//go:build integration

package api

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/superduck-ai/open-managed-agents/internal/auth"
	"github.com/superduck-ai/open-managed-agents/internal/codesessions"
	"github.com/superduck-ai/open-managed-agents/internal/config"
	"github.com/superduck-ai/open-managed-agents/internal/db"
	"github.com/superduck-ai/open-managed-agents/internal/filestore"
	"github.com/superduck-ai/open-managed-agents/internal/platformauth"
	"github.com/superduck-ai/open-managed-agents/internal/platformsession"
	"github.com/superduck-ai/open-managed-agents/internal/secrets"
	localkeys "github.com/superduck-ai/open-managed-agents/internal/secrets/local"
)

func platformAdminAPIDatabase(t *testing.T) *db.DB {
	t.Helper()
	address := os.Getenv("TEST_MIGRATION_DATABASE_URL")
	if address == "" {
		t.Skip("需要隔离 PostgreSQL；跳过不能视为验收通过")
	}
	connection, err := pgx.Connect(t.Context(), address)
	if err != nil {
		t.Fatal(err)
	}
	schema := "platform_admin_api_" + strings.ReplaceAll(uuid.NewV4().String(), "-", "")
	if _, err := connection.Exec(t.Context(), "CREATE SCHEMA "+schema); err != nil {
		_ = connection.Close(t.Context())
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_, _ = connection.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE")
		_ = connection.Close(context.Background())
	})
	parsed, err := url.Parse(address)
	if err != nil {
		t.Fatal(err)
	}
	query := parsed.Query()
	query.Set("search_path", schema)
	parsed.RawQuery = query.Encode()
	database, err := db.Open(t.Context(), config.Config{Database: config.DatabaseConfig{URL: parsed.String()}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(database.Close)
	if err := database.Migrate(t.Context()); err != nil {
		t.Fatal(err)
	}
	return database
}

func TestPlatformAdminOrganizationAccessPostgres(t *testing.T) {
	database := platformAdminAPIDatabase(t)
	operator, ordinary, outsider := uuid.NewV4().String(), uuid.NewV4().String(), uuid.NewV4().String()
	var home, foreign string
	if err := database.WithPlatformAuthTx(t.Context(), func(tx db.PlatformAuthTxStore) error {
		org, err := tx.InsertOrganization(t.Context(), db.PlatformAuthOrganizationInput{Name: "权限隔离来源组织"})
		if err != nil {
			return err
		}
		home = org.UUID
		target, err := tx.InsertOrganization(t.Context(), db.PlatformAuthOrganizationInput{Name: "未加入的组织"})
		if err != nil {
			return err
		}
		foreign = target.UUID
		for _, account := range []struct {
			id, org, role string
		}{{operator, home, "user"}, {ordinary, home, "admin"}, {outsider, home, "user"}, {ordinary, foreign, "admin"}} {
			if _, err := tx.InsertUser(t.Context(), db.PlatformAuthUserInput{UUID: account.id, ExternalID: "user_" + account.id, OrganizationUUID: account.org, Email: account.id + "@example.com", Role: account.role}); err != nil {
				return err
			}
		}
		if _, err := tx.InsertWorkspace(t.Context(), db.PlatformAuthWorkspaceInput{UUID: uuid.NewV4().String(), ExternalID: "wrkspc_home", OrganizationUUID: home, Name: "Default"}); err != nil {
			return err
		}
		_, err = tx.InsertWorkspace(t.Context(), db.PlatformAuthWorkspaceInput{UUID: uuid.NewV4().String(), ExternalID: "default", OrganizationUUID: foreign, Name: "Default"})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	store := platformsession.NewMemoryStore()
	for _, account := range []string{operator, ordinary, outsider} {
		if err := store.Save(t.Context(), account, platformsession.Session{UserUUID: account, UserExternalID: "user_" + account, VerifiedEmail: account + "@example.com", OrganizationUUID: home, AuthenticationMethod: "email_code_v1", ExpiresAt: new(time.Now().Add(time.Hour))}); err != nil {
			t.Fatal(err)
		}
	}
	credentials, err := codesessions.NewSessionCredentials(config.Config{})
	if err != nil {
		t.Fatal(err)
	}
	fileCredentials, err := filestore.NewTokenCredentials(config.Config{})
	if err != nil {
		t.Fatal(err)
	}
	provider := platformauth.New(config.AuthConfig{SMTP: config.EmailSMTPConfig{Addr: "localhost:1587", Password: "隔离测试"}}, database, nil, nil)
	keyProvider, err := localkeys.New(localkeys.KeyMaterial{KEK: make([]byte, 32)}, nil)
	if err != nil {
		t.Fatal(err)
	}
	serverConfig := config.Config{ExternalIntegration: config.ExternalIntegrationConfig{AdminEmails: []string{operator + "@example.com"}}}
	server := NewServer(ServerDeps{VaultSecrets: secrets.NewService(keyProvider), DB: database, Config: serverConfig, PlatformStore: store, PlatformAuth: provider, CodeSessionCredentials: credentials, FilestoreCredentials: fileCredentials})
	request := func(t *testing.T, method, path, account, org, workspace string, want int, bodies ...string) {
		t.Helper()
		body := `{}`
		if len(bodies) > 0 {
			body = bodies[0]
		}
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.AddCookie(&http.Cookie{Name: "sessionKey", Value: account})
		r.Header.Set("X-CSRF-Token", auth.PlatformCSRFToken(account))
		r.Header.Set("X-Organization-UUID", org)
		r.Header.Set("X-Workspace-ID", workspace)
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		server.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("%s %s：状态 %d，预期 %d：%s", method, path, w.Code, want, w.Body.String())
		}
	}
	request(t, "GET", "/api/platform-admin/organizations", operator, home, "default", 200)
	request(t, "GET", "/api/platform-admin/organizations", ordinary, home, "default", 403)
	request(t, "GET", "/v1/agents?beta=true", operator, home, "default", 200)
	workspace, err := database.CreateAdminWorkspace(t.Context(), db.AdminWorkspace{UUID: uuid.NewV4().String(), ExternalID: "wrkspc_private", OrganizationUUID: home, Name: "未加入的工作区", CreatedAt: time.Now(), DataResidency: []byte(`{}`), Tags: []byte(`{}`)})
	if err != nil {
		t.Fatal(err)
	}
	t.Run("按工作区初始化只使用真实超管权限", func(t *testing.T) {
		target, err := database.CreateAdminWorkspace(t.Context(), db.AdminWorkspace{UUID: uuid.NewV4().String(), ExternalID: "wrkspc_link", OrganizationUUID: foreign, Name: "反馈", CreatedAt: time.Now(), DataResidency: []byte("{}"), Tags: []byte("{}")})
		if err != nil {
			t.Fatal(err)
		}
		for _, id := range []string{target.ExternalID, "missing", "default"} {
			path := "/api/bootstrap?target_workspace_id=" + id
			request(t, "GET", path, "", "", "", 401)
			request(t, "GET", path, ordinary, "", "", 403)
		}
		orphan := target
		orphan.UUID, orphan.ExternalID, orphan.OrganizationUUID = uuid.NewV4().String(), "wrkspc_orphan", uuid.NewV4().String()
		if _, err := database.CreateAdminWorkspace(t.Context(), orphan); err != nil {
			t.Fatal(err)
		}
		for _, id := range []string{"missing", "default", target.UUID, orphan.ExternalID} {
			request(t, "GET", "/api/bootstrap?target_workspace_id="+id, operator, "", "", 404)
		}
		path := "/api/bootstrap?target_workspace_id=" + target.ExternalID
		request(t, "GET", "/api/bootstrap?target_workspace_id=", operator, "", "", 400)
		request(t, "GET", path, operator, home, "", 400)
		request(t, "GET", path, operator, "", workspace.ExternalID, 400)
		for _, header := range []string{"X-Api-Key", "Authorization"} {
			r := httptest.NewRequest(http.MethodGet, path, nil)
			r.AddCookie(&http.Cookie{Name: "sessionKey", Value: operator})
			r.Header.Set(header, "unused")
			w := httptest.NewRecorder()
			server.ServeHTTP(w, r)
			if w.Code != 403 {
				t.Fatalf("credential status = %d", w.Code)
			}
		}
		r := httptest.NewRequest(http.MethodGet, path, nil)
		r.AddCookie(&http.Cookie{Name: "sessionKey", Value: operator})
		w := httptest.NewRecorder()
		server.ServeHTTP(w, r)
		var result struct {
			Account struct {
				UUID string `json:"uuid"`
			} `json:"account"`
			Access struct {
				Source       string `json:"source"`
				Organization struct {
					UUID string `json:"uuid"`
				} `json:"organization"`
			} `json:"organization_access"`
		}
		if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || w.Code != 200 || result.Account.UUID != operator || result.Access.Organization.UUID != foreign || result.Access.Source != "platform_admin" || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("workspace bootstrap status=%d account=%v access=%+v err=%v", w.Code, result.Account, result.Access, err)
		}
		if _, err = database.GetActivePlatformUserByEmail(t.Context(), foreign, operator+"@example.com"); !errors.Is(err, db.ErrNotFound) {
			t.Fatalf("unexpected membership: %v", err)
		}
		if _, err = database.ArchiveAdminWorkspace(t.Context(), foreign, target.ExternalID); err != nil {
			t.Fatal(err)
		}
		request(t, "GET", path, operator, "", "", 404)
	})
	t.Run("普通账号拒绝且超管实时授权目标组织", func(t *testing.T) {
		request(t, "GET", "/v1/agents?beta=true", outsider, foreign, "default", 403)
		request(t, "GET", "/v1/agents?beta=true&organization_uuid="+foreign, operator, "", "default", 403)
		request(t, "GET", "/v1/agents?beta=true", operator, foreign, workspace.ExternalID, 403)
		request(t, "GET", "/api/console/organizations/"+home+"/members", operator, foreign, "default", 404)
		request(t, "GET", "/api/bootstrap", operator, foreign, "default", 200)
		request(t, "GET", "/v1/agents?beta=true", operator, home, "default", 200)
		request(t, "GET", "/v1/agents?beta=true", operator, foreign, "default", 200)
		request(t, "GET", "/v1/agents?beta=true", operator, home, workspace.ExternalID, 200)
		request(t, "GET", "/api/console/organizations/"+home+"/members", operator, home, "default", 200)
		request(t, "GET", "/api/platform-admin/organizations/"+foreign, ordinary, foreign, "default", 403)
		request(t, "GET", "/api/platform-admin/organizations/"+foreign, operator, foreign, workspace.ExternalID, 200)
		request(t, "GET", "/v1/agents?beta=true", ordinary, home, "default", 200)
	})
	t.Run("旧会话和开发认证配置不能激活平台访问", func(t *testing.T) {
		if err := store.Save(t.Context(), "legacy", platformsession.Session{UserUUID: operator, UserExternalID: "user_" + operator, VerifiedEmail: operator + "@example.com", OrganizationUUID: home}); err != nil {
			t.Fatal(err)
		}
		request(t, "GET", "/v1/agents?beta=true", "legacy", foreign, "default", 403)
		request(t, "GET", "/api/bootstrap?target_workspace_id=wrkspc_home", "legacy", "", "", 403)
		trustedProvider := server.platformAuth
		server.platformAuth = platformauth.New(config.AuthConfig{}, database, nil, nil)
		defer func() { server.platformAuth = trustedProvider }()
		request(t, "GET", "/api/bootstrap?target_workspace_id=wrkspc_home", operator, "", "", 403)
		request(t, "GET", "/v1/agents?beta=true", operator, foreign, "default", 403)
	})
	t.Run("目标不存在仍拒绝", func(t *testing.T) {
		request(t, "GET", "/api/bootstrap", operator, uuid.NewV4().String(), "default", 404)
	})
	t.Run("非成员平台来源可创建资源且不创建成员", func(t *testing.T) {
		request(t, "POST", "/api/console/organizations/"+foreign+"/llm_providers", operator, foreign, "default", 201, `{"name":"Platform","slug":"platform","base_url":"https://models.example.com","api_key":"test-provider-key","model_ids":["claude-sonnet"]}`)
		request(t, "POST", "/v1/agents?beta=true", outsider, foreign, "default", 403, `{"name":"refused","model":"claude-sonnet"}`)
		r := httptest.NewRequest(http.MethodPost, "/v1/agents?beta=true", strings.NewReader(`{"name":"platform-agent","model":"claude-sonnet"}`))
		r.AddCookie(&http.Cookie{Name: "sessionKey", Value: operator})
		r.Header.Set("X-Organization-UUID", foreign)
		w := httptest.NewRecorder()
		server.ServeHTTP(w, r)
		if w.Code != http.StatusOK {
			t.Fatalf("不带 CSRF 的平台会话 /v1 写请求 status=%d body=%s", w.Code, w.Body.String())
		}
		request(t, "GET", "/api/console/organizations/"+foreign+"/workspaces", operator, foreign, "default", 200)
		request(t, "GET", "/api/console/organizations/"+foreign+"/llm_providers", operator, foreign, "default", 200)
		request(t, "POST", "/api/console/organizations/"+foreign+"/workspaces/default/api_keys", operator, foreign, "default", 200, `{"name":"platform key"}`)
		if _, err := database.GetActivePlatformUserByEmail(t.Context(), foreign, operator+"@example.com"); !errors.Is(err, db.ErrNotFound) {
			t.Fatalf("不应创建成员: %v", err)
		}
		keys, err := database.ListConsoleAPIKeys(t.Context(), foreign, nil)
		if err != nil || len(keys) != 1 || keys[0].CreatedByUserUUID != nil {
			t.Fatalf("keys=%+v err=%v", keys, err)
		}
	})
	t.Run("移除组织成员不撤销独立后台授权", func(t *testing.T) {
		if _, err := database.DeleteAdminUser(t.Context(), home, "user_"+operator); err != nil {
			t.Fatal(err)
		}
		request(t, "GET", "/v1/agents?beta=true", operator, home, "default", 200)
		request(t, "GET", "/api/platform-admin/organizations/"+foreign, operator, "失效组织", "失效工作区", 200)
	})
	t.Run("授权依赖故障明确拒绝", func(t *testing.T) {
		database.Close()
		request(t, "GET", "/api/bootstrap", operator, foreign, "default", 503)
	})
}

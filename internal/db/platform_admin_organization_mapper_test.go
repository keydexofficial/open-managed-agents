package db

import (
	"database/sql/driver"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/superduck-ai/yourbatis"
)

func TestPlatformAdminOrganizationMapperBindings(t *testing.T) {
	organization := mapperTestResponse{columns: []string{"uuid", "name", "website", "industry", "management_version", "created_at", "member_count", "admin_count", "workspace_count"}, rows: [][]driver.Value{{"org", "组织", "", "", int64(2), time.Now(), int64(3), int64(1), int64(2)}}}
	for _, tc := range []struct {
		name      string
		call      func(PlatformAdminOrganizationMapper) error
		response  mapperTestResponse
		args      []any
		kind      yourbatis.StatementKind
		fragments []string
	}{
		{"Exists", func(m PlatformAdminOrganizationMapper) error { _, err := m.Exists(t.Context(), "org"); return err }, mapperTestResponse{columns: []string{"found"}, rows: [][]driver.Value{{true}}}, []any{"org"}, yourbatis.StatementSelect, []string{"SELECT EXISTS (SELECT 1 FROM organizations WHERE uuid = $1)"}},
		{"Find", func(m PlatformAdminOrganizationMapper) error { _, err := m.Find(t.Context(), "org"); return err }, organization, []any{"org"}, yourbatis.StatementSelect, []string{"FROM organizations o WHERE o.uuid = $1", "u.organization_uuid = o.uuid AND u.deleted_at IS NULL AND u.role = 'admin'"}},
		{"FindWorkspaceOrganization", func(m PlatformAdminOrganizationMapper) error {
			_, err := m.FindWorkspaceOrganization(t.Context(), "wrkspc_target")
			return err
		}, mapperTestResponse{columns: []string{"organization_uuid"}, rows: [][]driver.Value{{"org"}}}, []any{"wrkspc_target"}, yourbatis.StatementSelect, []string{"w.external_id = $1", "w.external_id <> 'default'", "w.archived_at IS NULL"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			failure := errors.New("执行失败")
			executor := newMapperTestExecutor(t, mapperTestResponse{queryErr: failure, execErr: failure})
			if err := tc.call(NewPlatformAdminOrganizationMapper(executor)); !errors.Is(err, failure) {
				t.Fatalf("未保留执行错误：%v", err)
			}
			executor = newMapperTestExecutor(t, tc.response)
			if err := tc.call(NewPlatformAdminOrganizationMapper(executor)); err != nil {
				t.Fatal(err)
			}
			assertMapperTestExecution(t, executor, "PlatformAdminOrganizationMapper."+tc.name, tc.kind, tc.args, tc.fragments...)
		})
	}
}

func TestPlatformAdminOrganizationMapperPagination(t *testing.T) {
	for _, cursor := range []string{"", "cursor"} {
		query := PlatformAdminPageQuery{OrganizationUUID: "org", Query: "组织'检索", After: cursor, Limit: 21}
		call := func(m PlatformAdminOrganizationMapper) error { _, err := m.List(t.Context(), query); return err }
		failure := errors.New("查询失败")
		executor := newMapperTestExecutor(t, mapperTestResponse{queryErr: failure})
		if err := call(NewPlatformAdminOrganizationMapper(executor)); !errors.Is(err, failure) {
			t.Fatalf("未保留查询错误：%v", err)
		}
		executor = newMapperTestExecutor(t, mapperTestResponse{columns: []string{"uuid", "name", "website", "industry", "management_version", "created_at", "member_count", "admin_count", "workspace_count"}})
		if err := call(NewPlatformAdminOrganizationMapper(executor)); err != nil {
			t.Fatal(err)
		}
		args := []any{query.Query, query.Query}
		fragments := []string{"o.name ILIKE '%' || $1 || '%' OR o.uuid::text = $2", "ORDER BY o.uuid LIMIT"}
		if cursor != "" {
			args = append(args, cursor)
			fragments = append(fragments, "o.uuid > $3")
		}
		args = append(args, query.Limit)
		assertMapperTestExecution(t, executor, "PlatformAdminOrganizationMapper.List", yourbatis.StatementSelect, args, fragments...)
		if strings.Contains(executor.bound.SQL, query.Query) {
			t.Fatal("查询值不应拼接到 SQL")
		}
	}
}

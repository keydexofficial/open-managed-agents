package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os/user"
	"slices"
	"strings"
	"uuid"

	"github.com/superduck-ai/open-managed-agents/internal/config"
	"github.com/superduck-ai/open-managed-agents/internal/logging"
	"github.com/superduck-ai/open-managed-agents/internal/platform"
	"github.com/superduck-ai/yourbatis"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
)

var (
	ErrNotFound                       = platform.ErrNotFound
	ErrInvalidState                   = errors.New("invalid state")
	ErrSessionInputPaused             = errors.New("session input is paused; resolve pending tools or budget first")
	ErrSessionInterruptTargetInvalid  = errors.New("interrupt target is terminated or invalid")
	ErrSessionInputConflict           = errors.New("session cannot accept input")
	ErrSessionToolUseNotPending       = fmt.Errorf("%w: tool use is not pending", ErrSessionInputConflict)
	ErrSessionToolConfirmationInvalid = errors.New("tool confirmation requires a pending ask event")
	ErrInvalidCursor                  = errors.New("invalid page cursor")
	ErrPreconditionFailed             = errors.New("precondition failed")
	ErrConsoleIdentityNotFound        = errors.New("console identity not found")
	ErrConsoleIdentityDisabled        = errors.New("console identity disabled")
	ErrDuplicate                      = errors.New("duplicate")
	ErrVersionConflict                = errors.New("version conflict")
	ErrIncompleteSecretEnvelope       = errors.New("incomplete vault credential secret envelope")
	ErrWorkerEpochMismatch            = errors.New("worker epoch mismatch")
	ErrWorkerNotRegistered            = errors.New("worker not registered")
	ErrWorkerLeaseExpired             = errors.New("worker lease expired")
	ErrStorageLimitExceeded           = errors.New("storage limit exceeded")
	ErrStorageUsageUnderflow          = errors.New("storage usage underflow")
	ErrLimitExceeded                  = errors.New("limit exceeded")
	ErrFileInUse                      = errors.New("file is in use")
	ErrFileReferenceNotFound          = errors.New("file reference not found")
	ErrStaleSchedule                  = errors.New("stale deployment schedule")
	ErrWorkspaceArchived              = errors.New("workspace archived")
)

type DB struct {
	pool     *pgxpool.Pool
	mapperDB *yourbatis.DB
}

type APIKey struct {
	UUID                uuid.UUID
	ExternalID          string
	OrganizationUUID    uuid.UUID
	WorkspaceUUID       uuid.UUID
	WorkspaceExternalID string
	RuntimeUserUUID     string
}

const (
	maintenanceRoleExistsQuery     = `select exists(select 1 from pg_roles where rolname = $1)`
	maintenanceDatabaseExistsQuery = `
		select exists(select 1 from pg_database where datname = $1)
	`
)

func OpenExisting(ctx context.Context, cfg config.Config, logger *slog.Logger) (*DB, error) {
	pool, err := openPool(ctx, cfg.Database.URL)
	if err != nil {
		return nil, err
	}
	return newDB(pool, logger), nil
}

func Open(ctx context.Context, cfg config.Config, logger *slog.Logger) (*DB, error) {
	pool, err := openPool(ctx, cfg.Database.URL)
	if err == nil {
		return newDB(pool, logger), nil
	}

	if bootstrapErr := EnsureDatabase(ctx, cfg.Database.URL); bootstrapErr != nil {
		return nil, fmt.Errorf("connect database: %w; bootstrap database: %v", err, bootstrapErr)
	}

	pool, err = openPool(ctx, cfg.Database.URL)
	if err != nil {
		return nil, fmt.Errorf("connect database after bootstrap: %w", err)
	}
	return newDB(pool, logger), nil
}

func newDB(pool *pgxpool.Pool, logger *slog.Logger) *DB {
	sqlDB := newStandardDB(pool)
	mapperDB := yourbatis.NewDB(
		sqlDB,
		yourbatis.DialectPostgres,
		yourbatis.WithDatabaseID("postgres"),
		yourbatis.WithLogger(newStatementLogger(logging.LoggerOrDefault(logger))),
	)
	return &DB{
		pool:     pool,
		mapperDB: mapperDB,
	}
}

func newStandardDB(pool *pgxpool.Pool) *sql.DB {
	// OpenDBFromPool 会把 database/sql 的 MaxIdleConns 固定为 0，避免包装层长期占住
	// pgxpool 连接；最大连接数与连接寿命继续由上面的唯一 pgxpool 约束。
	return stdlib.OpenDBFromPool(pool)
}

func openPool(ctx context.Context, databaseURL string) (*pgxpool.Pool, error) {
	poolCfg, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		return nil, err
	}
	poolCfg.MaxConns = 10
	if _, configured := poolCfg.ConnConfig.RuntimeParams["search_path"]; !configured {
		poolCfg.ConnConfig.RuntimeParams["search_path"] = "oma,public"
	}
	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, err
	}
	return pool, nil
}

func (d *DB) Close() {
	if d == nil {
		return
	}
	if d.mapperDB != nil {
		_ = d.mapperDB.Close()
	}
	if d.pool != nil {
		d.pool.Close()
	}
}

// SQLDB exposes the Yourbatis-owned database/sql wrapper to integrations.
// Callers must not close it or use it for application queries.
func (d *DB) SQLDB() *sql.DB {
	return d.mapperDB.SQLDB()
}

// ListenerPool exposes the existing pool for integration-owned LISTEN connections.
// Callers must not close it or use it for application queries. Stop integrations
// before DB.Close so their dedicated listener connections are also closed.
func (d *DB) ListenerPool() *pgxpool.Pool {
	return d.pool
}

func EnsureDatabase(ctx context.Context, databaseURL string) error {
	var candidates []string
	for _, maintenanceDB := range []string{"postgres", "template1"} {
		if candidate, err := maintenanceURL(databaseURL, maintenanceDB); err == nil && !slices.Contains(candidates, candidate) {
			candidates = append(candidates, candidate)
		}
	}
	for _, candidate := range currentUserMaintenanceURLs(databaseURL) {
		if !slices.Contains(candidates, candidate) {
			candidates = append(candidates, candidate)
		}
	}

	var errs []string
	for _, candidate := range candidates {
		if err := ensureDatabaseWithMaintenanceConnection(ctx, databaseURL, candidate); err != nil {
			errs = append(errs, fmt.Sprintf("%s: %v", redactPassword(candidate), err))
			continue
		}
		return nil
	}
	return fmt.Errorf("all database bootstrap connection attempts failed: %s", strings.Join(errs, "; "))
}

func ensureDatabaseWithMaintenanceConnection(ctx context.Context, databaseURL, maintenanceDatabaseURL string) error {
	target, err := url.Parse(databaseURL)
	if err != nil {
		return fmt.Errorf("parse database URL: %w", err)
	}
	dbName := strings.TrimPrefix(target.Path, "/")
	if dbName == "" {
		return errors.New("database URL must include a database name")
	}
	role := target.User.Username()
	password, _ := target.User.Password()
	if role == "" {
		return errors.New("database URL must include a database user")
	}

	maintenancePool, err := openPool(ctx, maintenanceDatabaseURL)
	if err != nil {
		return fmt.Errorf("connect maintenance database: %w", err)
	}
	defer maintenancePool.Close()
	maintenanceSQL := newStandardDB(maintenancePool)
	defer maintenanceSQL.Close()

	var roleExists bool
	if err := maintenanceSQL.QueryRowContext(ctx, maintenanceRoleExistsQuery, role).Scan(&roleExists); err != nil {
		return fmt.Errorf("check role: %w", err)
	}
	if !roleExists {
		if _, err := maintenanceSQL.ExecContext(ctx, fmt.Sprintf("create role %s login password %s", quoteIdent(role), quoteLiteral(password))); err != nil {
			return fmt.Errorf("create role %s: %w", role, err)
		}
	} else if password != "" {
		if _, err := maintenanceSQL.ExecContext(ctx, fmt.Sprintf("alter role %s with password %s", quoteIdent(role), quoteLiteral(password))); err != nil {
			return fmt.Errorf("alter role %s password: %w", role, err)
		}
	}

	var dbExists bool
	if err := maintenanceSQL.QueryRowContext(ctx, maintenanceDatabaseExistsQuery, dbName).Scan(&dbExists); err != nil {
		return fmt.Errorf("check database: %w", err)
	}
	if !dbExists {
		if _, err := maintenanceSQL.ExecContext(ctx, fmt.Sprintf("create database %s owner %s", quoteIdent(dbName), quoteIdent(role))); err != nil {
			return fmt.Errorf("create database %s: %w", dbName, err)
		}
	}
	return nil
}

func maintenanceURL(databaseURL, databaseName string) (string, error) {
	parsed, err := url.Parse(databaseURL)
	if err != nil {
		return "", err
	}
	parsed.Path = "/" + databaseName
	return parsed.String(), nil
}

func currentUserMaintenanceURLs(databaseURL string) []string {
	current, err := user.Current()
	if err != nil || current.Username == "" {
		return nil
	}
	parsed, err := url.Parse(databaseURL)
	if err != nil {
		return nil
	}
	parsed.User = url.User(current.Username)
	urls := make([]string, 0, 2)
	for _, dbName := range []string{"postgres", "template1"} {
		clone := *parsed
		clone.Path = "/" + dbName
		urls = append(urls, clone.String())
	}
	return urls
}

func redactPassword(raw string) string {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.User == nil {
		return raw
	}
	username := parsed.User.Username()
	if _, hasPassword := parsed.User.Password(); hasPassword {
		parsed.User = url.UserPassword(username, "xxxxx")
	}
	return parsed.String()
}

func (d *DB) Migrate(ctx context.Context) error {
	standardDB := newStandardDB(d.pool)
	defer standardDB.Close()

	if _, err := standardDB.ExecContext(ctx, `CREATE SCHEMA IF NOT EXISTS oma`); err != nil {
		return fmt.Errorf("create oma schema: %w", err)
	}
	if err := runGooseMigrations(ctx, standardDB); err != nil {
		return err
	}
	for {
		count, err := d.BackfillUsageRecords(ctx, 500)
		if err != nil {
			return err
		}
		if count == 0 {
			return nil
		}
	}
}

func (d *DB) Seed(ctx context.Context, bootstrap config.BootstrapConfig) error {
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		organizationMapper := NewAdminOrganizationMapper(executor)
		if _, err := organizationMapper.LockSeed(ctx); err != nil {
			return err
		}

		organizationName := strings.TrimSpace(bootstrap.OrganizationName)
		if organizationName == "" {
			organizationName = "Default Organization"
		}
		workspaceName := strings.TrimSpace(bootstrap.WorkspaceName)
		if workspaceName == "" {
			workspaceName = "Default Workspace"
		}
		userName := strings.TrimSpace(bootstrap.UserName)
		if userName == "" {
			userName = "Default User"
		}
		userEmail := strings.TrimSpace(bootstrap.UserEmail)
		if userEmail == "" {
			userEmail = "admin@example.invalid"
		}
		projectID := strings.TrimSpace(bootstrap.WorkspaceExternalID)
		if projectID == "" {
			projectID = "default"
		}
		userID := strings.TrimSpace(bootstrap.UserExternalID)
		if userID == "" {
			userID = "seed_user"
		}

		seed := NewSharedSeedMapper(executor)
		organization, err := seed.UpsertOrganization(ctx, sharedSeedOrganizationParams{
			ID:           "seed_org",
			UUID:         uuid.NewV4().String(),
			Name:         organizationName,
			BillingEmail: userEmail,
		})
		if err != nil {
			return err
		}
		project, err := seed.UpsertProject(ctx, sharedSeedProjectParams{
			ID:             projectID,
			UUID:           uuid.NewV4().String(),
			Name:           workspaceName,
			OrganizationID: organization.ID,
		})
		if err != nil {
			return err
		}
		user, err := seed.UpsertUser(ctx, sharedSeedUserParams{
			ID:    userID,
			UUID:  uuid.NewV4().String(),
			Email: userEmail,
			Name:  userName,
		})
		if err != nil {
			return err
		}
		if _, err := seed.UpsertMembership(ctx, sharedSeedMembershipParams{
			ID:             "seed_membership",
			UserID:         user.ID,
			OrganizationID: organization.ID,
		}); err != nil {
			return err
		}
		if err := seed.EnsureOrganizationSettings(ctx, sharedSeedOrganizationSettingsParams{
			OrganizationUUID: organization.UUID,
			OrganizationID:   organization.ID,
		}); err != nil {
			return err
		}
		if err := seed.EnsureWorkspaceSettings(ctx, sharedSeedWorkspaceSettingsParams{
			ProjectUUID:      project.UUID,
			ProjectID:        project.ID,
			OrganizationUUID: organization.UUID,
			IsDefault:        true,
		}); err != nil {
			return err
		}

		for _, key := range bootstrap.SeedAPIKeys {
			if strings.TrimSpace(key.ExternalID) == "" || key.Key == "" {
				return errors.New("seed api keys must include external_id and key")
			}
			if err := seed.UpsertAPIKey(ctx, sharedSeedAPIKeyParams{
				ID:          key.ExternalID,
				Token:       key.Key,
				Description: key.ExternalID,
				ProjectID:   project.ID,
				UserID:      user.ID,
			}); err != nil {
				return err
			}
		}
		return nil
	})
}

func (d *DB) GetAPIKey(ctx context.Context, keyHash string) (APIKey, error) {
	mapper := NewAdminAPIKeyMapper(d.mapperDB)
	row, err := mapper.FindActiveByKeyHash(ctx, keyHash)
	if err != nil {
		return APIKey{}, mapNoRows(err)
	}
	return row.apiKey()
}

func (d *DB) GetAPIKeyByToken(ctx context.Context, token string) (APIKey, error) {
	mapper := NewAdminAPIKeyMapper(d.mapperDB)
	row, err := mapper.FindActiveByToken(ctx, token)
	if err != nil {
		return APIKey{}, mapNoRows(err)
	}
	return row.apiKey()
}

func (r apiKeyAuthRow) apiKey() (APIKey, error) {
	keyUUID, err := parseDBUUID("api_key_uuid", r.UUID)
	if err != nil {
		return APIKey{}, err
	}
	organizationUUID, err := parseDBUUID("organization_uuid", r.OrganizationUUID)
	if err != nil {
		return APIKey{}, err
	}
	workspaceUUID, err := parseDBUUID("workspace_uuid", r.WorkspaceUUID)
	if err != nil {
		return APIKey{}, err
	}
	return APIKey{
		UUID:                keyUUID,
		ExternalID:          r.ExternalID,
		OrganizationUUID:    organizationUUID,
		WorkspaceUUID:       workspaceUUID,
		WorkspaceExternalID: r.WorkspaceExternalID,
		RuntimeUserUUID:     r.RuntimeUserUUID,
	}, nil
}

func quoteIdent(value string) string {
	return `"` + strings.ReplaceAll(value, `"`, `""`) + `"`
}

func quoteLiteral(value string) string {
	return `'` + strings.ReplaceAll(value, `'`, `''`) + `'`
}

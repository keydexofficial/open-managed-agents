//go:build integration

package db

import (
	"context"
	"database/sql"
	"io/fs"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"
)

func newIsolatedMigrationTestDatabase(t *testing.T, databaseURL string) (context.Context, *sql.DB, *goose.Provider) {
	t.Helper()
	ctx := context.Background()
	adminPool, err := pgxpool.New(ctx, databaseURL)
	if err != nil {
		t.Fatalf("open migration administration database: %v", err)
	}
	schema := "migration_environment_work_" + strings.ReplaceAll(time.Now().UTC().Format("20060102150405.000000000"), ".", "")
	if _, err := adminPool.Exec(ctx, "create schema "+schema); err != nil {
		adminPool.Close()
		t.Fatalf("create isolated migration schema: %v", err)
	}
	poolConfig, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		_, _ = adminPool.Exec(ctx, "drop schema "+schema+" cascade")
		adminPool.Close()
		t.Fatalf("parse migration database URL: %v", err)
	}
	poolConfig.ConnConfig.RuntimeParams["search_path"] = schema + ",public"
	pool, err := pgxpool.NewWithConfig(ctx, poolConfig)
	if err != nil {
		_, _ = adminPool.Exec(ctx, "drop schema "+schema+" cascade")
		adminPool.Close()
		t.Fatalf("open isolated migration database: %v", err)
	}
	standardDB := stdlib.OpenDBFromPool(pool)
	if _, err := standardDB.ExecContext(ctx, sharedTenancySchemaSQL); err != nil {
		_ = standardDB.Close()
		pool.Close()
		_, _ = adminPool.Exec(ctx, "drop schema "+schema+" cascade")
		adminPool.Close()
		t.Fatalf("create shared tenancy schema: %v", err)
	}
	t.Cleanup(func() {
		_ = standardDB.Close()
		pool.Close()
		_, _ = adminPool.Exec(context.Background(), "drop schema "+schema+" cascade")
		adminPool.Close()
	})
	return ctx, standardDB, newMigrationTestProvider(t, standardDB)
}

func newMigrationTestProvider(t *testing.T, standardDB *sql.DB) *goose.Provider {
	t.Helper()
	migrationFS, err := fs.Sub(embeddedMigrations, "migrations")
	if err != nil {
		t.Fatalf("open embedded migrations: %v", err)
	}
	provider, err := goose.NewProvider(
		goose.DialectPostgres,
		standardDB,
		migrationFS,
		goose.WithDisableGlobalRegistry(true),
		goose.WithLogger(goose.NopLogger()),
	)
	if err != nil {
		t.Fatalf("create migration provider: %v", err)
	}
	return provider
}

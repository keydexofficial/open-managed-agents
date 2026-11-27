//go:build integration

package db

import (
	"os"
	"testing"

	"github.com/superduck-ai/open-managed-agents/internal/auth"
	"github.com/superduck-ai/open-managed-agents/internal/config"
	"github.com/superduck-ai/yourbatis"
)

func TestSharedTenancyAuthPostgres(t *testing.T) {
	databaseURL := os.Getenv("TEST_MIGRATION_DATABASE_URL")
	if databaseURL == "" {
		t.Skip("TEST_MIGRATION_DATABASE_URL is not set")
	}
	ctx, standard, migrations := newIsolatedMigrationTestDatabase(t, databaseURL)
	if _, err := migrations.Up(ctx); err != nil {
		t.Fatal(err)
	}
	database := &DB{mapperDB: yourbatis.NewDB(standard, yourbatis.DialectPostgres)}
	const (
		secret    = "sk-ant-shared-tenancy-test"
		projectID = "proj_shared_tenancy"
		userID    = "user_shared_tenancy"
		userEmail = "shared-tenancy@example.invalid"
	)
	if err := database.Seed(ctx, config.BootstrapConfig{
		OrganizationName:    "Shared Tenancy",
		WorkspaceExternalID: projectID,
		WorkspaceName:       "Shared Project",
		UserExternalID:      userID,
		UserEmail:           userEmail,
		UserName:            "Shared User",
		SeedAPIKeys: []config.SeedAPIKey{{
			ExternalID: "apikey_shared_tenancy",
			Key:        secret,
		}},
	}); err != nil {
		t.Fatal(err)
	}

	key, err := database.GetAPIKey(ctx, auth.HashAPIKey(secret))
	if err != nil {
		t.Fatal(err)
	}
	if key.ExternalID != "apikey_shared_tenancy" || key.WorkspaceExternalID != projectID {
		t.Fatalf("api key = %+v", key)
	}
	membership, err := database.FindSharedSessionMembership(ctx, userID, userEmail)
	if err != nil {
		t.Fatal(err)
	}
	if membership.UserExternalID != userID || membership.OrganizationUUID != key.OrganizationUUID.String() {
		t.Fatalf("membership = %+v, key organization = %s", membership, key.OrganizationUUID)
	}
	if membership.UserUUID == "" {
		t.Fatal("membership user uuid is empty")
	}
}

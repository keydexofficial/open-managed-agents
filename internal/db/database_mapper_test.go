package db

import (
	"testing"

	"github.com/superduck-ai/yourbatis"
)

func TestDatabaseSeedMapperBuilders(t *testing.T) {
	organizationUUID := "11111111-1111-4111-8111-111111111111"
	workspaceUUID := "22222222-2222-4222-8222-222222222222"
	userUUID := "33333333-3333-4333-8333-333333333333"

	contracts := []mapperBuilderContract{
		{
			statement: adminOrganizationMapperSeedDefaultStatement,
			bound: buildAdminOrganizationMapperSeedDefault(
				yourbatis.DialectPostgres, "workspace_default", "default",
			),
			wantID:            "AdminOrganizationMapper.SeedDefault",
			wantKind:          yourbatis.StatementSelect,
			wantArgumentNames: []string{"workspaceExternalID", "name", "name"},
			wantSQLFragments:  []string{"WITH existing AS", "INSERT INTO organizations", "SELECT uuid FROM updated"},
		},
		{
			statement:         adminWorkspaceMapperSeedDefaultStatement,
			bound:             buildAdminWorkspaceMapperSeedDefault(yourbatis.DialectPostgres, "workspace_default", organizationUUID, "default"),
			wantID:            "AdminWorkspaceMapper.SeedDefault",
			wantKind:          yourbatis.StatementInsert,
			wantArgumentNames: []string{"externalID", "organizationUUID", "name"},
			wantSQLFragments:  []string{"INSERT INTO workspaces", "ON CONFLICT (external_id)"},
		},
		{
			statement:         adminUserMapperSeedDefaultStatement,
			bound:             buildAdminUserMapperSeedDefault(yourbatis.DialectPostgres, "user_default", organizationUUID, "admin@example.local", "Local Admin"),
			wantID:            "AdminUserMapper.SeedDefault",
			wantKind:          yourbatis.StatementInsert,
			wantArgumentNames: []string{"externalID", "organizationUUID", "email", "name"},
			wantSQLFragments:  []string{"INSERT INTO users", "ON CONFLICT (external_id)"},
		},
		{
			statement: adminAPIKeyMapperSeedDefaultStatement,
			bound: buildAdminAPIKeyMapperSeedDefault(yourbatis.DialectPostgres, seedAdminAPIKeyParams{
				ExternalID: "api_key_default", WorkspaceUUID: workspaceUUID, KeyHash: "hash",
				CreatedByUserUUID: userUUID, Name: "default", PartialKeyHint: "sk-ant...test",
			}),
			wantID:   "AdminAPIKeyMapper.SeedDefault",
			wantKind: yourbatis.StatementInsert,
			wantArgumentNames: []string{
				"params.ExternalID", "params.WorkspaceUUID", "params.KeyHash",
				"params.CreatedByUserUUID", "params.Name", "params.PartialKeyHint",
			},
			wantSensitiveArgumentNames: []string{"params.KeyHash"},
			wantSQLFragments:           []string{"INSERT INTO api_keys", "ON CONFLICT (external_id)"},
		},
	}

	for _, contract := range contracts {
		t.Run(contract.wantID, func(t *testing.T) {
			assertMapperBuilderContract(t, contract)
		})
	}
}

func TestAPIKeyAuthenticationMapperBuilder(t *testing.T) {
	assertMapperBuilderContract(t, mapperBuilderContract{
		statement:                  adminAPIKeyMapperFindActiveByKeyHashStatement,
		bound:                      buildAdminAPIKeyMapperFindActiveByKeyHash(yourbatis.DialectPostgres, "hash"),
		wantID:                     "AdminAPIKeyMapper.FindActiveByKeyHash",
		wantKind:                   yourbatis.StatementSelect,
		wantArgumentNames:          []string{"keyHash"},
		wantSensitiveArgumentNames: []string{"keyHash"},
		wantSQLFragments:           []string{"WHERE ak.key_hash = $1", "ak.status = 'active'"},
	})
	assertMapperBuilderContract(t, mapperBuilderContract{
		statement:                  adminAPIKeyMapperFindActiveByTokenStatement,
		bound:                      buildAdminAPIKeyMapperFindActiveByToken(yourbatis.DialectPostgres, "token"),
		wantID:                     "AdminAPIKeyMapper.FindActiveByToken",
		wantKind:                   yourbatis.StatementSelect,
		wantArgumentNames:          []string{"token"},
		wantSensitiveArgumentNames: []string{"token"},
		wantSQLFragments:           []string{"FROM public.\"api_key\"", "a.token = $1", "COALESCE(p.status, 'active') = 'active'"},
	})
}

func TestLangRouterKeyMapperBuilders(t *testing.T) {
	organizationUUID := "11111111-1111-4111-8111-111111111111"
	assertMapperBuilderContract(t, mapperBuilderContract{
		statement: langRouterKeyMapperFindActiveTokenStatement,
		bound: buildLangRouterKeyMapperFindActiveToken(yourbatis.DialectPostgres, langRouterKeyParams{
			OrganizationUUID: organizationUUID,
		}),
		wantID:            "LangRouterKeyMapper.FindActiveToken",
		wantKind:          yourbatis.StatementSelect,
		wantArgumentNames: []string{"params.OrganizationUUID"},
		wantSQLFragments: []string{
			"a.description = 'Open Managed Agents'",
			"p.mode <> 'api-keys'",
			"COALESCE(p.status, 'active') = 'active'",
			"COALESCE(o.status, 'active') = 'active'",
		},
	})
	assertMapperBuilderContract(t, mapperBuilderContract{
		statement: langRouterKeyMapperEnsureActiveTokenStatement,
		bound: buildLangRouterKeyMapperEnsureActiveToken(yourbatis.DialectPostgres, langRouterEnsureParams{
			Token:            "lgrouter_test_token",
			OrganizationUUID: organizationUUID,
		}),
		wantID:                     "LangRouterKeyMapper.EnsureActiveToken",
		wantKind:                   yourbatis.StatementSelect,
		wantArgumentNames:          []string{"params.OrganizationUUID", "params.Token"},
		wantSensitiveArgumentNames: []string{"params.Token"},
		wantSQLFragments: []string{
			"'oma_default_' || project_id",
			"ON CONFLICT (id) DO NOTHING",
			"p.mode <> 'api-keys'",
			"CASE p.mode WHEN 'credits' THEN 0 WHEN 'hybrid' THEN 1 ELSE 2 END",
		},
	})
}

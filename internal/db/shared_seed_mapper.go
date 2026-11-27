package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper SharedSeedMapper -sql ./shared_seed_mapper.xml -out ./shared_seed_mapper.sqlmap.gen.go -dialect postgres

type sharedSeedOrganizationParams struct {
	ID           string
	UUID         string
	Name         string
	BillingEmail string
}

type sharedSeedProjectParams struct {
	ID             string
	UUID           string
	Name           string
	OrganizationID string
}

type sharedSeedUserParams struct {
	ID    string
	UUID  string
	Email string
	Name  string
}

type sharedSeedMembershipParams struct {
	ID             string
	UserID         string
	OrganizationID string
}

type sharedSeedOrganizationSettingsParams struct {
	OrganizationUUID string
	OrganizationID   string
}

type sharedSeedWorkspaceSettingsParams struct {
	ProjectUUID      string
	ProjectID        string
	OrganizationUUID string
	IsDefault        bool
}

type sharedSeedProjectNameParams struct {
	ProjectID string
	Name      string
}

type sharedSeedAPIKeyParams struct {
	ID          string
	Token       string
	Description string
	ProjectID   string
	UserID      string
}

type sharedSeedRow struct {
	ID   string `db:"id"`
	UUID string `db:"uuid"`
}

type SharedSeedMapper interface {
	UpsertOrganization(ctx context.Context, params sharedSeedOrganizationParams) (sharedSeedRow, error)
	UpsertProject(ctx context.Context, params sharedSeedProjectParams) (sharedSeedRow, error)
	UpdateProjectName(ctx context.Context, params sharedSeedProjectNameParams) error
	UpsertUser(ctx context.Context, params sharedSeedUserParams) (sharedSeedRow, error)
	UpsertMembership(ctx context.Context, params sharedSeedMembershipParams) (sharedSeedRow, error)
	EnsureOrganizationSettings(ctx context.Context, params sharedSeedOrganizationSettingsParams) error
	EnsureWorkspaceSettings(ctx context.Context, params sharedSeedWorkspaceSettingsParams) error
	UpsertAPIKey(ctx context.Context, params sharedSeedAPIKeyParams) error
}

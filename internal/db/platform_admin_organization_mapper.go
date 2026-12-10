package db

import (
	"context"
	"time"
)

//go:generate go tool sqlmapgen -dir $PWD -mapper PlatformAdminOrganizationMapper -sql ./platform_admin_organization_mapper.xml -out ./platform_admin_organization_mapper.sqlmap.gen.go -dialect postgres

type PlatformAdminOrganization struct {
	UUID           string    `db:"uuid"`
	Name           string    `db:"name"`
	Website        string    `db:"website"`
	Industry       string    `db:"industry"`
	Version        int64     `db:"management_version"`
	MemberCount    int64     `db:"member_count"`
	WorkspaceCount int64     `db:"workspace_count"`
	AdminCount     int64     `db:"admin_count"`
	CreatedAt      time.Time `db:"created_at"`
}

type PlatformAdminOrganizationMapper interface {
	List(ctx context.Context, params PlatformAdminPageQuery) ([]PlatformAdminOrganization, error)
	Exists(ctx context.Context, organizationUUID string) (bool, error)
	Find(ctx context.Context, organizationUUID string) (PlatformAdminOrganization, error)
	FindWorkspaceOrganization(ctx context.Context, externalID string) (string, error)
}

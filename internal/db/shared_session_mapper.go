package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper SharedSessionMapper -sql ./shared_session_mapper.xml -out ./shared_session_mapper.sqlmap.gen.go -dialect postgres

type sharedSessionMembershipParams struct {
	ExternalUserID string
	Email          string
}

type sharedSessionMembershipRow struct {
	UserUUID         string `db:"user_uuid"`
	UserExternalID   string `db:"user_external_id"`
	OrganizationUUID string `db:"organization_uuid"`
}

type SharedSessionMapper interface {
	FindMembership(ctx context.Context, params sharedSessionMembershipParams) (sharedSessionMembershipRow, error)
}

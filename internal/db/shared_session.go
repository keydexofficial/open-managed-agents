package db

import (
	"context"
	"strings"
)

type SharedSessionMembership struct {
	UserUUID         string
	UserExternalID   string
	OrganizationUUID string
}

func (d *DB) FindSharedSessionMembership(ctx context.Context, externalUserID, email string) (SharedSessionMembership, error) {
	externalUserID = strings.TrimSpace(externalUserID)
	email = strings.TrimSpace(email)
	if externalUserID == "" && email == "" {
		return SharedSessionMembership{}, ErrNotFound
	}
	row, err := NewSharedSessionMapper(d.mapperDB).FindMembership(ctx, sharedSessionMembershipParams{
		ExternalUserID: externalUserID,
		Email:          email,
	})
	if err != nil {
		return SharedSessionMembership{}, mapNoRows(err)
	}
	return SharedSessionMembership{
		UserUUID:         row.UserUUID,
		UserExternalID:   row.UserExternalID,
		OrganizationUUID: row.OrganizationUUID,
	}, nil
}

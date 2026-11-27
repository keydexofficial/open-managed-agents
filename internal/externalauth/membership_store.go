package externalauth

import (
	"context"

	"github.com/superduck-ai/open-managed-agents/internal/db"
)

type DBMembershipStore struct {
	DB *db.DB
}

func (s DBMembershipStore) FindMembership(ctx context.Context, externalUserID, email string) (Membership, error) {
	membership, err := s.DB.FindSharedSessionMembership(ctx, externalUserID, email)
	if err != nil {
		return Membership{}, err
	}
	return Membership{
		UserRef: UserRef{
			UUID:       membership.UserUUID,
			ExternalID: membership.UserExternalID,
		},
		OrganizationUUID: membership.OrganizationUUID,
	}, nil
}

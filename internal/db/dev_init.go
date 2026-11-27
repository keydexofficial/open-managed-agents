package db

import (
	"context"
	"uuid"

	"github.com/superduck-ai/yourbatis"
)

type DevIdentity struct {
	OrganizationUUID string
	OrganizationName string
	User             AdminUser
	Workspaces       []AdminWorkspace
}

type DevAPIKey struct {
	ExternalID  string
	Token       string
	Description string
	ProjectID   string
	UserID      string
}

func (d *DB) CreateDevIdentity(ctx context.Context, input DevIdentity) error {
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		seed := NewSharedSeedMapper(executor)
		organization, err := seed.UpsertOrganization(ctx, sharedSeedOrganizationParams{
			ID:           input.OrganizationUUID,
			UUID:         input.OrganizationUUID,
			Name:         input.OrganizationName,
			BillingEmail: input.User.Email,
		})
		if err != nil {
			return err
		}
		user, err := seed.UpsertUser(ctx, sharedSeedUserParams{
			ID:    input.User.ExternalID,
			UUID:  uuid.NewV4().String(),
			Email: input.User.Email,
			Name:  input.User.Name,
		})
		if err != nil {
			return err
		}
		if _, err := seed.UpsertMembership(ctx, sharedSeedMembershipParams{
			ID:             "dev_membership_" + organization.ID,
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
		for _, workspace := range input.Workspaces {
			project, err := seed.UpsertProject(ctx, sharedSeedProjectParams{
				ID:             workspace.ExternalID,
				UUID:           workspace.UUID,
				Name:           workspace.Name,
				OrganizationID: organization.ID,
			})
			if err != nil {
				return err
			}
			if err := seed.EnsureWorkspaceSettings(ctx, sharedSeedWorkspaceSettingsParams{
				ProjectUUID:      project.UUID,
				ProjectID:        project.ID,
				OrganizationUUID: organization.UUID,
				IsDefault:        workspace.IsDefault,
			}); err != nil {
				return err
			}
		}
		return nil
	})
}

func (d *DB) RenameDevProject(ctx context.Context, projectID, name string) error {
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		return NewSharedSeedMapper(executor).UpdateProjectName(ctx, sharedSeedProjectNameParams{
			ProjectID: projectID,
			Name:      name,
		})
	})
}

func (d *DB) UpsertDevAPIKey(ctx context.Context, input DevAPIKey) error {
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		return NewSharedSeedMapper(executor).UpsertAPIKey(ctx, sharedSeedAPIKeyParams{
			ID:          input.ExternalID,
			Token:       input.Token,
			Description: input.Description,
			ProjectID:   input.ProjectID,
			UserID:      input.UserID,
		})
	})
}

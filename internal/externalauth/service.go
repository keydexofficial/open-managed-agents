package externalauth

import (
	"context"
	"log/slog"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/config"
	"github.com/superduck-ai/open-managed-agents/internal/logging"
)

type UserRef struct {
	UUID       string
	ExternalID string
}

type Membership struct {
	UserRef
	OrganizationUUID string
}

type SessionDirectory interface {
	GetSession(ctx context.Context, cookieHeader string) (SessionIdentity, error)
}

type MembershipStore interface {
	FindMembership(ctx context.Context, externalUserID, email string) (Membership, error)
}

type SessionResult struct {
	UserRef
	HomeOrganizationUUID string
}

type Resolver struct {
	cfg         config.ExternalIntegrationConfig
	directory   SessionDirectory
	memberships MembershipStore
	logger      *slog.Logger
}

func NewResolver(cfg config.ExternalIntegrationConfig, directory SessionDirectory, memberships MembershipStore, logger *slog.Logger) *Resolver {
	return &Resolver{
		cfg:         cfg,
		directory:   directory,
		memberships: memberships,
		logger:      logging.LoggerOrDefault(logger),
	}
}

func (r *Resolver) Enabled() bool {
	return r != nil && r.cfg.Enabled && r.directory != nil && r.memberships != nil
}

func (r *Resolver) LoginURL() string {
	if r == nil || !r.cfg.Enabled {
		return ""
	}
	return r.cfg.LoginURL
}

func (r *Resolver) SessionCookieNames() []string {
	if r == nil {
		return nil
	}
	return append([]string(nil), r.cfg.SessionCookieNames...)
}

func (r *Resolver) SessionCookieDomain() string {
	if r == nil {
		return ""
	}
	return r.cfg.SessionCookieDomain
}

func (r *Resolver) SessionTTL() time.Duration {
	if r == nil || r.cfg.SessionTTL <= 0 {
		return 24 * time.Hour
	}
	return r.cfg.SessionTTL
}

func (r *Resolver) ResolveSession(ctx context.Context, cookieHeader string) (SessionResult, error) {
	if !r.Enabled() {
		return SessionResult{}, ErrNoSession
	}
	identity, err := r.directory.GetSession(ctx, cookieHeader)
	if err != nil {
		return SessionResult{}, err
	}
	membership, err := r.memberships.FindMembership(ctx, identity.ExternalUserID, identity.Email)
	if err != nil {
		return SessionResult{}, err
	}
	return SessionResult{
		UserRef:              membership.UserRef,
		HomeOrganizationUUID: membership.OrganizationUUID,
	}, nil
}

package externalauth

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/config"
)

type fakeSessionDirectory struct {
	identity SessionIdentity
	err      error
	calls    int
}

func (d *fakeSessionDirectory) GetSession(_ context.Context, _ string) (SessionIdentity, error) {
	d.calls++
	return d.identity, d.err
}

type fakeMembershipStore struct {
	membership Membership
	err        error
	calls      int
}

func (s *fakeMembershipStore) FindMembership(_ context.Context, _, _ string) (Membership, error) {
	s.calls++
	return s.membership, s.err
}

func sessionTestConfig() config.ExternalIntegrationConfig {
	return config.ExternalIntegrationConfig{
		Enabled:        true,
		Issuer:         "langrouter",
		APIBaseURL:     "https://api.example.com",
		GatewayBaseURL: "https://api.example.com",
		RequestTimeout: time.Second,
		SessionTTL:     time.Hour,
	}
}

func TestResolveSessionUsesSharedMembership(t *testing.T) {
	directory := &fakeSessionDirectory{identity: SessionIdentity{ExternalUserID: "user_1", Email: "user@example.com", Name: "User"}}
	memberships := &fakeMembershipStore{membership: Membership{
		UserRef:          UserRef{UUID: "membership_uuid", ExternalID: "user_1"},
		OrganizationUUID: "organization_uuid",
	}}
	resolver := NewResolver(sessionTestConfig(), directory, memberships, nil)

	result, err := resolver.ResolveSession(t.Context(), "cookie")
	if err != nil {
		t.Fatal(err)
	}
	if result.UUID != "membership_uuid" || result.ExternalID != "user_1" || result.HomeOrganizationUUID != "organization_uuid" {
		t.Fatalf("result = %+v", result)
	}
	if directory.calls != 1 || memberships.calls != 1 {
		t.Fatalf("directory calls = %d, membership calls = %d", directory.calls, memberships.calls)
	}
}

func TestResolveSessionPropagatesDirectoryFailure(t *testing.T) {
	directory := &fakeSessionDirectory{err: ErrInvalidToken}
	resolver := NewResolver(sessionTestConfig(), directory, &fakeMembershipStore{}, nil)

	if _, err := resolver.ResolveSession(t.Context(), "cookie"); !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("err = %v, want ErrInvalidToken", err)
	}
}

func TestResolveSessionPropagatesMissingMembership(t *testing.T) {
	directory := &fakeSessionDirectory{identity: SessionIdentity{ExternalUserID: "user_1", Email: "user@example.com"}}
	memberships := &fakeMembershipStore{err: errors.New("not found")}
	resolver := NewResolver(sessionTestConfig(), directory, memberships, nil)

	if _, err := resolver.ResolveSession(t.Context(), "cookie"); err == nil {
		t.Fatal("missing membership was accepted")
	}
}

func TestResolveSessionDisabled(t *testing.T) {
	cfg := sessionTestConfig()
	cfg.Enabled = false
	resolver := NewResolver(cfg, &fakeSessionDirectory{}, &fakeMembershipStore{}, nil)

	if _, err := resolver.ResolveSession(t.Context(), "cookie"); !errors.Is(err, ErrNoSession) {
		t.Fatalf("err = %v, want ErrNoSession", err)
	}
}

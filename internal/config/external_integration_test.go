package config

import (
	"slices"
	"testing"
)

func validExternalIntegration() ExternalIntegrationConfig {
	cfg := ExternalIntegrationConfig{
		Enabled:             true,
		Issuer:              "langrouter",
		APIBaseURL:          "https://api.langrouter.ai",
		GatewayBaseURL:      "https://api.langrouter.ai",
		LoginURL:            "https://langrouter.ai/login",
		SessionCookieNames:  []string{"better-auth.session_token"},
		SessionCookieDomain: ".langrouter.ai",
		RequestTimeout:      1,
		SessionTTL:          1,
	}
	normalizeExternalIntegration(&cfg)
	return cfg
}

func TestValidateExternalIntegrationAcceptsValidConfig(t *testing.T) {
	if err := validateExternalIntegration(EnvironmentProd, validExternalIntegration()); err != nil {
		t.Fatal(err)
	}
}

func TestValidateExternalIntegrationDisabledIgnoresEmptyConfig(t *testing.T) {
	if err := validateExternalIntegration(EnvironmentProd, ExternalIntegrationConfig{Enabled: false}); err != nil {
		t.Fatal(err)
	}
}

func TestValidateExternalIntegrationRejectsOriginPath(t *testing.T) {
	cfg := validExternalIntegration()
	cfg.APIBaseURL = "https://api.langrouter.ai/v1"
	if err := validateExternalIntegration(EnvironmentProd, cfg); err == nil {
		t.Fatal("origin with path was accepted")
	}
}

func TestValidateExternalIntegrationRejectsInsecureOriginInProduction(t *testing.T) {
	cfg := validExternalIntegration()
	cfg.APIBaseURL = "http://api.langrouter.ai"
	if err := validateExternalIntegration(EnvironmentProd, cfg); err == nil {
		t.Fatal("http origin was accepted in prod")
	}
	cfg.APIBaseURL = "http://api.langrouter.ai"
	if err := validateExternalIntegration(EnvironmentDev, cfg); err != nil {
		t.Fatalf("http origin rejected in dev: %v", err)
	}
}

func TestValidateExternalIntegrationRejectsEmptyCookieNames(t *testing.T) {
	cfg := validExternalIntegration()
	cfg.SessionCookieNames = nil
	if err := validateExternalIntegration(EnvironmentProd, cfg); err == nil {
		t.Fatal("empty session cookie names were accepted")
	}
}

func TestValidateExternalIntegrationRejectsNonPositiveTTL(t *testing.T) {
	cfg := validExternalIntegration()
	cfg.SessionTTL = 0
	if err := validateExternalIntegration(EnvironmentProd, cfg); err == nil {
		t.Fatal("non-positive session ttl was accepted")
	}
}

func TestNormalizeExternalIntegrationAdminEmails(t *testing.T) {
	t.Setenv("ADMIN_EMAILS", "env@example.com")
	cfg := ExternalIntegrationConfig{AdminEmails: []string{" Ops@Example.com ", "ops@example.com", ""}}
	normalizeExternalIntegration(&cfg)
	if want := []string{"ops@example.com"}; !slices.Equal(cfg.AdminEmails, want) {
		t.Fatalf("admin emails = %v, want %v", cfg.AdminEmails, want)
	}
}

func TestNormalizeExternalIntegrationAdminEmailsFallsBackToEnv(t *testing.T) {
	t.Setenv("ADMIN_EMAILS", " First@Example.com, second@example.com ,, ")
	cfg := ExternalIntegrationConfig{}
	normalizeExternalIntegration(&cfg)
	if want := []string{"first@example.com", "second@example.com"}; !slices.Equal(cfg.AdminEmails, want) {
		t.Fatalf("admin emails = %v, want %v", cfg.AdminEmails, want)
	}
}

func TestValidatePlatformAdminEmailsRejectsInvalidAddress(t *testing.T) {
	if err := validatePlatformAdminEmails([]string{"not-an-email"}); err == nil {
		t.Fatal("invalid admin email was accepted")
	}
	if err := validatePlatformAdminEmails([]string{"ops@example.com"}); err != nil {
		t.Fatal(err)
	}
}

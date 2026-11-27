package externalauth

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/config"
)

func testClient(server *httptest.Server) *Client {
	return NewClient(config.ExternalIntegrationConfig{
		APIBaseURL:     server.URL,
		RequestTimeout: 2 * time.Second,
	})
}

func TestClientGetSession(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/auth/get-session" {
			t.Fatalf("unexpected path %q", r.URL.Path)
		}
		if got := r.Header.Get("Cookie"); got != "better-auth.session_token=abc" {
			t.Fatalf("cookie header = %q", got)
		}
		_, _ = w.Write([]byte(`{"user":{"id":"user_1","email":"user@example.com","name":"User"}}`))
	}))
	defer server.Close()

	identity, err := testClient(server).GetSession(t.Context(), "better-auth.session_token=abc")
	if err != nil {
		t.Fatal(err)
	}
	if identity.ExternalUserID != "user_1" || identity.Email != "user@example.com" || identity.Name != "User" {
		t.Fatalf("identity = %+v", identity)
	}
}

func TestClientGetSessionEmpty(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`null`))
	}))
	defer server.Close()

	_, err := testClient(server).GetSession(t.Context(), "better-auth.session_token=abc")
	if !errors.Is(err, ErrNoSession) {
		t.Fatalf("error = %v, want ErrNoSession", err)
	}
}

func TestClientGetSessionRejectsUnauthorized(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer server.Close()

	_, err := testClient(server).GetSession(t.Context(), "better-auth.session_token=abc")
	if !errors.Is(err, ErrInvalidToken) {
		t.Fatalf("error = %v, want ErrInvalidToken", err)
	}
}

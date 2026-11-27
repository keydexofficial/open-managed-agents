package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestExternalSessionCookieHeaderFiltersConfiguredNames(t *testing.T) {
	request := httptest.NewRequest(http.MethodGet, "/api/bootstrap", nil)
	request.AddCookie(&http.Cookie{Name: "sessionKey", Value: "oma"})
	request.AddCookie(&http.Cookie{Name: "better-auth.session_token", Value: "token"})
	request.AddCookie(&http.Cookie{Name: "unrelated", Value: "value"})

	header := externalSessionCookieHeader(request, []string{"better-auth.session_token", "__Secure-better-auth.session_token"})
	if header != "better-auth.session_token=token" {
		t.Fatalf("header = %q", header)
	}
}

func TestExternalSessionCookieHeaderRejectsOversizedCookies(t *testing.T) {
	request := httptest.NewRequest(http.MethodGet, "/api/bootstrap", nil)
	request.AddCookie(&http.Cookie{Name: "better-auth.session_token", Value: strings.Repeat("a", 9000)})

	if header := externalSessionCookieHeader(request, []string{"better-auth.session_token"}); header != "" {
		t.Fatalf("oversized header was accepted: %d bytes", len(header))
	}
}

func TestDropRequestCookiesKeepsUnrelatedCookies(t *testing.T) {
	request := httptest.NewRequest(http.MethodGet, "/api/bootstrap", nil)
	request.AddCookie(&http.Cookie{Name: "sessionKey", Value: "oma"})
	request.AddCookie(&http.Cookie{Name: "lastActiveOrg", Value: "org"})
	request.AddCookie(&http.Cookie{Name: "better-auth.session_token", Value: "token"})

	dropRequestCookies(request, "sessionKey", "lastActiveOrg")

	if _, err := request.Cookie("sessionKey"); err == nil {
		t.Fatal("sessionKey was not dropped")
	}
	if cookie, err := request.Cookie("better-auth.session_token"); err != nil || cookie.Value != "token" {
		t.Fatalf("external cookie lost: %+v, %v", cookie, err)
	}
}

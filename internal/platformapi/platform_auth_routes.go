package platformapi

import (
	"net/http"
	"strings"

	"github.com/superduck-ai/open-managed-agents/internal/platformsession"

	"github.com/go-chi/chi/v5"
)

type EmptyResponseWithSuccess struct {
	Success bool `json:"success"`
}

type loginMethodsResponse struct {
	Methods []string `json:"methods"`
}

type ExternalSessionCookie struct {
	Name   string
	Domain string
}

func RegisterPlatformEmailLoginRoutes(r chi.Router, sessions platformsession.Store, secureCookies bool, externalCookies []ExternalSessionCookie) {
	r.Get("/api/auth/login_methods", handleAuthLoginMethods)
	r.Post("/api/auth/logout", handleWebLogout(sessions, externalCookies, secureCookies))
	r.Post("/auth/logout", handleAndroidLogout(sessions))
}

func handleAuthLoginMethods(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, loginMethodsResponse{Methods: []string{"langrouter"}})
}

func handleWebLogout(sessions platformsession.Store, externalCookies []ExternalSessionCookie, secureCookies bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if err := deleteCurrentSession(r, sessions); err != nil {
			internalError(w, "failed to logout")
			return
		}
		clearSessionCookies(w)
		for _, cookie := range externalCookies {
			if strings.TrimSpace(cookie.Name) == "" {
				continue
			}
			http.SetCookie(w, &http.Cookie{
				Name:     cookie.Name,
				Value:    "",
				Path:     "/",
				Domain:   strings.TrimSpace(cookie.Domain),
				MaxAge:   -1,
				HttpOnly: true,
				Secure:   secureCookies,
				SameSite: http.SameSiteLaxMode,
			})
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	}
}

func handleAndroidLogout(sessions platformsession.Store) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if err := deleteCurrentSession(r, sessions); err != nil {
			internalError(w, "failed to logout")
			return
		}
		clearSessionCookies(w)
		writeJSON(w, http.StatusOK, EmptyResponseWithSuccess{Success: true})
	}
}

func clearSessionCookies(w http.ResponseWriter) {
	for _, name := range []string{"lastActiveOrg", "sessionKey"} {
		http.SetCookie(w, &http.Cookie{Name: name, Value: "", Path: "/", MaxAge: -1})
	}
}

func deleteCurrentSession(r *http.Request, sessions platformsession.Store) error {
	cookie, err := r.Cookie("sessionKey")
	if err != nil || strings.TrimSpace(cookie.Value) == "" {
		return nil
	}
	sessionKey := strings.TrimSpace(cookie.Value)
	if sessions != nil {
		if err := sessions.Delete(r.Context(), sessionKey); err != nil {
			return err
		}
	}
	return nil
}

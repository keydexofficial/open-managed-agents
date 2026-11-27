package api

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/auth"
	"github.com/superduck-ai/open-managed-agents/internal/config"
	"github.com/superduck-ai/open-managed-agents/internal/externalauth"
	platformapi "github.com/superduck-ai/open-managed-agents/internal/platformapi"
	"github.com/superduck-ai/open-managed-agents/internal/platformsession"
	"uuid"
)

func newExternalAuthResolver(deps ServerDeps, logger *slog.Logger) *externalauth.Resolver {
	if !deps.Config.ExternalIntegration.Enabled || deps.DB == nil {
		return nil
	}
	client := externalauth.NewClient(deps.Config.ExternalIntegration)
	return externalauth.NewResolver(
		deps.Config.ExternalIntegration,
		client,
		externalauth.DBMembershipStore{DB: deps.DB},
		logger,
	)
}

func (s *Server) externalSessionBridgeMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.externalAuth == nil || !s.externalAuth.Enabled() {
			next.ServeHTTP(w, r)
			return
		}
		cookieHeader := externalSessionCookieHeader(r, s.externalAuth.SessionCookieNames())
		if sessionKey := auth.ExtractPlatformSessionKey(r); sessionKey != "" {
			if existing, err := s.platformStore.Get(r.Context(), sessionKey); err == nil {
				if cookieHeader == "" {
					next.ServeHTTP(w, r)
					return
				}
				timeout := s.cfg.ExternalIntegration.RequestTimeout
				if timeout <= 0 {
					timeout = 5 * time.Second
				}
				checkCtx, cancelCheck := context.WithTimeout(r.Context(), timeout)
				externalSession, externalErr := s.externalAuth.ResolveSession(checkCtx, cookieHeader)
				cancelCheck()
				if externalErr == nil && externalSession.UUID == existing.UserUUID {
					next.ServeHTTP(w, r)
					return
				}
				if externalErr != nil && !errors.Is(externalErr, externalauth.ErrNoSession) && !errors.Is(externalErr, externalauth.ErrInvalidToken) {
					s.logger.DebugContext(r.Context(), "external session revalidation skipped", "error", externalErr)
					next.ServeHTTP(w, r)
					return
				}
				if err := s.platformStore.Delete(r.Context(), sessionKey); err != nil {
					s.logger.WarnContext(r.Context(), "delete stale external session", "error", err)
				}
			}
			dropRequestCookies(r, "sessionKey", "lastActiveOrg")
		}
		if cookieHeader == "" {
			next.ServeHTTP(w, r)
			return
		}
		timeout := s.cfg.ExternalIntegration.RequestTimeout
		if timeout <= 0 {
			timeout = 5 * time.Second
		}
		ctx, cancel := context.WithTimeout(r.Context(), timeout)
		defer cancel()
		result, err := s.externalAuth.ResolveSession(ctx, cookieHeader)
		if err != nil {
			s.logger.DebugContext(r.Context(), "external session bridge skipped", "error", err)
			next.ServeHTTP(w, r)
			return
		}
		sessionKey := "sk-ant-sid-session-key-" + uuid.NewV4().String()
		expiresAt := time.Now().UTC().Add(s.externalAuth.SessionTTL())
		session, err := s.db.ResolvePlatformSessionIdentity(r.Context(), platformsession.CreateInput{
			SessionKey: sessionKey,
			UserUUID:   result.UUID,
			OrgUUID:    result.HomeOrganizationUUID,
			ExpiresAt:  &expiresAt,
		})
		if err != nil {
			s.logger.WarnContext(r.Context(), "create bridged external session", "error", err)
			next.ServeHTTP(w, r)
			return
		}
		if err := s.platformStore.Save(r.Context(), sessionKey, session); err != nil {
			s.logger.WarnContext(r.Context(), "store bridged external session", "error", err)
			next.ServeHTTP(w, r)
			return
		}
		s.setPlatformSessionCookies(w, sessionKey, result.HomeOrganizationUUID)
		r.AddCookie(&http.Cookie{Name: "sessionKey", Value: sessionKey})
		next.ServeHTTP(w, r)
	})
}

func (s *Server) externalSessionCookies() []platformapi.ExternalSessionCookie {
	if s.externalAuth == nil || !s.externalAuth.Enabled() {
		return nil
	}
	names := s.externalAuth.SessionCookieNames()
	cookies := make([]platformapi.ExternalSessionCookie, 0, len(names))
	for _, name := range names {
		cookies = append(cookies, platformapi.ExternalSessionCookie{
			Name:   name,
			Domain: s.externalAuth.SessionCookieDomain(),
		})
	}
	return cookies
}

func (s *Server) setPlatformSessionCookies(w http.ResponseWriter, sessionKey, organizationUUID string) {
	secure := s.cfg.Env == config.EnvironmentProd || strings.HasPrefix(s.cfg.Auth.ConsoleURL, "https://")
	maxAge := int(s.externalAuth.SessionTTL().Seconds())
	if maxAge <= 0 {
		maxAge = 86400
	}
	http.SetCookie(w, &http.Cookie{
		Name:     "lastActiveOrg",
		Value:    organizationUUID,
		Path:     "/",
		MaxAge:   maxAge,
		HttpOnly: false,
		Secure:   secure,
		SameSite: http.SameSiteLaxMode,
	})
	http.SetCookie(w, &http.Cookie{
		Name:     "sessionKey",
		Value:    sessionKey,
		Path:     "/",
		MaxAge:   maxAge,
		HttpOnly: true,
		Secure:   secure,
		SameSite: http.SameSiteLaxMode,
	})
}

func dropRequestCookies(r *http.Request, names ...string) {
	dropped := make(map[string]struct{}, len(names))
	for _, name := range names {
		dropped[name] = struct{}{}
	}
	parts := make([]string, 0)
	for _, cookie := range r.Cookies() {
		if _, ok := dropped[cookie.Name]; ok {
			continue
		}
		parts = append(parts, cookie.Name+"="+cookie.Value)
	}
	if len(parts) == 0 {
		r.Header.Del("Cookie")
		return
	}
	r.Header.Set("Cookie", strings.Join(parts, "; "))
}

func externalSessionCookieHeader(r *http.Request, names []string) string {
	if len(names) == 0 {
		return ""
	}
	wanted := make(map[string]struct{}, len(names))
	for _, name := range names {
		wanted[name] = struct{}{}
	}
	parts := make([]string, 0, len(names))
	for _, cookie := range r.Cookies() {
		if _, ok := wanted[cookie.Name]; !ok {
			continue
		}
		parts = append(parts, cookie.Name+"="+cookie.Value)
	}
	header := strings.Join(parts, "; ")
	if len(header) > 8192 {
		return ""
	}
	return header
}

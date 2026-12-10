package platformadmin

import (
	"context"
	"errors"
	"log/slog"
	"strings"

	"github.com/superduck-ai/open-managed-agents/internal/db"
	"github.com/superduck-ai/open-managed-agents/internal/logging"
)

type Service struct {
	db          *db.DB
	adminEmails map[string]struct{}
	logger      *slog.Logger
}

func New(database *db.DB, adminEmails []string, logger *slog.Logger) *Service {
	allowed := make(map[string]struct{}, len(adminEmails))
	for _, email := range adminEmails {
		email = strings.ToLower(strings.TrimSpace(email))
		if email != "" {
			allowed[email] = struct{}{}
		}
	}
	return &Service{db: database, adminEmails: allowed, logger: logging.LoggerOrDefault(logger)}
}

type Actor struct {
	AccountUUID string
}

type Access struct {
	Role        *string  `json:"role"`
	Permissions []string `json:"permissions"`
}

func Permissions(granted bool) Access {
	a := Access{Permissions: []string{}}
	if granted {
		a.Role = new("super_admin")
		a.Permissions = []string{"platform:access", "platform:organizations:read", "platform:skills:manage"}
	}
	return a
}

func (s *Service) Authorize(ctx context.Context, accountUUID, email string) (db.PlatformAdminAccount, error) {
	email = strings.TrimSpace(email)
	if _, ok := s.adminEmails[strings.ToLower(email)]; !ok {
		return db.PlatformAdminAccount{}, ErrDenied
	}
	if strings.TrimSpace(accountUUID) == "" {
		return db.PlatformAdminAccount{}, ErrDenied
	}
	account, err := s.db.GetPlatformAccount(ctx, accountUUID)
	if errors.Is(err, db.ErrNotFound) {
		return db.PlatformAdminAccount{UUID: accountUUID, Email: email}, nil
	}
	if err != nil {
		return db.PlatformAdminAccount{}, err
	}
	if !strings.EqualFold(account.Email, email) {
		return db.PlatformAdminAccount{}, ErrDenied
	}
	return account, nil
}

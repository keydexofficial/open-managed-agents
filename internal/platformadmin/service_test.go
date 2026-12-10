package platformadmin

import (
	"errors"
	"testing"
)

func TestServiceAuthorizeRejectsBeforeDatabaseLookup(t *testing.T) {
	service := New(nil, []string{"Admin@Example.com"}, nil)
	for _, tc := range []struct {
		name    string
		account string
		email   string
	}{
		{"邮箱不在allowlist", "account", "other@example.com"},
		{"邮箱为空", "account", ""},
		{"账号为空", "", "admin@example.com"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := service.Authorize(t.Context(), tc.account, tc.email); !errors.Is(err, ErrDenied) {
				t.Fatalf("err = %v, want ErrDenied", err)
			}
		})
	}
}

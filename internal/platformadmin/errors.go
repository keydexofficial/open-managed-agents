package platformadmin

import (
	"errors"
	"net/http"

	"github.com/superduck-ai/open-managed-agents/internal/db"
)

type Error struct {
	Status  int
	Code    string
	Message string
}

func (e *Error) Error() string { return e.Message }

var (
	ErrDenied                    = &Error{http.StatusForbidden, "platform_access_denied", "仅超级管理员可访问管理后台"}
	ErrUnauthenticated           = &Error{http.StatusUnauthorized, "unauthenticated", "请先登录"}
	ErrVerifiedLogin             = &Error{http.StatusForbidden, "verified_login_required", "请使用真实邮箱验证码重新登录"}
	ErrCSRF                      = &Error{http.StatusForbidden, "invalid_csrf", "请求验证失败，请刷新页面"}
	ErrOAuthProviderVersion      = &Error{http.StatusConflict, "oauth_provider_version_conflict", "OAuth 服务方已变更，请刷新后重试"}
	ErrOAuthProviderUnavailable  = &Error{http.StatusServiceUnavailable, "platform_oauth_provider_unavailable", "OAuth 客户端解密服务暂不可用"}
	ErrOAuthProviderNameConflict = &Error{http.StatusConflict, "oauth_provider_name_conflict", "OAuth 客户端名称已存在"}
	ErrNotFound                  = &Error{http.StatusNotFound, "not_found", "目标不存在"}
	ErrUnavailable               = &Error{http.StatusServiceUnavailable, "unavailable", "管理服务暂不可用"}
)

func invalid(message string) error { return &Error{http.StatusBadRequest, "invalid_request", message} }

func publicError(err error) *Error {
	if e, ok := errors.AsType[*Error](err); ok {
		return e
	}
	if errors.Is(err, db.ErrNotFound) {
		return ErrNotFound
	}
	return ErrUnavailable
}

func mapOAuthProviderError(err error) error {
	if errors.Is(err, db.ErrNotFound) {
		return ErrNotFound
	}
	if errors.Is(err, db.ErrVersionConflict) {
		return ErrOAuthProviderVersion
	}
	if errors.Is(err, db.ErrDuplicate) {
		return ErrOAuthProviderNameConflict
	}
	return ErrOAuthProviderUnavailable
}

func invalidOAuthProviderLogoURL() error {
	return invalid("Logo URL 必须是有效的 HTTP(S) 地址")
}

func invalidOAuthProviderClients() error {
	return invalid("客户端 ID 和客户端密钥须同时填写，或同时留空")
}

func invalidOAuthProviderHosts() error { return invalid("默认允许主机必须是有效的域名") }

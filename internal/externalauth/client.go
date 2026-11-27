package externalauth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/superduck-ai/open-managed-agents/internal/config"
)

const maxResponseBytes = 4 << 20

var (
	ErrNoSession       = errors.New("external session not found")
	ErrInvalidToken    = errors.New("external token rejected")
	ErrUpstreamFailure = errors.New("external directory unavailable")
)

type SessionIdentity struct {
	ExternalUserID string
	Email          string
	Name           string
}

type Client struct {
	client *http.Client
	base   string
}

func NewClient(cfg config.ExternalIntegrationConfig) *Client {
	return &Client{
		client: &http.Client{Timeout: cfg.RequestTimeout},
		base:   strings.TrimRight(cfg.APIBaseURL, "/"),
	}
}

func (c *Client) GetSession(ctx context.Context, cookieHeader string) (SessionIdentity, error) {
	var payload struct {
		User *struct {
			ID    string `json:"id"`
			Email string `json:"email"`
			Name  string `json:"name"`
		} `json:"user"`
	}
	headers := http.Header{}
	if strings.TrimSpace(cookieHeader) != "" {
		headers.Set("Cookie", cookieHeader)
	}
	if err := c.getJSON(ctx, "/auth/get-session", headers, &payload); err != nil {
		return SessionIdentity{}, err
	}
	if payload.User == nil || strings.TrimSpace(payload.User.ID) == "" || strings.TrimSpace(payload.User.Email) == "" {
		return SessionIdentity{}, ErrNoSession
	}
	return SessionIdentity{
		ExternalUserID: strings.TrimSpace(payload.User.ID),
		Email:          strings.TrimSpace(payload.User.Email),
		Name:           strings.TrimSpace(payload.User.Name),
	}, nil
}

func (c *Client) getJSON(ctx context.Context, path string, headers http.Header, target any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base+path, nil)
	if err != nil {
		return fmt.Errorf("build external request: %w", err)
	}
	for name, values := range headers {
		for _, value := range values {
			request.Header.Add(name, value)
		}
	}
	request.Header.Set("Accept", "application/json")
	response, err := c.client.Do(request)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUpstreamFailure, err)
	}
	defer response.Body.Close()
	responseBody, err := io.ReadAll(io.LimitReader(response.Body, maxResponseBytes))
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUpstreamFailure, err)
	}
	if response.StatusCode == http.StatusUnauthorized || response.StatusCode == http.StatusForbidden {
		return ErrInvalidToken
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return fmt.Errorf("%w: status %d", ErrUpstreamFailure, response.StatusCode)
	}
	trimmed := strings.TrimSpace(string(responseBody))
	if trimmed == "" || trimmed == "null" {
		return ErrNoSession
	}
	if err := json.Unmarshal(responseBody, target); err != nil {
		return fmt.Errorf("%w: %v", ErrUpstreamFailure, err)
	}
	return nil
}

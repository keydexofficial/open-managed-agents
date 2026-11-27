package db

import (
	"context"
	"errors"

	"github.com/superduck-ai/open-managed-agents/internal/ids"
)

func (d *DB) GetLangRouterAPIKey(ctx context.Context, organizationUUID string) (string, error) {
	token, err := NewLangRouterKeyMapper(d.mapperDB).FindActiveToken(ctx, langRouterKeyParams{
		OrganizationUUID: organizationUUID,
	})
	if err != nil {
		return "", mapNoRows(err)
	}
	return token, nil
}

func (d *DB) EnsureLangRouterAPIKey(ctx context.Context, organizationUUID string) (string, error) {
	token, err := d.GetLangRouterAPIKey(ctx, organizationUUID)
	if err == nil {
		return token, nil
	}
	if !errors.Is(err, ErrNotFound) {
		return "", err
	}
	token, err = ids.New("lgrouter_")
	if err != nil {
		return "", err
	}
	created, err := NewLangRouterKeyMapper(d.mapperDB).EnsureActiveToken(ctx, langRouterEnsureParams{
		Token:            token,
		OrganizationUUID: organizationUUID,
	})
	if errors.Is(mapNoRows(err), ErrNotFound) {
		return d.GetLangRouterAPIKey(ctx, organizationUUID)
	}
	if err != nil {
		return "", mapNoRows(err)
	}
	return created, nil
}

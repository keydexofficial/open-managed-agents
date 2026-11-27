package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper LangRouterKeyMapper -sql ./langrouter_key_mapper.xml -out ./langrouter_key_mapper.sqlmap.gen.go -dialect postgres

type langRouterEnsureParams struct {
	Token            string
	OrganizationUUID string
}

type langRouterKeyParams struct {
	OrganizationUUID string
}

type LangRouterKeyMapper interface {
	FindActiveToken(ctx context.Context, params langRouterKeyParams) (string, error)
	EnsureActiveToken(ctx context.Context, params langRouterEnsureParams) (string, error)
}

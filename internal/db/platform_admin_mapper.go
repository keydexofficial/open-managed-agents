package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper PlatformAdminMapper -sql ./platform_admin_mapper.xml -out ./platform_admin_mapper.sqlmap.gen.go -dialect postgres

type PlatformAdminAccount struct {
	UUID  string `db:"uuid"`
	Email string `db:"email"`
	Name  string `db:"name"`
}

type PlatformAdminPageQuery struct {
	Role             string
	Query            string
	After            string
	Limit            int
	OrganizationUUID string
}

type PlatformAdminMapper interface {
	FindAccount(ctx context.Context, accountUUID string) (PlatformAdminAccount, error)
}

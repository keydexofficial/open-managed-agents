package db

import (
	"context"

	"github.com/superduck-ai/yourbatis"
)

type PlatformAdminTx struct{ executor yourbatis.Executor }

func (d *DB) WithPlatformAdminTx(ctx context.Context, fn func(*PlatformAdminTx) error) error {
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		return fn(&PlatformAdminTx{executor: executor})
	})
}

func (d *DB) GetPlatformAccount(ctx context.Context, accountUUID string) (PlatformAdminAccount, error) {
	row, err := NewPlatformAdminMapper(d.mapperDB).FindAccount(ctx, accountUUID)
	return row, mapNoRows(err)
}

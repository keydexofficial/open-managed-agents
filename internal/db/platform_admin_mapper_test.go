package db

import (
	"database/sql/driver"
	"errors"
	"testing"

	"github.com/superduck-ai/yourbatis"
)

func TestPlatformAdminMapperFindAccountBindings(t *testing.T) {
	account := mapperTestResponse{columns: []string{"uuid", "email", "name"}, rows: [][]driver.Value{{"account", "a@example.com", "账号"}}}
	failure := errors.New("执行失败")
	executor := newMapperTestExecutor(t, mapperTestResponse{queryErr: failure})
	if _, err := NewPlatformAdminMapper(executor).FindAccount(t.Context(), "account"); !errors.Is(err, failure) {
		t.Fatalf("未保留执行错误：%v", err)
	}
	executor = newMapperTestExecutor(t, account)
	if _, err := NewPlatformAdminMapper(executor).FindAccount(t.Context(), "account"); err != nil {
		t.Fatal(err)
	}
	assertMapperTestExecution(t, executor, "PlatformAdminMapper.FindAccount", yourbatis.StatementSelect, []any{"account"}, "u.uuid = $1 AND u.uuid = (SELECT identity.uuid")
}

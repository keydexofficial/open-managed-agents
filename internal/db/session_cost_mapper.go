package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper SessionCostMapper -sql ./session_cost_mapper.xml -out ./session_cost_mapper.sqlmap.gen.go -dialect postgres

type sessionCostParams struct {
	SessionID                string
	SessionUUID              string
	OrganizationUUID         string
	ProjectUUID              string
	UserUUID                 string
	APIKeyUUID               string
	OrganizationID           string
	ProjectID                string
	UserID                   string
	APIKeyID                 string
	LLMCostCents             int64
	InputTokens              int64
	OutputTokens             int64
	SandboxDurationSeconds   float64
	SandboxDurationCostCents int64
	SandboxStorageGiBSeconds float64
	SandboxStorageCostCents  int64
	TotalCostCents           int64
	StartedAt                string
	EndedAt                  string
}

type sessionCostContextParams struct {
	WorkspaceUUID     string
	SessionExternalID string
}

type sessionCostContextRow struct {
	SessionUUID     string  `db:"session_uuid"`
	SessionID       string  `db:"session_id"`
	OrganizationID  string  `db:"organization_id"`
	ProjectID       string  `db:"project_id"`
	UserID          string  `db:"user_id"`
	APIKeyID        string  `db:"api_key_id"`
	StorageBytes    int64   `db:"storage_bytes"`
	DurationSeconds float64 `db:"duration_seconds"`
	StartedAt       string  `db:"started_at"`
	EndedAt         string  `db:"ended_at"`
}

type SessionCostMapper interface {
	Context(ctx context.Context, params sessionCostContextParams) (sessionCostContextRow, error)
	Upsert(ctx context.Context, params sessionCostParams) error
}

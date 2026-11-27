package db

import (
	"context"
	"errors"
	"math"

	"github.com/superduck-ai/open-managed-agents/internal/billing"
)

func (d *DB) RefreshSessionCost(ctx context.Context, workspaceUUID, sessionExternalID string) error {
	if workspaceUUID == "" || sessionExternalID == "" {
		return nil
	}
	row, err := NewSessionCostMapper(d.mapperDB).Context(ctx, sessionCostContextParams{
		WorkspaceUUID:     workspaceUUID,
		SessionExternalID: sessionExternalID,
	})
	if errors.Is(mapNoRows(err), ErrNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	totals, err := d.SumSessionUsageTotals(ctx, workspaceUUID, sessionExternalID)
	if err != nil {
		return err
	}
	durationSeconds := row.DurationSeconds
	durationCents := billing.MeteringCents(0, durationSeconds)
	gibSeconds := float64(row.StorageBytes) / (1 << 30) * durationSeconds
	storageCents := billing.StorageCents(gibSeconds)
	total := totals.ListCostCents + durationCents + storageCents
	return NewSessionCostMapper(d.mapperDB).Upsert(ctx, sessionCostParams{
		SessionID:                row.SessionID,
		SessionUUID:              row.SessionUUID,
		OrganizationID:           row.OrganizationID,
		ProjectID:                row.ProjectID,
		UserID:                   row.UserID,
		APIKeyID:                 row.APIKeyID,
		LLMCostCents:             totals.ListCostCents,
		InputTokens:              totals.InputTokens,
		OutputTokens:             totals.OutputTokens,
		SandboxDurationSeconds:   math.Round(durationSeconds*1e6) / 1e6,
		SandboxDurationCostCents: durationCents,
		SandboxStorageGiBSeconds: math.Round(gibSeconds*1e6) / 1e6,
		SandboxStorageCostCents:  storageCents,
		TotalCostCents:           total,
		StartedAt:                row.StartedAt,
		EndedAt:                  row.EndedAt,
	})
}

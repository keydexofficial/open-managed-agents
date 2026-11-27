package db

import (
	"context"
	"encoding/json"
	"time"

	"github.com/superduck-ai/yourbatis"
)

type UsageRecord struct {
	PriceSnapshot      json.RawMessage
	Finalized          bool
	OrganizationUUID   string
	WorkspaceUUID      string
	AttemptID          string
	Source             string
	SessionUUID        *string
	SessionExternalID  string
	APIKeyUUID         *string
	UserUUID           *string
	Model              string
	StartedAt          time.Time
	EndedAt            time.Time
	InputTokens        int64
	OutputTokens       int64
	CacheReadTokens    int64
	CacheWriteTokens   int64
	CacheWrite5mTokens int64
	CacheWrite1hTokens int64
	SearchRequests     int64
	ModelCents         *int64
	SearchCents        int64
	Complete           bool
	Version            string
}

type UsageQuery struct {
	OrganizationUUID string
	WorkspaceUUIDs   []string
	Start            time.Time
	End              time.Time
	AsOf             time.Time
	Timezone         string
	Model            string
	Source           string
	SessionID        string
	APIKeyUUID       string
}

type UsageAggregate struct {
	Day                string
	Model              string
	WorkspaceUUID      string
	Source             string
	APIKeyUUID         string
	Requests           int64
	InputTokens        int64
	OutputTokens       int64
	CacheReadTokens    int64
	CacheWriteTokens   int64
	CacheWrite5mTokens int64
	CacheWrite1hTokens int64
	SearchRequests     int64
	ModelCents         int64
	SearchCents        int64
	Unpriced           int64
	Incomplete         int64
}

func (d *DB) InsertUsageRecord(ctx context.Context, record UsageRecord) error {
	if err := NewUsageRecordMapper(d.mapperDB).Insert(ctx, record); err != nil {
		return err
	}
	if record.SessionExternalID != "" {
		_ = d.RefreshSessionCost(ctx, record.WorkspaceUUID, record.SessionExternalID)
	}
	return nil
}

func (d *DB) AggregateUsage(ctx context.Context, query UsageQuery) ([]UsageAggregate, error) {
	if len(query.WorkspaceUUIDs) == 0 {
		return []UsageAggregate{}, nil
	}
	rows, err := NewUsageRecordMapper(d.mapperDB).Aggregate(ctx, query)
	if err != nil {
		return nil, err
	}
	result := make([]UsageAggregate, len(rows))
	for i, row := range rows {
		result[i] = UsageAggregate(row)
	}
	return result, nil
}

func (d *DB) BackfillUsageRecords(ctx context.Context, limit int) (int, error) {
	rows, err := NewUsageRecordMapper(d.mapperDB).ListUnmeteredSessionEvents(ctx, limit)
	if err != nil {
		return 0, err
	}
	type sessionRef struct {
		workspaceUUID string
		sessionID     string
	}
	affected := make(map[sessionRef]struct{})
	err = d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		for _, row := range rows {
			event := row.event()
			if err := insertSessionUsageRecord(ctx, executor, event); err != nil {
				return err
			}
			if event.SessionExternalID != "" {
				affected[sessionRef{workspaceUUID: event.WorkspaceUUID, sessionID: event.SessionExternalID}] = struct{}{}
			}
		}
		return nil
	})
	if err != nil {
		return len(rows), err
	}
	for ref := range affected {
		_ = d.RefreshSessionCost(ctx, ref.workspaceUUID, ref.sessionID)
	}
	return len(rows), nil
}

type UsageDimension struct {
	Model      string
	APIKeyUUID string
	FirstSeen  time.Time
}

func (d *DB) UsageDimensions(ctx context.Context, query UsageQuery) ([]UsageDimension, error) {
	if len(query.WorkspaceUUIDs) == 0 {
		return []UsageDimension{}, nil
	}
	rows, err := NewUsageRecordMapper(d.mapperDB).Dimensions(ctx, query)
	if err != nil {
		return nil, err
	}
	result := make([]UsageDimension, len(rows))
	for i, row := range rows {
		result[i] = UsageDimension(row)
	}
	return result, nil
}

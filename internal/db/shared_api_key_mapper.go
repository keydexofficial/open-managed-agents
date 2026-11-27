package db

import "context"

//go:generate go tool sqlmapgen -dir $PWD -mapper SharedAPIKeyMapper -sql ./shared_api_key_mapper.xml -out ./shared_api_key_mapper.sqlmap.gen.go -dialect postgres

type sharedAPIKeyInsertParams struct {
	ExternalID        string
	UUID              string
	Token             string
	Description       string
	OrganizationUUID  string
	WorkspaceUUID     string
	CreatedByUserUUID string
}

type sharedAPIKeyUpdateParams struct {
	OrganizationUUID string
	ExternalID       string
	SetName          bool
	Name             string
	SetStatus        bool
	Status           string
}

type SharedAPIKeyMapper interface {
	Insert(ctx context.Context, params sharedAPIKeyInsertParams) (string, error)
	UpdateByExternalID(ctx context.Context, params sharedAPIKeyUpdateParams) (int64, error)
	UpdateStatusByUUID(ctx context.Context, apiKeyUUID, status string) (int64, error)
}

package llmproviders

import (
	"context"
	"errors"

	"github.com/superduck-ai/open-managed-agents/internal/db"
)

func resolveGateway(ctx context.Context, database *db.DB, organizationUUID, modelID string) (Upstream, error) {
	catalog, err := LoadCatalog(ctx, database, organizationUUID)
	if err != nil {
		return Upstream{}, err
	}
	selected, err := catalog.Lookup(modelID)
	if err != nil {
		return Upstream{}, err
	}
	if database == nil {
		return Upstream{}, ErrNotConfigured
	}
	apiKey, err := database.GetLangRouterAPIKey(ctx, organizationUUID)
	if errors.Is(err, db.ErrNotFound) {
		apiKey, err = database.EnsureLangRouterAPIKey(ctx, organizationUUID)
	}
	if err != nil {
		return Upstream{}, ErrNotConfigured
	}
	client := gatewayClient()
	return Upstream{
		BaseURL:          client.BaseURL(),
		APIKey:           apiKey,
		ModelID:          selected.UpstreamModelID,
		QualifiedModelID: selected.QualifiedModelID(),
	}, nil
}

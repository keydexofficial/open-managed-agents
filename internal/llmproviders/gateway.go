package llmproviders

import (
	"context"
	"strings"
	"sync"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/billing"
	"github.com/superduck-ai/open-managed-agents/internal/db"
	"github.com/superduck-ai/open-managed-agents/internal/langrouter"
)

var gatewayConfig struct {
	sync.RWMutex
	client *langrouter.Client
}

func ConfigureGateway(baseURL string, timeout time.Duration) {
	gatewayConfig.Lock()
	defer gatewayConfig.Unlock()
	if strings.TrimSpace(baseURL) == "" {
		gatewayConfig.client = nil
		return
	}
	gatewayConfig.client = langrouter.NewClient(baseURL, timeout)
}

func gatewayClient() *langrouter.Client {
	gatewayConfig.RLock()
	defer gatewayConfig.RUnlock()
	return gatewayConfig.client
}

func GatewayPrices(ctx context.Context) (map[string]billing.ModelPrice, error) {
	catalog, err := gatewayCatalog(ctx)
	if err != nil {
		return nil, err
	}
	return catalog.Prices(), nil
}

func gatewayCatalog(ctx context.Context) (Catalog, error) {
	client := gatewayClient()
	if !client.Configured() {
		return Catalog{}, ErrNotConfigured
	}
	models, err := client.ListModels(ctx)
	if err != nil {
		return Catalog{}, err
	}
	return catalogFromGateway(models), nil
}

func catalogFromGateway(models []langrouter.Model) Catalog {
	providers := make([]db.LLMProvider, 0, len(models))
	aliases := make(map[string]string)
	for _, model := range models {
		metadata := db.LLMModel{
			ID:              model.ID,
			Name:            model.Name,
			ContextWindow:   model.ContextLength,
			MaxOutputTokens: model.MaxOutputTokens,
			InputModalities: model.InputModalities,
		}
		providers = append(providers, db.LLMProvider{
			Name:   "LangRouter",
			Models: db.LLMModels{metadata},
		})
		for _, alias := range model.Aliases {
			if strings.TrimSpace(alias) == "" || alias == model.ID {
				continue
			}
			if _, exists := aliases[alias]; !exists {
				aliases[alias] = model.ID
			}
		}
	}
	return Catalog{providers: providers, aliases: aliases, prices: gatewayPrices(models)}
}

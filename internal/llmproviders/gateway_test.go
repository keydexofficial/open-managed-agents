package llmproviders

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/superduck-ai/open-managed-agents/internal/langrouter"
)

func TestCatalogFromGatewayPreservesIDsAndAliases(t *testing.T) {
	catalog := catalogFromGateway([]langrouter.Model{{
		ID: "claude-opus", Name: "Claude Opus", Aliases: []string{"opus"},
		ContextLength: intPtr(200000), MaxOutputTokens: intPtr(8192),
	}})
	if got := catalog.ModelIDs(); len(got) != 2 || got[0] != "claude-opus" || got[1] != "opus" {
		t.Fatalf("model ids = %v", got)
	}
	selected, err := catalog.Lookup("opus")
	if err != nil || selected.UpstreamModelID != "claude-opus" || selected.QualifiedModelID() != "claude-opus" {
		t.Fatalf("lookup = %+v, %v", selected, err)
	}
	if selected.Provider.Models[0].Name != "Claude Opus" {
		t.Fatalf("display name = %q", selected.Provider.Models[0].Name)
	}
}

func TestLoadCatalogUsesConfiguredGateway(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"data":[{"id":"claude-sonnet","name":"Claude Sonnet"}]}`))
	}))
	defer server.Close()
	ConfigureGateway(server.URL, time.Second)
	t.Cleanup(func() { ConfigureGateway("", 0) })

	catalog, err := LoadCatalog(context.Background(), nil, "org")
	if err != nil {
		t.Fatal(err)
	}
	if ids := catalog.ModelIDs(); len(ids) != 1 || ids[0] != "claude-sonnet" {
		t.Fatalf("model ids = %v", ids)
	}
}

func intPtr(value int) *int { return &value }

func TestGatewayPricesConvertPerTokenToPerMillion(t *testing.T) {
	if got := perMillionPrice("0.0000003"); got != "0.3" {
		t.Fatalf("perMillionPrice = %q", got)
	}
	prices := gatewayPrices([]langrouter.Model{{ID: "claude-opus", PromptPrice: "0.000003", CompletionPrice: "0.000015"}})
	price, ok := prices["claude-opus"]
	if !ok || price.Rates == nil || *price.Rates.Input != "3" || *price.Rates.Output != "15" {
		t.Fatalf("prices = %+v", prices)
	}
}

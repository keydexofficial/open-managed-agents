package llmproviders

import (
	"math/big"
	"strings"

	"github.com/superduck-ai/open-managed-agents/internal/billing"
	"github.com/superduck-ai/open-managed-agents/internal/langrouter"
)

func gatewayPrices(models []langrouter.Model) map[string]billing.ModelPrice {
	prices := make(map[string]billing.ModelPrice)
	for _, model := range models {
		input := perMillionPrice(model.PromptPrice)
		output := perMillionPrice(model.CompletionPrice)
		if input == "" || output == "" {
			continue
		}
		price := billing.ModelPrice{Rates: &billing.Rates{Input: &input, Output: &output}}
		prices[model.ID] = price
		for _, alias := range model.Aliases {
			if strings.TrimSpace(alias) != "" {
				prices[alias] = price
			}
		}
	}
	return prices
}

func perMillionPrice(value string) string {
	value = strings.TrimSpace(value)
	if value == "" {
		return ""
	}
	rate, ok := new(big.Rat).SetString(value)
	if !ok || rate.Sign() < 0 {
		return ""
	}
	rate.Mul(rate, big.NewRat(1000000, 1))
	formatted := strings.TrimRight(strings.TrimRight(rate.FloatString(12), "0"), ".")
	if formatted == "" || formatted == "-0" {
		return "0"
	}
	return formatted
}

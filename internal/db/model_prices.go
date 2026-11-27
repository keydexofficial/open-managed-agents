package db

import (
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"

	"github.com/superduck-ai/open-managed-agents/internal/billing"
	"github.com/superduck-ai/yourbatis"
)

type CatalogPrice struct {
	Model    string
	Price    billing.ModelPrice
	Original jsontext.Value
}

func (d *DB) ReplaceModelPriceCatalog(ctx context.Context, source string, prices []CatalogPrice) error {
	if len(prices) == 0 {
		return errors.New("价格目录为空，保留已有价格")
	}
	rows := make([]modelPriceCatalogWrite, 0, len(prices))
	for _, p := range prices {
		if p.Model == "" || p.Price.Rates == nil {
			return errors.New("价格目录条目无效")
		}
		if err := p.Price.Rates.Validate(); err != nil {
			return err
		}
		value, err := json.Marshal(p.Price)
		if err != nil {
			return err
		}
		rows = append(rows, modelPriceCatalogWrite{Source: source, Model: p.Model, Price: value, Original: p.Original})
	}
	return d.mapperDB.Transaction(ctx, func(executor yourbatis.Executor) error {
		mapper := NewModelPriceCatalogMapper(executor)
		if err := mapper.DeleteSource(ctx, source); err != nil {
			return err
		}
		for _, row := range rows {
			if err := mapper.Save(ctx, row); err != nil {
				return err
			}
		}
		return nil
	})
}

func (d *DB) BillingCalculator() *billing.Calculator {
	return billing.NewDatabaseCalculator(func(ctx context.Context, _, _ string, requested []string) (map[string]billing.ModelPrice, error) {
		mapper := NewModelPriceCatalogMapper(d.mapperDB)
		var rows []modelPriceCatalogRow
		var err error
		if len(requested) == 0 {
			rows, err = mapper.FindAll(ctx)
		} else {
			rows, err = mapper.FindAny(ctx, requested)
		}
		if err != nil {
			return nil, err
		}
		prices := make(map[string]billing.ModelPrice, len(rows))
		for _, row := range rows {
			var price billing.ModelPrice
			if err := json.Unmarshal(row.Price, &price); err != nil {
				return nil, err
			}
			if _, exists := prices[row.Model]; !exists {
				prices[row.Model] = price
			}
		}
		return billing.PriceAliases(prices), nil
	})
}

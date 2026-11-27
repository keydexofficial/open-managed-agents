package langrouter

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

type Model struct {
	ID              string
	Name            string
	Aliases         []string
	InputModalities []string
	ContextLength   *int
	MaxOutputTokens *int
	PromptPrice     string
	CompletionPrice string
}

type Client struct {
	baseURL string
	http    *http.Client
}

func NewClient(baseURL string, timeout time.Duration) *Client {
	baseURL = strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	return &Client{
		baseURL: baseURL,
		http:    &http.Client{Timeout: timeout},
	}
}

func (c *Client) BaseURL() string {
	if c == nil {
		return ""
	}
	return c.baseURL
}

func (c *Client) Configured() bool {
	return c != nil && c.baseURL != ""
}

func (c *Client) ListModels(ctx context.Context) ([]Model, error) {
	if !c.Configured() {
		return nil, fmt.Errorf("langrouter gateway is not configured")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+"/v1/models", nil)
	if err != nil {
		return nil, err
	}
	response, err := c.http.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil, fmt.Errorf("langrouter models: status %d", response.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, 8<<20))
	if err != nil {
		return nil, err
	}
	return decodeModels(body)
}

func decodeModels(body []byte) ([]Model, error) {
	var payload struct {
		Data []struct {
			ID            string   `json:"id"`
			Name          string   `json:"name"`
			Aliases       []string `json:"aliases"`
			ContextLength *int     `json:"context_length"`
			MaxTokens     *int     `json:"max_tokens"`
			Architecture  struct {
				InputModalities []string `json:"input_modalities"`
			} `json:"architecture"`
			Pricing struct {
				Prompt     string `json:"prompt"`
				Completion string `json:"completion"`
			} `json:"pricing"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, err
	}
	models := make([]Model, 0, len(payload.Data))
	for _, item := range payload.Data {
		if strings.TrimSpace(item.ID) == "" {
			continue
		}
		models = append(models, Model{
			ID:              item.ID,
			Name:            item.Name,
			Aliases:         item.Aliases,
			InputModalities: item.Architecture.InputModalities,
			ContextLength:   item.ContextLength,
			MaxOutputTokens: item.MaxTokens,
			PromptPrice:     item.Pricing.Prompt,
			CompletionPrice: item.Pricing.Completion,
		})
	}
	return models, nil
}

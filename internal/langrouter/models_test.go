package langrouter

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestListModelsDecodesGatewayContract(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/models" {
			t.Fatalf("path = %q", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[{"id":"claude-opus","name":"Claude Opus","aliases":["opus"],"context_length":200000,"max_tokens":8192,"architecture":{"input_modalities":["text","image"]}}]}`))
	}))
	defer server.Close()

	models, err := NewClient(server.URL, time.Second).ListModels(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(models) != 1 || models[0].ID != "claude-opus" || models[0].Name != "Claude Opus" {
		t.Fatalf("models = %+v", models)
	}
	if len(models[0].Aliases) != 1 || models[0].Aliases[0] != "opus" {
		t.Fatalf("aliases = %v", models[0].Aliases)
	}
	if models[0].ContextLength == nil || *models[0].ContextLength != 200000 {
		t.Fatalf("context length = %v", models[0].ContextLength)
	}
}

func TestListModelsRejectsNonSuccessStatus(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer server.Close()

	if _, err := NewClient(server.URL, time.Second).ListModels(context.Background()); err == nil {
		t.Fatal("expected error")
	}
}

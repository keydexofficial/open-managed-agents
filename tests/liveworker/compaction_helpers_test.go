//go:build integration || e2e || e2b_integration

package liveworker

import (
	"encoding/json"
	"fmt"
	"net/http"

	"github.com/google/uuid"
)

type compactionRequest struct {
	Model     string `json:"model"`
	MaxTokens int    `json:"max_tokens"`
	Tools     []struct {
		Name        string `json:"name"`
		InputSchema struct {
			Properties map[string]struct {
				Enum []string `json:"enum"`
			} `json:"properties"`
		} `json:"input_schema"`
	} `json:"tools"`
	Messages []struct {
		Content json.RawMessage `json:"content"`
	} `json:"messages"`
}

func writeCompactionResponse(w http.ResponseWriter, model string, inputTokens int, text, tool string, args map[string]string) {
	w.Header().Set("Content-Type", "text/event-stream")
	write := func(kind string, fields map[string]any) {
		fields["type"] = kind
		encoded, _ := json.Marshal(fields)
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", kind, encoded)
		w.(http.Flusher).Flush()
	}
	write("message_start", map[string]any{"message": map[string]any{"id": "msg_" + uuid.NewString(), "type": "message", "role": "assistant", "model": model, "content": []any{}, "stop_reason": nil, "usage": map[string]int{"input_tokens": inputTokens, "output_tokens": 0}}})
	reason := "end_turn"
	if tool == "" {
		write("content_block_start", map[string]any{"index": 0, "content_block": map[string]string{"type": "text", "text": ""}})
		write("content_block_delta", map[string]any{"index": 0, "delta": map[string]string{"type": "text_delta", "text": text}})
	} else {
		reason = "tool_use"
		write("content_block_start", map[string]any{"index": 0, "content_block": map[string]any{"type": "tool_use", "id": "call_" + uuid.NewString(), "name": tool, "input": map[string]any{}}})
		encoded, _ := json.Marshal(args)
		write("content_block_delta", map[string]any{"index": 0, "delta": map[string]string{"type": "input_json_delta", "partial_json": string(encoded)}})
	}
	write("content_block_stop", map[string]any{"index": 0})
	write("message_delta", map[string]any{"delta": map[string]any{"stop_reason": reason, "stop_sequence": nil}, "usage": map[string]int{"output_tokens": 12}})
	write("message_stop", map[string]any{})
}

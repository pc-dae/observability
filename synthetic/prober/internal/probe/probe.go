package probe

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"

	"synthetic-prober/internal/state"
)

type Result struct {
	Outcome    string
	DurationMs float64
	Status     int
}

type Client struct {
	HTTP *http.Client
}

func URL(template, cluster string) string {
	return fmt.Sprintf(template, cluster)
}

func (c Client) Probe(ctx context.Context, target string, previous state.Result) Result {
	payload, err := metricPayload(time.Now(), previous)
	if err != nil {
		return Result{Outcome: "error"}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(payload))
	if err != nil {
		return Result{Outcome: "error"}
	}
	req.Header.Set("Content-Type", "application/json")

	started := time.Now()
	response, err := c.HTTP.Do(req)
	if err != nil {
		return Result{Outcome: outcome(ctx, err), DurationMs: milliseconds(started)}
	}
	_, drainErr := io.Copy(io.Discard, response.Body)
	closeErr := response.Body.Close()
	result := Result{DurationMs: milliseconds(started), Status: response.StatusCode}
	if drainErr != nil || closeErr != nil || response.StatusCode < http.StatusOK || response.StatusCode >= http.StatusMultipleChoices {
		result.Outcome = "error"
		return result
	}
	result.Outcome = "ok"
	return result
}

func metricPayload(now time.Time, previous state.Result) ([]byte, error) {
	return json.Marshal(map[string]any{
		"resourceMetrics": []any{map[string]any{
			"resource": map[string]any{"attributes": []any{}},
			"scopeMetrics": []any{map[string]any{
				"metrics": []any{map[string]any{
					"name": "synthetic.cluster.probe.duration",
					"unit": "ms",
					"gauge": map[string]any{"dataPoints": []any{map[string]any{
						"attributes":   []any{map[string]any{"key": "synthetic.probe.outcome", "value": map[string]string{"stringValue": previous.Outcome}}},
						"timeUnixNano": fmt.Sprintf("%d", now.UnixNano()),
						"asDouble":     previous.DurationMs,
					}}},
				}},
			}},
		}},
	})
}

func outcome(ctx context.Context, err error) string {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return "timeout"
	}
	return "error"
}

func milliseconds(started time.Time) float64 {
	return float64(time.Since(started)) / float64(time.Millisecond)
}

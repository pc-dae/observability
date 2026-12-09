package probe

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"synthetic-prober/internal/state"
)

func TestProbeSendsPreviousResult(t *testing.T) {
	t.Parallel()
	var payloads []map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/json" {
			t.Errorf("request = %s with Content-Type %q", r.Method, r.Header.Get("Content-Type"))
		}
		var payload map[string]any
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Fatal(err)
		}
		payloads = append(payloads, payload)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()

	client := Client{HTTP: server.Client()}
	first := client.Probe(context.Background(), server.URL, state.Result{Outcome: "bootstrap"})
	if first.Outcome != "ok" || first.DurationMs <= 0 {
		t.Fatalf("first probe = %#v, want successful measured result", first)
	}
	second := client.Probe(context.Background(), server.URL, state.Result{Outcome: first.Outcome, DurationMs: first.DurationMs})
	if second.Outcome != "ok" {
		t.Fatalf("second probe = %#v, want ok", second)
	}
	if got := dataPoint(t, payloads[0]); got.outcome != "bootstrap" || got.duration != 0 {
		t.Errorf("first payload = %#v, want bootstrap and 0", got)
	}
	if got := dataPoint(t, payloads[1]); got.outcome != "ok" || got.duration != first.DurationMs {
		t.Errorf("second payload = %#v, want ok and %v", got, first.DurationMs)
	}
}

func TestProbeClassifiesErrorAndTimeout(t *testing.T) {
	t.Parallel()
	t.Run("non-2xx", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer server.Close()
		result := (Client{HTTP: server.Client()}).Probe(context.Background(), server.URL, state.Result{Outcome: "bootstrap"})
		if result.Outcome != "error" || result.Status != http.StatusInternalServerError {
			t.Errorf("Probe() = %#v, want error and status 500", result)
		}
	})
	t.Run("timeout", func(t *testing.T) {
		unblock := make(chan struct{})
		server := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, _ *http.Request) {
			<-unblock
		}))
		defer server.Close()
		defer close(unblock)
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Millisecond)
		defer cancel()
		result := (Client{HTTP: server.Client()}).Probe(ctx, server.URL, state.Result{Outcome: "bootstrap"})
		if result.Outcome != "timeout" {
			t.Errorf("Probe() = %#v, want timeout", result)
		}
	})
}

func TestURL(t *testing.T) {
	t.Parallel()
	if got, want := URL("https://otel-gateway-metrics.apps.%s/v1/metrics", "cluster.example"), "https://otel-gateway-metrics.apps.cluster.example/v1/metrics"; got != want {
		t.Errorf("URL() = %q, want %q", got, want)
	}
}

type point struct {
	outcome  string
	duration float64
}

func dataPoint(t *testing.T, payload map[string]any) point {
	t.Helper()
	resourceMetrics, ok := payload["resourceMetrics"].([]any)
	if !ok || len(resourceMetrics) != 1 {
		t.Fatalf("resourceMetrics = %#v, want one item", payload["resourceMetrics"])
	}
	resourceMetric := resourceMetrics[0].(map[string]any)
	resource := resourceMetric["resource"].(map[string]any)
	resourceAttributes := resource["attributes"].([]any)
	if len(resourceAttributes) != 0 {
		t.Fatalf("resource attributes = %#v, want empty", resourceAttributes)
	}
	scopeMetrics := resourceMetric["scopeMetrics"].([]any)
	metrics := scopeMetrics[0].(map[string]any)["metrics"].([]any)
	metric := metrics[0].(map[string]any)
	if metric["name"] != "synthetic.cluster.probe.duration" {
		t.Fatalf("metric name = %v", metric["name"])
	}
	dataPoints := metric["gauge"].(map[string]any)["dataPoints"].([]any)
	data := dataPoints[0].(map[string]any)
	attributes := data["attributes"].([]any)
	attribute := attributes[0].(map[string]any)
	if attribute["key"] != "synthetic.probe.outcome" {
		t.Fatalf("attribute key = %v", attribute["key"])
	}
	value := attribute["value"].(map[string]any)
	if _, ok := data["timeUnixNano"].(string); !ok {
		t.Fatalf("timeUnixNano = %T, want string", data["timeUnixNano"])
	}
	return point{outcome: value["stringValue"].(string), duration: data["asDouble"].(float64)}
}

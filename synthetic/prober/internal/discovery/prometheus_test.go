package discovery

import (
	"context"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
)

func TestPrometheusDiscoverParsesAndFilters(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/prometheus/api/v1/query" {
			t.Errorf("request = %s %s", r.Method, r.URL.Path)
		}
		if got := r.URL.Query().Get("query"); got != DefaultPromQL {
			t.Errorf("query = %q, want %q", got, DefaultPromQL)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"status":"success","data":{"resultType":"vector","result":[
			{"metric":{"cluster":"beta"},"value":[1,"1"]},
			{"metric":{"cluster":"alpha"},"value":[1,"1"]},
			{"metric":{"cluster":"gamma"},"value":[1,"1"]},
			{"metric":{"cluster":"vms","synthetic_endpoint":"http://10.0.1.5:4330/v1/metrics"},"value":[1,"1"]},
			{"metric":{"cluster":"vms","synthetic_endpoint":"http://10.0.1.6:4330/v1/metrics"},"value":[1,"1"]},
			{"metric":{"cluster":"delta","synthetic_endpoint":"not-a-url"},"value":[1,"1"]},
			{"metric":{},"value":[1,"1"]}]}}`))
	}))
	defer server.Close()

	client := PrometheusClient{URL: server.URL + "/prometheus/", Query: DefaultPromQL, Label: "cluster", EndpointLabel: DefaultEndpointLabel, HTTP: server.Client()}
	clusters, err := client.Discover(context.Background(), map[string]struct{}{"gamma": {}})
	if err != nil {
		t.Fatalf("Discover() error = %v", err)
	}
	if want := []string{"alpha", "beta", "delta", "http://10.0.1.5:4330/v1/metrics", "http://10.0.1.6:4330/v1/metrics"}; !reflect.DeepEqual(clusters, want) {
		t.Errorf("Discover() = %#v, want %#v", clusters, want)
	}
}

func TestPrometheusDiscoverErrors(t *testing.T) {
	t.Parallel()
	for name, reply := range map[string]struct {
		status int
		body   string
	}{
		"http status":  {http.StatusBadGateway, ``},
		"query failed": {http.StatusOK, `{"status":"error","error":"bad query"}`},
		"bad json":     {http.StatusOK, `{`},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(reply.status)
				w.Write([]byte(reply.body))
			}))
			defer server.Close()
			client := PrometheusClient{URL: server.URL, Query: "up", Label: "cluster", HTTP: server.Client()}
			if _, err := client.Discover(context.Background(), nil); err == nil {
				t.Fatal("Discover() error = nil, want an error")
			}
		})
	}
}

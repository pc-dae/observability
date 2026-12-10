package discovery

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

// DefaultPromQL finds the clusters whose gateway has canary enabled: the gateway labels its
// otelcol_process_uptime self-metric synthetic_canary="true" and every metric it writes to
// Mimir or VictoriaMetrics with its cluster name. The name is matched as a prefix because
// Mimir may add a unit or _total suffix. Host collectors also label the metric with the URL
// to probe them at, synthetic_endpoint, because hosts share their group's cluster label.
const DefaultPromQL = `group by (cluster, synthetic_endpoint) (last_over_time({__name__=~"otelcol_process_uptime.*", synthetic_canary="true"}[10m]))`

// DefaultEndpointLabel is the label holding the URL a target is probed at, see DefaultPromQL.
const DefaultEndpointLabel = "synthetic_endpoint"

// PrometheusClient discovers clusters with an instant query against a Prometheus compatible
// API, e.g. Mimir's http://mimir-gateway.mimir.svc/prometheus or VictoriaMetrics' vmselect.
type PrometheusClient struct {
	URL   string // Base URL, /api/v1/query is appended
	Query string
	Label string // The label holding the cluster name
	// EndpointLabel holds the URL to probe a target at, when it isn't found from its cluster's
	// name, e.g. hosts. A series with it is discovered as its URL rather than its cluster name.
	EndpointLabel string
	HTTP          *http.Client
}

func (c PrometheusClient) Discover(ctx context.Context, excluded map[string]struct{}) ([]string, error) {
	endpoint := strings.TrimSuffix(c.URL, "/") + "/api/v1/query?" + url.Values{"query": {c.Query}}.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, fmt.Errorf("create Prometheus request: %w", err)
	}
	response, err := c.HTTP.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Prometheus request: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode < http.StatusOK || response.StatusCode >= http.StatusMultipleChoices {
		io.Copy(io.Discard, response.Body)
		return nil, fmt.Errorf("Prometheus returned status %d", response.StatusCode)
	}

	var result struct {
		Status string `json:"status"`
		Error  string `json:"error"`
		Data   struct {
			Result []struct {
				Metric map[string]string `json:"metric"`
			} `json:"result"`
		} `json:"data"`
	}
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode Prometheus response: %w", err)
	}
	if result.Status != "success" {
		return nil, fmt.Errorf("Prometheus query failed: %s", result.Error)
	}

	clusters := make(map[string]struct{})
	for _, series := range result.Data.Result {
		if c.EndpointLabel != "" {
			if endpoint := series.Metric[c.EndpointLabel]; IsURL(endpoint) {
				clusters[endpoint] = struct{}{}
				continue
			}
		}
		if cluster := series.Metric[c.Label]; cluster != "" {
			clusters[cluster] = struct{}{}
		}
	}
	for cluster := range excluded {
		delete(clusters, cluster)
	}
	return sorted(clusters), nil
}

// IsURL reports whether a discovered target is the URL to probe rather than a cluster name.
func IsURL(target string) bool {
	return strings.HasPrefix(target, "http://") || strings.HasPrefix(target, "https://")
}

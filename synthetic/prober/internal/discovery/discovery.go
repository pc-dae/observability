package discovery

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
)

type Client struct {
	URL       string
	APIKey    string
	AccountID int
	HTTP      *http.Client
}

func NRQL(window string) string {
	return "SELECT uniques(k8s.cluster.name, 1000) FROM Metric WHERE synthetic.canary = 'true' SINCE " + window
}

func (c Client) Discover(ctx context.Context, window string, excluded map[string]struct{}) ([]string, error) {
	body, err := json.Marshal(map[string]any{
		"query":     "query($accountId: Int!, $nrql: Nrql!) { actor { account(id: $accountId) { nrql(query: $nrql) { results } } } }",
		"variables": map[string]any{"accountId": c.AccountID, "nrql": NRQL(window)},
	})
	if err != nil {
		return nil, fmt.Errorf("marshal NerdGraph request: %w", err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.URL, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("create NerdGraph request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("API-Key", c.APIKey)
	response, err := c.HTTP.Do(req)
	if err != nil {
		return nil, fmt.Errorf("NerdGraph request: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode < http.StatusOK || response.StatusCode >= http.StatusMultipleChoices {
		io.Copy(io.Discard, response.Body)
		return nil, fmt.Errorf("NerdGraph returned status %d", response.StatusCode)
	}

	var result graphResponse
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		return nil, fmt.Errorf("decode NerdGraph response: %w", err)
	}
	if len(result.Errors) > 0 {
		return nil, fmt.Errorf("NerdGraph returned GraphQL errors: %s", result.Errors)
	}

	clusters := make(map[string]struct{})
	for _, row := range result.Data.Actor.Account.NRQL.Results {
		for _, cluster := range row.Uniques {
			if cluster != "" {
				clusters[cluster] = struct{}{}
			}
		}
	}
	for cluster := range excluded {
		delete(clusters, cluster)
	}
	return sorted(clusters), nil
}

func LoadExclude(path string) (map[string]struct{}, error) {
	contents, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return map[string]struct{}{}, err
	}
	if err != nil {
		return nil, err
	}
	excluded := make(map[string]struct{})
	for _, line := range strings.Split(string(contents), "\n") {
		name := strings.TrimSpace(line)
		if name != "" && !strings.HasPrefix(name, "#") {
			excluded[name] = struct{}{}
		}
	}
	return excluded, nil
}

func sorted(values map[string]struct{}) []string {
	items := make([]string, 0, len(values))
	for item := range values {
		items = append(items, item)
	}
	sort.Strings(items)
	return items
}

type graphResponse struct {
	Data struct {
		Actor struct {
			Account struct {
				NRQL struct {
					Results []struct {
						Uniques []string `json:"uniques.k8s.cluster.name"`
					} `json:"results"`
				} `json:"nrql"`
			} `json:"account"`
		} `json:"actor"`
	} `json:"data"`
	Errors []json.RawMessage `json:"errors"`
}

package discovery

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestDiscoverParsesFiltersAndBuildsQuery(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/json" {
			t.Errorf("request = %s with Content-Type %q", r.Method, r.Header.Get("Content-Type"))
		}
		if got := r.Header.Get("API-Key"); got != "test-key" {
			t.Errorf("API-Key = %q, want test-key", got)
		}
		var request struct {
			Query     string `json:"query"`
			Variables struct {
				AccountID int    `json:"accountId"`
				NRQL      string `json:"nrql"`
			} `json:"variables"`
		}
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
			t.Fatal(err)
		}
		if request.Query != "query($accountId: Int!, $nrql: Nrql!) { actor { account(id: $accountId) { nrql(query: $nrql) { results } } } }" {
			t.Errorf("unexpected GraphQL query %q", request.Query)
		}
		if request.Variables.AccountID != 42 {
			t.Errorf("account ID = %d, want 42", request.Variables.AccountID)
		}
		wantNRQL := "SELECT uniques(k8s.cluster.name, 1000) FROM Metric WHERE synthetic.canary = 'true' SINCE 15 minutes"
		if request.Variables.NRQL != wantNRQL {
			t.Errorf("NRQL = %q, want %q", request.Variables.NRQL, wantNRQL)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"data":{"actor":{"account":{"nrql":{"results":[{"uniques.k8s.cluster.name":["beta","alpha","beta"]}]}}}}}`))
	}))
	defer server.Close()

	client := Client{URL: server.URL, APIKey: "test-key", AccountID: 42, HTTP: server.Client()}
	clusters, err := client.Discover(context.Background(), "15 minutes", map[string]struct{}{"beta": {}})
	if err != nil {
		t.Fatalf("Discover() error = %v", err)
	}
	want := []string{"alpha"}
	if !reflect.DeepEqual(clusters, want) {
		t.Errorf("Discover() = %#v, want %#v", clusters, want)
	}
}

func TestDiscoverEmptyAndGraphQLErrors(t *testing.T) {
	t.Parallel()
	for name, response := range map[string]string{
		"empty":  `{"data":{"actor":{"account":{"nrql":{"results":[]}}}}}`,
		"errors": `{"errors":[{"message":"bad query"}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.Write([]byte(response))
			}))
			defer server.Close()
			clusters, err := (Client{URL: server.URL, HTTP: server.Client()}).Discover(context.Background(), "10 minutes", nil)
			if name == "errors" {
				if err == nil || !strings.Contains(err.Error(), "bad query") {
					t.Fatalf("Discover() error = %v, want GraphQL detail", err)
				}
				return
			}
			if err != nil || len(clusters) != 0 {
				t.Errorf("Discover() = %v, %v; want empty, nil", clusters, err)
			}
		})
	}
}

func TestLoadExclude(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "exclude.txt")
	if err := os.WriteFile(path, []byte("# hubs\nalpha\n\n beta \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	excluded, err := LoadExclude(path)
	if err != nil {
		t.Fatalf("LoadExclude() error = %v", err)
	}
	if _, ok := excluded["alpha"]; !ok {
		t.Error("alpha was not excluded")
	}
	if _, ok := excluded["beta"]; !ok {
		t.Error("beta was not excluded")
	}
}

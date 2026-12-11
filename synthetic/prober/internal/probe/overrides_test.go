package probe

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestLoadURLOverrides(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	path := filepath.Join(dir, "urls.txt")
	if err := os.WriteFile(path, []byte("# comment\n\nalpha https://a.example/v1/metrics\n  beta   http://b.svc:4330/v1/metrics  \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	overrides, err := LoadURLOverrides(path)
	if err != nil {
		t.Fatalf("LoadURLOverrides() error = %v", err)
	}
	want := map[string]string{"alpha": "https://a.example/v1/metrics", "beta": "http://b.svc:4330/v1/metrics"}
	if !reflect.DeepEqual(overrides, want) {
		t.Errorf("LoadURLOverrides() = %#v, want %#v", overrides, want)
	}

	template := "https://otel-gateway-metrics.apps.%s/v1/metrics"
	if got := Target(template, overrides, "alpha"); got != want["alpha"] {
		t.Errorf("Target(alpha) = %q", got)
	}
	if got := Target(template, overrides, "gamma"); got != "https://otel-gateway-metrics.apps.gamma/v1/metrics" {
		t.Errorf("Target(gamma) = %q", got)
	}

	missing, err := LoadURLOverrides(filepath.Join(dir, "missing.txt"))
	if err != nil || len(missing) != 0 {
		t.Errorf("missing file = %#v, %v; want empty, nil", missing, err)
	}

	if err := os.WriteFile(path, []byte("alpha\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadURLOverrides(path); err == nil {
		t.Error("LoadURLOverrides() of a line without a URL error = nil")
	}
}

func TestTargetDiscoveredAsURL(t *testing.T) {
	t.Parallel()
	url := "http://10.0.1.5:4330/v1/metrics"
	if got := Target("https://otel-gateway-metrics.apps.%s/v1/metrics", nil, url); got != url {
		t.Errorf("Target(%q) = %q", url, got)
	}
}

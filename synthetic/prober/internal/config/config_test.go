package config

import (
	"strings"
	"testing"
	"time"

	"synthetic-prober/internal/discovery"
)

func clearEnv(t *testing.T) {
	t.Helper()
	for _, key := range []string{
		"ROLE", "NR_API_KEY", "NR_ACCOUNT_ID", "NR_NERDGRAPH_URL", "DISCOVERY_WINDOW",
		"DISCOVERY_INTERVAL", "SHARD_SIZE", "ASSIGNMENT_CONFIGMAP", "WORKER_STATEFULSET",
		"EXCLUDE_FILE", "PROBE_INTERVAL", "PROBE_TIMEOUT", "SHARD_REFRESH_INTERVAL",
		"PROBE_URL_TEMPLATE", "ASSIGNMENT_DIR", "POD_NAME", "LISTEN_ADDR",
		"DISCOVERY_TYPE", "PROMETHEUS_URL", "PROMETHEUS_QUERY", "PROMETHEUS_CLUSTER_LABEL", "PROBE_URL_OVERRIDE_FILE",
	} {
		t.Setenv(key, "")
	}
}

func TestLoadManagerDefaults(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "manager")
	t.Setenv("NR_API_KEY", "test-key")
	t.Setenv("NR_ACCOUNT_ID", "42")

	settings, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if settings.Role != RoleManager {
		t.Errorf("Role = %q, want manager", settings.Role)
	}
	if settings.ShardSize != 5 {
		t.Errorf("ShardSize = %d, want 5", settings.ShardSize)
	}
	if settings.DiscoveryInterval != 5*time.Minute {
		t.Errorf("DiscoveryInterval = %s, want 5m", settings.DiscoveryInterval)
	}
	if settings.AssignmentConfigMap == "" || settings.WorkerStatefulSet == "" {
		t.Errorf("assignment/statefulset names must default, got %q / %q", settings.AssignmentConfigMap, settings.WorkerStatefulSet)
	}

	t.Setenv("SHARD_SIZE", "1000")
	settings, err = Load()
	if err != nil || settings.ShardSize != 1000 {
		t.Fatalf("SHARD_SIZE override = %d, err %v; want 1000", settings.ShardSize, err)
	}
}

func TestLoadManagerRequiresNewRelic(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "manager")
	if _, err := Load(); err == nil || !strings.Contains(err.Error(), "NR_ACCOUNT_ID") {
		t.Fatalf("Load() error = %v, want NR_ACCOUNT_ID error", err)
	}
}

func TestLoadManagerRejectsBadShardSize(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "manager")
	t.Setenv("NR_API_KEY", "k")
	t.Setenv("NR_ACCOUNT_ID", "42")
	t.Setenv("SHARD_SIZE", "0")
	if _, err := Load(); err == nil || !strings.Contains(err.Error(), "SHARD_SIZE") {
		t.Fatalf("Load() error = %v, want SHARD_SIZE error", err)
	}
}

func TestLoadWorkerDefaults(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "worker")
	t.Setenv("POD_NAME", "synthetic-prober-worker-3")

	settings, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if settings.Role != RoleWorker {
		t.Errorf("Role = %q, want worker", settings.Role)
	}
	if settings.ProbeInterval != 5*time.Second || settings.ProbeTimeout != 10*time.Second {
		t.Errorf("probe interval/timeout = %s/%s, want 5s/10s", settings.ProbeInterval, settings.ProbeTimeout)
	}
	if settings.RefreshInterval != 30*time.Second {
		t.Errorf("RefreshInterval = %s, want 30s", settings.RefreshInterval)
	}
	if settings.AssignmentFile != "/etc/synthetic-prober/assignments/shard-3" {
		t.Errorf("AssignmentFile = %q, want .../shard-3", settings.AssignmentFile)
	}
}

func TestLoadWorkerRequiresPodName(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "worker")
	if _, err := Load(); err == nil || !strings.Contains(err.Error(), "POD_NAME") {
		t.Fatalf("Load() error = %v, want POD_NAME error", err)
	}
}

func TestLoadWorkerRejectsNonOrdinalPodName(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "worker")
	t.Setenv("POD_NAME", "no-ordinal-suffix-")
	if _, err := Load(); err == nil {
		t.Fatalf("Load() error = nil, want ordinal error")
	}
}

func TestLoadRejectsUnknownRole(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "banana")
	if _, err := Load(); err == nil || !strings.Contains(err.Error(), "ROLE") {
		t.Fatalf("Load() error = %v, want ROLE error", err)
	}
}

func TestValidateURLTemplate(t *testing.T) {
	t.Parallel()
	if err := ValidateURLTemplate("https://example.test/%s/v1/metrics"); err != nil {
		t.Fatalf("ValidateURLTemplate() error = %v", err)
	}
	for _, bad := range []string{"https://example.test/v1/metrics", "https://%s.example.test/%s", "https://example.test/%s/%d"} {
		if err := ValidateURLTemplate(bad); err == nil {
			t.Errorf("ValidateURLTemplate(%q) error = nil, want error", bad)
		}
	}
}

func TestLoadManagerPrometheusDiscovery(t *testing.T) {
	clearEnv(t)
	t.Setenv("ROLE", "manager")
	t.Setenv("DISCOVERY_TYPE", "prometheus")
	if _, err := Load(); err == nil || !strings.Contains(err.Error(), "PROMETHEUS_URL") {
		t.Fatalf("Load() without PROMETHEUS_URL error = %v, want PROMETHEUS_URL required", err)
	}

	t.Setenv("PROMETHEUS_URL", "http://mimir-gateway.mimir.svc/prometheus")
	settings, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if settings.DiscoveryType != DiscoveryPrometheus || settings.PrometheusQuery != discovery.DefaultPromQL || settings.PrometheusLabel != "cluster" {
		t.Errorf("prometheus settings = %q %q %q", settings.DiscoveryType, settings.PrometheusQuery, settings.PrometheusLabel)
	}
	if settings.APIKey != "" || settings.AccountID != 0 {
		t.Errorf("New Relic settings set for prometheus discovery: %q %d", settings.APIKey, settings.AccountID)
	}

	t.Setenv("DISCOVERY_TYPE", "consul")
	if _, err := Load(); err == nil {
		t.Fatal("Load() with an unknown DISCOVERY_TYPE error = nil")
	}
}

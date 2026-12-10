package config

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"synthetic-prober/internal/discovery"
)

const (
	defaultURLTemplate = "https://otel-gateway-metrics.apps.%s/v1/metrics"

	RoleManager = "manager"
	RoleWorker  = "worker"

	DiscoveryNewRelic   = "newrelic"
	DiscoveryPrometheus = "prometheus"
)

type Config struct {
	Role string

	// Manager: discovery + sharding + orchestration.
	DiscoveryType string // newrelic (NerdGraph NRQL) or prometheus (PromQL instant query)

	// newrelic discovery.
	APIKey       string
	AccountID    int
	NerdGraphURL string
	Window       string

	// prometheus discovery.
	PrometheusURL   string
	PrometheusQuery string
	PrometheusLabel string
	// PrometheusEndpointLabel holds the URL to probe a target at, empty to find every target's
	// URL from its cluster name
	PrometheusEndpointLabel string

	DiscoveryInterval   time.Duration
	ShardSize           int
	AssignmentConfigMap string
	WorkerStatefulSet   string
	ExcludeFile         string

	// Worker: probe its assigned shard.
	ProbeInterval   time.Duration
	ProbeTimeout    time.Duration
	URLTemplate     string
	URLOverrideFile string // Lines of "<cluster> <url>", used instead of URLTemplate for those clusters
	AssignmentFile  string
	RefreshInterval time.Duration

	// Common.
	ListenAddr string
}

func Load() (Config, error) {
	role := env("ROLE", RoleWorker)
	switch role {
	case RoleManager:
		return loadManager(role)
	case RoleWorker:
		return loadWorker(role)
	default:
		return Config{}, fmt.Errorf("ROLE must be %q or %q, got %q", RoleManager, RoleWorker, role)
	}
}

func loadManager(role string) (Config, error) {
	settings := Config{DiscoveryType: env("DISCOVERY_TYPE", DiscoveryNewRelic)}
	switch settings.DiscoveryType {
	case DiscoveryNewRelic:
		accountID, err := requiredAccountID(os.Getenv("NR_ACCOUNT_ID"))
		if err != nil {
			return Config{}, err
		}
		if os.Getenv("NR_API_KEY") == "" {
			return Config{}, fmt.Errorf("NR_API_KEY is required for newrelic discovery")
		}
		settings.APIKey = os.Getenv("NR_API_KEY")
		settings.AccountID = accountID
		settings.NerdGraphURL = env("NR_NERDGRAPH_URL", "https://api.newrelic.com/graphql")
		settings.Window = env("DISCOVERY_WINDOW", "10 minutes ago")
	case DiscoveryPrometheus:
		settings.PrometheusURL = os.Getenv("PROMETHEUS_URL")
		if settings.PrometheusURL == "" {
			return Config{}, fmt.Errorf("PROMETHEUS_URL is required for prometheus discovery")
		}
		settings.PrometheusQuery = env("PROMETHEUS_QUERY", discovery.DefaultPromQL)
		settings.PrometheusLabel = env("PROMETHEUS_CLUSTER_LABEL", "cluster")
		settings.PrometheusEndpointLabel = envAllowEmpty("PROMETHEUS_ENDPOINT_LABEL", discovery.DefaultEndpointLabel)
	default:
		return Config{}, fmt.Errorf("DISCOVERY_TYPE must be %q or %q, got %q", DiscoveryNewRelic, DiscoveryPrometheus, settings.DiscoveryType)
	}
	discoveryInterval, err := duration("DISCOVERY_INTERVAL", env("DISCOVERY_INTERVAL", "5m"))
	if err != nil {
		return Config{}, err
	}
	shardSize, err := positiveInt("SHARD_SIZE", env("SHARD_SIZE", "5"))
	if err != nil {
		return Config{}, err
	}
	settings.Role = role
	settings.DiscoveryInterval = discoveryInterval
	settings.ShardSize = shardSize
	settings.AssignmentConfigMap = env("ASSIGNMENT_CONFIGMAP", "synthetic-prober-assignments")
	settings.WorkerStatefulSet = env("WORKER_STATEFULSET", "synthetic-prober-worker")
	settings.ExcludeFile = env("EXCLUDE_FILE", "/etc/synthetic-prober/exclude.txt")
	settings.ListenAddr = env("LISTEN_ADDR", ":8080")
	return settings, nil
}

func loadWorker(role string) (Config, error) {
	probeInterval, err := duration("PROBE_INTERVAL", env("PROBE_INTERVAL", "5s"))
	if err != nil {
		return Config{}, err
	}
	timeout, err := duration("PROBE_TIMEOUT", env("PROBE_TIMEOUT", "10s"))
	if err != nil {
		return Config{}, err
	}
	refresh, err := duration("SHARD_REFRESH_INTERVAL", env("SHARD_REFRESH_INTERVAL", "30s"))
	if err != nil {
		return Config{}, err
	}
	template := env("PROBE_URL_TEMPLATE", defaultURLTemplate)
	if err := ValidateURLTemplate(template); err != nil {
		return Config{}, err
	}
	assignmentFile, err := assignmentFile(env("ASSIGNMENT_DIR", "/etc/synthetic-prober/assignments"), os.Getenv("POD_NAME"))
	if err != nil {
		return Config{}, err
	}
	return Config{
		Role:            role,
		ProbeInterval:   probeInterval,
		ProbeTimeout:    timeout,
		URLTemplate:     template,
		URLOverrideFile: env("PROBE_URL_OVERRIDE_FILE", "/etc/synthetic-prober/urls.txt"),
		AssignmentFile:  assignmentFile,
		RefreshInterval: refresh,
		ListenAddr:      env("LISTEN_ADDR", ":8080"),
	}, nil
}

// assignmentFile resolves the shard file this worker reads from its StatefulSet pod
// ordinal: pod "<name>-<n>" reads "<dir>/shard-<n>".
func assignmentFile(dir, podName string) (string, error) {
	if podName == "" {
		return "", fmt.Errorf("POD_NAME is required for a worker (set it from metadata.name)")
	}
	ordinal := podName[strings.LastIndex(podName, "-")+1:]
	if ordinal == "" || podName[len(podName)-1] == '-' {
		return "", fmt.Errorf("POD_NAME %q has no StatefulSet ordinal suffix", podName)
	}
	if _, err := strconv.Atoi(ordinal); err != nil {
		return "", fmt.Errorf("POD_NAME %q ordinal %q is not a number: %w", podName, ordinal, err)
	}
	return filepath.Join(dir, "shard-"+ordinal), nil
}

func ValidateURLTemplate(template string) error {
	placeholders := 0
	for index := 0; index < len(template); index++ {
		if template[index] != '%' {
			continue
		}
		if index+1 >= len(template) {
			return fmt.Errorf("PROBE_URL_TEMPLATE must contain exactly one %%s")
		}
		switch template[index+1] {
		case '%':
			index++
		case 's':
			placeholders++
			index++
		default:
			return fmt.Errorf("PROBE_URL_TEMPLATE must contain exactly one %%s")
		}
	}
	if placeholders != 1 {
		return fmt.Errorf("PROBE_URL_TEMPLATE must contain exactly one %%s")
	}
	return nil
}

func env(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

// envAllowEmpty is env, but a variable that is set and empty is the empty string, not the fallback
func envAllowEmpty(key, fallback string) string {
	if value, ok := os.LookupEnv(key); ok {
		return value
	}
	return fallback
}

func duration(key, value string) (time.Duration, error) {
	parsed, err := time.ParseDuration(value)
	if err != nil || parsed <= 0 {
		return 0, fmt.Errorf("%s must be a positive duration", key)
	}
	return parsed, nil
}

func positiveInt(key, value string) (int, error) {
	parsed, err := strconv.Atoi(value)
	if err != nil || parsed <= 0 {
		return 0, fmt.Errorf("%s must be a positive integer", key)
	}
	return parsed, nil
}

func requiredAccountID(value string) (int, error) {
	if value == "" {
		return 0, fmt.Errorf("NR_ACCOUNT_ID is required")
	}
	accountID, err := strconv.Atoi(value)
	if err != nil || accountID <= 0 {
		return 0, fmt.Errorf("NR_ACCOUNT_ID must be a positive integer")
	}
	return accountID, nil
}

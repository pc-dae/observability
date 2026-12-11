package probe

import (
	"fmt"
	"os"
	"strings"
)

// LoadURLOverrides reads lines of "<cluster> <url>", blank lines and lines starting with # are
// ignored. A missing file means no overrides. The worker probes a listed cluster at its URL
// rather than the one built from the URL template, for clusters whose gateway isn't at
// otel-gateway-metrics.apps.<cluster>, e.g. kind and EKS clusters with their own ingress domain.
func LoadURLOverrides(path string) (map[string]string, error) {
	contents, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return map[string]string{}, nil
	}
	if err != nil {
		return nil, err
	}
	overrides := make(map[string]string)
	for number, line := range strings.Split(string(contents), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) != 2 {
			return nil, fmt.Errorf("%s line %d: want \"<cluster> <url>\", got %q", path, number+1, line)
		}
		overrides[fields[0]] = fields[1]
	}
	return overrides, nil
}

// Target is the URL to probe a cluster at, its override or the URL template's. A target
// discovered as a URL, e.g. a host's synthetic_endpoint, is probed at that URL.
func Target(template string, overrides map[string]string, cluster string) string {
	if target, ok := overrides[cluster]; ok {
		return target
	}
	if strings.HasPrefix(cluster, "http://") || strings.HasPrefix(cluster, "https://") {
		return cluster
	}
	return URL(template, cluster)
}

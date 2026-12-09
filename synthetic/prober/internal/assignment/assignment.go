package assignment

import (
	"os"
	"strings"
)

// Load reads a worker's shard-assignment file (one endpoint per line; blank lines
// and lines starting with '#' are ignored) and returns the endpoints. A missing
// file is reported with os.ErrNotExist so the caller can treat "no assignment yet"
// (the manager has not written one, or the ConfigMap has not mounted) differently
// from "assigned no endpoints".
func Load(path string) ([]string, error) {
	contents, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var endpoints []string
	for _, line := range strings.Split(string(contents), "\n") {
		endpoint := strings.TrimSpace(line)
		if endpoint != "" && !strings.HasPrefix(endpoint, "#") {
			endpoints = append(endpoints, endpoint)
		}
	}
	return endpoints, nil
}

package manager

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"synthetic-prober/internal/shard"
)

// Orchestrator applies the shard plan to the cluster. *k8s.Client satisfies it;
// tests use a fake.
type Orchestrator interface {
	ApplyConfigMap(ctx context.Context, name string, data map[string]string) error
	ScaleStatefulSet(ctx context.Context, name string, replicas int) error
}

// Status records the outcome of each reconcile for the health endpoint.
type Status interface {
	CompleteDiscovery(at time.Time, workers int)
}

// DiscoverFunc returns the current set of endpoints to probe.
type DiscoverFunc func(context.Context) ([]string, error)

// Manager discovers endpoints, divides them into shards of ShardSize, publishes the
// shards to the assignment ConfigMap and scales the worker StatefulSet to match. It
// re-runs every Interval, which is how cluster/VM lifecycle changes propagate: new
// endpoints are added to a shard, gone ones are removed, and the worker count grows
// or shrinks with the fleet.
type Manager struct {
	Discover        DiscoverFunc
	Orchestrator    Orchestrator
	ShardSize       int
	ConfigMapName   string
	StatefulSetName string
	Interval        time.Duration
	Status          Status
	Logger          *slog.Logger
}

func (m *Manager) Run(ctx context.Context) {
	m.reconcile(ctx)
	ticker := time.NewTicker(m.Interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			m.reconcile(ctx)
		}
	}
}

func (m *Manager) reconcile(ctx context.Context) {
	endpoints, err := m.Discover(ctx)
	if err != nil {
		m.Logger.Error("discover endpoints", "error", err)
		return
	}
	shards := shard.Plan(endpoints, m.ShardSize)
	data, replicas := assignments(shards)

	if err := m.Orchestrator.ApplyConfigMap(ctx, m.ConfigMapName, data); err != nil {
		m.Logger.Error("apply assignments configmap", "name", m.ConfigMapName, "error", err)
		return
	}
	if err := m.Orchestrator.ScaleStatefulSet(ctx, m.StatefulSetName, replicas); err != nil {
		m.Logger.Error("scale worker statefulset", "name", m.StatefulSetName, "replicas", replicas, "error", err)
		return
	}
	m.Status.CompleteDiscovery(time.Now(), replicas)
	m.Logger.Info("reconciled shards", "endpoints", len(endpoints), "shards", len(shards), "replicas", replicas, "shard_size", m.ShardSize)
}

// assignments builds the ConfigMap data (one key shard-<n> per shard) and the worker
// replica count. It always keeps at least one shard key and one replica so a worker
// pod stays ready with a (possibly empty) assignment even when nothing is discovered,
// rather than flapping the StatefulSet to zero.
func assignments(shards [][]string) (map[string]string, int) {
	data := make(map[string]string, len(shards))
	for i, endpoints := range shards {
		data[shardKey(i)] = strings.Join(endpoints, "\n") + "\n"
	}
	if len(data) == 0 {
		data[shardKey(0)] = ""
		return data, 1
	}
	return data, len(shards)
}

func shardKey(index int) string {
	return fmt.Sprintf("shard-%d", index)
}

package manager

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"testing"
	"time"
)

type fakeOrchestrator struct {
	data     map[string]string
	replicas int
	applyErr error
	scaleErr error
}

func (f *fakeOrchestrator) ApplyConfigMap(_ context.Context, _ string, data map[string]string) error {
	if f.applyErr != nil {
		return f.applyErr
	}
	f.data = data
	return nil
}

func (f *fakeOrchestrator) ScaleStatefulSet(_ context.Context, _ string, replicas int) error {
	if f.scaleErr != nil {
		return f.scaleErr
	}
	f.replicas = replicas
	return nil
}

type fakeStatus struct {
	calls int
}

func (s *fakeStatus) CompleteDiscovery(time.Time, int) { s.calls++ }

func newManager(endpoints []string, orch Orchestrator, status Status) *Manager {
	return &Manager{
		Discover:        func(context.Context) ([]string, error) { return endpoints, nil },
		Orchestrator:    orch,
		ShardSize:       5,
		ConfigMapName:   "assignments",
		StatefulSetName: "worker",
		Interval:        time.Minute,
		Status:          status,
		Logger:          slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func TestReconcilePlansShardsAndScales(t *testing.T) {
	t.Parallel()
	endpoints := make([]string, 0, 9)
	for i := 0; i < 9; i++ {
		endpoints = append(endpoints, fmt.Sprintf("cluster-%02d", i))
	}
	orch := &fakeOrchestrator{}
	status := &fakeStatus{}
	newManager(endpoints, orch, status).reconcile(context.Background())

	// 9 endpoints / shardSize 5 -> 2 shards -> 2 replicas.
	if orch.replicas != 2 {
		t.Errorf("replicas = %d, want 2", orch.replicas)
	}
	if len(orch.data) != 2 {
		t.Fatalf("configmap keys = %d, want 2 (%v)", len(orch.data), orch.data)
	}
	total := 0
	for _, key := range []string{"shard-0", "shard-1"} {
		body, ok := orch.data[key]
		if !ok {
			t.Fatalf("missing key %s in %v", key, orch.data)
		}
		for _, line := range splitNonEmpty(body) {
			total++
			_ = line
		}
	}
	if total != 9 {
		t.Errorf("assigned %d endpoints across shards, want 9", total)
	}
	if status.calls != 1 {
		t.Errorf("CompleteDiscovery calls = %d, want 1", status.calls)
	}
}

func TestReconcileEmptyKeepsOneWorker(t *testing.T) {
	t.Parallel()
	orch := &fakeOrchestrator{}
	newManager(nil, orch, &fakeStatus{}).reconcile(context.Background())
	if orch.replicas != 1 {
		t.Errorf("replicas = %d, want 1 (keep one worker ready)", orch.replicas)
	}
	if _, ok := orch.data["shard-0"]; !ok || len(orch.data) != 1 {
		t.Errorf("data = %v, want single empty shard-0", orch.data)
	}
}

func TestReconcileSkipsScaleWhenApplyFails(t *testing.T) {
	t.Parallel()
	orch := &fakeOrchestrator{applyErr: fmt.Errorf("boom")}
	status := &fakeStatus{}
	newManager([]string{"a", "b"}, orch, status).reconcile(context.Background())
	if orch.replicas != 0 {
		t.Errorf("replicas = %d, want 0 (scale must be skipped when apply fails)", orch.replicas)
	}
	if status.calls != 0 {
		t.Errorf("CompleteDiscovery calls = %d, want 0 on failure", status.calls)
	}
}

func splitNonEmpty(body string) []string {
	var out []string
	start := 0
	for i := 0; i <= len(body); i++ {
		if i == len(body) || body[i] == '\n' {
			if i > start {
				out = append(out, body[start:i])
			}
			start = i + 1
		}
	}
	return out
}

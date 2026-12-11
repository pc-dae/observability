package runner

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"synthetic-prober/internal/probe"
	"synthetic-prober/internal/state"
)

func TestSupervisorStartsAndStopsWorkers(t *testing.T) {
	t.Parallel()
	discover := newControlledDiscovery()
	status := newRecordingStatus()
	started := make(chan struct{})
	stopped := make(chan struct{})
	var stopOnce sync.Once
	supervisor := testSupervisor(discover.call, status, func(ctx context.Context, _ string, _ state.Result) (probe.Result, error) {
		select {
		case started <- struct{}{}:
		case <-ctx.Done():
			return probe.Result{}, ctx.Err()
		}
		<-ctx.Done()
		stopOnce.Do(func() { close(stopped) })
		return probe.Result{}, ctx.Err()
	})
	supervisor.DiscoveryInterval = 5 * time.Millisecond

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		supervisor.Run(ctx)
		close(done)
	}()

	discover.respond(t, discoveryReply{targets: []string{"alpha"}})
	waitSignal(t, started, "worker probe")
	if workers := waitValue(t, status.completed, "first discovery status"); workers != 1 {
		t.Fatalf("workers after first discovery = %d, want 1", workers)
	}
	discover.respond(t, discoveryReply{})
	waitSignal(t, stopped, "worker stop")
	if workers := waitValue(t, status.completed, "second discovery status"); workers != 0 {
		t.Fatalf("workers after target removal = %d, want 0", workers)
	}

	cancel()
	waitSignal(t, done, "supervisor shutdown")
}

func TestSupervisorRestartsUnexpectedWorkerExit(t *testing.T) {
	t.Parallel()
	for _, failure := range []string{"error", "panic"} {
		t.Run(failure, func(t *testing.T) {
			discover := newControlledDiscovery()
			status := newRecordingStatus()
			restarted := make(chan struct{})
			var calls atomic.Int32
			supervisor := testSupervisor(discover.call, status, func(ctx context.Context, _ string, _ state.Result) (probe.Result, error) {
				switch calls.Add(1) {
				case 1:
					if failure == "panic" {
						panic("test panic")
					}
					return probe.Result{}, errors.New("test error")
				case 2:
					close(restarted)
					<-ctx.Done()
					return probe.Result{}, ctx.Err()
				default:
					return probe.Result{}, errors.New("unexpected extra worker")
				}
			})
			supervisor.DiscoveryInterval = time.Hour

			ctx, cancel := context.WithCancel(context.Background())
			done := make(chan struct{})
			go func() {
				supervisor.Run(ctx)
				close(done)
			}()
			discover.respond(t, discoveryReply{targets: []string{"alpha"}})
			waitSignal(t, restarted, "worker restart")
			if calls.Load() != 2 {
				t.Fatalf("probe calls = %d, want 2", calls.Load())
			}
			cancel()
			waitSignal(t, done, "supervisor shutdown")
		})
	}
}

func TestSupervisorKeepsWorkersOnDiscoveryFailure(t *testing.T) {
	t.Parallel()
	discover := newControlledDiscovery()
	status := newRecordingStatus()
	started := make(chan struct{})
	stopped := make(chan struct{})
	supervisor := testSupervisor(discover.call, status, func(ctx context.Context, _ string, _ state.Result) (probe.Result, error) {
		close(started)
		<-ctx.Done()
		close(stopped)
		return probe.Result{}, ctx.Err()
	})
	supervisor.DiscoveryInterval = 5 * time.Millisecond

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		supervisor.Run(ctx)
		close(done)
	}()
	discover.respond(t, discoveryReply{targets: []string{"alpha"}})
	waitSignal(t, started, "worker probe")
	if workers := waitValue(t, status.completed, "first discovery status"); workers != 1 {
		t.Fatalf("workers after first discovery = %d, want 1", workers)
	}
	discover.respond(t, discoveryReply{err: errors.New("temporary discovery failure")})
	if workers := waitValue(t, status.completed, "failed discovery status"); workers != 1 {
		t.Fatalf("workers after failed discovery = %d, want 1", workers)
	}
	select {
	case <-stopped:
		t.Fatal("worker stopped after discovery failure")
	default:
	}

	cancel()
	waitSignal(t, stopped, "worker stop on shutdown")
	waitSignal(t, done, "supervisor shutdown")
}

type discoveryReply struct {
	targets []string
	err     error
}

type controlledDiscovery struct {
	calls   chan struct{}
	replies chan discoveryReply
}

func newControlledDiscovery() *controlledDiscovery {
	return &controlledDiscovery{calls: make(chan struct{}), replies: make(chan discoveryReply)}
}

func (d *controlledDiscovery) call(ctx context.Context) ([]string, error) {
	select {
	case d.calls <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case reply := <-d.replies:
		return reply.targets, reply.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (d *controlledDiscovery) respond(t *testing.T, reply discoveryReply) {
	t.Helper()
	waitSignal(t, d.calls, "discovery call")
	select {
	case d.replies <- reply:
	case <-time.After(time.Second):
		t.Fatal("timed out sending discovery response")
	}
}

type recordingStatus struct {
	mu        sync.Mutex
	workers   int
	completed chan int
}

func newRecordingStatus() *recordingStatus {
	return &recordingStatus{completed: make(chan int, 8)}
}

func (s *recordingStatus) CompleteDiscovery(_ time.Time, workers int) {
	s.mu.Lock()
	s.workers = workers
	s.mu.Unlock()
	s.completed <- workers
}

func (s *recordingStatus) SetWorkers(workers int) {
	s.mu.Lock()
	s.workers = workers
	s.mu.Unlock()
}

func testSupervisor(discover DiscoverFunc, status Status, probeFn ProbeFunc) *Supervisor {
	return &Supervisor{
		Discover: discover, Probe: probeFn, Status: status,
		DiscoveryInterval: time.Hour, ProbeInterval: time.Millisecond, ProbeTimeout: time.Second,
		URLTemplate: "https://otel-gateway-metrics.apps.%s/v1/metrics",
		Logger:      slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func waitSignal(t *testing.T, channel <-chan struct{}, name string) {
	t.Helper()
	select {
	case <-channel:
	case <-time.After(time.Second):
		t.Fatalf("timed out waiting for %s", name)
	}
}

func waitValue(t *testing.T, channel <-chan int, name string) int {
	t.Helper()
	select {
	case value := <-channel:
		return value
	case <-time.After(time.Second):
		t.Fatalf("timed out waiting for %s", name)
		return 0
	}
}

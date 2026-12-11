package runner

import (
	"context"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"synthetic-prober/internal/probe"
	"synthetic-prober/internal/state"
)

type DiscoverFunc func(context.Context) ([]string, error)

type ProbeFunc func(context.Context, string, state.Result) (probe.Result, error)

type Status interface {
	CompleteDiscovery(time.Time, int)
	SetWorkers(int)
}

type Supervisor struct {
	Discover          DiscoverFunc
	Probe             ProbeFunc
	Status            Status
	DiscoveryInterval time.Duration
	ProbeInterval     time.Duration
	ProbeTimeout      time.Duration
	URLTemplate       string
	URLOverrides      map[string]string // Probe URLs for clusters not at the URL template's
	Logger            *slog.Logger
}

type workerHandle struct {
	id     uint64
	cancel context.CancelFunc
}

type workerExit struct {
	cluster  string
	id       uint64
	canceled bool
}

type discoveryResult struct {
	targets []string
	err     error
	at      time.Time
}

func (s *Supervisor) Run(ctx context.Context) {
	desired := make(map[string]struct{})
	workers := make(map[string]workerHandle)
	exits := make(chan workerExit)
	var workersWG sync.WaitGroup
	var discoveryWG sync.WaitGroup
	var nextWorkerID uint64
	discoveryResults := make(chan discoveryResult, 1)
	discovering := false

	startWorker := func(cluster string) {
		nextWorkerID++
		workerCtx, cancel := context.WithCancel(ctx)
		handle := workerHandle{id: nextWorkerID, cancel: cancel}
		workers[cluster] = handle
		workersWG.Add(1)
		go func() {
			defer workersWG.Done()
			var workerErr error
			var panicValue any
			func() {
				defer func() {
					panicValue = recover()
				}()
				workerErr = s.runWorker(workerCtx, cluster)
			}()
			canceled := workerCtx.Err() != nil
			if panicValue != nil {
				s.Logger.Error("probe worker panic", "cluster", cluster, "panic", panicValue)
			} else if !canceled {
				if workerErr != nil {
					s.Logger.Error("probe worker exited", "cluster", cluster, "error", workerErr)
				} else {
					s.Logger.Error("probe worker exited unexpectedly", "cluster", cluster)
				}
			}
			select {
			case exits <- workerExit{cluster: cluster, id: handle.id, canceled: canceled}:
			case <-ctx.Done():
			}
		}()
	}

	reconcile := func(clusters []string) {
		nextDesired := make(map[string]struct{}, len(clusters))
		for _, cluster := range clusters {
			if cluster != "" {
				nextDesired[cluster] = struct{}{}
			}
		}
		for cluster, worker := range workers {
			if _, wanted := nextDesired[cluster]; !wanted {
				delete(workers, cluster)
				worker.cancel()
			}
		}
		desired = nextDesired
		for cluster := range desired {
			if _, running := workers[cluster]; !running {
				startWorker(cluster)
			}
		}
		s.Status.SetWorkers(len(workers))
	}

	startDiscovery := func() {
		if discovering {
			return
		}
		discovering = true
		discoveryWG.Add(1)
		go func() {
			defer discoveryWG.Done()
			targets, err := s.Discover(ctx)
			result := discoveryResult{targets: targets, err: err, at: time.Now()}
			select {
			case discoveryResults <- result:
			case <-ctx.Done():
			}
		}()
	}

	startDiscovery()
	ticker := time.NewTicker(s.DiscoveryInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			for cluster, worker := range workers {
				delete(workers, cluster)
				worker.cancel()
			}
			workersWG.Wait()
			discoveryWG.Wait()
			s.Status.SetWorkers(0)
			return
		case <-ticker.C:
			startDiscovery()
		case result := <-discoveryResults:
			discovering = false
			if result.err != nil {
				s.Logger.Error("discover probe targets", "error", result.err)
			} else {
				reconcile(result.targets)
			}
			s.Status.CompleteDiscovery(result.at, len(workers))
		case exit := <-exits:
			worker, running := workers[exit.cluster]
			if !running || worker.id != exit.id {
				continue
			}
			delete(workers, exit.cluster)
			if !exit.canceled && ctx.Err() == nil {
				if _, wanted := desired[exit.cluster]; wanted {
					startWorker(exit.cluster)
				}
			}
			s.Status.SetWorkers(len(workers))
		}
	}
}

func (s *Supervisor) runWorker(ctx context.Context, cluster string) error {
	previous := state.Result{Outcome: "bootstrap"}
	for {
		probeCtx, cancel := context.WithTimeout(ctx, s.ProbeTimeout)
		result, err := s.Probe(probeCtx, probe.Target(s.URLTemplate, s.URLOverrides, cluster), previous)
		cancel()
		if err != nil {
			return fmt.Errorf("probe %s: %w", cluster, err)
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		previous = state.Result{Outcome: result.Outcome, DurationMs: result.DurationMs}
		s.Logger.Info("probe", "cluster", cluster, "outcome", result.Outcome, "duration_ms", result.DurationMs, "status", result.Status)

		timer := time.NewTimer(s.ProbeInterval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"synthetic-prober/internal/assignment"
	"synthetic-prober/internal/config"
	"synthetic-prober/internal/discovery"
	"synthetic-prober/internal/health"
	"synthetic-prober/internal/k8s"
	"synthetic-prober/internal/manager"
	"synthetic-prober/internal/probe"
	"synthetic-prober/internal/runner"
	"synthetic-prober/internal/state"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	settings, err := config.Load()
	if err != nil {
		logger.Error("load configuration", "error", err)
		os.Exit(1)
	}
	logger = logger.With("role", settings.Role)

	status := &health.Status{}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", status.Handler)
	server := &http.Server{Addr: settings.ListenAddr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("health server", "error", err)
		}
	}()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch settings.Role {
	case config.RoleManager:
		runManager(ctx, settings, status, logger)
	case config.RoleWorker:
		runWorker(ctx, settings, status, logger)
	}
	shutdown(server, logger)
}

// runManager discovers the fleet, divides it into shards and keeps the assignment
// ConfigMap and worker StatefulSet in sync with it.
func runManager(ctx context.Context, settings config.Config, status *health.Status, logger *slog.Logger) {
	client, err := k8s.InCluster()
	if err != nil {
		logger.Error("build in-cluster Kubernetes client", "error", err)
		os.Exit(1)
	}
	httpClient := &http.Client{Timeout: 30 * time.Second}
	var discover func(context.Context, map[string]struct{}) ([]string, error)
	switch settings.DiscoveryType {
	case config.DiscoveryPrometheus:
		discover = discovery.PrometheusClient{
			URL: settings.PrometheusURL, Query: settings.PrometheusQuery, Label: settings.PrometheusLabel,
			EndpointLabel: settings.PrometheusEndpointLabel, HTTP: httpClient,
		}.Discover
	default:
		newRelic := discovery.Client{URL: settings.NerdGraphURL, APIKey: settings.APIKey, AccountID: settings.AccountID, HTTP: httpClient}
		discover = func(ctx context.Context, excluded map[string]struct{}) ([]string, error) {
			return newRelic.Discover(ctx, settings.Window, excluded)
		}
	}
	logger.Info("discovery", "type", settings.DiscoveryType)
	supervisor := &manager.Manager{
		Discover: func(ctx context.Context) ([]string, error) {
			excluded, err := discovery.LoadExclude(settings.ExcludeFile)
			if err != nil {
				if os.IsNotExist(err) {
					logger.Warn("exclude file is missing; using an empty exclude list", "path", settings.ExcludeFile)
				} else {
					logger.Warn("read exclude file", "path", settings.ExcludeFile, "error", err)
				}
				excluded = map[string]struct{}{}
			}
			return discover(ctx, excluded)
		},
		Orchestrator:    client,
		ShardSize:       settings.ShardSize,
		ConfigMapName:   settings.AssignmentConfigMap,
		StatefulSetName: settings.WorkerStatefulSet,
		Interval:        settings.DiscoveryInterval,
		Status:          status,
		Logger:          logger,
	}
	supervisor.Run(ctx)
}

// runWorker probes the endpoints in this worker's shard file, re-reading it so the
// manager can add or remove endpoints as the fleet changes.
func runWorker(ctx context.Context, settings config.Config, status *health.Status, logger *slog.Logger) {
	probeClient := probe.Client{HTTP: http.DefaultClient}
	overrides, err := probe.LoadURLOverrides(settings.URLOverrideFile)
	if err != nil {
		logger.Error("load probe URL overrides", "path", settings.URLOverrideFile, "error", err)
		os.Exit(1)
	}
	supervisor := &runner.Supervisor{
		Discover: func(context.Context) ([]string, error) {
			endpoints, err := assignment.Load(settings.AssignmentFile)
			if errors.Is(err, os.ErrNotExist) {
				logger.Warn("no shard assignment yet", "path", settings.AssignmentFile)
				return nil, nil
			}
			return endpoints, err
		},
		Probe: func(ctx context.Context, target string, previous state.Result) (probe.Result, error) {
			return probeClient.Probe(ctx, target, previous), nil
		},
		Status:            status,
		DiscoveryInterval: settings.RefreshInterval,
		ProbeInterval:     settings.ProbeInterval,
		ProbeTimeout:      settings.ProbeTimeout,
		URLTemplate:       settings.URLTemplate,
		URLOverrides:      overrides,
		Logger:            logger,
	}
	supervisor.Run(ctx)
}

func shutdown(server *http.Server, logger *slog.Logger) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := server.Shutdown(ctx); err != nil {
		logger.Error("shutdown health server", "error", err)
	}
}

package health

import (
	"fmt"
	"net/http"
	"sync"
	"time"
)

type Status struct {
	mu            sync.RWMutex
	lastDiscovery time.Time
	workers       int
}

func (s *Status) CompleteDiscovery(now time.Time, workers int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lastDiscovery = now
	s.workers = workers
}

func (s *Status) SetWorkers(workers int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.workers = workers
}

func (s *Status) Handler(w http.ResponseWriter, _ *http.Request) {
	s.mu.RLock()
	lastDiscovery := s.lastDiscovery
	workers := s.workers
	s.mu.RUnlock()
	if lastDiscovery.IsZero() {
		http.Error(w, fmt.Sprintf("last_discovery=never workers=%d", workers), http.StatusServiceUnavailable)
		return
	}
	w.WriteHeader(http.StatusOK)
	fmt.Fprintf(w, "last_discovery=%s workers=%d\n", lastDiscovery.UTC().Format(time.RFC3339Nano), workers)
}

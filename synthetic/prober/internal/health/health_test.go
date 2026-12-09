package health

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestHealthBeforeAndAfterCycle(t *testing.T) {
	t.Parallel()
	status := &Status{}
	request := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	first := httptest.NewRecorder()
	status.Handler(first, request)
	if first.Code != http.StatusServiceUnavailable {
		t.Errorf("status before cycle = %d, want %d", first.Code, http.StatusServiceUnavailable)
	}
	status.CompleteDiscovery(time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC), 2)
	second := httptest.NewRecorder()
	status.Handler(second, request)
	if second.Code != http.StatusOK || !strings.Contains(second.Body.String(), "last_discovery=2026-01-02T03:04:05Z") || !strings.Contains(second.Body.String(), "workers=2") {
		t.Errorf("status after cycle = %d %q, want 200 with last discovery and worker count", second.Code, second.Body.String())
	}
	status.SetWorkers(1)
	third := httptest.NewRecorder()
	status.Handler(third, request)
	if !strings.Contains(third.Body.String(), "workers=1") {
		t.Errorf("status after worker update = %q, want workers=1", third.Body.String())
	}
}

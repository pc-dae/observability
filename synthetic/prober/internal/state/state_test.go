package state

import "testing"

func TestReconcileRemovesUndiscoveredClusters(t *testing.T) {
	t.Parallel()
	store := New()
	store.Set("removed", Result{Outcome: "ok", DurationMs: 1})
	store.Set("retained", Result{Outcome: "ok", DurationMs: 2})
	store.Reconcile([]string{"retained"})
	if store.Has("removed") {
		t.Error("removed cluster state remains")
	}
	if !store.Has("retained") {
		t.Error("retained cluster state was removed")
	}
}

func TestPreviousReturnsBootstrapForNewCluster(t *testing.T) {
	t.Parallel()
	previous := New().Previous("new")
	if previous.Outcome != "bootstrap" || previous.DurationMs != 0 {
		t.Errorf("Previous() = %#v, want bootstrap and 0", previous)
	}
}

package shard

import (
	"fmt"
	"reflect"
	"testing"
)

func TestCount(t *testing.T) {
	t.Parallel()
	cases := []struct {
		n, size, want int
	}{
		{0, 5, 0},
		{1, 5, 1},
		{5, 5, 1},
		{6, 5, 2},
		{9, 5, 2},
		{10, 5, 2},
		{11, 5, 3},
		{20000, 1000, 20},
	}
	for _, c := range cases {
		if got := Count(c.n, c.size); got != c.want {
			t.Errorf("Count(%d, %d) = %d, want %d", c.n, c.size, got, c.want)
		}
	}
}

func TestPlanCoversEveryEndpointOnce(t *testing.T) {
	t.Parallel()
	endpoints := make([]string, 0, 9)
	for i := 0; i < 9; i++ {
		endpoints = append(endpoints, fmt.Sprintf("cluster-%02d", i))
	}
	shards := Plan(endpoints, 5)
	if len(shards) != 2 {
		t.Fatalf("Plan produced %d shards, want 2", len(shards))
	}
	seen := map[string]int{}
	for _, s := range shards {
		for _, e := range s {
			seen[e]++
		}
	}
	if len(seen) != len(endpoints) {
		t.Fatalf("covered %d endpoints, want %d", len(seen), len(endpoints))
	}
	for e, n := range seen {
		if n != 1 {
			t.Errorf("endpoint %s assigned to %d shards, want exactly 1", e, n)
		}
	}
}

func TestPlanIsDeterministic(t *testing.T) {
	t.Parallel()
	endpoints := []string{"c", "a", "b", "d", "e", "f"}
	first := Plan(endpoints, 5)
	// Different input order must not change the assignment.
	second := Plan([]string{"f", "e", "d", "c", "b", "a"}, 5)
	if !reflect.DeepEqual(first, second) {
		t.Errorf("Plan is not order-independent:\n%v\n%v", first, second)
	}
}

func TestPlanStableWhenEndpointRemoved(t *testing.T) {
	t.Parallel()
	// Removing one endpoint without changing the shard count must not move the others.
	endpoints := make([]string, 0, 10)
	for i := 0; i < 10; i++ {
		endpoints = append(endpoints, fmt.Sprintf("vm-%03d", i))
	}
	before := ownerByEndpoint(Plan(endpoints, 5)) // 10 -> 2 shards

	reduced := append([]string{}, endpoints[1:]...) // 9 endpoints, still 2 shards
	after := ownerByEndpoint(Plan(reduced, 5))

	moved := 0
	for _, e := range reduced {
		if before[e] != after[e] {
			moved++
		}
	}
	if moved != 0 {
		t.Errorf("%d endpoints moved shards after one removal; rendezvous should move none when shard count is unchanged", moved)
	}
}

func TestPlanEmpty(t *testing.T) {
	t.Parallel()
	if got := Plan(nil, 5); got != nil {
		t.Errorf("Plan(nil) = %v, want nil", got)
	}
}

func ownerByEndpoint(shards [][]string) map[string]int {
	owner := map[string]int{}
	for i, s := range shards {
		for _, e := range s {
			owner[e] = i
		}
	}
	return owner
}

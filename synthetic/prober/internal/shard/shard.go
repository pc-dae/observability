package shard

import (
	"hash/fnv"
	"sort"
)

// Plan groups endpoints into shards of about shardSize each and returns the shards
// in index order. The number of shards is ceil(len(endpoints)/shardSize); each
// endpoint is placed in the shard with the highest rendezvous (HRW) hash score.
// Rendezvous hashing keeps assignments stable: when endpoints are added or removed,
// or the shard count changes, only a minimal number of endpoints move between
// shards, so cluster/VM lifecycle churn reshuffles as few probes as possible.
func Plan(endpoints []string, shardSize int) [][]string {
	if shardSize < 1 {
		shardSize = 1
	}
	count := Count(len(endpoints), shardSize)
	if count == 0 {
		return nil
	}
	shards := make([][]string, count)
	for _, endpoint := range endpoints {
		owner := owner(endpoint, count)
		shards[owner] = append(shards[owner], endpoint)
	}
	for i := range shards {
		sort.Strings(shards[i])
	}
	return shards
}

// Count returns the number of shards for n endpoints at the given shard size.
func Count(n, shardSize int) int {
	if n <= 0 || shardSize < 1 {
		return 0
	}
	return (n + shardSize - 1) / shardSize
}

func owner(endpoint string, count int) int {
	best, bestScore := 0, uint64(0)
	for shard := 0; shard < count; shard++ {
		score := score(endpoint, shard)
		if shard == 0 || score > bestScore {
			best, bestScore = shard, score
		}
	}
	return best
}

func score(endpoint string, shard int) uint64 {
	h := fnv.New64a()
	h.Write([]byte(endpoint))
	h.Write([]byte{byte(shard), byte(shard >> 8), byte(shard >> 16), byte(shard >> 24)})
	return h.Sum64()
}

package state

type Result struct {
	Outcome    string
	DurationMs float64
}

type Store struct {
	results map[string]Result
}

func New() *Store {
	return &Store{results: make(map[string]Result)}
}

func (s *Store) Previous(cluster string) Result {
	if result, ok := s.results[cluster]; ok {
		return result
	}
	return Result{Outcome: "bootstrap"}
}

func (s *Store) Set(cluster string, result Result) {
	s.results[cluster] = result
}

func (s *Store) Reconcile(clusters []string) {
	current := make(map[string]struct{}, len(clusters))
	for _, cluster := range clusters {
		current[cluster] = struct{}{}
	}
	for cluster := range s.results {
		if _, ok := current[cluster]; !ok {
			delete(s.results, cluster)
		}
	}
}

func (s *Store) Has(cluster string) bool {
	_, ok := s.results[cluster]
	return ok
}

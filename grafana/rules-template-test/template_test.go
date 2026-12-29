// Expands every alert rule's annotations the way Grafana does, pkg/services/ngalert/state/template's Expand in
// Grafana's appVersion, with Prometheus' template expander and missingkey=invalid, for a series with a value, one whose
// value is NaN, which Grafana uses for a value it captured without data, and a state with no values at all, which
// Grafana expands e.g. for the first evaluations after it restarts or for a series that went missing. An annotation
// that fails to expand makes Grafana log "Error in expanding template". It reads the rules.yaml provisioning file the
// upstream grafana chart renders, named by $RULES, see bin/ci-grafana-rules.sh.
package rulestemplatetest

import (
	"context"
	"math"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/prometheus/common/model"
	"github.com/prometheus/prometheus/model/timestamp"
	"github.com/prometheus/prometheus/promql"
	"github.com/prometheus/prometheus/template"
	"gopkg.in/yaml.v3"
)

type provisioning struct {
	Groups []struct {
		Rules []struct {
			Title       string            `yaml:"title"`
			Annotations map[string]string `yaml:"annotations"`
		} `yaml:"rules"`
	} `yaml:"groups"`
}

// The template data Grafana's NewData builds, its Labels, Values and Value types
type labels map[string]string

type value struct {
	Labels labels
	Value  float64
}

func (v value) String() string { return strconv.FormatFloat(v.Value, 'f', -1, 64) }

type data struct {
	Labels labels
	Values map[string]value
	Value  any
}

// expand is Grafana's Expand, without its own functions, graphLink, tableLink and the label filters, which the rules
// don't use, so a template that uses one fails here and is noticed.
func expand(name, tmpl string, d data) (string, error) {
	if !strings.Contains(tmpl, "{{") {
		return tmpl, nil
	}
	tmpl = "{{- $labels := .Labels -}}{{- $values := .Values -}}{{- $value := .Value -}}" + tmpl
	query := func(context.Context, string, time.Time) (promql.Vector, error) { return nil, nil }
	external, _ := url.Parse("http://localhost:3000")
	expander := template.NewTemplateExpander(context.Background(), tmpl, "__alert_"+name, d,
		model.Time(timestamp.FromTime(time.Now())), query, external, []string{"missingkey=invalid"})
	result, err := expander.Expand()
	return strings.ReplaceAll(result, "<no value>", "[no value]"), err
}

func TestAnnotationsExpand(t *testing.T) {
	path := os.Getenv("RULES")
	if path == "" {
		t.Skip("RULES isn't set, run bin/ci-grafana-rules.sh")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var file provisioning
	if err := yaml.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	l := labels{"cluster": "test", "namespace": "apps", "pod": "web-1", "container": "app", "node": "n1",
		"deployment": "web", "statefulset": "db", "daemonset": "agent", "job_name": "batch",
		"persistentvolumeclaim": "data", "persistentvolume": "pv-1", "phase": "Failed", "reason": "OOMKilled",
		"owner_kind": "ReplicaSet", "customresource_kind": "Kustomization", "name": "apps", "kind": "PushSecret"}
	cases := map[string]data{
		"a value":   {Labels: l, Values: map[string]value{"A": {Labels: l, Value: 0.8}, "B": {Labels: l, Value: 0.8}, "C": {Labels: l, Value: 1}}, Value: 0.8},
		"NaN":       {Labels: l, Values: map[string]value{"A": {Labels: l, Value: math.NaN()}}, Value: math.NaN()},
		"no values": {Labels: l, Values: map[string]value{}, Value: ""},
	}
	count := 0
	for _, group := range file.Groups {
		for _, rule := range group.Rules {
			for annotation, text := range rule.Annotations {
				for name, d := range cases {
					count++
					got, err := expand(rule.Title, text, d)
					if err != nil {
						t.Errorf("%s's %s with %s: %v", rule.Title, annotation, name, err)
						continue
					}
					if strings.Contains(got, "[no value]") || strings.Contains(got, "{{") {
						t.Errorf("%s's %s with %s isn't fully expanded: %q", rule.Title, annotation, name, got)
					}
					if name == "a value" && strings.Contains(text, "humanizePercentage") && !strings.Contains(got, "80%") {
						t.Errorf("%s's %s with A 0.8 doesn't say 80%%: %q", rule.Title, annotation, got)
					}
					if name == "no values" && strings.Contains(text, "$values.A") && !strings.Contains(got, "an unknown") {
						t.Errorf("%s's %s without A doesn't say the value is unknown: %q", rule.Title, annotation, got)
					}
				}
			}
		}
	}
	if count == 0 {
		t.Fatal("no annotations in " + path)
	}
	t.Logf("%d annotation expansions checked", count)
}

// Renders each contact point's custom payload with Grafana's own alerting library, the code Grafana's webhook notifier
// runs, and checks it is the repository_dispatch request GitHub expects. It reads the contact point provisioning file
// the grafana chart renders, named by $CONTACT_POINTS, see bin/ci-grafana-alerting.sh: with a static token, the
// upstream chart's ConfigMap's contactpoints.yaml, whose token is the GITHUB_ALERTS_TOKEN environment variable, or,
// with $CONTACT_POINTS_ENGINE=eso, the GitHub App's ExternalSecret's github-contactpoints.yaml template, which it first
// renders as External Secrets Operator's v2 template engine does, a Go text/template, with a token from the generator.
// Then it expands environment variables in it the way Grafana's provisioning does, so the test sees what Grafana's
// notifier sees. Writes the first contact point's rendered requests to $PAYLOAD_OUT/<case>.json when
// set. They should match pc-dae-gitops/mac-k8s's .github/actions/alert-issues/testdata/grafana-*.json fixtures, which
// alert_issues.py's tests parse.
package payloadtest

import (
	"context"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"text/template"
	"time"

	"github.com/go-kit/log"
	"github.com/grafana/alerting/images"
	"github.com/grafana/alerting/receivers"
	webhook "github.com/grafana/alerting/receivers/webhook/v1"
	"github.com/grafana/alerting/templates"
	"github.com/prometheus/alertmanager/notify"
	"github.com/prometheus/alertmanager/types"
	"github.com/prometheus/common/model"
	"gopkg.in/yaml.v3"
)

type provisioning struct {
	ContactPoints []struct {
		Name      string `yaml:"name"`
		Receivers []struct {
			UID      string `yaml:"uid"`
			Type     string `yaml:"type"`
			Settings struct {
				URL         string            `yaml:"url"`
				Method      string            `yaml:"httpMethod"`
				Headers     map[string]string `yaml:"headers"`
				Scheme      string            `yaml:"authorization_scheme"`
				Credentials string            `yaml:"authorization_credentials"`
				MaxAlerts   int               `yaml:"maxAlerts"`
				Payload     struct {
					Template string `yaml:"template"`
				} `yaml:"payload"`
			} `yaml:"settings"`
		} `yaml:"receivers"`
	} `yaml:"contactPoints"`
}

// interpolate expands environment variables like Grafana's provisioning, pkg/services/provisioning/values: $$ is a
// literal $, $VAR and ${VAR} are environment variables, and unset ones become empty.
func interpolate(s string) string {
	parts := strings.Split(s, "$$")
	for i, p := range parts {
		parts[i] = os.ExpandEnv(p)
	}
	return strings.Join(parts, "$")
}

const testToken = "test-token-not-a-secret"

type dispatch struct {
	EventType     string `json:"event_type"`
	ClientPayload struct {
		Source   string `json:"source"`
		Group    string `json:"group"`
		Receiver string `json:"receiver"`
		Status   string `json:"status"`
		Alerts   []struct {
			Status       string            `json:"status"`
			Fingerprint  string            `json:"fingerprint"`
			Labels       map[string]string `json:"labels"`
			Annotations  map[string]string `json:"annotations"`
			StartsAt     time.Time         `json:"startsAt"`
			GeneratorURL string            `json:"generatorURL"`
		} `json:"alerts"`
	} `json:"client_payload"`
}

func TestContactPointPayload(t *testing.T) {
	file := os.Getenv("CONTACT_POINTS")
	if file == "" {
		t.Skip("CONTACT_POINTS isn't set, bin/ci-grafana.sh renders the chart and sets it")
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	switch engine := os.Getenv("CONTACT_POINTS_ENGINE"); engine {
	case "":
		t.Setenv("GITHUB_ALERTS_TOKEN", testToken)
	case "eso":
		raw = renderExternalSecretTemplate(t, string(raw), map[string]string{"token": testToken})
	default:
		t.Fatalf("CONTACT_POINTS_ENGINE %q, want eso or nothing", engine)
	}
	var p provisioning
	if err := yaml.Unmarshal(raw, &p); err != nil {
		t.Fatalf("%v\n%s", err, raw)
	}
	if len(p.ContactPoints) == 0 {
		t.Fatalf("no contact points in %s", file)
	}
	for i, cp := range p.ContactPoints {
		t.Run(cp.Name, func(t *testing.T) {
			if len(cp.Receivers) != 1 {
				t.Fatalf("want one receiver, got %d", len(cp.Receivers))
			}
			r := cp.Receivers[0]
			if r.Type != "webhook" || r.Settings.Payload.Template == "" {
				t.Fatalf("the receiver isn't a webhook with a custom payload: %+v", r)
			}
			if r.UID != cp.Name || !strings.HasPrefix(cp.Name, "github-") {
				t.Errorf("name %q and uid %q should be the same, github-<name>", cp.Name, r.UID)
			}
			if !strings.HasSuffix(r.Settings.URL, "/dispatches") || r.Settings.Method != "POST" {
				t.Errorf("%s %s isn't a repository_dispatch request", r.Settings.Method, r.Settings.URL)
			}
			if r.Settings.Scheme != "Bearer" || interpolate(r.Settings.Credentials) != testToken {
				t.Errorf("the credentials should be the token, from GITHUB_ALERTS_TOKEN or the ExternalSecret, got %s %q",
					r.Settings.Scheme, r.Settings.Credentials)
			}
			if r.Settings.MaxAlerts < 1 {
				t.Errorf("maxAlerts %d", r.Settings.MaxAlerts)
			}
			out := ""
			if i == 0 {
				out = os.Getenv("PAYLOAD_OUT")
			}
			renderCases(t, cp.Name, interpolate(r.Settings.URL), r.Settings.Method, r.Settings.Headers,
				interpolate(r.Settings.Payload.Template), out)
		})
	}
}

// renderExternalSecretTemplate renders an ExternalSecret's template.data value the way External Secrets Operator's v2
// engine does, pkg/template/v2: a Go text/template, failing on a missing key, with the secret data's keys as strings.
// ESO adds sprig's and its own functions, which the chart's templates don't use.
func renderExternalSecretTemplate(t *testing.T, text string, data map[string]string) []byte {
	t.Helper()
	tmpl, err := template.New("github-contactpoints.yaml").Option("missingkey=error").Parse(text)
	if err != nil {
		t.Fatalf("the ExternalSecret's template doesn't parse: %v", err)
	}
	var out strings.Builder
	if err := tmpl.Execute(&out, data); err != nil {
		t.Fatalf("the ExternalSecret's template doesn't render: %v", err)
	}
	return []byte(out.String())
}

func renderCases(t *testing.T, receiver, target, method string, headers map[string]string, template, out string) {
	start := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	cases := []struct {
		name        string
		groupLabels model.LabelSet
		alerts      []*types.Alert
		wantStatus  []string
	}{
		{
			name:        "firing",
			groupLabels: model.LabelSet{"alertname": "KubePodCrashLooping", "cluster": "voters", "namespace": "voters"},
			alerts: []*types.Alert{{Alert: model.Alert{
				Labels: model.LabelSet{"alertname": "KubePodCrashLooping", "cluster": "voters", "namespace": "voters",
					"pod": "voters-api-0"},
				Annotations:  model.LabelSet{"summary": "Pod is crash looping", "description": "Restarted 5 times\nsee @someone"},
				StartsAt:     start,
				GeneratorURL: "https://grafana.example.com/alerting/grafana/abc/view",
			}}},
			wantStatus: []string{"firing"},
		},
		{
			name:        "resolved-grouped",
			groupLabels: model.LabelSet{"alertname": "NodeNotReady", "cluster": "voters"},
			alerts: []*types.Alert{
				{Alert: model.Alert{Labels: model.LabelSet{"alertname": "NodeNotReady", "cluster": "voters", "node": "a"},
					StartsAt: start, EndsAt: start.Add(time.Minute)}},
				{Alert: model.Alert{Labels: model.LabelSet{"alertname": "NodeNotReady", "cluster": "voters", "node": "b"},
					StartsAt: start, EndsAt: start.Add(time.Minute)}},
			},
			wantStatus: []string{"resolved", "resolved"},
		},
		{
			name:        "no-cluster-label",
			groupLabels: model.LabelSet{"alertname": "DatasourceNoData"},
			alerts: []*types.Alert{{Alert: model.Alert{Labels: model.LabelSet{"alertname": "DatasourceNoData"},
				StartsAt: start}}},
			wantStatus: []string{"firing"},
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			tmpl := templates.ForTests(t)
			tmpl.ExternalURL, _ = url.Parse("https://grafana.example.com")
			sender := receivers.MockNotificationService()
			n := webhook.New(webhook.Config{
				URL:          target,
				HTTPMethod:   method,
				ExtraHeaders: headers,
				Payload:      webhook.CustomPayload{Template: template},
			}, receivers.Metadata{}, tmpl, sender, &images.UnavailableProvider{}, log.NewNopLogger(), 1)

			// The clock is after the resolved alerts' EndsAt and before the firing ones'
			for _, a := range c.alerts {
				if a.EndsAt.IsZero() {
					a.EndsAt = time.Now().Add(time.Hour)
				}
			}
			ctx := notify.WithGroupKey(context.Background(), "{}/{}:"+c.groupLabels.String())
			ctx = notify.WithGroupLabels(ctx, c.groupLabels)
			ctx = notify.WithReceiverName(ctx, receiver)
			if ok, err := n.Notify(ctx, c.alerts...); err != nil || !ok {
				t.Fatalf("Notify: %v %v", ok, err)
			}
			body := sender.Webhook.Body
			var d dispatch
			if err := json.Unmarshal([]byte(body), &d); err != nil {
				t.Fatalf("the payload isn't JSON: %v\n%s", err, body)
			}
			var top map[string]json.RawMessage
			_ = json.Unmarshal([]byte(body), &top)
			if len(top) != 2 {
				t.Errorf("want only event_type and client_payload, got %d keys", len(top))
			}
			var cp map[string]json.RawMessage
			_ = json.Unmarshal(top["client_payload"], &cp)
			if len(cp) > 10 {
				t.Errorf("GitHub allows 10 top level client_payload properties, got %d", len(cp))
			}
			if d.EventType != "grafana-alert" || d.ClientPayload.Source != "grafana" {
				t.Errorf("event_type %q, source %q", d.EventType, d.ClientPayload.Source)
			}
			// The repository is the one the contact point's url dispatches to, the payload doesn't choose it
			if _, ok := cp["repo"]; ok {
				t.Errorf("client_payload has a repo, the configuration repository the url names handles the alert")
			}
			if d.ClientPayload.Group == "" || d.ClientPayload.Receiver != receiver {
				t.Errorf("group %q, receiver %q", d.ClientPayload.Group, d.ClientPayload.Receiver)
			}
			if len(d.ClientPayload.Alerts) != len(c.wantStatus) {
				t.Fatalf("%d alerts, want %d:\n%s", len(d.ClientPayload.Alerts), len(c.wantStatus), body)
			}
			for i, a := range d.ClientPayload.Alerts {
				if a.Status != c.wantStatus[i] || len(a.Fingerprint) != 16 || a.Labels["alertname"] == "" ||
					!a.StartsAt.Equal(start) {
					t.Errorf("alert %d: %+v", i, a)
				}
			}
			if out != "" {
				if err := os.WriteFile(filepath.Join(out, c.name+".json"), []byte(body), 0o644); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

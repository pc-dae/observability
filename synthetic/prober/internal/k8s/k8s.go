// Package k8s is a tiny in-cluster Kubernetes client built on the service-account
// token and the standard library only (no client-go), to keep the prober image
// dependency-free. It implements just the two operations the manager needs:
// server-side applying the shard-assignment ConfigMap and scaling the worker
// StatefulSet.
package k8s

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

const (
	tokenFile     = "/var/run/secrets/kubernetes.io/serviceaccount/token"
	caFile        = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
	namespaceFile = "/var/run/secrets/kubernetes.io/serviceaccount/namespace"
	fieldManager  = "synthetic-prober-manager"
)

type Client struct {
	Host      string
	Namespace string
	token     string
	http      *http.Client
}

// InCluster builds a client from the mounted service-account credentials.
func InCluster() (*Client, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, fmt.Errorf("not running in a cluster: KUBERNETES_SERVICE_HOST/PORT unset")
	}
	token, err := os.ReadFile(tokenFile)
	if err != nil {
		return nil, fmt.Errorf("read service account token: %w", err)
	}
	caPEM, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("read service account CA: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("parse service account CA bundle")
	}
	namespace, err := os.ReadFile(namespaceFile)
	if err != nil {
		return nil, fmt.Errorf("read service account namespace: %w", err)
	}
	return &Client{
		Host:      fmt.Sprintf("https://%s:%s", host, port),
		Namespace: strings.TrimSpace(string(namespace)),
		token:     strings.TrimSpace(string(token)),
		http: &http.Client{
			Timeout:   30 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}},
		},
	}, nil
}

// ApplyConfigMap server-side applies the given data to the named ConfigMap. Because
// the manager is the sole field manager of the data field (force=true), keys it no
// longer sets - e.g. shard-N after a scale-down - are removed, keeping the mounted
// assignments in exact sync with the current plan.
func (c *Client) ApplyConfigMap(ctx context.Context, name string, data map[string]string) error {
	body, err := json.Marshal(map[string]any{
		"apiVersion": "v1",
		"kind":       "ConfigMap",
		"metadata":   map[string]any{"name": name, "namespace": c.Namespace},
		"data":       data,
	})
	if err != nil {
		return err
	}
	url := fmt.Sprintf("%s/api/v1/namespaces/%s/configmaps/%s?fieldManager=%s&force=true",
		c.Host, c.Namespace, name, fieldManager)
	return c.do(ctx, http.MethodPatch, url, "application/apply-patch+yaml", body)
}

// ScaleStatefulSet sets the replica count of the named StatefulSet via its scale
// subresource.
func (c *Client) ScaleStatefulSet(ctx context.Context, name string, replicas int) error {
	body, err := json.Marshal(map[string]any{"spec": map[string]any{"replicas": replicas}})
	if err != nil {
		return err
	}
	url := fmt.Sprintf("%s/apis/apps/v1/namespaces/%s/statefulsets/%s/scale", c.Host, c.Namespace, name)
	return c.do(ctx, http.MethodPatch, url, "application/merge-patch+json", body)
}

func (c *Client) do(ctx context.Context, method, url, contentType string, body []byte) error {
	req, err := http.NewRequestWithContext(ctx, method, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Content-Type", contentType)
	req.Header.Set("Accept", "application/json")
	response, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < http.StatusOK || response.StatusCode >= http.StatusMultipleChoices {
		snippet, _ := io.ReadAll(io.LimitReader(response.Body, 512))
		return fmt.Errorf("%s %s: status %d: %s", method, url, response.StatusCode, strings.TrimSpace(string(snippet)))
	}
	io.Copy(io.Discard, response.Body)
	return nil
}

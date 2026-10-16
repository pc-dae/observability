> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

# Splunk Enterprise

The `splunk-enterprise` Helm chart deploys a standalone Splunk Enterprise instance on a Kind or AWS EKS cluster. It is laid out like the otel charts, so Flux can deploy it with a `HelmRelease` that uses the `observability` `GitRepository` as its source.

The instance gives the otel gateway a local Splunk HTTP Event Collector (HEC) endpoint to send to. It is sized for development and test clusters. For production-scale indexer or search head clustering, use the [Splunk Operator for Kubernetes](https://github.com/splunk/splunk-operator) instead.

## Contents

| File | Purpose |
| --- | --- |
| `splunk-enterprise/templates/statefulset.yaml` | Single replica StatefulSet running `splunk/splunk` with the `splunk_standalone` role, with persistent volumes for `/opt/splunk/etc` and `/opt/splunk/var` |
| `splunk-enterprise/templates/config-map.yaml` | splunk-ansible `default.yml`, creates the indexes listed in `values.yaml` and applies `extraDefaults` |
| `splunk-enterprise/templates/services.yaml` | `splunk` service (web 8000, HEC 8088, management 8089) and the headless service for the StatefulSet |
| `splunk-enterprise/templates/ingress.yaml` | Optional web and HEC ingresses, using nginx on Kind or the AWS Load Balancer Controller (`alb`) on EKS |
| `splunk-enterprise/templates/secret.yaml` | Optional admin password and HEC token secret, for testing without Vault |

## Prerequisites

- **Licence:** set `acceptLicense: true` to accept the [Splunk General Terms](https://www.splunk.com/en_us/legal/splunk-general-terms.html). The chart will not render without it. With no licence file, Splunk runs a 60 day Enterprise trial and then falls back to the Free licence. To use a licence file, set `license.secretName` to a Secret containing `enterprise.lic`.
- **Secret:** a Secret named `splunk-secrets` with the keys `password` (at least 8 characters) and `hecToken` (a GUID, e.g. from `uuidgen`).
- **Kind:** the `hostpath` storage class, which pc-dae-gitops creates from `resources/kind-storageclass.yaml`. On pc-dae-gitops Kind clusters its volumes are on a Docker Desktop host mount, the `fakeowner` filesystem, which Splunk doesn't recognise. Splunk then fails to start with `homePath='...' of index=_audit on unusable filesystem`. Set `optimisticFileLocking: true` to fix this; the mac-k8s splunk app sets it. It adds `OPTIMISTIC_ABOUT_FILE_LOCKING=1` to `splunk-launch.conf`.
- **EKS:** the EBS CSI driver and a `gp3` storage class. If you enable the ingress, you also need the AWS Load Balancer Controller and an ACM certificate that matches the ingress host names.

### Apple Silicon

The `splunk/splunk` image is published for `linux/amd64` only. An arm64 Kind node cannot pull it, and it ignores the image if you load it with `kind load` (`no match for platform in manifest`).

The workaround is to relabel the image as arm64 without changing its contents. The amd64 binaries still run under Docker Desktop's Rosetta emulation.

On pc-dae-gitops Kind clusters, add `splunk` to `KIND_EXTRAS`, after `registry`. `kind-cluster.sh` then relabels the image and pushes it to the local registry as `localhost:5001/splunk:10.2.2`. The extra runs when the cluster is created and also when it already exists, but it only pushes the image if the registry doesn't have that tag yet. The registry is kept when clusters are deleted, so this is done once for each tag. Set `KIND_SPLUNK_TAG` if you change `image.tag`. Then set `splunkImageRepository: localhost:5001/splunk` in the splunk app config.

Without pc-dae-gitops, relabel the image and load it into the cluster:

```bash
printf 'FROM --platform=linux/amd64 splunk/splunk:10.2.2\n' | \
  docker buildx build --platform linux/arm64 --provenance=false --load -t local/splunk:10.2.2 -
kind load docker-image local/splunk:10.2.2 --name <cluster name>
```

Then add these values to the HelmRelease:

```yaml
    image:
      repository: local/splunk
      pullPolicy: Never
```

Repeat the relabel and load steps when you change `image.tag` or recreate the cluster. The build warns `FromPlatformFlagConstDisallowed`; that warning is expected.

Startup takes about 2 to 3 minutes under emulation. The startup probe allows 15 minutes.

## Deploying with pc-dae-gitops

`mac-k8s` has the Flux app in `local-cluster/apps/splunk`. Add it to `resource-descriptions/apps.yaml` in the cluster's repository, and copy the observability repository token template to `resources/secrets/apps/splunk/observability-git-token.json`. `deploy-apps.sh` creates the Vault secrets and the Flux Kustomizations:

```yaml
  - name: splunk
    namespace: splunk
    config:
      observabilityGitHubServer: ${GITHUB_SERVER}
      observabilityGitHubOrg: pc-dae
      observabilityGitHubRepo: observability
      observabilityBranch: develop
      splunkImageRepository: local/splunk # Apple Silicon only, see above
      splunkImagePullPolicy: Never # Apple Silicon only
    secrets:
      splunk-secrets:
        password: ${SPLUNK_ADMIN_PASSWORD}
        hecToken: ${SPLUNK_HEC_TOKEN}
```

The app's `config` also takes `splunkClusterType` (`kind`, the default, or `eks`) and `splunkIngressClassName` (default `nginx`). The cluster-config `clusterType` (`k8s` or `crc`) isn't passed to this chart, because it expects `kind` or `eks`. Any other value falls back to the cluster's default storage class.

The ingresses are at `splunk.<dnsSuffix>` and `splunk-hec.<dnsSuffix>`, with certificates from the `local-ca-issuer` cluster issuer.

On EKS, set `clusterType: eks`, leave out the cert-manager annotation, and add any ALB annotations you need, e.g. `alb.ingress.kubernetes.io/scheme: internet-facing`. The ALB is internal by default.

## Sending otel data to Splunk

Inside the cluster, HEC is available over plain HTTP at:

```
http://splunk.splunk.svc:8088/services/collector/event
```

Set the `splunk_hec` exporter's `endpoint` and `index` in the otel-gateway chart to match. The index must be one of those in `indexes` in `values.yaml`, or added there. The HEC token has no index restriction. The `splunk-hec-token` secret used by the otel charts must contain the same token as `splunk-secrets`.

Set `hec.ssl: true` to serve HEC over HTTPS with Splunk's self-signed certificate. The exporter then needs `insecure_skip_verify: true`, or a trusted certificate.

## Corporate environments

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to pull the image from a mirror registry with an image pull secret, see [obs-lib](../lib/obs-lib/README.md). An image in a `localhost` registry, such as the relabelled arm64 image, isn't mirrored. Splunk doesn't connect outside the cluster, so it doesn't need the proxy or additional root CAs. The chart depends on the `obs-lib` library chart, so run `helm dependency build splunk/splunk-enterprise` before rendering it locally.

## Access

With the ingress enabled, the web UI is at `https://splunk.<dnsSuffix>`. Without it, use a port forward:

```bash
kubectl -n splunk port-forward svc/splunk 8000:8000 8088:8088
```

Log in as `admin` with the password in `splunk-secrets`.

## Verification

The container settings used by the chart were tested with `splunk/splunk:10.2.2` in Docker, under amd64 emulation. The settings were: user 41812, supplementary group 999, all capabilities dropped except `NET_BIND_SERVICE`, and the rendered `default.yml`. The test confirmed that:

- splunk-ansible completes and HEC reports healthy
- the `otel_logs` event index and `otel_metrics` metric index are created
- HEC accepts events and metrics, and they can be searched
- the web UI is served on port 8000
- data persists across a container restart

The chart was also installed with `helm install` on a Kind v0.33.0 arm64 cluster on Apple Silicon, using the relabelled image above. The pod became ready, and an event sent to HEC through the `splunk` service could be searched. The ingress, the Flux HelmRelease and EKS have not yet been tested.

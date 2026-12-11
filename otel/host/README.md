> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Host collectors

OpenTelemetry Collector for virtual machines outside Kubernetes, RHEL and Windows. It collects host metrics, the journal or the Windows event logs, the collector's own metrics and OTLP from applications on the host. It sends them to the otel forwarder (`mode: forward`), to the targets (`mode: direct`) or both.

| Folder | What it is |
| --- | --- |
| `config` | The `host-config` chart, the collector's configuration, `collector.yaml`, rendered with `helm template` when a package is built, not deployed to a cluster |
| `collector` | The config packages: the RPM and MSI that install the configuration for the upstream otelcol-contrib packages, their build scripts and the environments' settings |
| `infra/aws` | Test VMs on AWS, a RHEL 9 and a Windows Server 2022 instance, which install the packages, applied by tofu-controller, see [Deploying to AWS](#deploying-to-aws) |

## Two packages per platform

Each host has the upstream otelcol-contrib package, from the [opentelemetry-collector-releases](https://github.com/open-telemetry/opentelemetry-collector-releases/releases) GitHub release, and the `otelcol-host-config` package built here. Each is upgraded on its own: a new collector release doesn't need a new config package unless the configuration must change, and a configuration change doesn't need a new collector. The config package requires the collector version it was validated with, `collectorVersion` in `config/values.yaml`, or a later one.

The config package doesn't change the upstream package's files, an upgrade of either leaves the other's alone.

| | RHEL | Windows |
| --- | --- | --- |
| Upstream package | `otelcol-contrib_<version>_linux_amd64.rpm`, `/usr/bin/otelcol-contrib`, the `otelcol-contrib` service runs as the `otelcol-contrib` user | `otelcol-contrib_<version>_windows_x64.msi`, the `otelcol-contrib` service runs as LocalSystem |
| Config package | `otelcol-host-config-<version>-1.noarch.rpm`, requires `otelcol-contrib >= <collectorVersion>` | `otelcol-host-config-<version>-x64.msi`, a major upgrade replaces the previous version |
| Configuration | `/etc/otelcol-host/config.yaml` | `C:\ProgramData\otelcol-host\config.yaml` |
| How the service uses it | A systemd drop-in, `/etc/systemd/system/otelcol-contrib.service.d/10-otelcol-host.conf`, replaces the unit's `ExecStart` | The upstream MSI's `COLLECTOR_SVC_ARGS` property, the service's arguments, `--config=C:\ProgramData\otelcol-host\config.yaml`, given on every install and upgrade of the upstream MSI |
| Run time settings | `/etc/otelcol-host/runtime.env`, the drop-in's `EnvironmentFile` | The service's `Environment` registry value |
| Forwarder's CA certificate | `/etc/otelcol-host/ca.crt` | `C:\ProgramData\otelcol-host\ca.crt` |
| Persistent sending queues | `/var/lib/otelcol-host`, created by the config package | `C:\ProgramData\otelcol-host\storage` |

The upstream RPM's unit reads its command line from `OTELCOL_OPTIONS` in an `EnvironmentFile`, which a drop-in's `Environment=` can't override, so the drop-in replaces `ExecStart`. The drop-in also adds the `systemd-journal` group, for the journald receiver. The upstream RPM neither enables nor starts the service. The config RPM's `%post` enables and restarts it, and removing the config RPM puts the service back on the upstream configuration.

The upstream MSI deletes and recreates the service on every upgrade. `COLLECTOR_SVC_ARGS` must be given each time, without it the service uses the upstream `config.yaml`. The service's `Environment` value is also lost, so the deployment sets it again after every install. The MSI starts the service and fails if it doesn't start, so the configuration and the CA certificate are installed first.

## Run time settings

Settings only known on the host are environment variables, read when the collector starts:

| Variable | Used for |
| --- | --- |
| `OTEL_MCE_DNS_SUFFIX` | The forwarder's domain, its endpoints are `https://<otelNamespace>-forwarder-<name>.<OTEL_MCE_DNS_SUFFIX>`. Used when `mceDnsSuffix` is empty when the package is built, the default |
| `OTEL_SYNTHETIC_ENDPOINT` | With `canary`, the URL the synthetic prober probes the host at, `http://<host's address>:4330/v1/metrics` |
| `NEW_RELIC_LICENSE_KEY`, `SPLUNK_HEC_TOKEN` | The New Relic and Splunk targets in `mode: direct` |

## Configuration

`config/values.yaml` has the defaults, `collector/rhel/values.yaml` and `collector/windows/values.yaml` the platforms' paths, and `collector/environments/<name>.yaml` an environment's settings, e.g. its targets.

- **Targets:** New Relic, Splunk, VictoriaMetrics, Mimir and Loki. In `mode: forward` the host sends New Relic metrics to the forwarder's `metrics` endpoint, Splunk logs to `logs`, Prometheus format metrics, for VictoriaMetrics and Mimir, to `victoriametrics`, and Loki logs to `loki`. The forwarder's own targets decide where they go. In `mode: direct` the host writes to the targets itself, using their `endpoint`, `auth` and `tls` settings.
- **Prometheus format metrics:** the `metrics/prom` pipeline sends the host metrics, the collector's own and the applications' OTLP metrics. Their `cluster` label is `hostGroup` and `k8s_node_name` is the host's name, as for the node collectors, so the node dashboards show the hosts.
- **Queues:** each exporter's persistent sending queue is sized in bytes, from the data rate it is expected to send and how long it should hold data while its target is unreachable, as for the node collector: `MiBPerMinute` × `maxElapsedMinutes` × (1 + `rateHeadroomPct`/100). `logs.MiBPerMinute` and `metrics.MiBPerMinute` are the defaults, `logs.loki`, `metrics.victoriametrics` and `metrics.mimir` override them. `maxElapsedMinutes` is also each exporter's `retry_on_failure.max_elapsed_time`.
- **Synthetic probing:** with `canary`, the collector has the `otlp/synthetic` receiver on port 4330. It labels its `otelcol_process_uptime` metric `synthetic_canary="true"`, `synthetic_endpoint` (`OTEL_SYNTHETIC_ENDPOINT`) and `synthetic_target`, the host's name, and the probe metric `synthetic_target`. The [synthetic prober](../../synthetic/prober/README.md) discovers each host in Mimir or VictoriaMetrics as its `synthetic_endpoint` URL, as the hosts in a group share their `cluster` label, and posts its probes there. The Synthetic Probes dashboard has an indicator per cluster and host. `canary` needs the VictoriaMetrics or Mimir target.

## Building the packages

```bash
otel/host/collector/build-packages.sh -e aws-eks-voters
```

builds both packages, or use `rhel/build-rpm.sh` or `windows/build-msi.sh`. They need helm, openssl and docker or podman:

1. Render the configuration from `config` with the platform's and the environment's values, `-e <name>` for `environments/<name>.yaml`, none for the defaults.
2. Validate it with `otelcol-contrib validate`, in the `otel/opentelemetry-collector-contrib` image of the configuration's `collectorVersion`. The Windows Event Log receiver can only be built on Windows, so a Windows configuration's are replaced with journald receivers to validate the rest. `--skip-validate` skips it.
3. Build the package in a container: the RPM with rpmbuild in RHEL 9's UBI image, the MSI with wixl, msitools' WiX compiler, in Fedora's.

The packages are written to `data/host-packages/<environment>/rhel` and `.../windows`, with a `SHA256SUMS` file. `data` isn't committed. The version is the `collector/VERSION` file's, or `-v <version>`. It must be `<major>.<minor>.<patch>`, the MSI needs each part at most 255.255.65535. Build a new version for every change, the deployment only installs a version it doesn't have.

The rendered configuration starts with a comment naming the package version, the platform, the environment and the `collectorVersion`.

## Deploying to AWS

`infra/aws` creates two test VMs in the AWS account of an EKS cluster set up by pc-dae-gitops' `setup.sh --target eks`, e.g. aws-eks-voters. They send to the otel forwarder on that cluster, which writes to its Mimir and Loki.

```mermaid
flowchart LR
  gh[GitHub release<br/>otelcol-contrib RPM, MSI] --> rhel & win
  s3[(S3 bucket<br/>config packages, CA)] --> rhel & win
  ssm[SSM State Manager<br/>associations] -- deploy-rhel.sh<br/>deploy-windows.ps1 --> rhel & win
  rhel[RHEL 9 VM] & win[Windows 2022 VM] -- OTLP/HTTPS --> ing[ingress<br/>otel-forwarder-*.dnsSuffix]
  ing --> fwd[otel forwarder] --> mimir[(Mimir)] & loki[(Loki)]
  prober[synthetic prober] -- :4330 --> rhel & win
```

- **Network:** the VMs are in the EKS VPC's private subnets. The ingress domain's private hosted zone, which `setup.sh` associates with the VPC, resolves the forwarder's host names to the ingress load balancer's private addresses, and the VPC's CIDR is in the load balancer's source ranges. GitHub, S3 and SSM are reached through the VPC's NAT gateway. The VMs' security group allows port 4330 from the VPC, for the prober's pods.
- **Terraform:** `infra/aws/hosts`, applied by tofu-controller from `infra/aws/flux/hosts.yaml`'s Terraform object, `<app>-hosts`. It creates the packages bucket, `otel-hosts-<account id>-<region>-<cluster>`, the VMs' IAM role, with SSM and read access to the bucket, the security group, the VMs and the SSM documents and associations. RHEL's AMIs don't have the SSM agent, the RHEL VM's user data installs it. A newer AMI doesn't replace a VM.
- **Deployment:** an SSM Command document per platform downloads the config package and the CA certificate from the bucket, then runs `deploy-rhel.sh` or `deploy-windows.ps1`. They install otelcol-contrib from its GitHub release, after checking its SHA256, write the run time settings and the CA certificate, install the config package, open port 4330 and check the collector's health check, `http://127.0.0.1:13133/`. A lower version than the installed one is installed as a rollback. A run changes nothing when the VM has the versions and settings already.
- **When it runs:** a State Manager association per platform runs the document when a VM first registers with SSM, when the association's parameters, the versions, or its document change, and every 30 minutes, `deploy_schedule`. A failed run, e.g. because the packages aren't uploaded yet, is retried at the next. Its output is written to `s3://<bucket>/ssm-output/`.

### First deployment

1. Deploy the forwarder and the VMs' Terraform to the EKS cluster, see [aws-eks-voters and mac-k8s changes](#aws-eks-voters-and-mac-k8s-changes). The bucket is created with the VMs.
2. Build and upload the packages, and the CA certificate that issued the forwarder ingress's certificates, the cluster repository's `resources/CA.cer`, with AWS credentials for the account, e.g. the cluster repository's `.envrc`:

   ```bash
   otel/host/collector/build-packages.sh -e aws-eks-voters
   otel/host/collector/upload-packages.sh -e aws-eks-voters --ca ../../pc-dae-gitops/aws-eks-voters/resources/CA.cer
   ```

3. The associations' next run installs the packages, or run them now:

   ```bash
   aws ssm start-associations-once --association-ids $(kubectl -n flux-system get secret otel-hosts-outputs \
     -o jsonpath='{.data.association_ids}' | base64 -d | tr ',' ' ')
   ```

### Upgrading

- **Configuration:** change it, bump `collector/VERSION`, e.g. to `1.0.1`, build and upload the packages, then set `config_version` in `infra/aws/flux/hosts.yaml` to it and push. tofu-controller updates the associations, which run on the VMs. Upload the packages before pushing, or the run fails until the next one after they are uploaded.
- **Collector:** set `collector_version` in `infra/aws/flux/hosts.yaml` and push. The release must have `otelcol-contrib` RPM and MSI assets: v0.163.0 has none, only the eBPF profiler, so upgrade from 0.162.0 to 0.164.0. The 0.162.0 configuration validates with 0.164.0. To require the new version, set `collectorVersion` in `config/values.yaml` and build a new config package.
- **Rollback:** set the earlier version, the deployment installs a lower version over a higher one.

### Checking the VMs

```bash
# The deployment's last runs
aws ssm describe-association-executions --association-id <id> --max-results 3
aws ssm list-commands --filters key=DocumentName,value=otel-hosts-voters-deploy-rhel --max-results 3
# A shell on a VM, the instance IDs are in the otel-hosts-outputs secret
aws ssm start-session --target <instance id>
#   RHEL:    journalctl -u otelcol-contrib; systemctl cat otelcol-contrib; rpm -q otelcol-contrib otelcol-host-config
#   Windows: Get-Service otelcol-contrib; Get-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\otelcol-contrib
```

In Grafana, the hosts' metrics have `cluster="voters-vms"`, the environment's `hostGroup`, and the host in `k8s_node_name`. The New Relic host dashboards, e.g. New Relic / Host Summary, list the host group in their Cluster variable, and the Synthetic Probes dashboard shows an indicator per VM. From config 1.0.2 and the loki chart 0.3.1, the logs have the host group as `k8s_cluster_name` and the host as `host_name`, labels Loki indexes, on the Hosts / Logs dashboard:

```logql
{k8s_cluster_name="voters-vms", host_name=~"ip-10-0-.*|EC2AMAZ-.*", k8s_namespace_name=""}
```

Earlier logs have neither label, only `service_name="otel-collector"` and `host_name` as structured metadata: `{service_name="otel-collector"} | host_name=~"..."`.

### Logging in to the VMs

SSH to the RHEL VM as `ec2-user`, with your key, and RDP to the Windows VM as `Administrator`, with your password. They are in private subnets, so connect through SSM port forwarding, which needs no inbound rule, or directly from `access_cidrs`, e.g. a VPN's, which opens 22 and 3389 to them.

Set them in the `otel-hosts-access` Secret in flux-system, on the cluster that runs the Terraform object, the EKS cluster. It is optional, without it the VMs have neither:

```bash
kubectl -n flux-system create secret generic otel-hosts-access \
  --from-file=ssh_public_key=$HOME/.ssh/id_ed25519.pub \
  --from-literal=windows_admin_password='<at least 14 characters, three of upper, lower, digits and symbols>'
flux -n flux-system reconcile terraform otel-hosts   # or wait for the 30 minute interval
```

To change them, replace the Secret, e.g. `kubectl create secret ... --dry-run=client -o yaml | kubectl apply -f -`, and reconcile. The Terraform, `infra/aws/hosts/access.tf`, stores the password as the SecureString parameter `/otel-hosts-<cluster>/windows-admin-password`, and adds a State Manager association per VM that writes the key to `/home/ec2-user/.ssh/authorized_keys` and sets the Administrator password from the parameter, when they change and on `deploy_schedule`, without replacing the VMs. The password is also in the Terraform state, in the encrypted state bucket.

Connect, with the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html), e.g. `brew install --cask session-manager-plugin`:

```bash
outputs() { kubectl -n flux-system get secret otel-hosts-outputs -o jsonpath="{.data.$1}" | base64 -d; }
# RHEL, then ssh -p 2222 ec2-user@localhost
aws ssm start-session --target $(outputs rhel_instance_id) \
  --document-name AWS-StartPortForwardingSession --parameters portNumber=22,localPortNumber=2222
# Windows, then an RDP client, e.g. Windows App on a Mac, to localhost:13389 as Administrator
aws ssm start-session --target $(outputs windows_instance_id) \
  --document-name AWS-StartPortForwardingSession --parameters portNumber=3389,localPortNumber=13389
```

`aws ssm start-session --target <id>` without the document is a shell, as `ssm-user` on RHEL and the SSM agent's account on Windows.

### Cost

Estimated from eu-west-1 on-demand list prices, check them before creating the VMs. The RHEL VM, a t3.small with RHEL's licence, is about $0.05 an hour, the Windows VM, a t3.medium with Windows' licence, about $0.065, and their 70 GiB of gp3 volumes about $0.01. With S3 and SSM, which cost next to nothing at this scale, about $0.13 an hour, about $3 for a day. Set `rhel_enabled` or `windows_enabled` false to remove a VM, deleting the Terraform object destroys everything, the bucket included.

### aws-eks-voters and mac-k8s changes

Made on 10 December 2026, mac-k8s e60b8d5 and aws-eks-voters 7f923d6.

1. **mac-k8s, private infra source:** the `<app>-infra-source` GitRepository in flux-system had no `secretRef`, so an app's infra had to be in a public repository, and this one is private. In `local-cluster/resourcesets/apps.yaml`, when the app has a `sourceSecret`, a copy of the secret is added to flux-system and a patch to the `<app>-infra-source` Kustomization:

   ```yaml
   <<- if $sourceSecret >>
   ---
   apiVersion: v1
   kind: Secret
   metadata:
     name: << $app >>-<< $sourceSecret >>
     namespace: flux-system
     annotations:
       fluxcd.controlplane.io/copyFrom: << $ns >>/<< $sourceSecret >>
   <<- end >>
   ```

   and in `<app>-infra-source`'s spec:

   ```yaml
   <<- if $sourceSecret >>
   patches:
     - target:
         kind: GitRepository
       patch: |
         - op: add
           path: /spec/secretRef
           value:
             name: << $app >>-<< $sourceSecret >>
   <<- end >>
   ```

2. **mac-k8s, tf-runner permissions:** `terraform/aws/eks/tf-runner.tf` gives the tf-runner role `AmazonEC2FullAccess`, `AmazonRDSFullAccess`, the state bucket and Route 53. The hosts' Terraform also needs to create the IAM role, instance profile and policy, the S3 bucket and the SSM documents and associations. Its `otel-hosts` policy has `iam:CreateRole`, `DeleteRole`, `GetRole`, `TagRole`, `UntagRole`, `ListRolePolicies`, `ListAttachedRolePolicies`, `ListInstanceProfilesForRole`, `PutRolePolicy`, `GetRolePolicy`, `DeleteRolePolicy`, `AttachRolePolicy`, `DetachRolePolicy`, `CreateInstanceProfile`, `DeleteInstanceProfile`, `GetInstanceProfile`, `TagInstanceProfile`, `AddRoleToInstanceProfile`, `RemoveRoleFromInstanceProfile` and `PassRole`, on `arn:aws:iam::<account>:role/otel-hosts-*` and `instance-profile/otel-hosts-*`; `s3:*` on `arn:aws:s3:::otel-hosts-*` and its objects; `ssm:CreateDocument`, `UpdateDocument`, `DeleteDocument`, `DescribeDocument`, `GetDocument`, `ListDocumentVersions`, `UpdateDocumentDefaultVersion`, `DescribeDocumentPermission`, `AddTagsToResource`, `ListTagsForResource`, `RemoveTagsFromResource`, `CreateAssociation`, `UpdateAssociation`, `DeleteAssociation` and `DescribeAssociation`; and `eks:DescribeCluster`, which it has. For [logging in](#logging-in-to-the-vms) it also has `ssm:PutParameter`, `GetParameter`, `GetParameters` and `DeleteParameter` on `arn:aws:ssm:*:*:parameter/otel-hosts-*`, and `ssm:DescribeParameters`. tofu-controller on the kind cluster applies the EKS Terraform from mac-k8s main.
3. **aws-eks-voters, `target-cluster/apps/inputs/apps.yaml`:** the forwarder release and the infra in the `otel` app. The forwarder writes to this cluster's Mimir and Loki, and its own metrics there, as there is no New Relic target. Its endpoints are Ingresses with certificates from `local-ca-issuer`:

   ```yaml
         - name: otel
           ...
           infra:
             path: otel/host/infra/aws/flux
             # tofu-controller
             dependsOn:
               - core-eks
           releases:
             ...
             - name: otel-forwarder
               chart: ./otel/forwarder/collector
               values:
                 otelNamespace: ${nameSpace}
                 clusterType: ${clusterType}
                 clusterName: ${clusterName}${suffix:=}
                 mceDnsSuffix: ${dnsSuffix}
                 replicas: 1
                 selfMetrics:
                   toGateway: false
                 targets:
                   newrelic:
                     enabled: false
                   splunk:
                     enabled: false
                   victoriametrics:
                     enabled: false
                   mimir:
                     enabled: true
                     endpoint: http://mimir-gateway.mimir.svc/otlp
                   loki:
                     enabled: true
                     endpoint: http://loki-gateway.loki.svc/otlp
                 ingress:
                   className: ${ingressClassName}
                   annotations:
                     cert-manager.io/cluster-issuer: local-ca-issuer
                 # Small persistent queues for the test VMs
                 logs:
                   storage:
                     size: 2Gi
                   loki:
                     storage:
                       size: 2Gi
                 metrics:
                   storage:
                     size: 2Gi
                   mimir:
                     storage:
                       size: 2Gi
                   victoriametrics:
                     storage:
                       size: 2Gi
   ```

   The synthetic-prober app needs no change, the chart's 0.4.0 image discovers the VMs by their `synthetic_endpoint`.

The forwarder can be deployed before the VMs, it costs three 2 GiB volumes. With these values it renders one replica, `logs/loki` and `metrics/mimir` pipelines and Ingresses at `otel-forwarder-{logs,metrics,loki,victoriametrics}.<dnsSuffix>`, and its configuration passes `otelcol-contrib validate` 0.162.0.

## Verification

- The RHEL and Windows configurations, with the defaults and the aws-eks-voters environment, pass `otelcol-contrib validate` 0.162.0, the Windows ones with journald in place of the Event Log receivers. The aws-eks-voters RHEL configuration also passes 0.164.0.
- The RPM installs in RHEL 9's UBI image only after otelcol-contrib 0.162.0, with the files' owners and modes as in the spec. The MSI's tables have the major upgrade, `C:\ProgramData\otelcol-host\config.yaml` and the x64 template.
- `deploy-rhel.sh` ran in a systemd RHEL 9 UBI container, with the instance metadata stubbed: it installed otelcol-contrib 0.162.0 from GitHub and config 1.0.0, the collector was healthy and used the host configuration, a second run changed nothing, and it upgraded and rolled back the config, 1.0.0 to 1.0.1 and back, and the collector, 0.162.0 to 0.164.0 and back. The collector reached the EKS ingress at `otel-forwarder-loki.<dnsSuffix>` with the CA certificate, which answered 404 as the forwarder isn't deployed. The script is the same after going through the SSM document.
- `tofu validate`, and `tofu plan` against the account: 13 resources, the VMs in the private subnet `voters-private-eu-west-1c`, `RHEL-9.8.0_HVM-20261021-x86_64-0-Hourly2-GP3` and `Windows_Server-2022-English-Full-Base-2026.12.09`.

### In aws-eks-voters, 10 December 2026

tofu-controller created the bucket, role, security group, SSM documents and associations and both VMs, which registered with SSM. The associations then:

| Run | RHEL | Windows |
| --- | --- | --- |
| First deployment, otelcol-contrib 0.162.0, config 1.0.0 | Success | Success |
| Config 1.0.0 to 1.0.1 | Success | Success |
| otelcol-contrib 0.162.0 to 0.164.0 | Success | Success, the service's environment set again after the MSI upgrade |

After the upgrades, both collectors were healthy on 0.164.0 with config 1.0.1, and:

- **Metrics:** Mimir had the host metrics of both VMs, by `k8s_node_name`, 223 series for RHEL and 153 for Windows, and their canary markers with `synthetic_endpoint`.
- **Probes:** the prober discovered both VMs and probed each one, in 2 minutes 24 probes of RHEL and 20 of Windows were `ok`, with one Windows timeout.
- **Logs:** both VMs' collectors sent logs to the forwarder, which sent them to Loki without failures. In 30 minutes Loki had 468 journald records from RHEL and 3 Event Log records from Windows, which only reads new events.

Fixed on the way:

- The forwarder's container port name was longer than Kubernetes' 15 characters, it is now `forward-vm`.
- The forwarder read `proxy-config`, which EKS doesn't have; it now reads it on OpenShift only.
- The security group's description had an apostrophe, which AWS refuses.
- RHEL's minimal image has no `cmp`, the script compares sha256 sums; `rpm -q` prints "not installed" with status 1, read by an `installed_version` helper.
- journald's receiver had `/var/log/journal`, which the image doesn't have; it now uses journald's default.
- Windows PowerShell gives a binary download's `Content` as bytes, the MSI's checksum is now read from a downloaded file.
- The prober's CA bundle `subPath` named a missing key, mounting an empty directory, so every probe failed with status 0. It is now the item's path, prober chart 0.4.1.

The RHEL collector's first exports got HTTP 421 from the ingress controller, before the forwarder's Ingresses and certificates were ready. They stopped after that, and the persistent queue kept the data.

### Follow-ups

- **Log labels:** done in config 1.0.2, see Checking the VMs.
- **Mimir 504s:** the kind cluster's collectors get occasional HTTP 504 from Traefik in front of Mimir, when a distributor's Kafka write stalls. The exporter retries them and nothing is lost.

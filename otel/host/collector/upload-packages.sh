#!/usr/bin/env bash
# Uploads the otelcol-host-config packages built by build-packages.sh, and the CA certificate of the otel forwarder's
# ingress, to the host packages S3 bucket, created by otel/host/infra/aws/hosts, which the VMs' deployment reads, see
# Deploying to AWS in otel/host/README.md:
#   s3://<bucket>/<environment>/rhel/otelcol-host-config-<version>-1.noarch.rpm
#   s3://<bucket>/<environment>/windows/otelcol-host-config-<version>-x64.msi
#   s3://<bucket>/<environment>/ca.crt
# A version that is already uploaded isn't replaced, build a new version instead, unless --force is given. Needs AWS
# credentials for the account, e.g. the cluster repository's .envrc
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-eu-west-1}}"
CLUSTER="${EKS_CLUSTER_NAME:-voters}"
BUCKET=""
CA_FILE=""
FORCE=false

function usage() {
  cat <<USAGE
Usage: $(basename "$0") -e <environment> [options]
Uploads the otelcol-host-config packages and the forwarder's CA certificate to the host packages S3 bucket
  -e, --environment <name>  The environment the packages were built for, environments/<name>.yaml
  -v, --version <version>   The package version, default the VERSION file's, ${PKG_VERSION}
  -o, --output <dir>        Where build-packages.sh wrote the packages, default ${OUTPUT_DIR}
      --ca <file>           The CA certificate, PEM, that issued the forwarder ingress's certificates, uploaded as
                            ca.crt, e.g. the cluster repository's resources/CA.cer. Default, don't upload it
      --region <region>     Default AWS_REGION, ${REGION}
      --cluster <name>      The EKS cluster's name, default EKS_CLUSTER_NAME, ${CLUSTER}
      --bucket <name>       Default otel-hosts-<account id>-<region>-<cluster>, the Terraform's name for it
      --force               Replace a version that is already uploaded
  -h, --help                Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--environment) ENVIRONMENT="$2"; shift 2 ;;
    -v|--version) PKG_VERSION="$2"; shift 2 ;;
    -o|--output) OUTPUT_DIR="$2"; shift 2 ;;
    --ca) CA_FILE="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --cluster) CLUSTER="$2"; shift 2 ;;
    --bucket) BUCKET="$2"; shift 2 ;;
    --force) FORCE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ -z "${BUCKET}" ]]; then
  account="$(aws sts get-caller-identity --query Account --output text)"
  BUCKET="otel-hosts-${account}-${REGION}-${CLUSTER}"
fi
if ! aws s3api head-bucket --bucket "${BUCKET}" --region "${REGION}" >/dev/null 2>&1; then
  echo "The bucket ${BUCKET} doesn't exist, or isn't readable, it is created by otel/host/infra/aws/hosts" >&2
  exit 1
fi

files=(
  "rhel/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm"
  "windows/otelcol-host-config-${PKG_VERSION}-x64.msi"
)
for file in "${files[@]}"; do
  local_file="${OUTPUT_DIR}/${ENVIRONMENT}/${file}"
  key="${ENVIRONMENT}/${file}"
  if [[ ! -f "${local_file}" ]]; then
    echo "${local_file} doesn't exist, run build-packages.sh -e ${ENVIRONMENT} -v ${PKG_VERSION}" >&2
    exit 1
  fi
  if [[ "${FORCE}" != "true" ]] && aws s3api head-object --bucket "${BUCKET}" --key "${key}" --region "${REGION}" >/dev/null 2>&1; then
    echo "s3://${BUCKET}/${key} exists, not replacing it, build a new version or use --force"
    continue
  fi
  aws s3 cp --region "${REGION}" --only-show-errors "${local_file}" "s3://${BUCKET}/${key}"
  echo "Uploaded s3://${BUCKET}/${key}"
done

if [[ -n "${CA_FILE}" ]]; then
  if ! openssl x509 -in "${CA_FILE}" -noout >/dev/null 2>&1; then
    echo "${CA_FILE} isn't a PEM certificate" >&2
    exit 1
  fi
  aws s3 cp --region "${REGION}" --only-show-errors "${CA_FILE}" "s3://${BUCKET}/${ENVIRONMENT}/ca.crt"
  echo "Uploaded s3://${BUCKET}/${ENVIRONMENT}/ca.crt"
fi

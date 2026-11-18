#!/usr/bin/env bash

# Utility to push chart to Registry
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "push-chart.sh [--debug] --path <path to chart>" >&2
    echo "This script will push a chart to a Registry" >&2
    echo "  --path: path of the chart in the observability repository, e.g. otel/gateway/collector" >&2
    echo "  --debug: emit debugging information" >&2
    echo "Reads REGISTRY_USER, REGISTRY_CREDS, HELM_REGISTRY, HELM_REPOSITORY and NEXUS_URL from .helm-config.sh" >&2
    echo "at the top level of the repository, NEXUS_URL is used to check if the chart version already exists" >&2
}

function args()
{
  debug_str=""
  curl_debug=""
  path=""
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";curl_debug="-v";;
               "-h") usage; exit 0;;
           "--help") usage; exit 0;;
               "-?") usage; exit 0;;
          "--path") (( arg_index+=1 ));path="${arg_list[@]:${arg_index}}"
                     break;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi;
           echo "unexpected argument: ${arg_list[${arg_index}]}" >&2
           usage; exit 1;;
    esac
    (( arg_index+=1 ))
  done

  if [[ -z "${path:-}" ]]; then
    echo "--path is required" >&2
    usage
    exit 1
  fi
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source "$SCRIPT_DIR/add-path.sh"
source "$SCRIPT_DIR/lib.sh"

CHART_VERSION=$(yq eval '.version' ${path}/Chart.yaml)
chart_name=$(yq eval '.name' ${path}/Chart.yaml)
source ${top_level}/.helm-config.sh
export HELM_EXPERIMENTAL_OCI="1"
echo "${REGISTRY_CREDS}" | helm registry login -u "${REGISTRY_USER}" --password-stdin ${HELM_REGISTRY} 2>/dev/null
rm -rf ${path}/Chart.lock
helm dependency build ${path} 2>/dev/null
helm ${debug_str:-} package ${path} --dependency-update --version "$CHART_VERSION" --destination /tmp

set +e
REPO_PATH="${HELM_REPOSITORY}/${chart_name}"
IMAGE_TAG="${CHART_VERSION}"

image_count=$(curl -k -s ${curl_debug:-} -u ${REGISTRY_USER}:${REGISTRY_CREDS} -X GET "${NEXUS_URL}/service/rest/v1/search?repository=docker-hosted&name=${REPO_PATH}&version=${IMAGE_TAG}" | jq --arg tag "${IMAGE_TAG}" '[.items[] | select(.version == $tag)] | length')

if [[ $image_count -gt 0 ]]; then
  echo "Helm chart for: ${REPO_PATH}:${IMAGE_TAG} already exists in ${HELM_REGISTRY}/${HELM_REPOSITORY}, exiting"
  exit 0
fi

set -e
helm push /tmp/${chart_name}-${CHART_VERSION}.tgz oci://${HELM_REGISTRY}/${HELM_REPOSITORY}
helm registry logout ${HELM_REGISTRY}
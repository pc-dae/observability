#!/usr/bin/env bash

# Utility to query metrics from otel pipelines
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "otel-metrics.sh [--debug] [--vm] [--list] [--pod <pod name>] [--pipeline <pipeline name>] [--prev]" >&2
    echo "                [--command <command>] [--args <args>]" >&2
    echo "This script will query metrics from a pipeline" >&2
    echo "  --vm: host not k8s cluster" >&2
    echo "  --debug: emit debugging information" >&2
    echo "  --list: list the files available" >&2
    echo "  --command: command, defaults to cat" >&2
    echo "  --pod: pod name, defaults to 'gateway-collector-0'" >&2
    echo "  --pipeline: pipeline name, defaults to 'nr'" >&2
    echo "  --prev: use the previous timestamped debug file for the pipeline" >&2
}

function args()
{
  debug_str=""
  pod="gateway-collector-0"
  pipeline="nr"
  namespace="otel"
  curl_debug="-s"
  op="cat"
  cmd_args=""
  use_prev=""
  list=""
  K8S="yes"
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--vm") K8S="";;
          "--debug") set -x; curl_debug="-v";debug_str="--debug";;
          "--list") list="yes";;
          "--pipeline") (( arg_index+=1 ));pipeline=${arg_list[${arg_index}]};;
          "--pod") (( arg_index+=1 ));pod=${arg_list[${arg_index}]};;
          "--command") (( arg_index+=1 ));op=${arg_list[${arg_index}]};;
          "--args") (( arg_index+=1 ));cmd_args=${arg_list[${arg_index}]};;
          "--prev") use_prev="1";;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done
  if [ -z "${pipeline:-}" ]; then
    echo "--pipeline is required" >&2
    usage
    exit 1
  fi
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

top_level="$(git rev-parse --show-toplevel)"

if [ -n "${list:-}" ]; then
  op="ls"
  cmd_args="-l"
  file="/var/lib/otelcol/debug"
  if [ -n "${K8S:-}" ]; then
    kubectl -n "${namespace}" exec -i "${pod}" -c debug -- ${op} ${cmd_args} "${file}"
  else
    "${SCRIPT_DIR}/local-vm.sh" sudo ${op} ${cmd_args} "${file}" ${jq_cmd:-} 
  fi
  exit
else
  file="/var/lib/otelcol/debug/${pipeline}.json"
  if [ -n "${use_prev:-}" ]; then
    if [ -n "${K8S:-}" ]; then
      prev_file="$(kubectl -n "${namespace}" exec -i "${pod}" -c debug -- sh -c "ls -1t /var/lib/otelcol/debug/${pipeline}-*-size.json 2>/dev/null | sed -n '1p'")"
    else
      prev_file="$("${SCRIPT_DIR}/local-vm.sh" sudo ls -1t /var/lib/otelcol/debug/${pipeline}-*-size.json 2>/dev/null | sed -n '1p')"
    fi
    if [ -n "${prev_file}" ]; then
      file="${prev_file}"
    else
      echo "Warning: no previous file found for pipeline '${pipeline}', using current file '${file}'" >&2
    fi
  fi
fi

if [ -n "${K8S:-}" ]; then
  kubectl -n "${namespace}" exec -i "${pod}" -c debug -- ${op} ${cmd_args} "${file}" | $top_level/utils/fix-json.py | jq -r '.'
else
  "${SCRIPT_DIR}/local-vm.sh" sudo ${op} ${cmd_args} "${file}" ${jq_cmd:-} | $top_level/utils/fix-json.py | jq -r '.'
fi

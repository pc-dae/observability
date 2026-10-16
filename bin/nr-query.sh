#!/usr/bin/env bash

# Utility to do newrelic query
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "nr-query.sh [--debug] --query <query> | <query names(s)>" >&2
    echo "This script will run the new relic queries from files or use query specified on command line" >&2
    echo "  --query: provide query on command line, in double quotes" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "If you ommit the --query option you mist provide one or more query name. The query name must match" >&2
    echo "a filename in 'resources/nr-queries' without the '.nrql' suffix, i.e. unique-metrics to run" >&2
    echo "the query in 'resources/nr-queries/unique-metrics.nrql'." >&2
    echo "Variable substitution is performed on these files before executing the query so they can contain" >&2
    echo "bash environmental variables. For queries with embedded environmental variables you must set." >&2
    echo "the required environmental variables before running the query." >&2
}

function args()
{
  debug_str=""

  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
               "-h") usage; exit 0;;
           "--help") usage; exit 0;;
               "-?") usage; exit 0;;
          "--query") (( arg_index+=1 ));query="${arg_list[@]:${arg_index}}"
                     break;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi;
           queryFiles="${arg_list[@]:${arg_index}}"
           break;;
    esac
    (( arg_index+=1 ))
  done

  if [[ -z "${queryFiles:-}" && -z "${query:-}" ]]; then
    echo "at least one query is required" >&2
    usage
    exit 1
  fi
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source "$SCRIPT_DIR/add-path.sh"
source "$SCRIPT_DIR/lib.sh"

if [ -z "${Q_clusterName:-}" ]; then
  if [ -f config/cluster-params.yaml ]; then
    export Q_clusterName="$(yq '.clusterName' config/cluster-params.yaml)"
  else
    if [ -n "${CLUSTER_URL:-}" ]; then
      export Q_clusterName="$(echo "$CLUSTER_URL" | cut -f3 -d/ | cut -f1 -d: | cut -f2- -d. )"
    fi
  fi
fi

echo "Query variables set..." >&2
set +e
env | grep -E "^Q_" | sort >&2
set -e

jq_filter='def with_human_timestamp:
  if type == "object" then
    if has("timestamp") then
      . + {
        humanTimeStamp: (
          ((.timestamp | tonumber) / 1000) | todateiso8601
        )
      }
    else
      .
    end
    | with_entries(.value |= with_human_timestamp)
  elif type == "array" then
    map(with_human_timestamp)
  else
    .
  end;

with_human_timestamp'

if [ -n "${query:-}" ]; then
  newrelic nrql query --query "$query" > /tmp/cmdline-$$.json
  jq -r "${jq_filter}" /tmp/cmdline-$$.json
  exit
fi

for query in $queryFiles; do
  if [ ! -f ${top_level}/resources/nr-queries/${query}.nrql ]; then
    echo "query file: ${query}.nrql, not found in resources/nr-queries folder" >&2
  fi
  cat ${top_level}/resources/nr-queries/${query}.nrql | sed s/\`/\'/g | envsubst > /tmp/$query-$$.yaml
  if [[ "$(grep "variable is Required" /tmp/$query-$$.yaml | wc -l)" -ne 0 ]]; then
    echo "Required variable(s) not set..." >&2
    grep "variable is Required" /tmp/$query-$$.yaml >&2
    exit 1
  fi
  echo "$query -------------------------------------" >&2
  cat /tmp/$query-$$.yaml >&2
  echo
  newrelic nrql query --query "$(cat /tmp/$query-$$.yaml)" > /tmp/$query-$$.json 2>/dev/null
  jq -r "${jq_filter}" /tmp/$query-$$.json
done

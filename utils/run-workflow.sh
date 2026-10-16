#!/usr/bin/env bash

# Utility to trigger workflow job

set -euo pipefail

function usage()
{
    echo "usage ${0} --workflow <workflow name> [--args-file <path to json file>] " >&2
    echo "           [ --workflow-ref <branch> ] [ --auto ] [ --debug ]" >&2
    echo "This script will trigger a workflow" >&2
    echo "--workflow       Specifiy the workflow" >&2
    echo "--workflow-ref   Specify the branch the workflow to run from, defaults to main" >&2
    echo "--debug          Will emit commands executed and other debugging information" >&2
    echo "--auto           automatically open the workflow job in browser" >&2
}

function args() {
  debug=""
  workflow_ref="main"
  workflow_debug="false"
  auto=""
  args_file=""

  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") debug="--debug";set -x;workflow_debug=true;;
          "--auto") auto="true";;
          "--workflow") (( arg_index+=1 ));workflow=${arg_list[${arg_index}]};;
          "--workflow-ref") (( arg_index+=1 ));workflow_ref=${arg_list[${arg_index}]};;
          "--args-file") (( arg_index+=1 ));args_file=${arg_list[${arg_index}]};;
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
}

args "$@"

export SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

if [ "$workflow" == "nr-dashboards" ]; then
  workflow_file="nr-dashboards.yml"
  cat >/tmp/inputs.json <<EOF
{
  "ref":"$workflow_ref",
  "inputs": {
    "account":"$account",
    "plan_only": $plan_only,
    "action": "$action",
    "debug": $workflow_debug
  }
}
EOF
fi

dtg="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
response_code="$(curl -w "%{http_code}" -s -L -X POST -H "Accept: application/vnd.github+json" -H "Authorization: Bearer $GITHUB_TOKEN" -H "X-GitHub-Api-Version: 2022-11-28" \
  https://github.com/api/v3/repos/pc-dae/observability/actions/workflows/${workflow_file}/dispatches \
  -d @/tmp/inputs.json -o /tmp/resp.json)"

if [ "${response_code}" != "204" ]; then
    echo "failed to submit job: $response_code"
    cat /tmp/resp.json
    exit 1
fi

echo "Workflow triggered"

echo "Waiting for the job to start"
sleep 5 # Ensure it created

actor="${GITHUB_ACTOR:-$(gh api user | jq -r '.login')}"

id="$(curl -s -L -X GET -H 'Accept: application/vnd.github+json' -H "Authorization: Bearer $GITHUB_TOKEN" -H 'X-GitHub-Api-Version: 2022-11-28' \
 https://github.com/api/v3/repos/pc-dae/observability/actions/runs | \
 jq --arg user $actor --arg dtg "$dtg" \
 -r '.workflow_runs[]  | select ( .actor.login == $user and .event == "workflow_dispatch" and .run_started_at > $dtg ) | .id' | head -1)"
 
html_url="$(curl -s -L -X GET -H 'Accept: application/vnd.github+json' -H "Authorization: Bearer $GITHUB_TOKEN" -H 'X-GitHub-Api-Version: 2022-11-28' \
  https://github.com/api/v3/repos/pc-dae/observability/actions/runs/${id}/attempts/1 | jq -r '.html_url')"

if [ -n "$auto" ]; then
  open $html_url
else
  echo "Workflow run triggered for $workflow: $html_url"
fi

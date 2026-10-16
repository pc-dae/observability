#!/usr/bin/env bash

# Deploy or delete the privileged host-debug pod used by run-tests.py --validate-host, see debug-pod.yaml
# Usage: debug-pod.sh <node> [--delete] [--image <image>]
# kubectl uses the current context, e.g. KUBECONFIG=~/.kube/eks-voters.yaml for the voters EKS cluster

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

function usage()
{
  echo "usage ${0} <node> [--delete] [--image <image>]" >&2
  echo "Deploys the privileged host-debug pod, in the host-debug namespace, on the node, for run-tests.py --validate-host" >&2
  echo "  --delete: delete the pod, its namespace and its cluster role" >&2
  echo "  --image: the pod's image, it needs bash, kubectl, jq, curl and procps, default ${IMAGE}" >&2
}

IMAGE="${DEBUG_IMAGE:-paulcarltondae/debug-pod:0.2.0}"
delete=0
node=""
while (( $# > 0 )); do
  case "$1" in
    --delete) delete=1 ;;
    --image) shift; IMAGE="$1" ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "invalid argument: $1" >&2; usage; exit 1 ;;
    *) node="$1" ;;
  esac
  shift
done

if [ "${delete}" == "1" ]; then
  kubectl delete namespace host-debug --ignore-not-found
  kubectl delete clusterrolebinding host-debug --ignore-not-found
  kubectl delete clusterrole host-debug --ignore-not-found
  exit
fi

if [ -z "${node}" ]; then
  usage
  exit 1
fi

# The pod's node can't be changed, replace it when it's on another node
current="$(kubectl get pod -n host-debug host-debug -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)"
if [ -n "${current}" ] && [ "${current}" != "${node}" ]; then
  kubectl delete pod -n host-debug host-debug --wait
fi
NODE="${node}" IMAGE="${IMAGE}" envsubst '${NODE} ${IMAGE}' < "${SCRIPT_DIR}/debug-pod.yaml" | kubectl apply -f -
kubectl wait --for=condition=Ready pod/host-debug -n host-debug --timeout=180s
echo "host-debug is running on ${node}, delete it with ${0} --delete when you've finished"

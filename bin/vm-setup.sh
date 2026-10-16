#!/usr/bin/env bash

# Utility to setup a local vm
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--reset] [--stop] [--delete]" >&2
    echo "This script creates/deletes and a local vm" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --reset: restart running vm" >&2
    echo "  --stop: stop running vm" >&2
    echo "  --delete: stop vm (if running) and delete overlay disk" >&2
}

function args()
{
  debug_str=""
  vm_reset=""
  vm_stop=""
  vm_delete=""
  vm_name=""

  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
          "--reset") vm_reset="1";;
           "--stop") vm_stop="1";;
         "--delete") vm_delete="1";;
               "-h") usage; exit 0;;
           "--help") usage; exit 0;;
               "-?") usage; exit 0;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done

  vm_name="$(basename $PWD)"

  if [[ ! "${vm_name}" =~ [0-9]$ ]]; then
    echo "invalid <vm name>: '${vm_name}' (must end with a digit)" >&2
    usage
    exit 1
  fi

  export VM_RESET="${vm_reset}"
  export VM_STOP="${vm_stop}"
  export VM_DELETE="${vm_delete}"
  export VM_NAME="${vm_name}"
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source "$SCRIPT_DIR/envs.sh"
source "$SCRIPT_DIR/lib.sh"

if [ -n "$debug_str" ]; then
  env | sort
fi

if [ -n "${VM_STOP:-}" ]; then
  stop_vm "$VM_NAME"
fi

if [ -n "${VM_DELETE:-}" ]; then
  stop_vm "$VM_NAME" || true
  DISK_DIR="${top_level}/images"
  DISK="${DISK_DIR}/otel-test-${VM_NAME}.qcow2"
  if [ -f "$DISK" ]; then
    rm -f "$DISK"
    echo "Deleted overlay disk: $DISK"
  else
    echo "Overlay disk not found (nothing to delete): $DISK"
  fi
  exit 0
fi

if [ -n "${VM_STOP:-}" ]; then
  exit 0
fi

start_vm "$VM_NAME"
setup_vm_otel "$VM_NAME"

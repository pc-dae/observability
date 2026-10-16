#!/usr/bin/env bash
export VM_NAME="$(basename $PWD)"
if [[ "$VM_NAME" =~ ([0-9]+)$ ]]; then
    vm_num="${BASH_REMATCH[1]}"
else
    echo "VM name must end with a digit (e.g. vm1, myvm2). Got: '$VM_NAME'"
    return 1
fi
export PORT=$((2222 + vm_num))
ssh -i $PWD/secrets/id_vm1 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $PORT paulc@127.0.0.1 "$@"

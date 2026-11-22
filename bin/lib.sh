#!/usr/bin/env bash

# Library of functions
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

function combined_ca_certs() {
  rm -f /tmp/${ENV_NAME:-}-combined-certs.pem >/dev/null 2>&1 || true

  cat ${top_level}/resources/root-ca.crt >> /tmp/${ENV_NAME:-}-combined-certs.pem

  if [ "${CLUSTER_TYPE:-}" == "poc" ]; then
    export POC_DNS_SUFFIX=$DNS_SUFFIX
  fi
  if [ -n "${POC_DNS_SUFFIX:-}" ]; then
    if [ ! -e ${top_level}/resources/$POC_DNS_SUFFIX.crt ]; then
      echo "POC_DNS_SUFFIX="$POC_DNS_SUFFIX" but router CA file resources/$POC_DNS_SUFFIX.crt is missing"
      exit 1
    fi
    cat ${top_level}/resources/$POC_DNS_SUFFIX.crt >> /tmp/${ENV_NAME:-}-combined-certs.pem
    echo "" >> /tmp/${ENV_NAME:-}-combined-certs.pem
  fi

  local out_file="/tmp/combined-certs.yaml"
  local ca_file="/tmp/${ENV_NAME:-}-combined-certs.pem"

  sed -i'' -e '/^[[:space:]]*$/d' "$ca_file"

  cat > "$out_file" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: custom-ca
  namespace: \$NAMESPACE
data:
  ca-bundle.crt: |
$(sed 's/^/    /' "$ca_file")
EOF
}

function show_cm_cert_bundle() {
  local cm="${1:?usage: show_cm_cert_bundle <configmap> <namespace>}"
  local ns="${2:?usage: show_cm_cert_bundle <configmap> <namespace>}"

  local bundle="/tmp/${cm}-${ns}-ca-bundle.crt"
  local normalized="/tmp/${cm}-${ns}-ca-bundle.normalized.pem"

  kubectl -n "$ns" get cm "$cm" -o jsonpath='{.data.ca-bundle\.crt}' > "$bundle"

  # Normalize: ensure BEGIN/END markers are on their own lines before splitting.
  awk '
    {
      gsub(/-----BEGIN CERTIFICATE-----/, "\n-----BEGIN CERTIFICATE-----\n")
      gsub(/-----END CERTIFICATE-----/, "\n-----END CERTIFICATE-----\n")
      print
    }
  ' "$bundle" \
    | sed '/^[[:space:]]*$/d' > "$normalized"

  # Split into /tmp/cm-cert-001.pem, /tmp/cm-cert-002.pem, ...
  rm -f /tmp/cm-cert-*.pem >/dev/null 2>&1 || true
  awk '
    /-----BEGIN CERTIFICATE-----/ {i++; out=sprintf("/tmp/cm-cert-%03d.pem", i)}
    out {print > out}
    /-----END CERTIFICATE-----/ {out=""}
  ' "$normalized"

  for f in /tmp/cm-cert-*.pem; do
    [ -e "$f" ] || break

    local basic_constraints
    basic_constraints="$(openssl x509 -in "$f" -noout -text 2>/dev/null | awk '
      /X509v3 Basic Constraints/ {inbc=1; next}
      inbc && /^[[:space:]]*X509v3/ {exit}
      inbc && NF {print; exit}
    ')"

    local is_ca="no"
    if echo "$basic_constraints" | grep -q "CA:TRUE"; then
      is_ca="yes"
    fi

    echo "===== $f (CA: $is_ca) ====="
    if [ -n "$basic_constraints" ]; then
      echo "basicConstraints:${basic_constraints}"
    else
      echo "basicConstraints: <missing>"
    fi

    openssl x509 -in "$f" -noout -subject -issuer -serial -startdate -enddate -fingerprint -sha256
    echo
  done
}

function stop_vm() {
    local VM_NAME=${1:-"vm1"}

    local vm_num PORT
    if [[ "$VM_NAME" =~ ([0-9]+)$ ]]; then
        vm_num="${BASH_REMATCH[1]}"
    else
        echo "VM name must end with a digit (e.g. vm1, myvm2). Got: '$VM_NAME'"
        return 1
    fi
    export PORT=$((2222 + vm_num))

    QMP_SOCK="/tmp/qemu-${VM_NAME}.qmp"

    # If QMP exists, request graceful shutdown first
    if [ -S "${QMP_SOCK:-}" ]; then
        # Enable capabilities then request ACPI shutdown
        {
            echo '{ "execute": "qmp_capabilities" }'
            echo '{ "execute": "system_powerdown" }'
        } | nc -U "${QMP_SOCK:-}" >/dev/null 2>&1 || true

        # Wait a bit for SSH port to close
        local i
        for i in {1..20}; do
            if ! nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
                return 0
            fi
            sleep 1
        done

        # Force QEMU quit if still up
        {
            echo '{ "execute": "qmp_capabilities" }'
            echo '{ "execute": "quit" }'
        } | nc -U "${QMP_SOCK:-}" >/dev/null 2>&1 || true

        sleep 1
        if ! nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
            return 0
        fi
    fi

    # Fallback (less safe): try to kill the specific forwarded-port instance
    pkill -f "/opt/homebrew/bin/qemu-system-aarch64.*hostfwd=tcp::${PORT}-:22" >/dev/null 2>&1 || true
}

function start_vm() {
    local VM_NAME=${1:-"vm1"}
    QEMU=/opt/homebrew/bin/qemu-system-aarch64
    local QEMU_IMG=/opt/homebrew/bin/qemu-img
    local BASE_DISK="${top_level}/images/otel-test.qcow2"
    local DISK_DIR="${top_level}"
    local DISK="$PWD/secrets/otel-test-${VM_NAME}.qcow2"
    SHARE="$PWD/SharedVM"
    LOGFILE="/tmp/qemu-${VM_NAME}.log"
    # Derive unique SSH port from vm name using trailing digits: ...N -> 2222+N
    local vm_num
    if [[ "$VM_NAME" =~ ([0-9]+)$ ]]; then
        vm_num="${BASH_REMATCH[1]}"
    else
        echo "VM name must end with a digit (e.g. vm1, myvm2). Got: '$VM_NAME'"
        exit 1
    fi

    local PORT=$((2222 + vm_num))
    mkdir -p "$SHARE"
    if [ ! -f $PWD/secrets/id_vm1 ]; then
      mkdir -p secrets
      vault kv get -format json kv/poc/vm-key | jq -r '.data.data."private-key"' > $PWD/secrets/id_vm1
      chmod 400 $PWD/secrets/id_vm1
    fi
    # Detect existing VM (by forwarded SSH port) unless VM_RESET is set (non-empty)
    if [ -z "${VM_RESET:-}" ]; then
        if nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
            echo "VM appears to already be running (port $PORT is open). Skipping start."
            echo "Set VM_RESET=1 to force restart."
            return 0
        fi
    else
        echo "VM_RESET is set; attempting to stop any existing VM before starting..."
        stop_vm "$VM_NAME" || true
        rm -f "$QMP_SOCK" >/dev/null 2>&1 || true
        sleep 1
    fi

    if [ ! -f "$BASE_DISK" ]; then
        echo "Base disk not found: $BASE_DISK" >&2
        echo "Please download from Azure, contact paul.carlton@dae.mn for details" >&2
        exit 1
    fi

    # Create per-VM qcow2 overlay (backed by the base image) for safe concurrent VMs.
    if [ ! -f "$DISK" ]; then
        if [ ! -x "$QEMU_IMG" ]; then
            echo "qemu-img not found/executable at: $QEMU_IMG" >&2
            return 1
        fi
        mkdir -p secrets
        "$QEMU_IMG" create -f qcow2 -F qcow2 -b "$BASE_DISK" "$DISK" >/dev/null
    fi

    nohup $QEMU \
    -m 4096 \
    -cpu host \
    -M virt \
    -accel hvf \
    -bios /opt/homebrew/share/qemu/edk2-aarch64-code.fd \
    -drive if=virtio,format=qcow2,file="$DISK" \
    -netdev user,id=net0,hostfwd=tcp::${PORT}-:22 \
    -device virtio-net-device,netdev=net0 \
    -virtfs local,id=hostshare,path="$SHARE",security_model=none,mount_tag=hostshare \
    -nographic \
    > "$LOGFILE" 2>&1 &

    # Wait for VM login prompt to appear in the log (timeout after 60s)
    local start_time
    start_time="$(date +%s)"
    while true; do
        if cat "$LOGFILE" 2>/dev/null | grep -q "paulc1 login:"; then
            echo "VM is up (detected 'paulc1 login:' in $LOGFILE)."
            break
        fi

        local now
        now="$(date +%s)"
        if [ $((now - start_time)) -ge 60 ]; then
            echo "Timeout waiting for VM to start (no 'paulc1 login:' in $LOGFILE after 60s)."
            echo "Last 50 log lines:"
            tail -n 50 "$LOGFILE" 2>/dev/null || true
            exit 1
        fi

        sleep 2
    done

    ssh -i $PWD/secrets/id_vm1 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p ${PORT} paulc@127.0.0.1 "sudo hostnamectl set-hostname $VM_NAME"

    echo "VM started in background. Log: $LOGFILE"
    echo "SSH into your VM with:"
    echo "ssh -i $PWD/secrets/id_vm1 -p ${PORT} paulc@127.0.0.1"
}

function setup_vm_otel() {
  local VM_NAME=${1:-"vm1"}

  # Ensure router CA is available to the VM via the share
  mkdir -p "$PWD/SharedVM"
  combined_ca_certs
  cp "/tmp/${ENV_NAME:-}-combined-certs.pem" "$PWD/SharedVM/ca.crt"

  # Ship the VM apply script via the share
  cp "${top_level}/resources/vm-apply-otel-config.sh" "$PWD/SharedVM/vm-apply-otel-config.sh"
  chmod +x "$PWD/SharedVM/vm-apply-otel-config.sh"

  helm dependency build ${top_level}/otel/host/config >/dev/null
  helm template --debug otel-vm ${top_level}/otel/host/config \
  --set mceDnsSuffix="${MCE_DNS_SUFFIX:-}" \
  --set otelNamespace="otel-host" > "$PWD/SharedVM/config.yaml"

  local vm_num PORT
  if [[ "$VM_NAME" =~ ([0-9]+)$ ]]; then
    vm_num="${BASH_REMATCH[1]}"
  else
    echo "VM name must end with a digit (e.g. vm1, myvm2). Got: '$VM_NAME'"
    return 1
  fi
  PORT=$((2222 + vm_num))

  ssh -i $PWD/secrets/id_vm1 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p "$PORT" paulc@127.0.0.1 \
    "sudo bash -lc 'set -euo pipefail
      sudo mkdir -p /mnt/hostshare
      if ! mountpoint -q /mnt/hostshare; then
        sudo mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/hostshare
      fi

      if id -u otelcol-contrib >/dev/null 2>&1; then
        sudo usermod -aG adm otelcol-contrib
        sudo usermod -aG syslog otelcol-contrib
      fi

      sudo bash /mnt/hostshare/vm-apply-otel-config.sh \"${VM_NAME}\"
    '"
  echo "do local-vm.sh to connect to VM"
}

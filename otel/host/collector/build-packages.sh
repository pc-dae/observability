#!/usr/bin/env bash
# Builds the otelcol-host-config RPM and MSI, see rhel/build-rpm.sh, windows/build-msi.sh and otel/host/README.md.
# Takes the same options, e.g. build-packages.sh -e aws-eks-voters
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"${dir}/rhel/build-rpm.sh" "$@"
"${dir}/windows/build-msi.sh" "$@"

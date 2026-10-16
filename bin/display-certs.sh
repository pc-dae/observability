#!/usr/bin/env bash

# Utility to display certificates from a PEM bundle file
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--details] --file <file-path>" >&2
    echo "This script will display certs from a file" >&2
    echo "  --debug:   emit debugging information" >&2
    echo "  --details: display full certificate details (default: issuer, CN and CA status only)" >&2
}

function args()
{
  debug_str=""
  certs_file=""
  details=0
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
         "--details") details=1;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
            "--file") (( arg_index+=1 ));certs_file=${arg_list[${arg_index}]};;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done
  if [ -z "$certs_file" ]; then
    echo "--file option is required" >&2
    usage; exit
  fi
}

function process_certs()
{
  if [ ! -f "$certs_file" ]; then
    echo "file not found: $certs_file" >&2
    exit 1
  fi

  local cert_num=0
  local tmp_cert
  tmp_cert=$(mktemp)

  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == "-----BEGIN CERTIFICATE-----" ]]; then
      echo "$line" > "$tmp_cert"
    elif [[ "$line" == "-----END CERTIFICATE-----" ]]; then
      echo "$line" >> "$tmp_cert"
      (( cert_num+=1 ))
      echo "========================================================"
      echo "Certificate ${cert_num}"
      echo "========================================================"
      display_cert "$tmp_cert"
      echo ""
      > "$tmp_cert"
    else
      echo "$line" >> "$tmp_cert"
    fi
  done < "$certs_file"

  rm -f "$tmp_cert"

  if (( cert_num == 0 )); then
    echo "no certificates found in: $certs_file" >&2
    exit 1
  fi

  echo "========================================================"
  echo "Total certificates processed: ${cert_num}"
  echo "========================================================"
}

function display_cert()
{
  local tmp_cert="${1}"

  if (( details == 1 )); then
    openssl x509 -noout -text -in "$tmp_cert" 2>&1
  else
    local subject issuer serial is_ca basic_constraints
    subject=$(openssl x509 -noout -subject -in "$tmp_cert" 2>/dev/null | sed 's/subject=//')
    issuer=$(openssl x509 -noout -issuer -in "$tmp_cert" 2>/dev/null | sed 's/issuer=//')
    serial=$(openssl x509 -noout -serial -in "$tmp_cert" 2>/dev/null | sed 's/serial=//')
    basic_constraints=$(openssl x509 -noout -text -in "$tmp_cert" 2>/dev/null | awk '
      /X509v3 Basic Constraints/ {inbc=1; next}
      inbc && /^[[:space:]]*X509v3/ {exit}
      inbc && NF {print; exit}
    ')
    if echo "$basic_constraints" | grep -q "CA:TRUE"; then
      is_ca="yes"
    else
      is_ca="no"
    fi
    echo "  Subject: ${subject}"
    echo "  Issuer:  ${issuer}"
    echo "  Serial:  ${serial}"
    echo "  CA:      ${is_ca}"
  fi
}

args "$@"
process_certs



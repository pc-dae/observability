#!/bin/bash
# The RHEL VM's user data: RHEL's AMIs don't have the SSM agent, State Manager then runs the deployment, see ssm.tf
set -euo pipefail

token="$(curl -fsS -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')"
region="$(curl -fsS -H "X-aws-ec2-metadata-token: ${token}" http://169.254.169.254/latest/meta-data/placement/region)"
for attempt in 1 2 3 4 5; do
  if dnf install -y "https://s3.${region}.amazonaws.com/amazon-ssm-${region}/latest/linux_amd64/amazon-ssm-agent.rpm"; then
    break
  fi
  sleep $((attempt * 10))
done
systemctl enable --now amazon-ssm-agent

# Written to the <app>-hosts-outputs secret in flux-system by the Terraform object, see ../flux/hosts.yaml

output "packages_bucket" {
  description = "The bucket otel/host/collector/upload-packages.sh uploads the config packages and CA certificate to"
  value       = aws_s3_bucket.packages.id
}

output "rhel_instance_id" {
  description = "The RHEL VM, connect with aws ssm start-session --target <id>"
  value       = try(aws_instance.rhel[0].id, "")
}

output "rhel_private_ip" {
  description = "The RHEL VM's address, the synthetic prober probes http://<address>:4330/v1/metrics"
  value       = try(aws_instance.rhel[0].private_ip, "")
}

output "windows_instance_id" {
  description = "The Windows VM, connect with aws ssm start-session --target <id>"
  value       = try(aws_instance.windows[0].id, "")
}

output "windows_private_ip" {
  description = "The Windows VM's address, the synthetic prober probes http://<address>:4330/v1/metrics"
  value       = try(aws_instance.windows[0].private_ip, "")
}

output "association_ids" {
  description = "The deployment's State Manager associations, upload-packages.sh --deploy runs them now"
  value       = join(",", concat(aws_ssm_association.rhel[*].association_id, aws_ssm_association.windows[*].association_id))
}

output "access_association_ids" {
  description = "The associations that set the SSH key and the Administrator password, see access.tf"
  value       = join(",", concat(aws_ssm_association.access_rhel[*].association_id, aws_ssm_association.access_windows[*].association_id))
}

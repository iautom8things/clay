output "control_security_group_id" {
  description = "Attach as the control box's only security group."
  value       = aws_security_group.control.id
}

output "tunnel_id" {
  description = "Tunnel ID. Retrieve its connector token separately; tokens are not Terraform inputs or outputs."
  value       = cloudflare_zero_trust_tunnel_cloudflared.control.id
}

output "hostnames" {
  value = var.hostnames
}

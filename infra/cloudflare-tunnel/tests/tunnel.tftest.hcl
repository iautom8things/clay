mock_provider "aws" {}

mock_provider "cloudflare" {
  mock_resource "cloudflare_zero_trust_tunnel_cloudflared" {
    defaults = { id = "11111111-2222-4333-8444-555555555555" }
  }
}

variables {
  aws_profile           = "unused-offline"
  aws_account_id        = "222222222222"
  vpc_id                = "vpc-0123456789abcdef0"
  cloudflare_account_id = "0123456789abcdef0123456789abcdef"
  cloudflare_zone_id    = "abcdef0123456789abcdef0123456789"
  hostnames = {
    app      = "app.example.com"
    download = "download.example.com"
  }
}

run "outbound_origin" {
  command = plan

  assert {
    condition = (
      length(aws_security_group.control.ingress) == 0 &&
      aws_security_group.control.vpc_id == var.vpc_id
    )
    error_message = "The control box must have no inbound rule, including SSH, HTTP and Cloudflare IP allowlists."
  }

  assert {
    condition = length(aws_security_group.control.egress) == 1 && alltrue([
      for rule in aws_security_group.control.egress : rule.protocol == "-1" &&
      contains(rule.cidr_blocks, "0.0.0.0/0") && contains(rule.ipv6_cidr_blocks, "::/0")
    ])
    error_message = "The control plane needs outbound internet, including tunnel TCP/UDP 7844."
  }

  assert {
    condition = (
      cloudflare_zero_trust_tunnel_cloudflared.control.config_src == "cloudflare" &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.source == "cloudflare" &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.tunnel_id == cloudflare_zero_trust_tunnel_cloudflared.control.id &&
      cloudflare_zero_trust_tunnel_cloudflared.control.account_id == var.cloudflare_account_id &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.account_id == var.cloudflare_account_id
    )
    error_message = "The systemd connector must use one remotely managed tunnel in the supplied account."
  }

  assert {
    condition = (
      length(cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress) == 3 &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[0].hostname == var.hostnames.app &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[0].service == "http://127.0.0.1:4747" &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[1].hostname == var.hostnames.download &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[1].service == "http://127.0.0.1:4748" &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[2].hostname == null &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[2].service == "http_status:404"
    )
    error_message = "App and downloads must reach separate loopback services; unmatched hosts must return 404."
  }

  assert {
    condition = length(cloudflare_dns_record.origin) == 2 && alltrue([
      for role, record in cloudflare_dns_record.origin : record.name == var.hostnames[role] &&
      record.zone_id == var.cloudflare_zone_id && record.type == "CNAME" && record.proxied && record.ttl == 1 &&
      record.content == "${cloudflare_zero_trust_tunnel_cloudflared.control.id}.cfargotunnel.com"
    ])
    error_message = "Both hosts must be proxied CNAMEs to the same tunnel, never records exposing the origin IP."
  }
}

run "duplicate_hosts" {
  command = plan
  variables {
    hostnames = { app = "app.example.com", download = "app.example.com" }
  }
  expect_failures = [var.hostnames]
}

run "wildcard_host" {
  command = plan
  variables {
    hostnames = { app = "*.example.com", download = "download.example.com" }
  }
  expect_failures = [var.hostnames]
}

run "duplicate_ports" {
  command = plan
  variables {
    origin_ports = { app = 4747, download = 4747 }
  }
  expect_failures = [var.origin_ports]
}

run "metrics_port" {
  command = plan
  variables {
    origin_ports = { app = 20241, download = 4748 }
  }
  expect_failures = [var.origin_ports]
}

run "fractional_port" {
  command = plan
  variables {
    origin_ports = { app = 4747.5, download = 4748 }
  }
  expect_failures = [var.origin_ports]
}

run "custom_ports" {
  command = plan
  variables {
    origin_ports = { app = 8080, download = 8081 }
  }
  assert {
    condition = (
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[0].service == "http://127.0.0.1:8080" &&
      cloudflare_zero_trust_tunnel_cloudflared_config.control.config.ingress[1].service == "http://127.0.0.1:8081"
    )
    error_message = "Custom origin ports must configure both services while retaining loopback addresses."
  }
}

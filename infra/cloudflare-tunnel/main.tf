resource "cloudflare_zero_trust_tunnel_cloudflared" "control" {
  account_id = var.cloudflare_account_id
  name       = var.name
  config_src = "cloudflare"
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "control" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.control.id
  source     = "cloudflare"

  config = {
    ingress = [
      {
        hostname = var.hostnames.app
        service  = "http://127.0.0.1:${var.origin_ports.app}"
      },
      {
        hostname = var.hostnames.download
        service  = "http://127.0.0.1:${var.origin_ports.download}"
      },
      { service = "http_status:404" }
    ]
  }
}

resource "cloudflare_dns_record" "origin" {
  for_each = var.hostnames

  zone_id = var.cloudflare_zone_id
  name    = each.value
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.control.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
}

resource "aws_security_group" "control" {
  name        = var.name
  description = "Control box: outbound connections only; HTTP enters through Cloudflare Tunnel."
  vpc_id      = var.vpc_id

  ingress = []

  egress {
    description      = "Control-plane APIs, database and cloudflared TCP/UDP 7844."
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = { Name = var.name }
}

# Cloudflare Tunnel

Left from hosted Clay, which is cancelled and whose code is gone. Clay doesn't use
this module. It stays so a tunnel made from it can still be destroyed with
`tofu destroy`. Don't deploy it.

The module defines one remotely managed Cloudflare Tunnel for the app and
download hostnames of a hosted control box. Both DNS records point at the
tunnel, which forwards to HTTP services on `127.0.0.1:4747` and
`127.0.0.1:4748` and answers 404 for any other hostname. The control box's
security group has no inbound rules.

## How it was deployed

The module needs an existing AWS account and VPC and a Cloudflare account and
zone. It creates no EC2 instance. Attach `control_security_group_id` as the
control box's only security group, since AWS combines rules across groups. The
Cloudflare provider reads `CLOUDFLARE_API_TOKEN`. Copy
`terraform.tfvars.example` and fill in your values.

The connector token is not a Terraform input or output. Copy it from the
Cloudflare dashboard into a protected file and install the systemd unit:

```sh
install -d -o root -g root -m 0700 /etc/clay
install -o root -g root -m 0600 /secure/path/tunnel-token /etc/clay/cloudflared.token
install -o root -g root -m 0644 systemd/clay-cloudflared.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now clay-cloudflared.service
```

The unit runs `cloudflared` (2025.4.0 or newer) as a dynamic unprivileged user
with systemd `LoadCredential` and a read-only filesystem.

## Offline checks

You need OpenTofu 1.9 or later, Python 3 and a `cloudflared` binary. No cloud
credentials are used:

```sh
tofu init -backend=false -input=false -lockfile=readonly
CLOUDFLARED_BIN=/absolute/path/to/cloudflared ./check.sh
```

`check.sh` checks formatting and validation, runs the plan tests with mocked
providers and validates the generated ingress rules with `cloudflared`. For a
Linux unit and firewall check:

```sh
docker build -t clay-tunnel-check:local tests
LINUX_CLOUDFLARED_BIN=/absolute/path/to/linux-cloudflared ./tests/check_linux.sh
```

`acceptance/` holds the firewall rules and probe the Linux check uses.

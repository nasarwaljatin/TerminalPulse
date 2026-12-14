#!/usr/bin/env bash
# One-time setup of TerminalPulse on an EC2 instance (Ubuntu), using Docker Compose.
#
#   git clone https://github.com/nasarwaljatin/TerminalPulse.git
#   sudo bash TerminalPulse/deploy/ec2/setup.sh
#
# Safe to re-run: it keeps the existing .env (passwords and admin key) and pulls the latest images.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: sudo bash $0" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

# 1. Docker + Compose plugin (skipped if already installed).
if ! docker compose version >/dev/null 2>&1; then
  echo "==> Installing Docker"
  apt-get update -y
  if ! apt-get install -y docker.io docker-compose-v2; then
    curl -fsSL https://get.docker.com | sh
  fi
  systemctl enable --now docker
fi
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  usermod -aG docker "$SUDO_USER" # lets you run docker without sudo after logging in again
fi

# 2. Swap, so the whole stack fits in a 1 GB t3.micro (skipped if swap already exists).
if [ -z "$(swapon --show --noheadings)" ]; then
  echo "==> Adding a 2 GB swap file"
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# 3. Secrets, generated once and kept in deploy/ec2/.env (not committed).
if [ ! -s .env ]; then
  echo "==> Generating passwords and the admin API key"
  umask 077
  cat > .env <<EOF
POSTGRES_PASSWORD=$(openssl rand -hex 16)
ADMIN_API_KEY=$(openssl rand -hex 24)
SIM_TERMINALS=200
EOF
  if [ -n "${SUDO_USER:-}" ]; then chown "$SUDO_USER" .env; fi
fi

# 4. Pull the images CI published and start everything.
echo "==> Starting TerminalPulse (the first pull takes a few minutes)"
docker compose pull --quiet
docker compose up -d --remove-orphans

echo "==> Waiting for the dashboard"
for _ in $(seq 1 90); do
  if curl -sf "http://localhost:${HTTP_PORT:-80}/readyz" >/dev/null; then break; fi
  sleep 2
done
curl -sf "http://localhost:${HTTP_PORT:-80}/readyz" >/dev/null || {
  echo "The API did not become ready. Check: docker compose -f $DIR/docker-compose.yml logs api" >&2
  exit 1
}

# Public IP from the instance metadata service (IMDSv2), if we're on EC2.
TOKEN="$(curl -sf -m 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' || true)"
IP="$(curl -sf -m 2 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4 || true)"
[[ "$IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || IP="<your-instance-public-ip>"
PORT_SUFFIX=""; [ "${HTTP_PORT:-80}" = 80 ] || PORT_SUFFIX=":${HTTP_PORT}"

cat <<MSG

TerminalPulse is running.
  Dashboard      : http://${IP}${PORT_SUFFIX}
  Admin API key  : grep ADMIN_API_KEY ${DIR}/.env   (the dashboard asks for it before remote commands)
  Status         : cd ${DIR} && sudo docker compose ps
  Update         : cd ${DIR} && git pull && sudo docker compose pull && sudo docker compose up -d
MSG

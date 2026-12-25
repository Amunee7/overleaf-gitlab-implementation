#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO_DIR/deploy.env"
[ -f "$ENV_FILE" ] && { echo "deploy.env już istnieje"; exit 0; }
cp "$REPO_DIR/deploy.env.example" "$ENV_FILE"
HOST_IP="$(hostname -I | awk '{print $1}')"
sed -i "s/^PUBLIC_HOST=.*/PUBLIC_HOST=${HOST_IP}/" "$ENV_FILE"
if grep -q '^EXTRA_HOSTS_IP=' "$ENV_FILE"; then
  sed -i "s/^EXTRA_HOSTS_IP=.*/EXTRA_HOSTS_IP=${HOST_IP}/" "$ENV_FILE"
else
  echo "EXTRA_HOSTS_IP=${HOST_IP}" >> "$ENV_FILE"
fi
if grep -q '^WEBHOOK_SECRET=' "$ENV_FILE"; then
  sed -i "s/^WEBHOOK_SECRET=.*/WEBHOOK_SECRET=$(openssl rand -hex 24)/" "$ENV_FILE"
else
  echo "WEBHOOK_SECRET=$(openssl rand -hex 24)" >> "$ENV_FILE"
fi
{
  echo "GITLAB_ROOT_PASSWORD=$(openssl rand -hex 16)"
  echo "OVERLEAF_ADMIN_EMAIL=CHANGE_ME"
} >> "$ENV_FILE"
chmod 600 "$ENV_FILE"
echo "Utworzono $ENV_FILE. Ustaw OVERLEAF_ADMIN_EMAIL (i ewentualnie PUBLIC_HOST na nazwę DNS)."

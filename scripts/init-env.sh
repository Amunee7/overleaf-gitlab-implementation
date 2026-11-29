#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO_DIR/deploy.env"
[ -f "$ENV_FILE" ] && { echo "deploy.env już istnieje"; exit 0; }
cp "$REPO_DIR/deploy.env.example" "$ENV_FILE"
sed -i "s/^PUBLIC_HOST=.*/PUBLIC_HOST=$(hostname -I | awk '{print $1}')/" "$ENV_FILE"
{
  echo "GITLAB_ROOT_PASSWORD=$(openssl rand -hex 16)"
  echo "WEBHOOK_SECRET=$(openssl rand -hex 24)"
  echo "OVERLEAF_ADMIN_EMAIL=CHANGE_ME"
  echo "CAS_TEST_PASSWORD=$(openssl rand -hex 8)"
  echo "OVERLEAF_OIDC_CLIENT_SECRET=$(openssl rand -hex 24)"
} >> "$ENV_FILE"
chmod 600 "$ENV_FILE"
echo "Utworzono $ENV_FILE. Ustaw OVERLEAF_ADMIN_EMAIL (i ewentualnie PUBLIC_HOST na nazwę DNS)."
  echo "CAS_TEST_PASSWORD=$(openssl rand -hex 8)"
  echo "OVERLEAF_OIDC_CLIENT_SECRET=$(openssl rand -hex 24)"

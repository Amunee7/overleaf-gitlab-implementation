#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
GITLAB_DIR="${GITLAB_DIR:-$REPO_DIR/gitlab}"
ENV_FILE="$REPO_DIR/deploy.env"

if [ -z "${TOOLKIT_REF:-}" ]; then
  TOOLKIT_REF="$(awk '/Toolkit:/ {print $3}' "$REPO_DIR/docs/versions.md" 2>/dev/null || true)"
  TOOLKIT_REF="${TOOLKIT_REF:-master}"
fi

sudo apt-get update
sudo apt-get install -y git docker.io docker-compose-v2 python3 openssl curl
sudo usermod -aG docker "$USER"
docker ps >/dev/null 2>&1 || { echo "Wyloguj się i zaloguj ponownie, potem uruchom skrypt jeszcze raz." >&2; exit 1; }

"$REPO_DIR/scripts/init-env.sh"
set -a; . "$ENV_FILE"; set +a
if [ "${OVERLEAF_ADMIN_EMAIL:-CHANGE_ME}" = "CHANGE_ME" ]; then
  echo "Ustaw OVERLEAF_ADMIN_EMAIL w $ENV_FILE i uruchom skrypt ponownie." >&2
  exit 1
fi

# 1. Start Caddy i eksport certyfikatu Caddy CA przed uruchomieniem GitLaba i Bridge
(cd "$REPO_DIR/caddy" && docker compose up -d)
for _ in $(seq 1 30); do
  if docker exec caddy-proxy test -f /data/caddy/pki/authorities/local/root.crt 2>/dev/null; then
    break
  fi
  sleep 1
done

sudo rm -rf "$REPO_DIR/gitlab/config/trusted-certs/caddy-ca.crt"
sudo mkdir -p "$REPO_DIR/gitlab/config/trusted-certs"
{
  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/root.crt
  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/intermediate.crt
} | sudo tee "$REPO_DIR/gitlab/config/trusted-certs/caddy-ca.crt" >/dev/null

# 2. Instalacja i konfiguracja Overleaf Toolkit
if [ -d "$TOOLKIT_DIR" ] && [ ! -x "$TOOLKIT_DIR/bin/init" ]; then
  echo "BŁĄD: $TOOLKIT_DIR istnieje, ale to nie jest Overleaf Toolkit (brak bin/init)." >&2
  exit 1
fi
[ -d "$TOOLKIT_DIR" ] || git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
git -C "$TOOLKIT_DIR" checkout "$TOOLKIT_REF"
[ -f "$TOOLKIT_DIR/config/overleaf.rc" ] || (cd "$TOOLKIT_DIR" && bin/init)

for f in overleaf.rc version docker-compose.override.yml; do
  cp "$REPO_DIR/overleaf/config/$f" "$TOOLKIT_DIR/config/$f"
done

if [ ! -f "$TOOLKIT_DIR/config/.variables.provisioned" ]; then
  cp "$REPO_DIR/overleaf/config/variables.env.example" "$TOOLKIT_DIR/config/variables.env"
  python3 - "$TOOLKIT_DIR/config/variables.env" <<'PY'
import secrets, sys
path = sys.argv[1]
out = []
for line in open(path):
    if line.rstrip("\n").endswith("=CHANGE_ME"):
        out.append(line.split("=")[0] + "=" + secrets.token_hex(32) + "\n")
    else:
        out.append(line)
open(path, "w").write("".join(out))
PY
  touch "$TOOLKIT_DIR/config/.variables.provisioned"
fi

(cd "$TOOLKIT_DIR" && bin/up -d)

# 3. Start GitLab CE (z docker-compose.override.yml dla extra_hosts domen *.prz.local)
mkdir -p "$GITLAB_DIR"
if [ "$GITLAB_DIR" != "$REPO_DIR/gitlab" ]; then
  cp "$REPO_DIR/gitlab/docker-compose.yml" "$GITLAB_DIR/docker-compose.yml"
  [ -f "$REPO_DIR/gitlab/docker-compose.override.yml" ] && cp "$REPO_DIR/gitlab/docker-compose.override.yml" "$GITLAB_DIR/docker-compose.override.yml"
fi
(cd "$GITLAB_DIR" && docker compose --env-file "$ENV_FILE" up -d)

# 4. Inicjalizacja GitLaba (token API do deploy.env, ustawienia webhooków, System Hook)
"$REPO_DIR/scripts/bootstrap.sh"

# 5. Start mostka Overleaf <-> GitLab (po zapisaniu GITLAB_API_TOKEN w deploy.env)
rm -f "$REPO_DIR/bridge/.env"
(cd "$REPO_DIR/bridge" && docker compose --env-file "$ENV_FILE" up -d --build)

# 6. Konfiguracja SSO (Keycloak OIDC/CAS)
[ -x "$REPO_DIR/scripts/connect-university-cas.sh" ] && "$REPO_DIR/scripts/connect-university-cas.sh"

( crontab -l 2>/dev/null | grep -v 'scripts/backup.sh' ; \
  echo "30 2 * * * $REPO_DIR/scripts/backup.sh >> $HOME/backup.log 2>&1" ) | crontab -

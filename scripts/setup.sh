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
if [[ -z "${KEYCLOAK_ADMIN_PASSWORD:-}" || "${KEYCLOAK_ADMIN_PASSWORD}" == CHANGE_ME* ]]; then
  echo "BŁĄD: Ustaw prawidłowe KEYCLOAK_ADMIN_PASSWORD w $ENV_FILE (nie może zaczynać się od CHANGE_ME)." >&2
  exit 1
fi
EXTRA_IP="${EXTRA_HOSTS_IP:-${PUBLIC_HOST:-}}"
[ -n "$EXTRA_IP" ] || { echo "Ustaw PUBLIC_HOST lub EXTRA_HOSTS_IP w $ENV_FILE." >&2; exit 1; }

# 1. Start Caddy i eksport certyfikatu Caddy CA przed uruchomieniem pozostałych usług
(cd "$REPO_DIR/caddy" && docker compose --env-file "$ENV_FILE" up -d)
for _ in $(seq 1 30); do
  if docker exec caddy-proxy test -f /data/caddy/pki/authorities/local/root.crt 2>/dev/null; then
    break
  fi
  sleep 1
done
docker exec caddy-proxy test -f /data/caddy/pki/authorities/local/root.crt \
  || { echo "BŁĄD: brak root.crt w caddy-proxy." >&2; exit 1; }

CA_FILE="$REPO_DIR/gitlab/config/trusted-certs/caddy-ca.crt"
[ -d "$CA_FILE" ] && sudo rm -rf "$CA_FILE"
CA_TMP="$(mktemp)"
{
  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/root.crt
  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/intermediate.crt
} > "$CA_TMP"
CA_CHANGED=0
if ! sudo test -f "$CA_FILE" || ! sudo cmp -s "$CA_TMP" "$CA_FILE"; then
  sudo mkdir -p "$REPO_DIR/gitlab/config/trusted-certs"
  sudo cp "$CA_TMP" "$CA_FILE"
  sudo chmod 644 "$CA_FILE"
  CA_CHANGED=1
fi
rm -f "$CA_TMP"

if [ "$CA_CHANGED" -eq 1 ] || [ ! -f /usr/local/share/ca-certificates/caddy-local.crt ]; then
  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/root.crt \
    | sudo tee /usr/local/share/ca-certificates/caddy-local.crt >/dev/null
  sudo update-ca-certificates
fi

# 2. Start Keycloak (przed Overleafem i GitLabem)
echo "Uruchamianie serwera Keycloak..."
(cd "$REPO_DIR/keycloak" && docker compose --env-file "$ENV_FILE" up -d)

# 3. Instalacja i konfiguracja Overleaf Toolkit
if [ -d "$TOOLKIT_DIR" ] && [ ! -x "$TOOLKIT_DIR/bin/init" ]; then
  echo "BŁĄD: $TOOLKIT_DIR istnieje, ale to nie jest Overleaf Toolkit (brak bin/init)." >&2
  exit 1
fi
[ -d "$TOOLKIT_DIR" ] || git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
git -C "$TOOLKIT_DIR" checkout "$TOOLKIT_REF"
[ -f "$TOOLKIT_DIR/config/overleaf.rc" ] || (cd "$TOOLKIT_DIR" && bin/init)

for f in overleaf.rc version; do
  cp "$REPO_DIR/overleaf/config/$f" "$TOOLKIT_DIR/config/$f"
done

[ -d "$TOOLKIT_DIR/config/caddy-ca.pem" ] && sudo rm -rf "$TOOLKIT_DIR/config/caddy-ca.pem"
cp -f "$CA_FILE" "$TOOLKIT_DIR/config/caddy-ca.pem"
chmod 644 "$TOOLKIT_DIR/config/caddy-ca.pem"

SHARE_IMG="$(awk '/image:/ {print $2; exit}' "$REPO_DIR/overleaf/config/docker-compose.override.yml")"
SHARE_IMG="${SHARE_IMG:-overleafcep/sharelatex:6.3.0-ext-v5.1}"
cat <<YAML > "$TOOLKIT_DIR/config/docker-compose.override.yml"
services:
  sharelatex:
    image: ${SHARE_IMG}
    environment:
      NODE_EXTRA_CA_CERTS: /etc/ssl/certs/caddy-ca.pem
    extra_hosts:
      - "${SSO_BROKER_DOMAIN}:${EXTRA_IP}"
      - "${GITLAB_DOMAIN}:${EXTRA_IP}"
      - "${OVERLEAF_DOMAIN}:${EXTRA_IP}"
    volumes:
      - ${TOOLKIT_DIR}/config/caddy-ca.pem:/etc/ssl/certs/caddy-ca.pem:ro
YAML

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

TEX_IMG="$(sed -n 's/^TEX_LIVE_DOCKER_IMAGE=//p' "$TOOLKIT_DIR/config/variables.env" 2>/dev/null | tail -n1 || true)"
if [ -n "$TEX_IMG" ] && ! docker image inspect "$TEX_IMG" >/dev/null 2>&1; then
  docker pull "$TEX_IMG"
fi

(cd "$TOOLKIT_DIR" && bin/up -d)

# 4. Start GitLab CE (extra_hosts jest już w gitlab/docker-compose.yml)
mkdir -p "$GITLAB_DIR"
if [ "$GITLAB_DIR" != "$REPO_DIR/gitlab" ]; then
  cp "$REPO_DIR/gitlab/docker-compose.yml" "$GITLAB_DIR/docker-compose.yml"
fi
OLD_GL_ID="$(docker inspect -f '{{.Id}}' gitlab 2>/dev/null || true)"
(cd "$GITLAB_DIR" && docker compose --env-file "$ENV_FILE" up -d)
NEW_GL_ID="$(docker inspect -f '{{.Id}}' gitlab 2>/dev/null || true)"
if [ "$CA_CHANGED" -eq 1 ] && [ -n "$OLD_GL_ID" ] && [ "$OLD_GL_ID" = "$NEW_GL_ID" ]; then
  docker exec gitlab gitlab-ctl reconfigure
fi

# 5. Inicjalizacja GitLaba (token API do deploy.env, allowlista webhooków, System Hook)
"$REPO_DIR/scripts/bootstrap.sh"

# 6. Start mostka Overleaf <-> GitLab (po zapisaniu GITLAB_API_TOKEN w deploy.env)
rm -f "$REPO_DIR/bridge/.env"
(cd "$REPO_DIR/bridge" && docker compose --env-file "$ENV_FILE" up -d --build)

# 7. Konfiguracja SSO (Keycloak OIDC)
if [ -n "${UNIV_IDP_DISCOVERY_URL:-}" ] && [ -x "$REPO_DIR/scripts/connect-university-cas.sh" ]; then
    "$REPO_DIR/scripts/connect-university-cas.sh"
else
    echo "Pominięto konfigurację zewnętrznego IdP (brak UNIV_IDP_DISCOVERY_URL)."
fi

( crontab -l 2>/dev/null | grep -v 'scripts/backup.sh' ; \
  echo "30 2 * * * $REPO_DIR/scripts/backup.sh >> $HOME/backup.log 2>&1" ) | crontab -

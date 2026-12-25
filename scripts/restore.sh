#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Użycie: $0 <ścieżka_do_katalogu_kopii> [--ip <NOWE_IP_HOSTA>]" >&2
  exit 1
fi

BACKUP_DIR="$(cd "$1" && pwd)"
shift
NEW_IP=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ip)
      NEW_IP="${2:?Brak wartości dla --ip}"
      shift 2
      ;;
    *)
      echo "Nieznana opcja: $1" >&2
      exit 1
      ;;
  esac
done

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
GITLAB_DIR="${GITLAB_DIR:-$REPO_DIR/gitlab}"
HELPER_IMAGE="${HELPER_IMAGE:-alpine}"
ENV_FILE="$REPO_DIR/deploy.env"

for req in caddy-data.tgz keycloak-data.tgz overleaf.tgz bridge-data.tgz gitlab.rb gitlab-secrets.json deploy.env; do
  if [[ ! -f "$BACKUP_DIR/$req" ]]; then
    echo "BŁĄD: brak wymaganego pliku $BACKUP_DIR/$req" >&2
    exit 1
  fi
done
GL_TAR="$(find "$BACKUP_DIR" -maxdepth 1 -name '*_gitlab_backup.tar' | head -n1)"
[[ -n "$GL_TAR" ]] || { echo "BŁĄD: brak pliku *_gitlab_backup.tar w $BACKUP_DIR" >&2; exit 1; }
GL_BACKUP_ID="$(basename "$GL_TAR" _gitlab_backup.tar)"

echo "==> [1/6] Odtwarzanie deploy.env i sekretów..."
cp "$BACKUP_DIR/deploy.env" "$ENV_FILE"
chmod 600 "$ENV_FILE"
if [[ -f "$BACKUP_DIR/.gitlab-admin-token" ]]; then
  cp "$BACKUP_DIR/.gitlab-admin-token" "$REPO_DIR/.gitlab-admin-token"
  chmod 600 "$REPO_DIR/.gitlab-admin-token"
fi
if [[ -n "$NEW_IP" ]]; then
  sed -i "s/^PUBLIC_HOST=.*/PUBLIC_HOST=${NEW_IP}/" "$ENV_FILE"
  if grep -q '^EXTRA_HOSTS_IP=' "$ENV_FILE"; then
    sed -i "s/^EXTRA_HOSTS_IP=.*/EXTRA_HOSTS_IP=${NEW_IP}/" "$ENV_FILE"
  else
    echo "EXTRA_HOSTS_IP=${NEW_IP}" >> "$ENV_FILE"
  fi
fi
set -a; . "$ENV_FILE"; set +a
EXTRA_IP="${EXTRA_HOSTS_IP:-${PUBLIC_HOST:-}}"
[[ -n "$EXTRA_IP" ]] || { echo "BŁĄD: ustaw PUBLIC_HOST lub EXTRA_HOSTS_IP w deploy.env (lub użyj --ip)." >&2; exit 1; }

echo "==> [2/6] Odtwarzanie Caddy (caddy-data.tgz PRZED startem)..."
(cd "$REPO_DIR/caddy" && docker compose --env-file "$ENV_FILE" up --no-start)
gunzip -c "$BACKUP_DIR/caddy-data.tgz" | docker cp - caddy-proxy:/data/
(cd "$REPO_DIR/caddy" && docker compose --env-file "$ENV_FILE" start)

for _ in $(seq 1 30); do
  docker exec caddy-proxy test -f /data/caddy/pki/authorities/local/root.crt 2>/dev/null && break
  sleep 1
done
CA_TMP="$(mktemp)"
docker exec caddy-proxy cat /data/caddy/pki/authorities/local/root.crt > "$CA_TMP"
sudo cp "$CA_TMP" /usr/local/share/ca-certificates/caddy-local.crt
sudo update-ca-certificates
sudo mkdir -p "$GITLAB_DIR/config/trusted-certs"
sudo cp "$CA_TMP" "$GITLAB_DIR/config/trusted-certs/caddy-ca.crt"
sudo chmod 644 "$GITLAB_DIR/config/trusted-certs/caddy-ca.crt"

echo "==> [3/6] Odtwarzanie Keycloak (keycloak-data.tgz)..."
(cd "$REPO_DIR/keycloak" && docker compose --env-file "$ENV_FILE" up --no-start)
KC_VOL="$(docker inspect keycloak --format '{{range .Mounts}}{{if eq .Destination "/opt/keycloak/data"}}{{.Name}}{{end}}{{end}}')"
[[ -n "$KC_VOL" ]] || { echo "BŁĄD: brak wolumenu /opt/keycloak/data dla keycloak" >&2; exit 1; }
docker run --rm -v "$KC_VOL":/d -v "$BACKUP_DIR":/b:ro "$HELPER_IMAGE" sh -c \
  'rm -rf /d/* && tar -xzf /b/keycloak-data.tgz -C /d && chown -R 1000:0 /d'
(cd "$REPO_DIR/keycloak" && docker compose --env-file "$ENV_FILE" start)

echo "==> [4/6] Odtwarzanie Overleaf (overleaf.tgz + TeX Live)..."
mkdir -p "$TOOLKIT_DIR"
if [[ ! -x "$TOOLKIT_DIR/bin/up" ]]; then
  TOOLKIT_REF="$(awk '/Toolkit:/ {print $3}' "$REPO_DIR/docs/versions.md" 2>/dev/null || true)"
  git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
  git -C "$TOOLKIT_DIR" checkout "${TOOLKIT_REF:-master}"
fi
sudo tar --numeric-owner -xzf "$BACKUP_DIR/overleaf.tgz" -C "$TOOLKIT_DIR"
sudo mkdir -p "$TOOLKIT_DIR/data/overleaf/data/compiles"
if [[ -d "$TOOLKIT_DIR/data/overleaf/data/cache" ]]; then
  sudo chown --reference="$TOOLKIT_DIR/data/overleaf/data/cache" "$TOOLKIT_DIR/data/overleaf/data/compiles"
else
  sudo chown 33:33 "$TOOLKIT_DIR/data/overleaf/data/compiles"
fi
cp -f "$CA_TMP" "$TOOLKIT_DIR/config/caddy-ca.pem"
chmod 644 "$TOOLKIT_DIR/config/caddy-ca.pem"
rm -f "$CA_TMP"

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

TEX_IMG="$(sed -n 's/^TEX_LIVE_DOCKER_IMAGE=//p' "$TOOLKIT_DIR/config/variables.env" 2>/dev/null | tail -n1 || true)"
if [[ -n "$TEX_IMG" ]] && ! docker image inspect "$TEX_IMG" >/dev/null 2>&1; then
  docker pull "$TEX_IMG"
fi
(cd "$TOOLKIT_DIR" && bin/up -d)

echo "==> [5/6] Odtwarzanie GitLab CE..."
sudo mkdir -p "$GITLAB_DIR/config" "$GITLAB_DIR/data/backups"
sudo cp "$BACKUP_DIR/gitlab.rb" "$GITLAB_DIR/config/gitlab.rb"
sudo cp "$BACKUP_DIR/gitlab-secrets.json" "$GITLAB_DIR/config/gitlab-secrets.json"
sudo cp "$GL_TAR" "$GITLAB_DIR/data/backups/"
sudo chmod 644 "$GITLAB_DIR/data/backups/$(basename "$GL_TAR")"
(cd "$GITLAB_DIR" && docker compose --env-file "$ENV_FILE" up -d)

echo "Czekam na GitLab (healthy)..."
for _ in $(seq 1 90); do
  [[ "$(docker inspect -f '{{.State.Health.Status}}' gitlab 2>/dev/null || true)" == "healthy" ]] && break
  sleep 10
done
[[ "$(docker inspect -f '{{.State.Health.Status}}' gitlab 2>/dev/null || true)" == "healthy" ]] \
  || { echo "BŁĄD: GitLab nie osiągnął statusu healthy" >&2; exit 1; }

docker exec gitlab gitlab-ctl stop puma || true
docker exec gitlab gitlab-ctl stop sidekiq || true
docker exec gitlab gitlab-backup restore BACKUP="$GL_BACKUP_ID" FORCE=yes
docker exec gitlab gitlab-ctl reconfigure
docker exec gitlab gitlab-ctl restart
"$REPO_DIR/scripts/bootstrap.sh"

echo "==> [6/6] Odtwarzanie mostka (bridge-data.tgz)..."
rm -f "$REPO_DIR/bridge/.env"
(cd "$REPO_DIR/bridge" && docker compose --env-file "$ENV_FILE" up --no-start --build)
BRIDGE_VOL="$(docker inspect overleaf-gitlab-bridge --format '{{range .Mounts}}{{if eq .Destination "/var/lib/bridge"}}{{.Name}}{{end}}{{end}}')"
[[ -n "$BRIDGE_VOL" ]] || { echo "BŁĄD: brak wolumenu /var/lib/bridge dla overleaf-gitlab-bridge" >&2; exit 1; }
docker run --rm -v "$BRIDGE_VOL":/d -v "$BACKUP_DIR":/b:ro "$HELPER_IMAGE" sh -c \
  'rm -rf /d/* && tar -xzf /b/bridge-data.tgz -C /d'
(cd "$REPO_DIR/bridge" && docker compose --env-file "$ENV_FILE" start)

echo ""
echo "Gotowe! Odtwarzanie z $BACKUP_DIR zakończone."
echo "Szybka weryfikacja:"
echo "  curl -s http://127.0.0.1:${BRIDGE_PORT:-8090}/health"
echo "  docker exec caddy-proxy cat /data/caddy/pki/authorities/local/root.crt | openssl x509 -noout -fingerprint -sha256"

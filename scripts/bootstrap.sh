#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
ENV_FILE="$REPO_DIR/deploy.env"
set -a; . "$ENV_FILE"; set +a
TOKEN_FILE="$REPO_DIR/.gitlab-admin-token"

echo "Czekam na GitLab (do 15 min)..."
status=""
for i in $(seq 1 90); do
  status="$(docker inspect -f '{{.State.Health.Status}}' gitlab 2>/dev/null || true)"
  [ "$status" = "healthy" ] && break
  sleep 10
done
[ "$status" = "healthy" ] || { echo "GitLab nie osiągnął statusu healthy" >&2; exit 1; }

# 1. Token API konta root (tworzony raz, zapisany lokalnie i wpisany do deploy.env)
if [ ! -s "$TOKEN_FILE" ]; then
  GL_TOKEN="glpat-$(openssl rand -hex 12)"
  docker exec gitlab gitlab-rails runner "
    u = User.find_by_username('root')
    t = u.personal_access_tokens.build(name: 'bootstrap', scopes: [:api], expires_at: 365.days.from_now)
    t.set_token('${GL_TOKEN}')
    t.save!
  "
  echo "$GL_TOKEN" > "$TOKEN_FILE"
  chmod 600 "$TOKEN_FILE"
fi

API_TOKEN="$(cat "$TOKEN_FILE")"
grep -q '^GITLAB_API_TOKEN=' "$ENV_FILE" \
  && sed -i "s|^GITLAB_API_TOKEN=.*|GITLAB_API_TOKEN=${API_TOKEN}|" "$ENV_FILE" \
  || echo "GITLAB_API_TOKEN=${API_TOKEN}" >> "$ENV_FILE"

GITLAB_PORT="${GITLAB_PORT:-8929}"
BRIDGE_PORT="${BRIDGE_PORT:-8090}"
GITLAB_API="http://127.0.0.1:${GITLAB_PORT}/api/v4"
HOOK_URL="http://overleaf-gitlab-bridge:${BRIDGE_PORT}/webhook/gitlab"

# 2. Zezwól na webhooki oraz system hooki w sieci wewnętrznej Dockera
curl -fsS --retry 30 --retry-connrefused --retry-delay 10 \
  --request PUT --header "PRIVATE-TOKEN: ${API_TOKEN}" \
  "${GITLAB_API}/application/settings?allow_local_requests_from_web_hooks_and_services=true&allow_local_requests_from_system_hooks=true" >/dev/null
echo "GitLab: ustawienia sieciowe dla webhooków i system hooków zapisane."

# 3. Utwórz globalny System Hook (jeśli jeszcze nie istnieje)
EXISTING_HOOKS="$(curl -fsS --header "PRIVATE-TOKEN: ${API_TOKEN}" "${GITLAB_API}/hooks")"
if echo "$EXISTING_HOOKS" | grep -qF "$HOOK_URL"; then
  echo "GitLab: globalny System Hook już istnieje."
else
  curl -fsS --request POST --header "PRIVATE-TOKEN: ${API_TOKEN}" \
    --data-urlencode "url=${HOOK_URL}" \
    --data "push_events=true" \
    --data "enable_ssl_verification=false" \
    --data-urlencode "token=${WEBHOOK_SECRET}" \
    "${GITLAB_API}/hooks" >/dev/null
  echo "GitLab: utworzono globalny System Hook dla wszystkich repozytoriów."
fi

# 4. Konto administratora Overleafa (opcjonalne przy logowaniu przez OIDC/CAS)
(cd "$TOOLKIT_DIR" && bin/docker-compose exec -T sharelatex /bin/bash -c \
  "cd /overleaf/services/web; node modules/server-ce-scripts/scripts/create-user --admin --email='${OVERLEAF_ADMIN_EMAIL}'") \
  || echo "Overleaf: konto admina już istnieje lub pominięto."
echo "Gotowe. Token API zapisany w deploy.env, hasło roota GitLaba w deploy.env."

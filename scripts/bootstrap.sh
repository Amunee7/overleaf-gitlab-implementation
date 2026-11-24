#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
set -a; . "$REPO_DIR/deploy.env"; set +a
TOKEN_FILE="$REPO_DIR/.gitlab-admin-token"

echo "Czekam na GitLab (do 15 min)..."
status=""
for i in $(seq 1 90); do
  status="$(docker inspect -f '{{.State.Health.Status}}' gitlab 2>/dev/null || true)"
  [ "$status" = "healthy" ] && break
  sleep 10
done
[ "$status" = "healthy" ] || { echo "GitLab nie osiągnął statusu healthy" >&2; exit 1; }

# Token API konta root (tworzony raz, zapisany lokalnie, poza repozytorium)
if [ ! -s "$TOKEN_FILE" ]; then
  GL_TOKEN="$(openssl rand -hex 10)"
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
GITLAB_API="http://${PUBLIC_HOST}:${GITLAB_PORT}/api/v4"
HOOK_URL="http://${PUBLIC_HOST}:${BRIDGE_PORT}/webhook/gitlab"

# 1. Zezwól na webhooki oraz system hooki do sieci lokalnej
curl -fsS --retry 30 --retry-connrefused --retry-delay 10 \
  --request PUT --header "PRIVATE-TOKEN: ${API_TOKEN}" \
  "${GITLAB_API}/application/settings?allow_local_requests_from_web_hooks_and_services=true&allow_local_requests_from_system_hooks=true" >/dev/null
echo "GitLab: ustawienia sieciowe dla webhooków i system hooków zapisane."

# 2. Utwórz globalny System Hook (jeśli jeszcze nie istnieje)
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

# Konto administratora Overleafa (jeśli istnieje, polecenie zgłosi błąd i idziemy dalej)
(cd "$TOOLKIT_DIR" && bin/docker-compose exec -T sharelatex /bin/bash -c \
  "cd /overleaf/services/web; node modules/server-ce-scripts/scripts/create-user --admin --email='${OVERLEAF_ADMIN_EMAIL}'") \
  || echo "Overleaf: nie utworzono admina (może już istnieje)."
echo "Gotowe. Link aktywacyjny Overleafa jest powyżej. Hasło roota GitLaba: w deploy.env."

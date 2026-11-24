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

# Zezwól na webhooki do sieci lokalnej (zastępuje klikanie w Admin Area)
curl -fsS --retry 30 --retry-connrefused --retry-delay 10 --request PUT --header "PRIVATE-TOKEN: $(cat "$TOKEN_FILE")" \
  "http://${PUBLIC_HOST}:${GITLAB_PORT}/api/v4/application/settings?allow_local_requests_from_web_hooks_and_services=true" >/dev/null
echo "GitLab: ustawienie sieci webhooków zapisane."

# Konto administratora Overleafa (jeśli istnieje, polecenie zgłosi błąd i idziemy dalej)
(cd "$TOOLKIT_DIR" && bin/docker-compose exec -T sharelatex /bin/bash -c \
  "cd /overleaf/services/web; node modules/server-ce-scripts/scripts/create-user --admin --email='${OVERLEAF_ADMIN_EMAIL}'") \
  || echo "Overleaf: nie utworzono admina (może już istnieje)."
echo "Gotowe. Link aktywacyjny Overleafa jest powyżej. Hasło roota GitLaba: w deploy.env."

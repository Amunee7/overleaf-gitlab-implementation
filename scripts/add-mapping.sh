#!/usr/bin/env bash
# Użycie: OVERLEAF_GIT_TOKEN=... scripts/add-mapping.sh ID_PROJEKTU_OVERLEAF sciezka/repo_w_gitlabie
# Projekt w GitLabie musi już istnieć (pusty, bez README).
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
set -a; . "$REPO_DIR/deploy.env"; set +a
export GL_TOKEN="$(cat "$REPO_DIR/.gitlab-admin-token")"
export OL_ID="$1" GL_PATH="$2"
: "${OVERLEAF_GIT_TOKEN:?ustaw OVERLEAF_GIT_TOKEN}"
export OVERLEAF_GIT_TOKEN

BODY="$(python3 - <<'PY'
import json, os
h = os.environ["PUBLIC_HOST"]
print(json.dumps({
  "id": os.environ["OL_ID"],
  "overleaf_url": f"http://git:{os.environ['OVERLEAF_GIT_TOKEN']}@{h}/git/{os.environ['OL_ID']}",
  "gitlab_url": f"http://oauth2:{os.environ['GL_TOKEN']}@{h}:{os.environ['GITLAB_PORT']}/{os.environ['GL_PATH']}.git",
}))
PY
)"
curl -fsS -X POST "http://${PUBLIC_HOST}:${BRIDGE_PORT}/mappings" -H 'Content-Type: application/json' -d "$BODY"
echo

PROJ="$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$GL_PATH")"
curl -fsS -X POST -H "PRIVATE-TOKEN: $GL_TOKEN" \
  --data-urlencode "url=http://${PUBLIC_HOST}:${BRIDGE_PORT}/webhook/gitlab" \
  --data "push_events=true" --data "enable_ssl_verification=false" \
  --data-urlencode "token=${WEBHOOK_SECRET}" \
  "http://${PUBLIC_HOST}:${GITLAB_PORT}/api/v4/projects/${PROJ}/hooks" >/dev/null
echo "Webhook utworzony."

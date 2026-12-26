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

curl -fsS -X POST -H "X-Gitlab-Token: ${WEBHOOK_SECRET:-}" "http://127.0.0.1:${BRIDGE_PORT}/mappings" \
  -H 'Content-Type: application/json' -d "$BODY"
echo
echo "Mapowanie zarejestrowane (obsługiwane przez globalny System Hook)."

#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"

mkdir -p "$REPO_DIR/overleaf/config" "$REPO_DIR/docs"
cp "$TOOLKIT_DIR/config/overleaf.rc" "$REPO_DIR/overleaf/config/overleaf.rc"
cp "$TOOLKIT_DIR/config/version" "$REPO_DIR/overleaf/config/version"
cp "$TOOLKIT_DIR/config/docker-compose.override.yml" "$REPO_DIR/overleaf/config/docker-compose.override.yml"
sed -E 's/^([A-Za-z0-9_]*(PASS|SECRET|TOKEN|KEY)[A-Za-z0-9_]*)=.*/\1=CHANGE_ME/' \
  "$TOOLKIT_DIR/config/variables.env" > "$REPO_DIR/overleaf/config/variables.env.example"

{
  echo "# Wersje (generowane przez scripts/pull-config.sh)"
  echo "- Toolkit: $(git -C "$TOOLKIT_DIR" rev-parse HEAD)"
  echo "- Obraz Overleaf: $(awk '/image:/ {print $2}' "$REPO_DIR/overleaf/config/docker-compose.override.yml")"
  echo "- Obraz GitLab (działający): $(docker inspect -f '{{.Config.Image}}' gitlab 2>/dev/null || echo brak)"
} > "$REPO_DIR/docs/versions.md"

git -C "$REPO_DIR" status --short

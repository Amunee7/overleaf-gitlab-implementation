#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
TOOLKIT_REF="${TOOLKIT_REF:-master}"   # po pierwszym wdrożeniu wpisz hash z docs/versions.md
GITLAB_DIR="${GITLAB_DIR:-$HOME/gitlab}"

sudo apt-get update
sudo apt-get install -y git docker.io docker-compose-v2
sudo usermod -aG docker "$USER"
docker ps >/dev/null 2>&1 || { echo "Wyloguj się i zaloguj ponownie, potem uruchom skrypt jeszcze raz."; exit 1; }

[ -d "$TOOLKIT_DIR" ] || git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
git -C "$TOOLKIT_DIR" checkout "$TOOLKIT_REF"
[ -f "$TOOLKIT_DIR/config/overleaf.rc" ] || (cd "$TOOLKIT_DIR" && bin/init)

cp "$REPO_DIR/overleaf/config/overleaf.rc" "$TOOLKIT_DIR/config/overleaf.rc"
cp "$REPO_DIR/overleaf/config/version" "$TOOLKIT_DIR/config/version"
cp "$REPO_DIR/overleaf/config/docker-compose.override.yml" "$TOOLKIT_DIR/config/docker-compose.override.yml"
cp "$REPO_DIR/overleaf/config/variables.env.example" "$TOOLKIT_DIR/config/variables.env"
echo "UZUPEŁNIJ sekrety w $TOOLKIT_DIR/config/variables.env (wartości CHANGE_ME)."

(cd "$TOOLKIT_DIR" && bin/up -d)

mkdir -p "$GITLAB_DIR"
cp "$REPO_DIR/gitlab/docker-compose.yml" "$GITLAB_DIR/docker-compose.yml"
(cd "$GITLAB_DIR" && docker compose up -d)

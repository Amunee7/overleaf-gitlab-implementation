#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
TOOLKIT_REF="${TOOLKIT_REF:-master}"
GITLAB_DIR="${GITLAB_DIR:-$HOME/gitlab}"

sudo apt-get update
sudo apt-get install -y git docker.io docker-compose-v2 python3
sudo usermod -aG docker "$USER"
docker ps >/dev/null 2>&1 || { echo "Wyloguj się i zaloguj ponownie, potem uruchom skrypt jeszcze raz."; exit 1; }

if [ -d "$TOOLKIT_DIR" ] && [ ! -x "$TOOLKIT_DIR/bin/init" ]; then
    echo "BŁĄD: $TOOLKIT_DIR istnieje, ale to nie jest Overleaf Toolkit (brak bin/init)." >&2
    echo "Zmień nazwę tego katalogu albo ustaw TOOLKIT_DIR na inną ścieżkę." >&2
    exit 1
fi

[ -d "$TOOLKIT_DIR" ] || git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
git -C "$TOOLKIT_DIR" checkout "$TOOLKIT_REF"
[ -f "$TOOLKIT_DIR/config/overleaf.rc" ] || (cd "$TOOLKIT_DIR" && bin/init)

cp "$REPO_DIR/overleaf/config/overleaf.rc" "$TOOLKIT_DIR/config/overleaf.rc"
cp "$REPO_DIR/overleaf/config/version" "$TOOLKIT_DIR/config/version"
cp "$REPO_DIR/overleaf/config/docker-compose.override.yml" "$TOOLKIT_DIR/config/docker-compose.override.yml"
cp "$REPO_DIR/overleaf/config/variables.env.example" "$TOOLKIT_DIR/config/variables.env"

if grep -q '=CHANGE_ME' "$TOOLKIT_DIR/config/variables.env"; then
    echo "Generowanie losowych sekretów w variables.env..."
    python3 -c '
import secrets, sys
path = sys.argv[1]
with open(path, "r") as f:
    lines = f.readlines()
with open(path, "w") as f:
    for line in lines:
        if "=CHANGE_ME" in line:
            key = line.split("=")[0]
            f.write(f"{key}={secrets.token_hex(32)}\n")
        else:
            f.write(line)
' "$TOOLKIT_DIR/config/variables.env"
fi

(cd "$TOOLKIT_DIR" && bin/up -d)

mkdir -p "$GITLAB_DIR"
cp "$REPO_DIR/gitlab/docker-compose.yml" "$GITLAB_DIR/docker-compose.yml"
(cd "$GITLAB_DIR" && docker compose up -d)

if [ -f "$REPO_DIR/bridge/docker-compose.yml" ]; then
    (cd "$REPO_DIR/bridge" && docker compose up -d --build)
fi

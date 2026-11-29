#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
GITLAB_DIR="${GITLAB_DIR:-$HOME/gitlab}"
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
if [ "$OVERLEAF_ADMIN_EMAIL" = "CHANGE_ME" ]; then
  echo "Ustaw OVERLEAF_ADMIN_EMAIL w $ENV_FILE i uruchom skrypt ponownie." >&2
  exit 1
fi

if [ -d "$TOOLKIT_DIR" ] && [ ! -x "$TOOLKIT_DIR/bin/init" ]; then
  echo "BŁĄD: $TOOLKIT_DIR istnieje, ale to nie jest Overleaf Toolkit (brak bin/init)." >&2
  exit 1
fi
[ -d "$TOOLKIT_DIR" ] || git clone https://github.com/overleaf/toolkit.git "$TOOLKIT_DIR"
git -C "$TOOLKIT_DIR" checkout "$TOOLKIT_REF"
[ -f "$TOOLKIT_DIR/config/overleaf.rc" ] || (cd "$TOOLKIT_DIR" && bin/init)

for f in overleaf.rc version docker-compose.override.yml; do
  cp "$REPO_DIR/overleaf/config/$f" "$TOOLKIT_DIR/config/$f"
done

# variables.env: szablon + losowe sekrety tylko przy pierwszej instalacji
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

(cd "$TOOLKIT_DIR" && bin/up -d)

mkdir -p "$GITLAB_DIR"
cp "$REPO_DIR/gitlab/docker-compose.yml" "$GITLAB_DIR/docker-compose.yml"
cp "$ENV_FILE" "$GITLAB_DIR/.env"
(cd "$GITLAB_DIR" && docker compose up -d)

cp "$ENV_FILE" "$REPO_DIR/bridge/.env"
(cd "$REPO_DIR/bridge" && docker compose up -d --build)

cp "$ENV_FILE" "$REPO_DIR/cas/.env"
(cd "$REPO_DIR/cas" && docker compose up -d --build)

"$REPO_DIR/scripts/bootstrap.sh"

( crontab -l 2>/dev/null | grep -v 'scripts/backup.sh' ; \
  echo "30 2 * * * $REPO_DIR/scripts/backup.sh >> $HOME/backup.log 2>&1" ) | crontab -

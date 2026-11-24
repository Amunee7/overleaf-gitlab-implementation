#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
GITLAB_DIR="${GITLAB_DIR:-$HOME/gitlab}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups}"
TS="$(date +%F_%H%M)"
DEST="$BACKUP_ROOT/$TS"
mkdir -p "$DEST"

# GitLab: repozytoria i baza + sekrety/konfiguracja
docker exec -t gitlab gitlab-backup create BACKUP="$TS"
sudo cp "$GITLAB_DIR/data/backups/${TS}_gitlab_backup.tar" "$DEST/"
sudo cp "$GITLAB_DIR/config/gitlab-secrets.json" "$GITLAB_DIR/config/gitlab.rb" "$DEST/"

# Overleaf: kopia "na zimno" (krótka przerwa), bez cache kompilacji
(cd "$TOOLKIT_DIR" && bin/stop)
sudo tar -czf "$DEST/overleaf.tgz" --exclude='data/overleaf/data/compiles' -C "$TOOLKIT_DIR" data config
(cd "$TOOLKIT_DIR" && bin/up -d)

# Most: wolumen z mapowaniami
VOL="$(docker volume ls -q | grep 'bridge_data$' | head -1)"
docker run --rm -v "$VOL":/d -v "$DEST":/b alpine tar -czf /b/bridge-data.tgz -C /d .

# Sekrety wdrożenia (poza repozytorium)
cp "$REPO_DIR/deploy.env" "$REPO_DIR/.gitlab-admin-token" "$DEST/" 2>/dev/null || true

sudo chown -R "$USER": "$DEST"
chmod -R go-rwx "$DEST"
find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +14 -exec rm -rf {} +
echo "Kopia: $DEST"

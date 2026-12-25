#!/usr/bin/env bash
set -euo pipefail
umask 077

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLKIT_DIR="${TOOLKIT_DIR:-$HOME/overleaf-toolkit}"
GITLAB_DIR="${GITLAB_DIR:-$HOME/gitlab}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups}"
BACKUP_OWNER="${BACKUP_OWNER:-${USER:-$(id -un)}}"
HELPER_IMAGE="${HELPER_IMAGE:-alpine}"
KEYCLOAK_CONTAINER="${KEYCLOAK_CONTAINER:-keycloak}"
BRIDGE_CONTAINER="${BRIDGE_CONTAINER:-overleaf-gitlab-bridge}"
CADDY_CONTAINER="${CADDY_CONTAINER:-caddy-proxy}"

TS="$(date +%F_%H%M%S)"
DEST="$BACKUP_ROOT/$TS"
mkdir -p "$DEST"

OVERLEAF_STOPPED=0
BRIDGE_STOPPED=0
KEYCLOAK_STOPPED=0
CADDY_STOPPED=0

cleanup() {
    if [[ "$OVERLEAF_STOPPED" -eq 1 ]]; then
    docker start mongo >/dev/null || true
    for _ in $(seq 1 30); do
        [[ "$(docker inspect -f '{{.State.Health.Status}}' mongo 2>/dev/null || true)" == "healthy" ]] && break
        sleep 1
    done
    docker start redis git-bridge sharelatex >/dev/null || echo "Błąd: nie udało się uruchomić Overleafa" >&2
    fi
    if [[ "$KEYCLOAK_STOPPED" -eq 1 ]]; then
        docker start "$KEYCLOAK_CONTAINER" >/dev/null || echo "Błąd: nie udało się uruchomić Keycloak" >&2
    fi
    if [[ "$CADDY_STOPPED" -eq 1 ]]; then
        docker start "$CADDY_CONTAINER" >/dev/null || echo "Błąd: nie udało się uruchomić Caddy" >&2
    fi
    if [[ "$BRIDGE_STOPPED" -eq 1 ]]; then
        docker start "$BRIDGE_CONTAINER" >/dev/null || echo "Błąd: nie udało się uruchomić mostka" >&2
    fi
}
trap cleanup EXIT

is_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

# Zatrzymanie mostka, żeby nie modyfikował mappings.json ani nie generował błędów podczas kopii
if is_running "$BRIDGE_CONTAINER"; then
    docker stop "$BRIDGE_CONTAINER" >/dev/null
    BRIDGE_STOPPED=1
fi

# GitLab: repozytoria, baza i konfiguracja (bez -t, aby działało w cronie)
docker exec gitlab gitlab-backup create BACKUP="$TS"
docker cp "gitlab:/var/opt/gitlab/backups/${TS}_gitlab_backup.tar" "$DEST/"
docker exec gitlab rm -f "/var/opt/gitlab/backups/${TS}_gitlab_backup.tar"
docker cp gitlab:/etc/gitlab/gitlab-secrets.json "$DEST/"
docker cp gitlab:/etc/gitlab/gitlab.rb "$DEST/"

# Overleaf: kopia (overleaf, mongo, redis, git-bridge, config)
docker stop sharelatex git-bridge redis mongo >/dev/null
OVERLEAF_STOPPED=1
sudo tar --numeric-owner -czf "$DEST/overleaf.tgz" \
    --exclude='data/overleaf/data/compiles' \
    -C "$TOOLKIT_DIR" data config
docker start mongo >/dev/null
for _ in $(seq 1 30); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' mongo 2>/dev/null || true)" == "healthy" ]] && break
    sleep 1
done
docker start redis git-bridge sharelatex >/dev/null
OVERLEAF_STOPPED=0

# Keycloak: kopia wolumenu keycloak_data (w trybie start-dev zawiera bazę H2)
KC_VOL="$(docker inspect "$KEYCLOAK_CONTAINER" --format '{{range .Mounts}}{{if eq .Destination "/opt/keycloak/data"}}{{.Name}}{{end}}{{end}}')"
if [[ -z "$KC_VOL" ]]; then
    echo "Błąd: nie znaleziono wolumenu /opt/keycloak/data dla kontenera $KEYCLOAK_CONTAINER" >&2
    exit 1
fi
if is_running "$KEYCLOAK_CONTAINER"; then
    docker stop "$KEYCLOAK_CONTAINER" >/dev/null
    KEYCLOAK_STOPPED=1
fi
docker run --rm -v "$KC_VOL":/d:ro -v "$DEST":/b "$HELPER_IMAGE" tar -czf /b/keycloak-data.tgz -C /d .
if [[ "$KEYCLOAK_STOPPED" -eq 1 ]]; then
    docker start "$KEYCLOAK_CONTAINER" >/dev/null
    KEYCLOAK_STOPPED=0
fi

# Mostek: wolumen bridge_data (jednoznaczne wyszukanie wolumenu)
BRIDGE_VOL="$(docker inspect "$BRIDGE_CONTAINER" --format '{{range .Mounts}}{{if eq .Destination "/var/lib/bridge"}}{{.Name}}{{end}}{{end}}' 2>/dev/null || true)"
if [[ -z "$BRIDGE_VOL" ]]; then
    mapfile -t MATCHES < <(docker volume ls -q | grep -E '(^|_)bridge_data$' || true)
    if [[ "${#MATCHES[@]}" -ne 1 ]]; then
        echo "Błąd: oczekiwano dokładnie 1 wolumenu bridge_data, znaleziono: ${#MATCHES[@]}" >&2
        exit 1
    fi
    BRIDGE_VOL="${MATCHES[0]}"
fi
docker run --rm -v "$BRIDGE_VOL":/d:ro -v "$DEST":/b "$HELPER_IMAGE" tar -czf /b/bridge-data.tgz -C /d .

# Caddy: kopia /data/caddy (klucze lokalnego CA, certyfikaty TLS i stan ACME)
if ! docker inspect "$CADDY_CONTAINER" >/dev/null 2>&1; then
    echo "Błąd: nie znaleziono kontenera $CADDY_CONTAINER" >&2
    exit 1
fi
if is_running "$CADDY_CONTAINER"; then
    docker stop "$CADDY_CONTAINER" >/dev/null
    CADDY_STOPPED=1
fi
docker cp "$CADDY_CONTAINER:/data/caddy" - | gzip -c > "$DEST/caddy-data.tgz"
if [[ "$CADDY_STOPPED" -eq 1 ]]; then
    docker start "$CADDY_CONTAINER" >/dev/null
    CADDY_STOPPED=0
fi
if [[ "$BRIDGE_STOPPED" -eq 1 ]]; then
    docker start "$BRIDGE_CONTAINER" >/dev/null
    BRIDGE_STOPPED=0
fi

# Sekrety wdrożenia (poza repozytorium)
for f in "$REPO_DIR/deploy.env" "$REPO_DIR/.gitlab-admin-token"; do
    if [[ -f "$f" ]]; then
        cp "$f" "$DEST/"
    else
        echo "Ostrzeżenie: brak pliku $f" >&2
    fi
done

# Manifest dokładnych obrazów i digestów użytych w chwili wykonania kopii
{
    for c in sharelatex git-bridge mongo redis gitlab keycloak caddy-proxy overleaf-gitlab-bridge; do
        IMG="$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null || echo 'BRAK')"
        IMG_ID="$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null || echo 'BRAK')"
        if [[ "$IMG_ID" != "BRAK" ]]; then
            DIGEST="$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}local{{end}}' "$IMG_ID" 2>/dev/null || echo 'BRAK')"
        else
            DIGEST="BRAK"
        fi
        echo "$c | $IMG | $DIGEST"
    done
    TL_IMG="$(grep -E '^TEX_LIVE_DOCKER_IMAGE=' "$TOOLKIT_DIR/config/variables.env" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
    TL_IMG="${TL_IMG:-texlive/texlive:latest-full}"
    TL_DIGEST="$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}local{{end}}' "$TL_IMG" 2>/dev/null || echo 'BRAK')"
    echo "texlive-sandbox | $TL_IMG | $TL_DIGEST"
} > "$DEST/images.txt"
sudo chown -R "$BACKUP_OWNER": "$DEST"
chmod -R go-rwx "$DEST"
find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +14 -exec rm -rf {} +
echo "Kopia: $DEST"

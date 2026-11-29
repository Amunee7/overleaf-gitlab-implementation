#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-$HOME/overleaf-gitlab-deploy}"
ENV_FILE="${DEPLOY_DIR}/deploy.env"
REALM="prz"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[BŁĄD] Brak pliku ${ENV_FILE}. Skopiuj deploy.env.example do deploy.env i uzupełnij zmienne." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

SSO_BROKER_DOMAIN="${SSO_BROKER_DOMAIN:-}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-}"
UNIV_IDP_ALIAS="${UNIV_IDP_ALIAS:-university-cas}"
UNIV_IDP_PROTOCOL="${UNIV_IDP_PROTOCOL:-oidc}"
UNIV_IDP_DISCOVERY_URL="${UNIV_IDP_DISCOVERY_URL:-}"
UNIV_IDP_CLIENT_ID="${UNIV_IDP_CLIENT_ID:-}"
UNIV_IDP_CLIENT_SECRET="${UNIV_IDP_CLIENT_SECRET:-}"
UNIV_FORCE_REDIRECT="${UNIV_FORCE_REDIRECT:-true}"

missing=()
[[ -z "$SSO_BROKER_DOMAIN" ]] && missing+=("SSO_BROKER_DOMAIN")
[[ -z "$KEYCLOAK_ADMIN_PASSWORD" ]] && missing+=("KEYCLOAK_ADMIN_PASSWORD")
[[ -z "$UNIV_IDP_DISCOVERY_URL" ]] && missing+=("UNIV_IDP_DISCOVERY_URL")
[[ -z "$UNIV_IDP_CLIENT_ID" ]] && missing+=("UNIV_IDP_CLIENT_ID")
[[ -z "$UNIV_IDP_CLIENT_SECRET" ]] && missing+=("UNIV_IDP_CLIENT_SECRET")

if (( ${#missing[@]} > 0 )); then
  echo "[BŁĄD] Uzupełnij w ${ENV_FILE} wymagane zmienne: ${missing[*]}" >&2
  exit 1
fi

KEYCLOAK_DC="${DEPLOY_DIR}/keycloak/docker-compose.yml"
if [[ -f "$KEYCLOAK_DC" ]]; then
  sed -i -E "s|^([[:space:]]*KC_HOSTNAME:[[:space:]]*).*|\1\"https://${SSO_BROKER_DOMAIN}\"|" "$KEYCLOAK_DC"
  docker compose -f "$KEYCLOAK_DC" up -d
fi

if ! docker ps --format '{{.Names}}' | grep -qx 'keycloak'; then
  echo "[BŁĄD] Kontener 'keycloak' nie jest uruchomiony." >&2
  exit 1
fi

KCADM="docker exec -i keycloak /opt/keycloak/bin/kcadm.sh"

echo "==> [1/4] Oczekiwanie na gotowość API Keycloak i logowanie administratora..."
for _ in $(seq 1 30); do
  if $KCADM config credentials \
    --server http://localhost:8080 \
    --realm master \
    --user admin \
    --password "${KEYCLOAK_ADMIN_PASSWORD}" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

echo "==> [2/4] Pobieranie metadanych OIDC z ${UNIV_IDP_DISCOVERY_URL}..."
META_JSON="$(curl -fsSL "$UNIV_IDP_DISCOVERY_URL")"
AUTH_URL="$(python3 -c 'import sys,json; print(json.load(sys.stdin)["authorization_endpoint"])' <<<"$META_JSON")"
TOKEN_URL="$(python3 -c 'import sys,json; print(json.load(sys.stdin)["token_endpoint"])' <<<"$META_JSON")"
USERINFO_URL="$(python3 -c 'import sys,json; print(json.load(sys.stdin).get("userinfo_endpoint",""))' <<<"$META_JSON")"
JWKS_URL="$(python3 -c 'import sys,json; print(json.load(sys.stdin).get("jwks_uri",""))' <<<"$META_JSON")"
ISSUER_URL="$(python3 -c 'import sys,json; print(json.load(sys.stdin)["issuer"])' <<<"$META_JSON")"

echo "==> [3/4] Rejestracja dostawcy tożsamości '${UNIV_IDP_ALIAS}' w realmie '${REALM}'..."
IDP_PAYLOAD=$(cat <<EOF
{
  "alias": "${UNIV_IDP_ALIAS}",
  "displayName": "Centralny System Logowania Uczelni (CAS)",
  "providerId": "${UNIV_IDP_PROTOCOL}",
  "enabled": true,
  "trustEmail": true,
  "storeToken": false,
  "firstBrokerLoginFlowAlias": "first broker login",
  "config": {
    "authorizationUrl": "${AUTH_URL}",
    "tokenUrl": "${TOKEN_URL}",
    "userInfoUrl": "${USERINFO_URL}",
    "jwksUrl": "${JWKS_URL}",
    "issuer": "${ISSUER_URL}",
    "clientId": "${UNIV_IDP_CLIENT_ID}",
    "clientSecret": "${UNIV_IDP_CLIENT_SECRET}",
    "clientAuthMethod": "client_secret_post",
    "defaultScope": "openid profile email",
    "syncMode": "FORCE",
    "useJwksUrl": "true"
  }
}
EOF
)

if $KCADM get "identity-provider/instances/${UNIV_IDP_ALIAS}" -r "${REALM}" >/dev/null 2>&1; then
  echo "$IDP_PAYLOAD" | $KCADM update "identity-provider/instances/${UNIV_IDP_ALIAS}" -r "${REALM}" -f -
else
  echo "$IDP_PAYLOAD" | $KCADM create "identity-provider/instances" -r "${REALM}" -f -
fi

echo "==> [4/4] Konfiguracja przezroczystego przekierowania (bez ekranu pośredniego Keycloak)..."
FBL_EXECS="$($KCADM get "authentication/flows/first%20broker%20login/executions" -r "${REALM}")"
REVIEW_ID="$(python3 -c '
import sys, json
for e in json.load(sys.stdin):
    if e.get("providerId") == "idp-review-profile":
        print(e["id"]); break
' <<<"$FBL_EXECS")"

if [[ -n "$REVIEW_ID" ]]; then
  $KCADM update "authentication/flows/first%20broker%20login/executions" -r "${REALM}" \
    -b "{\"id\":\"${REVIEW_ID}\",\"requirement\":\"DISABLED\"}" >/dev/null
fi

if [[ "$UNIV_FORCE_REDIRECT" == "true" ]]; then
  BROWSER_EXECS="$($KCADM get "authentication/flows/browser/executions" -r "${REALM}")"
  REDIR_INFO="$(python3 -c '
import sys, json
for e in json.load(sys.stdin):
    if e.get("providerId") == "identity-provider-redirector":
        print(e["id"], e.get("authenticationConfig", ""))
        break
' <<<"$BROWSER_EXECS")"

  REDIR_ID="$(awk '{print $1}' <<<"$REDIR_INFO")"
  CONFIG_ID="$(awk '{print $2}' <<<"$REDIR_INFO")"

  if [[ -n "$CONFIG_ID" ]]; then
    $KCADM update "authentication/config/${CONFIG_ID}" -r "${REALM}" \
      -s "alias=${UNIV_IDP_ALIAS}" \
      -s "config.defaultProvider=${UNIV_IDP_ALIAS}" >/dev/null
  elif [[ -n "$REDIR_ID" ]]; then
    $KCADM create "authentication/executions/${REDIR_ID}/config" -r "${REALM}" \
      -s "alias=${UNIV_IDP_ALIAS}" \
      -s "config.defaultProvider=${UNIV_IDP_ALIAS}" >/dev/null
  fi
fi

echo ""
echo "Gotowe. Broker SSO przekierowuje ruch bezpośrednio na uczelniany CAS (${ISSUER_URL})."
echo "Adres zwrotny (Redirect URI) do zarejestrowania po stronie uczelnianego CAS:"
echo "  https://${SSO_BROKER_DOMAIN}/realms/${REALM}/broker/${UNIV_IDP_ALIAS}/endpoint"

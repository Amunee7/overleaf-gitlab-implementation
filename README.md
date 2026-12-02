# Overleaf Extended CE + GitLab CE + Keycloak + Bridge (wdrożenie)

Środowisko pracy zespołowej i edycji dokumentów LaTeX dla uczelni:
- **Caddy** (`caddy:2-alpine`, porty `80`, `443`) – reverse proxy z automatyczną terminacją TLS, nagłówkami `X-Forwarded-*` oraz przekierowaniem ekranu logowania Overleafa (`/login` $\rightarrow$ `/oidc/login`).
- **Keycloak** (port `8085`) – broker tożsamości (OIDC / CAS) zapewniający pojedyncze logowanie (SSO) do Overleafa i GitLaba.
- **Overleaf Extended CE** (`6.3.0-ext-v5.1`) – edytor LaTeX z izolacją kompilacji w kontenerach potomnych (*Sandboxed Compiles*, `texlive/texlive:latest-full`), usługą `git-bridge` oraz przyspieszonym co 1 minutę zrzutem historii (`project-history`).
- **GitLab CE** (port `8929`, SSH `2224`) – centralne repozytorium kodu i kontroli wersji z globalnym System Hookiem.
- **Overleaf-GitLab Bridge** (FastAPI, port `8090`) – w pełni autonomiczny, dwukierunkowy serwis synchronizujący:
  - automatycznie wykrywa nowe projekty w MongoDB Overleafa co 10 s i tworzy dla nich prywatne repozytoria w GitLabie (`<nazwa-projektu>-<id6>`),
  - sam generuje i odświeża tokeny PAT Overleafa (`olp_...` w `oauthAccessTokens`) oraz tokeny impersonacji GitLaba (`write_repository`), dzięki czemu `git push` działa także na chronionych gałęziach `main`,
  - natychmiast odbiera zdarzenia `push` z GitLaba (`/webhook/gitlab`) i scala zmiany z powrotem do Overleafa.

---

## Wymagania maszyny wirtualnej
- Zalecane min. **12 GB RAM** oraz **60 GB** przestrzeni dyskowej. (Na razie brakuje optymalizacji, możliwe jest usunięcie kilku elementów obrazów dockera, szczególnie GitLaba).
- **Rozwiązywanie nazw (środowisko lokalne / labowe):** wpis w `/etc/hosts` na komputerze klienckim wskazujący na IP maszyny wirtualnej dla domen.

---

## Struktura repozytorium
- `caddy/` – konfiguracja reverse proxy (`Caddyfile`) i `docker-compose.yml` dla kontenera `caddy-proxy`.
- `keycloak/` – definicja kontenera brokera tożsamości (`docker-compose.yml`) oraz szablony importu realmu (`import/`).
- `overleaf/config/` – szablony konfiguracji Overleaf Toolkit (`overleaf.rc`, `version`, `docker-compose.override.yml`, `variables.env.example`).
- `gitlab/` – definicja kontenera GitLab CE (`docker-compose.yml`) oraz odwzorowanie domen lokalnych (`docker-compose.override.yml`).
- `bridge/` – kod źródłowy (`main.py`), `Dockerfile`, `requirements.txt` i `docker-compose.yml` serwisu synchronizującego (stan mapowań i tokenów przechowywany trwale w wolumenie `bridge_data`).
- `scripts/` – skrypty automatyzujące wdrożenie i utrzymanie:
  - `init-env.sh` – generuje lokalny plik `deploy.env` z losowymi hasłami i automatycznie wykrytym adresem IP (`PUBLIC_HOST`).
  - `setup.sh` – instalator całego stosu w wymaganej kolejności: uruchamia `caddy-proxy` i eksportuje certyfikat CA do `gitlab/config/trusted-certs/caddy-ca.crt`, instaluje Overleaf Toolkit i ustawia 1-minutowy zrzut `project-history`, uruchamia GitLaba, wywołuje `bootstrap.sh`, buduje `overleaf-gitlab-bridge`, konfiguruje SSO (`connect-university-cas.sh`) oraz dodaje zadanie `cron` dla kopii zapasowych.
  - `bootstrap.sh` – konfiguruje działającą instancję: generuje token API konta `root` (`.gitlab-admin-token` + wpis `GITLAB_API_TOKEN` w `deploy.env`), odblokowuje ruch sieci lokalnej dla hooków, rejestruje **globalny System Hook** w GitLabie oraz tworzy konto administratora w Overleafie.
  - `connect-university-cas.sh` – uruchamia Keycloak i spina uwierzytelnianie OIDC/CAS z Overleafem i GitLabem.
  - `add-mapping.sh` – ręczna rejestracja dodatkowej pary projektów (Overleaf $\leftrightarrow$ GitLab) w API mostka (opcjonalna – nowe projekty są wykrywane automatycznie).
  - `backup.sh` – wykonuje kopię zapasową GitLaba, danych Overleafa (bez cache kompilacji), wolumenu `bridge_data` oraz lokalnych sekretów.
  - `pull-config.sh` – pobiera zmiany z `~/overleaf-toolkit/config/` do repozytorium (maskując sekrety) i aktualizuje `docs/versions.md`.
- `docs/` – dziennik decyzji i zmian (`CHANGELOG.md`) oraz przypięte wersje komponentów (`versions.md`).

---

## Wdrożenie na czystej maszynie (Disaster Recovery)

1. **Przygotuj system i repozytorium**:

   ```bash
   sudo apt-get update && sudo apt-get install -y git docker.io docker-compose-v2
   sudo usermod -aG docker "$USER"

   # Wyloguj się i zaloguj ponownie, aby aktywować grupę docker

   git clone git@github.com:Amunee7/overleaf-gitlab-implementation.git ~/overleaf-gitlab-deploy
   cd ~/overleaf-gitlab-deploy
   ```

2. **Zainicjuj konfigurację środowiska (`deploy.env`):**

   ```bash
   scripts/setup.sh
   ```

   Skrypt utworzy plik `deploy.env` i zatrzyma się w celu uzupełnienia danych administratora i domen. Edytuj plik i ustaw `OVERLEAF_ADMIN_EMAIL` (oraz zweryfikuj `PUBLIC_HOST`, `OVERLEAF_DOMAIN`, `GITLAB_DOMAIN`, `SSO_BROKER_DOMAIN`):

   ```bash
   nano deploy.env
   ```

3. **Uruchom pełną instalację i konfigurację usług:**

   ```bash
   scripts/setup.sh
   ```

   Skrypt automatycznie wyeksportuje certyfikat CA Caddy, pobierze obrazy, poczeka na status `healthy` GitLaba, wygeneruje `GITLAB_API_TOKEN`, zarejestruje globalny System Hook i uruchomi mostek synchronizacji. Hasło startowe konta `root` w GitLabie znajduje się w pliku `deploy.env` (`GITLAB_ROOT_PASSWORD`).


---


### Ręczne uruchomienie lub przeładowanie usług po zmianach

```bash
(cd ~/overleaf-gitlab-deploy/caddy && docker compose up -d)
(cd ~/overleaf-gitlab-deploy/keycloak && docker compose up -d)
(cd ~/overleaf-toolkit && bin/up -d)
(cd ~/overleaf-gitlab-deploy/gitlab && docker compose --env-file ../deploy.env up -d)
(cd ~/overleaf-gitlab-deploy/bridge && docker compose --env-file ../deploy.env up -d --build)
```


### Kopie zapasowe i aktualizacja konfiguracji w repozytorium

```bash
# Ręczne wykonanie kopii zapasowej (automatycznie uruchamiana codziennie o 02:30 przez cron)
~/overleaf-gitlab-deploy/scripts/backup.sh

# Pobranie zmian z ~/overleaf-toolkit/config/ do repozytorium (z maskowaniem sekretów)
cd ~/overleaf-gitlab-deploy && scripts/pull-config.sh && git diff
```

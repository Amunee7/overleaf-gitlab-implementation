# Overleaf – GitLab – Keycloak (Docker)

Samohostowana platforma do wspólnego pisania prac i dokumentów w LaTeX z dwukierunkową synchronizacją projektów między edytorem Overleaf a repozytoriami GitLab, logowaniem SSO przez Keycloak (OIDC/CAS) oraz reverse proxy Caddy (HTTPS).

## Architektura i składowe

* **Caddy** – reverse proxy z automatyczną obsługą TLS (lokalne CA lub publiczne/uczelniane certyfikaty).
* **Overleaf** – edytor LaTeX z kompilacją PDF w izolowanych kontenerach TeX Live oraz usługą `git-bridge`.
* **GitLab CE** – repozytoria Git, historia zmian oraz Global System Hook powiadamiający mostek o nowych commitach.
* **Keycloak** – broker tożsamości (OIDC) umożliwiający integrację z uczelnianym systemem CAS/IdP.
* **overleaf-gitlab-bridge** – mostek dwukierunkowej synchronizacji reagujący na webhooki GitLaba.

## Wymagania

* System Linux (Debian/Ubuntu) z zainstalowanymi pakietami `git`, `docker`, `docker compose`, `python3`, `openssl`, `curl`.
* Dostęp do konta z uprawnieniami `sudo` oraz przynależność do grupy `docker`.
* Wystarczająca ilość miejsca na dysku na bazę GitLaba oraz obraz TeX Live.
* Własne domeny dla usług (lub lokalne wpisy w pliku `hosts` / DNS w środowisku testowym).

## Struktura repozytorium

  caddy/ – konfiguracja reverse proxy (Caddyfile, docker-compose.yml).

  gitlab/ – konfiguracja GitLab CE oraz katalog zaufanych certyfikatów.

  keycloak/ – konfiguracja brokera tożsamości.

  overleaf/ – bazowe szablony konfiguracji dla Overleaf Toolkit.

  bridge/ – kod i definicja kontenera mostka synchronizacji.

  scripts/ – automatyzacja instalacji (setup.sh, init-env.sh, bootstrap.sh), integracji SSO (connect-university-cas.sh), kopii (backup.sh) oraz odtwarzania (restore.sh).

  docs/ – dokumentacja pomocnicza.


## Szybkie wdrożenie

1. **Sklonuj repozytorium:**
   ```bash
   git clone <URL_REPOZYTORIUM> ~/overleaf-gitlab-deploy
   cd ~/overleaf-gitlab-deploy

2. **Przygotuj plik środowiskowy:**

        ./scripts/init-env.sh

3. **Uzupełnij w pliku deploy.env wymagane pola:**

   - OVERLEAF_ADMIN_EMAIL – adres e-mail administratora Overleafa,

   - SSO_BROKER_DOMAIN, GITLAB_DOMAIN, OVERLEAF_DOMAIN – domeny poszczególnych usług,

   - EXTRA_HOSTS_IP – adres IP hosta wyłącznie w lokalnym laboratorium bez DNS (na serwerze z działającym DNS pozostaw puste),

   - opcjonalnie sekcję UNIV_IDP_* do podpięcia uczelnianego CAS/OIDC.

4. **Uruchom instalację:**

        ./scripts/setup.sh

  Skrypt automatycznie uruchomi Caddy, wyeksportuje certyfikat CA dla hosta i kontenerów, skonfiguruje Overleaf Toolkit (wraz z pobraniem obrazu TeX Live), uruchomi GitLab CE, skonfiguruje wąską allowlistę webhooków oraz System Hook (scripts/bootstrap.sh), zbuduje mostek synchronizacji i doda codzienne zadanie backup.sh do crona.

  (Opcjonalnie) Podłącz uczelniany CAS/OIDC:
    Po uzupełnieniu zmiennych UNIV_IDP_* w deploy.env:
    
    ./scripts/connect-university-cas.sh

  Uwaga dotycząca lokalnego CA: przy korzystaniu z wewnętrznego certyfikatu Caddy (tls internal) zaimportuj certyfikat główny (root.crt) do przeglądarki na komputerach klienckich, aby uniknąć ostrzeżeń TLS. W środowisku produkcyjnym z publicznym lub uczelnianym CA ten krok nie jest wymagany.

## Kopia zapasowa i odtwarzanie
### Tworzenie kopii zapasowej

    ./scripts/backup.sh

Kopia zapisywana jest w ~/backups/<DATA_CZAS>/ z restrykcyjnymi uprawnieniami i obejmuje:

  - archiwum GitLaba (*_gitlab_backup.tar), gitlab.rb oraz gitlab-secrets.json,

  - dane i konfigurację Overleafa (overleaf.tgz),

  - wolumen Keycloaka (keycloak-data.tgz),

  - mapowania mostka (bridge-data.tgz),

  - dane i klucze lokalnego CA serwera Caddy (caddy-data.tgz),

  - pliki deploy.env, .gitlab-admin-token oraz manifest obrazów (images.txt).

Kopie starsze niż 14 dni są usuwane automatycznie.
### Odtwarzanie na czystej maszynie

    # Odtwarzanie przy zachowaniu tego samego adresu IP / DNS
    ./scripts/restore.sh ~/backups/<DATA_CZAS>

    # Odtwarzanie z migracją na nowy adres IP hosta
    ./scripts/restore.sh ~/backups/<DATA_CZAS> --ip <NOWE_IP>

Skrypt przywraca usługi w kolejności zależności (Caddy wraz z oryginalnym CA przed startem kontenera → Keycloak → Overleaf i TeX Live → GitLab wraz z rekonfiguracją i bootstrap.sh → mostek synchronizacji).
Utrzymanie i przydatne polecenia
### Status i logi

    
    # Podgląd stanu wszystkich kontenerów
    docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    
    # Logi mostka synchronizacji
    docker logs -f --tail 50 overleaf-gitlab-bridge
    
    # Test gotowości mostka
    curl -s [http://127.0.0.1:8090/health](http://127.0.0.1:8090/health) && echo

### Przeładowanie pojedynczych usług


    # Overleaf
    cd ~/overleaf-toolkit && bin/up -d
    
    # GitLab CE
    cd ~/overleaf-gitlab-deploy/gitlab && docker compose --env-file ../deploy.env up -d
    
    # Mostek synchronizacji
    cd ~/overleaf-gitlab-deploy/bridge && docker compose --env-file ../deploy.env up -d
    
    # Caddy
    cd ~/overleaf-gitlab-deploy/caddy && docker compose --env-file ../deploy.env up -d
    
    # Keycloak
    cd ~/overleaf-gitlab-deploy/keycloak && docker compose --env-file ../deploy.env up -d

### Rekonfiguracja webhooków i allowlisty GitLaba

Jeśli zmieni się sekret webhooka lub trzeba ponownie zweryfikować Global System Hook oraz allowlistę ruchu lokalnego dla kontenera mostka:

    ./scripts/bootstrap.sh

Po zmianie WEBHOOK_SECRET w deploy.env przeładuj kontener mostka, aby wczytał nową wartość:

    cd ~/overleaf-gitlab-deploy/bridge && docker compose --env-file ../deploy.env up -d

### Dodanie mapowania projektu

    ./scripts/add-mapping.sh


  Globalne żądania webhooków do sieci lokalnej pozostają w GitLabie wyłączone – scripts/bootstrap.sh dodaje wyłącznie wąską allowlistę dla kontenera mostka.

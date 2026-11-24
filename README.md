# Overleaf Extended CE + GitLab CE + Bridge (wdrożenie)

Środowisko pracy zespołowej i edycji dokumentów LaTeX dla uczelni:
- **Overleaf Extended CE** (`6.3.0-ext-v5.1`) z izolacją kompilacji w kontenerach potomnych (*Sandboxed Compiles*, `texlive/texlive:latest-full`) oraz usługą `git-bridge`.
- **GitLab CE** (port `8929`, SSH `2224`) jako centralne repozytorium kodu i kontroli wersji.
- **Overleaf-GitLab Bridge** (FastAPI, port `8090`) – dwukierunkowy serwis synchronizujący projekty (cykliczny odczyt z Overleafa co 15 s + natychmiastowy odbiór zdarzeń `push` z globalnego System Hooka GitLaba).

## Wymagania maszyny wirtualnej
- **System:** Ubuntu Server (zalecane min. **12 GB RAM** oraz **60 GB** przestrzeni dyskowej).
- **Partycja główna (`/`):** przed instalacją należy rozszerzyć wolumen LVM do pełnego rozmiaru dysku (`sudo lvextend -r -l +100%FREE /dev/mapper/ubuntu--vg-ubuntu--lv`), ponieważ sam rozpakowany obraz `texlive/texlive:latest-full` zajmuje ok. 9,2 GB.

## Struktura repozytorium
- `overleaf/config/` – szablony konfiguracji Overleaf Toolkit (`overleaf.rc`, `version`, `docker-compose.override.yml`, `variables.env.example`).
- `gitlab/` – sparametryzowany `docker-compose.yml` dla GitLab CE.
- `bridge/` – kod źródłowy (`main.py`), `Dockerfile` i `docker-compose.yml` serwisu synchronizującego (trwałe mapowania zapisywane w wolumenie `bridge_data/mappings.json`).
- `scripts/` – skrypty automatyzujące wdrożenie i utrzymanie:
  - `init-env.sh` – generuje lokalny plik `deploy.env` z losowymi hasłami i automatycznie wykrytym adresem IP (`PUBLIC_HOST`).
  - `setup.sh` – idempotentny instalator całego stosu (Docker, Overleaf Toolkit, jednorazowe generowanie sekretów w `variables.env`, uruchomienie kontenerów, wywołanie `bootstrap.sh` oraz konfiguracja zadania `cron` dla kopii zapasowych).
  - `bootstrap.sh` – konfiguruje działającą instancję: tworzy token API konta `root` (`.gitlab-admin-token`), odblokowuje ruch sieci lokalnej dla hooków, rejestruje **globalny System Hook** w GitLabie oraz tworzy konto administratora w Overleafie.
  - `add-mapping.sh` – rejestruje parę projektów (Overleaf $\leftrightarrow$ GitLab) w API mostu.
  - `backup.sh` – wykonuje kopię zapasową GitLaba, danych Overleafa (bez cache kompilacji), wolumenu `bridge_data` oraz lokalnych sekretów.
  - `pull-config.sh` – pobiera zmiany z `~/overleaf-toolkit/config/` do repozytorium (maskując sekrety) i aktualizuje `docs/versions.md`.
- `docs/` – dziennik decyzji i zmian (`CHANGELOG.md`) oraz przypięte wersje komponentów (`versions.md`).

---

## Wdrożenie na czystej maszynie (Disaster Recovery)

1. **Przygotuj system i repozytorium** (klonuj wyłącznie do `~/overleaf-gitlab-deploy`, **nie** do `~/overleaf-toolkit`):
   ```bash
   sudo apt-get update && sudo apt-get install -y git docker.io docker-compose-v2
   sudo usermod -aG docker "$USER"```
   # Wyloguj się i zaloguj ponownie, aby aktywować grupę docker
   ```bash
   git clone git@github.com:Amunee7/overleaf-gitlab-implementation.git ~/overleaf-gitlab-deploy
   cd ~/overleaf-gitlab-deploy```

   Zainicjuj konfigurację środowiska (deploy.env):
    
    ```bash
    scripts/setup.sh```

   Skrypt utworzy plik deploy.env i zatrzyma się w celu uzupełnienia adresu administratora. Edytuj plik i ustaw OVERLEAF_ADMIN_EMAIL (oraz zweryfikuj PUBLIC_HOST):
    
    ```bash
    nano deploy.env```

   Uruchom pełną instalację i konfigurację usług:

    ```bash
    scripts/setup.sh```

   Po pobraniu obrazów i osiągnięciu statusu healthy przez GitLaba skrypt automatycznie zarejestruje globalny System Hook i wypisze link aktywacyjny do konta administratora Overleafa (w linku zamień localhost na adres z PUBLIC_HOST). Hasło startowe konta root w GitLabie znajduje się w pliku deploy.env (GITLAB_ROOT_PASSWORD).

Łączenie projektu Overleaf z repozytorium GitLab

   W Overleafie wygeneruj token dostępu w Account Settings -> Git Access Tokens (olp_...) oraz skopiuj 24-znakowe ID projektu z adresu URL (/project/<ID>).

   W GitLabie utwórz pusty projekt (bez pliku README.md).

   Zarejestruj powiązanie jednym poleceniem (globalny System Hook obsłuży zdarzenia push automatycznie):
    

    cd ~/overleaf-gitlab-deploy
    OVERLEAF_GIT_TOKEN="<TOKEN_OVERLEAF>" scripts/add-mapping.sh "<ID_PROJEKTU_OVERLEAF>" "<WLASCICIEL>/<NAZWA_REPO>"


Zarządzanie usługami i kopiami zapasowymi

   Sprawdzenie stanu kontenerów (oczekiwane 6 usług: sharelatex, git-bridge, mongo, redis, gitlab, overleaf-gitlab-bridge):
    

    docker ps --format '{{.Names}} {{.Status}} {{.Ports}}'

   Ręczne uruchomienie usług po zatrzymaniu:
    

    (cd ~/overleaf-toolkit && bin/up -d)
    (cd ~/gitlab && docker compose up -d)
    (cd ~/overleaf-gitlab-deploy/bridge && docker compose up -d)

   Ręczne wykonanie kopii zapasowej (automatycznie uruchamiana codziennie o 02:30 przez cron):
    

    ~/overleaf-gitlab-deploy/scripts/backup.sh

   Synchronizacja zmian konfiguracji Overleafa do repozytorium:
    

    cd ~/overleaf-gitlab-deploy && scripts/pull-config.sh && git diff


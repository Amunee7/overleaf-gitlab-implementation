# Overleaf Extended CE + GitLab CE + Bridge (wdrożenie)

Środowisko dla uczelni: Overleaf Extended CE (z sandboxem kompilacji TeX Live i `git-bridge`), GitLab CE oraz dwukierunkowy kontener-most (`bridge`).

## Wymagania maszyny wirtualnej
- System: Ubuntu Server (zalecane min. 12 GB RAM, 60 GB przestrzeni dyskowej z rozszerzoną partycją główną `/` pod obraz `texlive/texlive:latest-full`).

## Odtworzenie środowiska od zera (Disaster Recovery)
1. Sklonuj repozytorium do katalogu `~/overleaf-gitlab-deploy` (nie do `~/overleaf-toolkit`!):
   ```bash
   git clone [https://github.com/Amunee7/overleaf-gitlab-implementation.git](https://github.com/Amunee7/overleaf-gitlab-implementation.git) ~/overleaf-gitlab-deploy
   cd ~/overleaf-gitlab-deploy```

# Instalacja
2. Uruchom skrypt instalacyjny (zainstaluje Dockera, pobierze Overleaf Toolkit, wygeneruje losowe klucze w miejsce CHANGE_ME i uruchomi wszystkie kontenery):	
   ```bash
   TOOLKIT_REF=$(awk '/Toolkit:/ {print $3}' docs/versions.md) scripts/setup.sh```

3. Po uruchomieniu kontenerów:
   - Overleaf (http://<IP>/launchpad): utwórz konto administratora i wygeneruj token Git w Account Settings -> Git Access Tokens.
   - GitLab (http://<IP>:8929): pobierz hasło startowe roota (docker exec gitlab cat /etc/gitlab/initial_root_password), wygeneruj Personal Access Token z uprawnieniami read_repository oraz write_repository, a w Admin Area -> Settings -> Network -> Outbound requests zezwól na ruch webhooków do sieci lokalnej.

4. Zarejestruj parę projektów w API mostu (http://<IP>:8090/mappings):
   - overleaf_url: http://git:<TOKEN_OVERLEAF>@<IP>/git/<ID_PROJEKTU> (użytkownik musi mieć nazwę git).
   - gitlab_url: http://oauth2:<TOKEN_GITLAB>@<IP>:8929/<WLASCICIEL>/<REPO>.git.

   ```bash
   scripts/pull-config.sh && git diff && git commit -am "Opis zmiany" && git push```


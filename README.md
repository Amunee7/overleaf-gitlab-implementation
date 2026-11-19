# Overleaf Extended CE + GitLab CE (wdrożenie)

Środowisko dla uczelni: Overleaf Extended CE, GitLab CE, integracja Git, docelowo logowanie CAS.

## Wdrożenie
1. Zainstaluj Ubuntu Server.
2. Sklonuj to repozytorium i uruchom `scripts/setup.sh`.
3. Uzupełnij sekrety w `config/variables.env` Toolkitu.

## Aktualizacja repo po zmianach na maszynie
`scripts/pull-config.sh`, potem `git diff`, `git commit`.

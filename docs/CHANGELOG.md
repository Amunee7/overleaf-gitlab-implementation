# Dziennik zmian i decyzji
- 2026-11-19: baza Overleaf Extended CE (6.3.0-ext-v5.1), SERVER_PRO=true, sandbox i git-bridge działają
- 2026-11-19: GitLab: przypięta wersja obrazu gitlab/gitlab-ce:19.6.0-ce.0
zmiana url na serwer ubuntu
bridge: dodano kod i docker-compose dla kontenera synchronizującego (port 8090)
setup.sh i konfiguracja: automatyczne generowanie kluczy CHANGE_ME, obsługa bridge oraz aktualizacja IP GitLaba na 192.168.48.144
bridge
bridge i docs: dodano trwały zapis mapowań w mappings.json, endpoint GET /mappings oraz instrukcję odtworzenia środowiska w README.md
poprawka w bridge
deploy: deploy.env, init-env.sh, bootstrap.sh, add-mapping.sh, backup.sh; setup.sh idempotentny; sekret webhooka
- 2026-11-24: bootstrap.sh: curl ponawia próby (--retry-connrefused), bo status healthy GitLaba nie gwarantował jeszcze odpowiedzi na porcie 8929
- 2026-11-24: wdrożono globalny System Hook GitLaba w bootstrap.sh oraz uproszczono add-mapping.sh (eliminacja webhooków per projekt)

## 2026-12-26
- `bridge`: naprawiono składnię zmiennych środowiskowych (`WEBHOOK_SECRET`, `POLL_INTERVAL`, `CONFLICT_POLICY`) w `bridge/docker-compose.yml`.

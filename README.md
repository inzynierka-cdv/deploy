# deploy

Konfiguracja uruchomieniowa VM-ek projektu: co dziala na `vm-ingest`, `vm-loader` i `vm-api`, oraz jak trafia
tam nowa wersja aplikacji. Infrastruktura (VM-ki, bucket, Pub/Sub, IAM, pliki `/etc/app/*.env`) jest w repo `infra`.

## Jak to dziala

```
push na main w repo aplikacji
  -> build-deploy.yml: docker build -> Artifact Registry (<app>:<git-sha>)
  -> SSH przez IAP: sudo /opt/deploy/deploy.sh <app> <git-sha>
       -> zapis tagu w /etc/app/tags.env, docker compose pull + up --wait
       -> nowa wersja nie wstaje: logi + powrot do poprzedniego tagu

push na main w tym repo
  -> deploy-config.yml: git pull w /opt/deploy na kazdej VM-ce + deploy.sh (obecne tagi)
```

Pliki na VM-ce:

| Plik | Wlasciciel | Zawartosc |
|---|---|---|
| `/etc/app/config.env` | Terraform (startup script) | `VM_NAME`, `PROJECT_ID`, `BUCKET_NAME`, `SUBSCRIPTION`, `COMMANDS_SUBSCRIPTION`, `REGISTRY`, `PUBLIC_HOST`, `GOOGLE_CLIENT_ID` |
| `/etc/app/secrets.env` | startup script (generuje raz) | `POSTGRES_PASSWORD`, `INGEST_API_TOKEN`, `JWT_SECRET` |
| `/etc/app/tags.env` | `deploy.sh` | `<SERWIS>_TAG=<git-sha>` |

## Podpiecie nowej aplikacji

1. Serwis w `<vm>/compose.yaml` z obrazem `${REGISTRY:?}/<app>:${<APP>_TAG:?...}` i healthcheckiem.
2. W repo aplikacji `.github/workflows/deploy.yml`:

   ```yaml
   on:
     push: { branches: [main] }
     workflow_dispatch:
   permissions: { contents: read, id-token: write }
   jobs:
     deploy:
       uses: inzynierka-cdv/deploy/.github/workflows/build-deploy.yml@main
       with: { app: <app>, vm: <vm> }
   ```

3. Push tego repo (nowy compose na VM-kach), potem push aplikacji (pierwszy tag).

## Najczesciej potrzebne na VM-ce

```bash
gcloud compute ssh vm-<vm> --tunnel-through-iap
sudo docker ps                                  # stan kontenerow i healthcheckow
sudo docker logs --tail 100 <kontener>          # logi (docker compose wymaga --env-file, zob. deploy.sh)
sudo cat /etc/app/tags.env                      # wdrozone wersje
sudo /opt/deploy/deploy.sh                      # restart z obecnymi tagami
sudo /opt/deploy/deploy.sh <serwis> <git-sha>   # reczny deploy / rollback do starszego obrazu
```

Rollback mozna tez zrobic z GitHuba: `workflow_dispatch` workflow `deploy` w repo aplikacji na starszym commicie.

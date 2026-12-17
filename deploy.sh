#!/bin/bash
# Wdrozenie na VM-ce. Uruchamiany jako root (sudo):
#   deploy.sh <serwis> <tag>   - CI: nowa wersja obrazu serwisu (np. deploy.sh loader 3f2c1ab...)
#   deploy.sh                  - startup script / workflow repo deploy: start z obecnymi tagami
#
# Nie robi git pull - zmiany w tym repo wdraza osobny workflow (.github/workflows/deploy-config.yml),
# zeby deploy aplikacji nie wciagal przy okazji niezwiazanych zmian konfiguracji.
#
# Pliki na VM-ce (tworzy startup script z infra):
#   /etc/app/config.env   - wartosci z Terraforma (VM_NAME, REGISTRY, BUCKET_NAME, ...), nadpisywany przy starcie
#   /etc/app/secrets.env  - hasla generowane raz, przy pierwszym starcie VM-ki
#   /etc/app/tags.env     - tagi obrazow (<SERWIS>_TAG=...), pisze je tylko ten skrypt
set -euo pipefail

CONFIG_DIR=/etc/app
DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "[deploy] $*"; }
die() { echo "[deploy] BLAD: $*" >&2; exit 1; }

compose() {
  docker compose -f "$COMPOSE_FILE" \
    --env-file "$CONFIG_DIR/config.env" \
    --env-file "$CONFIG_DIR/secrets.env" \
    --env-file "$CONFIG_DIR/tags.env" \
    "$@"
}

tag_key() { local key="${1^^}_TAG"; echo "${key//-/_}"; }

get_tag() { grep "^$(tag_key "$1")=" "$CONFIG_DIR/tags.env" | cut -d= -f2- || true; }

# Podmienia albo dopisuje <SERWIS>_TAG, pozostale tagi zostawia
set_tag() {
  local key; key="$(tag_key "$1")"
  if grep -q "^$key=" "$CONFIG_DIR/tags.env"; then
    sed -i "s|^$key=.*|$key=$2|" "$CONFIG_DIR/tags.env"
  else
    echo "$key=$2" >> "$CONFIG_DIR/tags.env"
  fi
}

# --- Certyfikat TLS (tylko VM-ki z serwisem certbot i publicznym adresem) -----

certbot_sh() { compose run --rm --no-deps --entrypoint sh certbot -c "$1" >/dev/null; }

make_dummy_cert() {
  local live="/etc/letsencrypt/live/$PUBLIC_HOST"
  certbot_sh "mkdir -p $live \
    && openssl req -x509 -nodes -newkey rsa:2048 -days 30 -subj /CN=$PUBLIC_HOST \
       -keyout $live/privkey.pem -out $live/fullchain.pem 2>/dev/null \
    && touch $live/.dummy"
}

ensure_cert() {
  [ -n "${PUBLIC_HOST:-}" ] && grep -q '^  certbot:' "$COMPOSE_FILE" || return 0
  local live="/etc/letsencrypt/live/$PUBLIC_HOST"

  # 1. Bez certyfikatu nginx nie wystartuje, a bez nginxa Let's Encrypt nie zweryfikuje domeny,
  #    wiec na start wystarczy tymczasowy self-signed.
  if ! certbot_sh "test -f $live/fullchain.pem"; then
    log "Tworze tymczasowy certyfikat dla $PUBLIC_HOST"
    make_dummy_cert
  fi
  compose up -d nginx

  # 2. Prawdziwy certyfikat (HTTP-01: Let's Encrypt pobiera plik z /.well-known/ przez nginx)
  if certbot_sh "test -f $live/.dummy"; then
    log "Pobieram certyfikat Let's Encrypt dla $PUBLIC_HOST"
    if certbot_sh "rm -rf $live /etc/letsencrypt/archive/$PUBLIC_HOST /etc/letsencrypt/renewal/$PUBLIC_HOST.conf \
        && certbot certonly --webroot -w /var/www/certbot -d $PUBLIC_HOST \
           --agree-tos --register-unsafely-without-email --non-interactive"; then
      compose exec nginx nginx -s reload
    else
      log "Nie udalo sie pobrac certyfikatu - zostaje tymczasowy, kolejna proba przy nastepnym deployu"
      make_dummy_cert
    fi
  fi
}

# --- Main ----------------------------------------------------------------------

main() {
  # Jeden deploy na VM-ke naraz. concurrency w GitHub Actions dziala tylko w obrebie jednego repo, a te VM-ke
  # wdrazaja rozne repo (aplikacja + deploy-config) i startup script; dwa rownolegle `compose up` na tym samym
  # projekcie wywracaja sie na podmianie kontenera ("removal already in progress", "name already in use").
  exec 9>/run/lock/app-deploy.lock
  if ! flock -n 9; then
    log "Inny deploy trwa na tej VM-ce - czekam (max 15 min)"
    flock -w 900 9 || die "inny deploy trwa ponad 15 min"
  fi

  [ -f "$CONFIG_DIR/config.env" ] || die "brak $CONFIG_DIR/config.env (tworzy go startup script)"
  set -a; . "$CONFIG_DIR/config.env"; set +a
  COMPOSE_FILE="$DEPLOY_DIR/$VM_NAME/compose.yaml"
  [ -f "$COMPOSE_FILE" ] || die "brak $COMPOSE_FILE - na tej VM-ce nic nie wdrazamy"
  touch "$CONFIG_DIR/tags.env"

  local service="" previous=""
  if [ $# -eq 2 ]; then
    service=$1
    local tag=$2
    [[ $service =~ ^[a-z0-9-]+$ ]] && grep -q "^  $service:" "$COMPOSE_FILE" \
      || die "nieznany serwis '$service' w $COMPOSE_FILE"
    [[ $tag =~ ^[A-Za-z0-9_.-]+$ ]] || die "niepoprawny tag '$tag'"

    log "Wdrazam $service:$tag na vm-$VM_NAME"
    previous="$(get_tag "$service")"
    set_tag "$service" "$tag"
    compose pull "$service"
  elif [ $# -eq 0 ]; then
    if ! grep -q '_TAG=.' "$CONFIG_DIR/tags.env"; then
      log "Brak tagow w tags.env - kontenery uruchomi pierwszy deploy z CI"
      exit 0
    fi
    log "Uruchamiam serwisy na vm-$VM_NAME z obecnymi tagami"
  else
    die "uzycie: deploy.sh [<serwis> <tag>]"
  fi

  # Po git pull plik montowany przez bind moze miec nowy inode. Zmiana etykiety odtworzy cron.
  if [ "$VM_NAME" = "ingest" ]; then
    CRONTAB_SHA=$(sha256sum "$DEPLOY_DIR/ingest/crontab")
    export CRONTAB_SHA="${CRONTAB_SHA%% *}"
  fi
  ensure_cert

  # --wait: czeka na healthchecki; nowa wersja, ktora nie wstaje, konczy deploy bledem
  if ! compose up -d --wait --wait-timeout 180 --remove-orphans; then
    # Logi PRZED rollbackiem - po przywroceniu starej wersji kontener (i jego logi) znika
    log "Logi nowej wersji (ostatnie 100 linii):"
    compose ps -a || true
    compose logs --no-color --tail 100 ${service:+"$service"} || true
    if [ -n "$service" ] && [ -n "$previous" ]; then
      log "Nowa wersja nie wstala - przywracam $service:$previous"
      set_tag "$service" "$previous"
      compose up -d --wait --wait-timeout 180 || true
    fi
    die "deploy nie powiodl sie - przyczyna w logach powyzej"
  fi

  # Stare wersje obrazow szybko zapelnilyby dysk VM-ki (20 GB)
  docker image prune -af >/dev/null
  log "OK"
}

main "$@"

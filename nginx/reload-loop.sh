#!/bin/sh
# Uruchamiany przez entrypoint obrazu nginx (/docker-entrypoint.d) przed startem nginxa.
# Co 6 h przeladowuje konfiguracje, zeby nginx wczytal certyfikat odnowiony przez kontener certbot.
(while :; do sleep 6h; nginx -s reload; done) >/dev/null 2>&1 &

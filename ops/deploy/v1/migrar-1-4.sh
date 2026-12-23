#!/usr/bin/env bash
# Las 12 migraciones pendientes de la version 1.4 (HF1 + F31 + importador 2026-12), en orden y con el script de siempre
# (apply-main-migration.sh: blob del manifiesto, predecesora, transaccion, VERIFY = 0 y registro). Los Ktor siguen en marcha.
#   bash ops/deploy/v1/migrar-1-4.sh ensayo [carpeta]   # sobre el ultimo volcado, en un PG17 temporal de este equipo; no toca MAIN
#   bash ops/deploy/v1/migrar-1-4.sh main               # MAIN (lo ejecuta SOLO el propietario, con MAIN_DB_URL y un volcado de hoy)
# Se puede repetir: lo ya registrado se salta. Si una falla, se para y las siguientes no se tocan. Si se corto la red DESPUES de
# aplicar y ANTES de registrar, repetir da error («already exists»): ver «Si algo se corta» en docs/engineering/PUBLICAR_1_4.md.
set -euo pipefail
cd "$(dirname "$0")/../../.."
D=ops/deploy/v1
MANIFIESTOS="$D/main-migrations-2026-11-hf1.manifest $D/main-migrations-2026-11-f31.manifest $D/main-migrations-2026-12-importador.manifest"
PG_IMAGE="public.ecr.aws/supabase/postgres:17.6.1.171"
C=v1-4-ensayo

psql_destino() {
  if [ -n "${REHEARSAL_CONTAINER:-}" ]; then docker exec -i "$REHEARSAL_CONTAINER" psql -U postgres -h localhost -d postgres -X -qAt -v ON_ERROR_STOP=1
  else MSYS_NO_PATHCONV=1 docker run --rm -i -e MAIN_DB_URL "$PG_IMAGE" sh -c 'exec psql "$MAIN_DB_URL" -X -qAt -v ON_ERROR_STOP=1'; fi
}
migrar() { # aplica lo que falte; la confirmacion se teclea UNA vez, antes de llamar aqui
  local m version f hechas n=0
  hechas="$(echo 'select version from supabase_migrations.schema_migrations;' | psql_destino)"
  for m in $MANIFIESTOS; do
    while read -r version _ <&3; do
      f="$(ls supabase/migrations/${version}_*.sql)"; n=$((n + 1))
      if grep -qx "$version" <<< "$hechas"; then echo "[$n/12] $version ya registrada: se salta"; continue; fi
      echo "[$n/12] $(basename "$f")"
      MANIFEST="$m" bash "$D/apply-main-migration.sh" "$f" <<< "$version" || { echo "PARADO en $version. Las siguientes no se han tocado."; exit 1; }
    done 3< <(tr -d '\r' < "$m" | grep -vE '^[[:space:]]*(#|$)')
  done
  [ "$n" = 12 ] || { echo "ERROR: los manifiestos traen $n migraciones, no 12"; exit 1; }
}

case "${1:-}" in
ensayo)
  BK="${2:-$(ls -d "$HOME"/.oposibots-gate/backups/main-ndiooyyqtaeysnedywer-* 2>/dev/null | sort | tail -1)}"
  for x in roles.sql schema.sql data.sql migrations_history.dump; do [ -f "$BK/$x" ] || { echo "ERROR: falta $x en '$BK' (antes: lanzar-v1.sh backup)"; exit 1; }; done
  ( cd "$BK" && sha256sum -c --quiet SHA256SUMS )
  # Un COPY que falla deja su tabla vacia y el ensayo no probaria nada: hace falta la comparacion de filas de restaurar-prueba.
  [ -f "$BK/conteo-diff.txt" ] || { echo "ERROR: antes ejecuta lanzar-v1.sh restaurar-prueba (compara las filas de esta copia)"; exit 1; }
  if [ -s "$BK/conteo-diff.txt" ] && [ "${ACEPTO_DIFERENCIAS:-}" != 1 ]; then
    echo "ERROR: la copia no tiene las mismas filas que MAIN:"; cat "$BK/conteo-diff.txt"
    echo "Si solo son filas escritas despues de la copia, repite con ACEPTO_DIFERENCIAS=1."; exit 1
  fi
  echo "Ensayo sobre $BK"
  docker rm -f "$C" >/dev/null 2>&1 || true
  trap 'docker rm -f v1-4-ensayo >/dev/null 2>&1 || true' EXIT
  pw="r$(date +%s)$RANDOM"
  docker run -d --name "$C" -e POSTGRES_PASSWORD="$pw" "$PG_IMAGE" >/dev/null
  for _ in $(seq 1 60); do docker exec "$C" pg_isready -U postgres -h localhost >/dev/null 2>&1 && break; sleep 2; done
  sleep 5
  for x in roles schema data; do
    echo "  $x.sql: $(docker exec -i -e PGPASSWORD="$pw" "$C" psql -U postgres -h localhost -d postgres -X -q < "$BK/$x.sql" 2>&1 | grep -c ERROR || true) errores (en roles son normales)"
  done
  docker exec -i -e PGPASSWORD="$pw" "$C" pg_restore -U postgres -h localhost -d postgres --no-owner < "$BK/migrations_history.dump"
  export REHEARSAL_CONTAINER="$C"
  migrar
  echo "ENSAYO OK: las 12 migraciones se aplican sobre los datos del volcado con VERIFY = 0. MAIN no se ha tocado."
  ;;
main)
  if [ -z "${REHEARSAL_CONTAINER:-}" ]; then : "${MAIN_DB_URL:?define MAIN_DB_URL (session pooler de MAIN) en esta terminal}"; fi
  bash scripts/verify-migrations-manifest.sh >/dev/null || { echo "ERROR: los manifiestos no cuadran con este arbol."; exit 1; }
  printf 'Se van a aplicar en %s las migraciones pendientes de la 1.4. Escribe MIGRAR para seguir: ' "${REHEARSAL_CONTAINER:-MAIN (PRODUCCION)}"
  IFS= read -r t; [ "$t" = MIGRAR ] || { echo "Cancelado: no se ha tocado nada."; exit 1; }
  migrar
  echo "OK: base lista para la imagen 1.4. Siguiente: lanzar-v1.sh arrancar"
  ;;
*) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

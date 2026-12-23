#!/usr/bin/env bash
# Ensayo LOCAL de las 12 migraciones de la 1.4 (HF1 + F31 + importador) con ops/deploy/v1/migrar-1-4.sh, sobre la forma de MAIN tras la 1.3
# (misma reconstruccion que docs/ledger/2026/11/rehearse-f31-2026-11.sh, datos sinteticos). NO toca MAIN: contenedor desechable sin puerto.
# Comprueba: cancelar no toca nada; las 12 aplicadas con VERIFY = 0 y registradas; repetir no hace nada; ROLLBACK inverso con huella == punto de partida.
# La huella ignora comentarios: el cuerpo de admin_import_lote_duplicados en MAIN no lleva uno que si esta en su fichero.
# Uso (Git Bash, desde la raiz del arbol): bash docs/ledger/2026/12/rehearse-v1-4-2026-12.sh <directorio de salida>
set -uo pipefail
cd "$(dirname "$0")/../../../.." || exit 2
OUT="${1:?directorio de salida}"; mkdir -p "$OUT"; LOG="$OUT/rehearsal.log"; : > "$LOG"
C=v1-4-2026-12-rehearsal
IMG="public.ecr.aws/supabase/postgres@sha256:658d1c9b09ae4f61b8e95087b6859181b4b7d6940d769cf7b605609c8aad43e9" # 17.6.1.171
MANIFESTS="ops/deploy/v1/main-migrations-2026-11-hf1.manifest ops/deploy/v1/main-migrations-2026-11-f31.manifest ops/deploy/v1/main-migrations-2026-12-importador.manifest"
DEPLOYED_2026_11=ops/deploy/v1/main-migrations-2026-11.manifest
BASE="${MAIN_BASELINE:-/c/Users/franr/.oposibots-gate/baseline-20261014/baseline_main.sql}"
BASE_SHA=07acead5e0598df501aabd83e1e281d8776e653bea846e98932f233021354a46
VIEWS="${MAIN_VIEWS:-/c/Users/franr/.oposibots-gate/baseline/06_views.sql}"
PRE="20261023100000 20261023100300 20261023100400 20261023100500"; NEVER="20261023100100"
say() { echo "$*" | tee -a "$LOG"; }
fail() { say "FAIL: $*"; exit 1; }
[ "$(sha256sum "$BASE" | cut -c1-64)" = "$BASE_SHA" ] || fail "captura de MAIN inesperada ($BASE)"
versions() { tr -d '\r' < "$1" | grep -Ev '^[[:space:]]*(#|$)' | awk '{print $1}'; }
NEW="$(for m in $MANIFESTS; do versions "$m"; done)"; NOV="$(versions "$DEPLOYED_2026_11")"
is_in() { printf '%s\n' "$2" | grep -qx "${1%%_*}"; }
in_list() { local v; for v in $2; do [ "${1%%_*}" = "$v" ] && return 0; done; return 1; }

TMPD="$(mktemp -d)"
docker rm -f $C >/dev/null 2>&1
trap 'docker rm -f '$C' >/dev/null 2>&1; rm -rf "$TMPD"' EXIT
docker run -d --name $C --memory 1g --cpus 2 -e POSTGRES_PASSWORD=postgres "$IMG" >/dev/null || fail "no arranca $IMG"
p()  { docker exec -i $C psql -U postgres -h localhost -d postgres -X -q -v ON_ERROR_STOP=1 "$@"; }
pa() { docker exec -i $C psql -U supabase_admin -h localhost -d postgres -X -q -v ON_ERROR_STOP=1 "$@"; }
for _ in $(seq 1 90); do
  [ "$(p -At -c "select count(*) from pg_roles where rolname in ('anon','authenticated','service_role')" 2>/dev/null)" = 3 ] \
    && [ "$(p -At -c "select to_regclass('auth.users') is not null" 2>/dev/null)" = t ] && break; sleep 2; done
say "ok:   $(p -At -c "select version()" | cut -d' ' -f1-2)"

# ---- punto de partida: forma de MAIN tras V1 (igual que rehearse-server-2026-11.sh) ----
lines=$(grep -n '^-- seccion 09' "$BASE" | cut -d: -f1)
{ head -n $((lines - 1)) "$BASE"; sed -n '6,$p' "$VIEWS"; tail -n +"$lines" "$BASE"; } | grep -v '^ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin' > "$TMPD/boot.sql"
p -1 < "$TMPD/boot.sql" >/dev/null 2>"$TMPD/err" || { grep -v NOTICE "$TMPD/err" | tail -5; fail "boot"; }
pa < supabase/baseline/main_shape_auth_users.sql >/dev/null 2>&1 || fail "auth.users"
pa < supabase/canonical/sec_v1_01_main_intervention/storage_test/00_storage_objects_stub.sql >/dev/null 2>&1 || fail "stub storage"
p < docs/audit-v1/evidence/V1-DEPLOY-REHEARSAL/seed_synthetic.sql >/dev/null || fail "semilla"
pa -c "create schema if not exists supabase_migrations; create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text); grant usage on schema supabase_migrations to postgres; grant all on supabase_migrations.schema_migrations to postgres;" >/dev/null
tr -d '\r' < supabase/baseline/MAIN_MIGRATION_HISTORY.txt | grep -Ev '^[[:space:]]*(#|$)' \
  | awk '{printf "insert into supabase_migrations.schema_migrations (version, name) values (%c%s%c, %c%s%c);\n", 39, $1, 39, 39, $2, 39}' | p >/dev/null
reg() { echo "insert into supabase_migrations.schema_migrations (version, name) values ('${1%%_*}', '${1#*_}') on conflict do nothing;" | p >/dev/null; }
for v in $PRE; do f=$(ls supabase/migrations/${v}_*.sql); p < "$f" >/dev/null 2>&1 || fail "preaplicada $v"; reg "$(basename "$f" .sql)"; done
pa -c "do \$\$ declare r record; begin for r in select polname from pg_policy where polrelid = 'storage.objects'::regclass and polcmd in ('a','w','d','*') and (coalesce(pg_get_expr(polqual, polrelid),'') ~ '(es_admin|can_manage_content)\\(' or coalesce(pg_get_expr(polwithcheck, polrelid),'') ~ '(es_admin|can_manage_content)\\(') loop execute format('drop policy %I on storage.objects', r.polname); end loop; end \$\$;" >/dev/null
# ventana V1 (2026-10-22), la ventana servidor 2026-11, F20 y la ventana 1.3 (ya en MAIN), en orden de version; F31 queda fuera
declare -A PATHOF
for m in $(tr -d '\r' < supabase/baseline/PENDING_MIGRATIONS.txt | grep -Ev '^[[:space:]]*(#|$)'); do PATHOF[$m]="supabase/migrations/$m.sql"; done
for f in supabase/migrations/20261020100000_*.sql supabase/migrations/20261021100000_*.sql supabase/migrations/20261023*_security_*.sql; do PATHOF[$(basename "$f" .sql)]="$f"; done
n=0; k=0
for m in $(printf '%s\n' "${!PATHOF[@]}" | sort); do
  is_in "$m" "$NEW" && continue; in_list "$m" "$PRE $NEVER" && continue
  case "${m%%_*}" in 20261023100100|20261119100000) continue ;; esac # nunca en MAIN
  p < "${PATHOF[$m]}" >/dev/null 2>"$TMPD/err" || { grep -E 'ERROR|HINT' "$TMPD/err"; fail "punto de partida: $m no aplica"; }
  reg "$m"; if is_in "$m" "$NOV"; then k=$((k + 1)); else n=$((n + 1)); fi
done
[ "$k" = "$(echo "$NOV" | wc -l | tr -d ' ')" ] || fail "punto de partida: la ventana 2026-11 no esta completa ($k)"
say "ok:   punto de partida = MAIN de hoy: $n de la ventana V1 + $k de la ventana 2026-11 aplicadas y registradas; historial $(p -At -c "select count(*) || ' versiones, ultima ' || max(version) from supabase_migrations.schema_migrations")"

fingerprint() { # misma huella que rehearse-server-2026-11.sh
  p -At > "$TMPD/fp.raw" <<'SQL' || fail "huella"
select 'col:'||table_schema||'.'||table_name||'.'||column_name||':'||data_type||':'||is_nullable||':'||coalesce(column_default,'') from information_schema.columns where table_schema in ('public','private');
select 'con:'||conrelid::regclass::text||'.'||conname||':'||pg_get_constraintdef(oid) from pg_constraint where connamespace in ('public'::regnamespace,'private'::regnamespace);
select 'idx:'||schemaname||'.'||tablename||'.'||indexname||':'||indexdef from pg_indexes where schemaname in ('public','private');
select 'trg:'||tgrelid::regclass::text||'.'||tgname||':'||tgfoid::regproc::text from pg_trigger where not tgisinternal and (tgrelid::regclass::text not like 'auth.%' or tgrelid = 'auth.users'::regclass);
select 'fn:'||p.oid::regprocedure::text||':'||p.prosecdef::text||':'||coalesce(p.proconfig::text,'')||':'||coalesce(p.proacl::text,'')||':'||md5(regexp_replace(p.prosrc, '[[:space:]]*--[^\n]*', '', 'g')) from pg_proc p where p.pronamespace in ('public'::regnamespace,'private'::regnamespace);
select 'pol:'||schemaname||'.'||tablename||'.'||policyname||':'||cmd||':'||roles::text||':'||coalesce(qual,'')||':'||coalesce(with_check,'') from pg_policies where schemaname in ('public','private','storage');
select 'rel:'||c.oid::regclass::text||':'||c.relkind::text||':'||c.relrowsecurity::text||':'||coalesce(c.relacl::text,'') from pg_class c where c.relnamespace in ('public'::regnamespace,'private'::regnamespace,'storage'::regnamespace) and c.relkind in ('r','p','v','S');
SQL
  sort "$TMPD/fp.raw" > "$1"
}
block() { awk -v n="$2" '$0 ~ "^[[:space:]]*-- "n"-END[[:space:]]*$" {e=1; exit} s {print} $0 ~ "^[[:space:]]*-- "n"-BEGIN[[:space:]]*$" {s=1} END {exit !(s && e)}' "$1" \
  | { bad=0; while IFS= read -r l; do l="${l%$'\r'}"; case "$l" in --*) l="${l#--}"; echo "${l# }" ;; *) bad=1 ;; esac; done; exit $bad; }; }
# La captura no trae filas de comunidades; MAIN si tiene estas dos (leido el 2026-12-23) y 20261222100400 las exige.
echo "insert into public.comunidades_autonomas (codigo,nombre,slug,activa,posicion) values ('ES-CE','Ceuta','ceuta',true,18),('ES-ML','Melilla','melilla',true,19) on conflict do nothing;" | p >/dev/null || fail "comunidades"
W=ops/deploy/v1/migrar-1-4.sh; export REHEARSAL_CONTAINER=$C
fingerprint "$OUT/fp_start.txt"
echo no | bash $W main > "$OUT/cancel.log" 2>&1 && fail "sin confirmar no se detiene"
fingerprint "$TMPD/fp_neg.txt"; cmp -s "$OUT/fp_start.txt" "$TMPD/fp_neg.txt" || fail "cancelar cambio el catalogo"
say "ok:   sin teclear MIGRAR no se toca nada"
echo MIGRAR | bash $W main > "$OUT/apply.log" 2>&1 || { tail -15 "$OUT/apply.log"; fail "migrar-1-4.sh"; }
[ "$(grep -c 'aplicada, VERIFY = 0, registrada' "$OUT/apply.log")" = 12 ] || fail "no son 12 aplicadas"
say "ok:   12 migraciones aplicadas, VERIFY = 0 y registradas; segundos: $(grep -oE 'aplicada en [0-9]+' "$OUT/apply.log" | grep -oE '[0-9]+' | paste -sd+ | bc 2>/dev/null || echo '?')"
fingerprint "$OUT/fp_applied.txt"
echo MIGRAR | bash $W main > "$OUT/repeat.log" 2>&1 || fail "repetir falla"
[ "$(grep -c 'se salta' "$OUT/repeat.log")" = 12 ] || fail "repetir no salta las 12"
say "ok:   repetir no hace nada (12 saltadas)"
for v in $(echo "$NEW" | sort -r); do
  block "$(ls supabase/migrations/${v}_*.sql)" ROLLBACK | p >/dev/null 2>"$TMPD/err" || { cat "$TMPD/err"; fail "ROLLBACK de $v"; }
done
fingerprint "$OUT/fp_rolledback.txt"
diff "$OUT/fp_start.txt" "$OUT/fp_rolledback.txt" > "$OUT/rollback_diff.txt" || { cut -c1-250 "$OUT/rollback_diff.txt" | head -20; fail "el ROLLBACK no devuelve el punto de partida"; }
say "ok:   ROLLBACK inverso: huella == punto de partida"
say "V1-4-REHEARSAL OK"

#!/usr/bin/env bash
# Control negativo de db-pg17-gate.sh (DB-CI-PG17), con PostgreSQL 17 REAL (Docker): una copia sin tocar del arbol PASA y cada
# mutacion sembrada FALLA por SU motivo (mensaje FAIL concreto), nunca por otro. Desde la captura de MAIN del 2026-10-14
# (supabase/baseline/MAIN_MIGRATION_HISTORY.txt) las pendientes son 20261022100000 (revisiones de pregunta) y 20261022100100 (E2-P03);
#   manifiesto: la pendiente borrada de PENDING_MIGRATIONS.txt / una ya aplicada en MAIN anadida / un VERIFY ausente
#   (a) grant select de solicitudes_eliminacion_cuenta a authenticated en la pendiente -> frontera de assertions.sql
#   (a2) grant execute de idem_begin (objeto de MAIN) a authenticated -> la matriz grants/RLS de assertions.sql
#   (b) EXECUTE de cliente sobre app_record_attempt_answer en la pendiente -> su VERIFY
#   (c) error de sintaxis en la pendiente -> ON_ERROR_STOP
#   (d) ROLLBACK de la pendiente sin borrar revisiones_pregunta -> la huella tras el rollback no es la del bootstrap
#   (e) SELECT de cliente sobre revisiones_pregunta -> su VERIFY
#   (f) el congelado VIGENTE (app_congelar_preguntas_intento de 3 argumentos, 20261108100300 desde F14) deja de ligar las preguntas a su revision
#       -> la asercion de comportamiento de assertions.sql
#   (g) N3-3 / tarea 4: el cerrojo por clave de tienda MOVIDO por debajo de la busqueda (el texto sigue, el VERIFY de 102900 pasa) en la reversion
#       (mutA), el reembolso (mutA2) y el credito -> la carrera REAL de dos conexiones del paso 6 (R1 / R2 / R3-R4)
#   (h) N3-1: reconcile vuelve a bloquear la fila antes que la clave (texto de 103000 intacto) -> 40P01 en la carrera D1 del paso 6
#   (i) HF1: las cuatro funciones de disparador de 20261115000000 sin SECURITY DEFINER -> su VERIFY
#   (j) C7: INSERT por columnas de authenticated en una tabla de public -> scripts/db-assert-no-client-writes.sql
#   (k) SI-1.4: 20261119100000 deja de revocar examenes (el estado del baseline) -> su VERIFY (y sin excepciones el assert C7 tambien lo veria)
#   DEBT-156b (sin contenedor): una _security_ no V1 sin ROLLBACK / sin VERIFY / sin clase de dbtest; una V1 (20261022*) con _security_ fuera de PENDING;
#     una V1 por V1_MIGRATIONS.txt (otro prefijo) con _security_ fuera de PENDING; una V1 _security_ ya en el historial de MAIN deja de ser pendiente
set -uo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
n=0
fresh() { n=$((n + 1)); w="$tmp/w$n"; mkdir -p "$w/scripts" "$w/backend/dbtest/src"; cp -R supabase "$w/"; cp -R backend/dbtest/src/test "$w/backend/dbtest/src/"; cp scripts/db-pg17-gate.sh scripts/db-assert-no-client-writes.sql "$w/scripts/"; }
gate() { MIG_ROOT="$w" bash "$w/scripts/db-pg17-gate.sh" >"$tmp/out" 2>&1; }
expect_fail() { # $1 = escenario, $2 = mensaje FAIL esperado
  gate && { cat "$tmp/out"; echo "TEST FAIL: $1 paso"; exit 1; }
  grep -q "^FAIL: .*$2" "$tmp/out" || { tail -20 "$tmp/out"; echo "TEST FAIL: $1 fallo por otro motivo (se esperaba: $2)"; exit 1; }
  echo "ok:   $1 -> $(grep '^FAIL:' "$tmp/out" | head -1)"
}
mutated() { cmp -s "$1" "${1#$w/}" && { echo "TEST FAIL: mutacion vacua en $1"; exit 1; }; return 0; }
rev=supabase/migrations/20261022100000_slice3_attempt_content_revisions.sql
pend=supabase/baseline/PENDING_MIGRATIONS.txt
# Sin version de MAIN posterior a 20261021 y con las _security_ de la ventana al frente (WINDOW_SECURITY), la sustitucion se hace
# quitando una pendiente V1 y poniendo una ya aplicada como PRIMERA linea: la lista sigue ordenada y solo cambia el conjunto.
fresh; sed -i -e '/^20261022100000_slice3_attempt_content_revisions$/d' -e '0,/^2026/s/^2026/20261015100000_security_audit_log_index\n2026/' "$w/$pend"; mutated "$w/$pend"
expect_fail "pendiente sustituida por una ya aplicada en MAIN" "PENDING_MIGRATIONS.txt y (repo - historial de MAIN) difieren"
fresh; sed -i '/^-- VERIFY-BEGIN/,/^-- VERIFY-END/d' "$w/$rev"; mutated "$w/$rev"
expect_fail "bloque VERIFY ausente" "20261022100000_slice3_attempt_content_revisions: bloque VERIFY ausente"
# DEBT-156b: las _security_ quedan fuera de PENDING pero no fuera de control (paso 1b).
sec=supabase/migrations/20261023100300_security_moderator_requires_active_account.sql
fresh; sed -i '/^-- ROLLBACK-BEGIN/,/^-- ROLLBACK-END/d' "$w/$sec"; mutated "$w/$sec"
expect_fail "_security_ sin ROLLBACK" "20261023100300_security_moderator_requires_active_account: bloque ROLLBACK ausente"
fresh; sed -i '/^-- VERIFY-BEGIN/,/^-- VERIFY-END/d' "$w/$sec"; mutated "$w/$sec"
expect_fail "_security_ sin VERIFY" "20261023100300_security_moderator_requires_active_account: bloque VERIFY ausente"
fresh; rm "$w/backend/dbtest/src/test/kotlin/com/oposicontrol/dbtest/security/ModeratorActiveAccountMigrationTest.kt"
expect_fail "_security_ sin clase de dbtest" "20261023100300_security_moderator_requires_active_account: ninguna prueba de backend/dbtest la nombra"
fresh; cp "$w/$sec" "$w/supabase/migrations/20261022109900_v1_security_probe.sql"
expect_fail "una V1 (20261022*) con _security_" "20261022109900_v1_security_probe: una migracion V1"
# is_v1 por V1_MIGRATIONS.txt (prefijo que no es 20261022*): tambien debe seguir PENDIENTE.
fresh; cp "$w/$sec" "$w/supabase/migrations/20261024109900_security_v1list_probe.sql"; printf '\n20261024109900_security_v1list_probe\n' >> "$w/supabase/V1_MIGRATIONS.txt"; mutated "$w/supabase/V1_MIGRATIONS.txt"
expect_fail "una V1 (V1_MIGRATIONS.txt) con _security_" "20261024109900_security_v1list_probe: una migracion V1"
# Historial de MAIN recapturado tras el despliegue V1: 20261022100100 (V1, _security_) aplicada en MAIN y fuera de PENDING -> el
# manifiesto CUADRA (el fallo llega despues, en el VERIFY ausente sembrado a proposito para no arrancar contenedor).
fresh; echo '20261022100100 security_exam_publication_time' >> "$w/supabase/baseline/MAIN_MIGRATION_HISTORY.txt"; sed -i '/^20261022100100_/d' "$w/$pend"; mutated "$w/$pend"
sed -i '/^-- VERIFY-BEGIN/,/^-- VERIFY-END/d' "$w/$rev"
expect_fail "V1 _security_ ya aplicada en MAIN deja de ser pendiente" "20261022100000_slice3_attempt_content_revisions: bloque VERIFY ausente"

fresh; gate || { cat "$tmp/out"; echo "TEST FAIL: la copia sin mutar deberia pasar"; exit 1; }; echo "ok:   copia sin mutar pasa"
fresh; echo 'grant select on table public.solicitudes_eliminacion_cuenta to authenticated;' >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(a) grant de cliente en la pendiente" "assertions.sql"
grep -q 'ASSERT FAILED: select \* from public.solicitudes_eliminacion_cuenta -> expected 42501' "$tmp/out" \
  || { echo "TEST FAIL: (a) sin la asercion de frontera anon/authenticated"; exit 1; }
fresh; echo 'grant execute on function public.idem_begin(uuid, text, text, text, interval, interval) to authenticated;' >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(a2) EXECUTE de cliente sobre una RPC SECURITY DEFINER" "assertions.sql"
grep -q 'client EXECUTE on SECURITY DEFINER: idem_begin(uuid,text,text,text,interval,interval) authenticated' "$tmp/out" \
  || { echo "TEST FAIL: (a2) sin el mensaje de la matriz grants/RLS"; exit 1; }
fresh; echo 'grant execute on function public.app_record_attempt_answer(uuid, uuid, uuid, uuid, integer, integer, integer) to authenticated;' >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(b) EXECUTE de cliente sobre el comando de respuesta" "20261022100000_slice3_attempt_content_revisions: VERIFY con contadores distintos de 0"
grep -q 'VERIFY revision_commands_executable_by_clients = 1' "$tmp/out" || { echo "TEST FAIL: (b) sin el contador"; exit 1; }
fresh; echo 'selec 1;' >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(c) error de sintaxis" "20261022100000_slice3_attempt_content_revisions no aplica"
fresh; sed -i '/^-- drop table if exists public.revisiones_pregunta;$/d' "$w/$rev"; mutated "$w/$rev"
expect_fail "(d) rollback incompleto" "el ROLLBACK falla\|tras los ROLLBACK el catalogo no vuelve al bootstrap"
fresh; echo 'grant select on table public.revisiones_pregunta to authenticated;' >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(e) SELECT de cliente sobre las revisiones" "20261022100000_slice3_attempt_content_revisions: VERIFY con contadores distintos de 0"
grep -q 'VERIFY revisions_client_privileges = 1' "$tmp/out" || { echo "TEST FAIL: (e) sin el contador"; exit 1; }
off=supabase/migrations/20261108100300_v1_auto_demo.sql  # F14: el congelado vigente vive ahora en 20261108100300 (antes 20261022101300)
fresh; sed -i 's/^      insert into public.preguntas_intento (intento_id, pregunta_id, posicion, revision_pregunta_id, rol, anulada_al_inicio, sustituye_a_posicion)$/      insert into public.preguntas_intento (intento_id, pregunta_id, posicion, rol, anulada_al_inicio, sustituye_a_posicion)/; s/^      select p_intento_id, u.pregunta_id, u.ord::integer, r.id, u.rol, u.anul, u.sust$/      select p_intento_id, u.pregunta_id, u.ord::integer, u.rol, u.anul, u.sust/' "$w/$off"; mutated "$w/$off"
[ "$(grep -c '^      select p_intento_id, u.pregunta_id, u.ord::integer, u.rol, u.anul, u.sust$' "$w/$off")" = 1 ] || { echo "TEST FAIL: (f) la mutacion no toca exactamente el congelado vigente"; exit 1; }
expect_fail "(f) el congelado no liga la revision" "assertions.sql"
grep -q 'every frozen question bound to a revision' "$tmp/out" || { echo "TEST FAIL: (f) sin la asercion de la revision"; exit 1; }
# (g)/(h): la carrera debe fallar por su RESULTADO (mensaje semantico de expect/noerr), nunca por la secuenciacion (retencion, bloqueo, senal).
race_semantic() { # $1 = escenario, $2 = regex BRE del fallo semantico, $3 = regex de los ids de carrera cuya secuenciacion debe estar limpia
  grep -q "$2" "$tmp/out" || { grep "^  race" "$tmp/out"; echo "TEST FAIL: $1 sin el fallo semantico esperado"; exit 1; }
  ! grep -q "^  race \($3\): \(la conexion .* no llego a retener\|la conexion .* no se bloqueo\|la senal de liberacion vencio\|espera:\)" "$tmp/out" \
    || { grep "^  race" "$tmp/out"; echo "TEST FAIL: $1 fallo por la secuenciacion de la carrera, no por el cerrojo"; exit 1; }
  echo "ok:   $1 -> $(grep "$2" "$tmp/out" | head -1 | sed 's/^ *//')"
}
# (g) Mueve la linea del cerrojo `store-key:` de la funcion $2 justo antes de la primera linea de esa funcion que empieza por $3.
store_mig=supabase/migrations/20261022102900_v1_store_payments_concurrency.sql
move_lock() {
  awk -v fn="function public.$2(" -v marker="$3" '
    /^create (or replace )?function public\./ { cur = $0 }
    index(cur, fn) && /^  perform pg_advisory_xact_lock\(hashtextextended\(.store-key:/ && held == "" { held = $0; next }
    held != "" && !done && index(cur, fn) && index($0, marker) == 1 { print held; done = 1 }
    { print }
    END { if (held == "" || !done) exit 1 }' "$1" > "$1.mut" && mv "$1.mut" "$1"
}
fresh; move_lock "$w/$store_mig" app_store_refund_reversed "  perform pg_advisory_xact_lock(hashtextextended('wallet:'" || { echo "TEST FAIL: mutA no aplica"; exit 1; }; mutated "$w/$store_mig"
expect_fail "(g) mutA: cerrojo de la reversion movido bajo la busqueda" "carreras de tienda con dos conexiones"
race_semantic "(g) R1" "^  race R1\.1: '.*' (esperado 'REVERSAL_RECORDED')$" 'R1\.[12]'
fresh; move_lock "$w/$store_mig" app_store_refund_purchase "  return query select r.outcome" || { echo "TEST FAIL: mutA2 no aplica"; exit 1; }; mutated "$w/$store_mig"
expect_fail "(g2) mutA2: cerrojo del reembolso movido bajo la busqueda" "carreras de tienda con dos conexiones"
race_semantic "(g2) R2" "^  race R2\.1: '.*' (esperado 'REFUNDED|reembolsada|1|1')$" 'R2\.[12]'
fresh; move_lock "$w/$store_mig" app_store_credit_purchase "  return query select * from public.app_credit_payment_order(" || { echo "TEST FAIL: mutC no aplica"; exit 1; }; mutated "$w/$store_mig"
expect_fail "(g3) cerrojo del credito movido tras los huerfanos" "carreras de tienda con dos conexiones"
race_semantic "(g3) R3/R4" "^  race R3\.1: '.*' (esperado 'REVERSAL_HELD')$\|^  race R4\.1: '.*' (esperado 'en_revision|0|0')$" 'R[34]\.[12]'
r3=supabase/migrations/20261022103000_v1_store_payments_round3.sql
fresh
{ sed -n '1,/^-- 4\. N3-1:/p' "$w/$r3" | sed '$d'
  sed -n '/^create function public.app_store_reconcile_orphans/,/^\$\$;/p' "$w/$store_mig" \
    | sed 's/^create function/create or replace function/; s/^begin$/begin\n  -- mutante: pg_try_advisory_xact_lock solo en el texto; la fila se bloquea antes que la clave/'
  sed -n '/^-- 5\. Subscriptions:/,$p' "$w/$r3"; } > "$w/$r3.mut" && mv "$w/$r3.mut" "$w/$r3"; mutated "$w/$r3"
expect_fail "(h) N3-1: reconcile fila-antes-que-clave" "carreras de tienda con dos conexiones"
race_semantic "(h) D1 40P01" "^  race D1\.[12] [abc]: ERROR: *deadlock detected" 'D1\.[12]'
# (i) HF1: las cuatro funciones de disparador vuelven a SECURITY INVOKER (el 42501 de produccion como service_role) -> su VERIFY
hf1=supabase/migrations/20261115000000_v1_servicios_seccion_permiso.sql
fresh; sed -i '/^security definer$/d' "$w/$hf1"; mutated "$w/$hf1"
expect_fail "(i) HF1: funciones de disparador sin SECURITY DEFINER" "20261115000000_v1_servicios_seccion_permiso: VERIFY con contadores distintos de 0"
grep -q 'VERIFY hf1_trigger_function_not_security_definer = 4' "$tmp/out" || { echo "TEST FAIL: (i) sin el contador"; exit 1; }
# (j) C7: una tabla de public con INSERT por COLUMNAS para authenticated (con RLS: la segunda capa no excusa el grant) -> db-assert-no-client-writes.sql
fresh; printf '%s\n' "create table public.gate_probe_client_write (id integer primary key, nota text);" "alter table public.gate_probe_client_write enable row level security;" "grant insert (nota) on public.gate_probe_client_write to authenticated;" >> "$w/$rev"; mutated "$w/$rev"
expect_fail "(j) escritura directa de cliente en una tabla de public" "db-assert-no-client-writes.sql"
# (k) SI-1.4: la pendiente que cierra las 14 tablas heredadas ya no revoca examenes -> su VERIFY (cuenta 3: INSERT/UPDATE/DELETE de authenticated)
si14=supabase/migrations/20261119100000_v1_client_write_revoke_baseline.sql
fresh; sed -i '/^  public.examenes,$/d' "$w/$si14"; mutated "$w/$si14"
expect_fail "(k) SI-1.4: examenes sigue con escritura de authenticated" "20261119100000_v1_client_write_revoke_baseline: VERIFY con contadores distintos de 0"
grep -q 'VERIFY baseline_client_write_privilege = 3' "$tmp/out" || { echo "TEST FAIL: (k) sin el contador"; exit 1; }
echo "db-pg17-gate.test OK ($n escenarios)"

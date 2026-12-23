-- =============================================================================
-- SI-1.4 (2026-11-19, higiene del gate y del baseline, auditada por Control): ningun cliente (anon, authenticated) escribe
-- directo en las 14 tablas heredadas de contenido/planes. Forward-only, idempotente, UNA transaccion.
-- =============================================================================
--
-- SOLO GATE: NO SE APLICA A MAIN (decision del propietario, 2026-11-19; APTO con condiciones de Control). No se registra en
-- supabase_migrations de MAIN. Manifiesto ops/deploy/v1/main-migrations-2026-11-si14.manifest con clase `never`
-- (apply-main-migration.sh solo admite --verify-only). Sigue en PENDING_MIGRATIONS.txt porque el gate la necesita.
--
-- ESTADO DE MAIN: estas 14 tablas YA solo tienen SELECT para anon/authenticated: lo cerraron a mano (GO del propietario)
-- 20261023100000_security_content_admin_write_revoke y 20261023100600_security_plans_store_client_write_revoke, que NO son
-- pendientes del gate (DEBT-156b). En MAIN esta migracion es un NO-OP.
--
-- POR QUE EXISTE: supabase/baseline/main_shape_subset.sql es la captura de MAIN del 2026-10-14, ANTERIOR a esas dos, y aun
-- concede DELETE/INSERT/UPDATE a authenticated (lineas ~2864-2927); main_shape_subset_extra*.sql crean beneficios_plan,
-- capacidades_especialidad y suscripciones con los privilegios por defecto de Supabase (ALL para anon y authenticated). Con
-- esta pendiente, baseline + pendientes reproduce MAIN y scripts/db-assert-no-client-writes.sql corre SIN excepciones.
--
-- QUE HACE: REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON <14 tablas> FROM anon, authenticated. Nada mas: ningun SELECT,
-- REFERENCES, TRIGGER ni MAINTAIN, ningun privilegio de service_role, ninguna politica, ninguna fila.
-- BLOQUEO: solo reescribe pg_class.relacl (catalogo, milisegundos); lock_timeout 5s.
-- DATOS: ninguno.  INDICES: ninguno.  ORDEN: independiente de la imagen Ktor (Ktor escribe con service_role).
--
-- ROLLBACK: NO RECOMENDADO. Reabriria el agujero (escritura directa de clientes con la clave publica). El bloque de abajo
-- existe SOLO para que el gate PG17 compruebe que la huella vuelve a F0 en su contenedor desechable: devuelve EXACTAMENTE
-- los grants de la captura del baseline. NUNCA ejecutarlo en MAIN (alli concederia privilegios que MAIN no tiene).
-- ROLLBACK-BEGIN
-- begin;
-- grant insert, update, delete, truncate on table public.beneficios_plan, public.capacidades_especialidad, public.suscripciones to anon, authenticated;
-- grant insert, update, delete on table public.comunidades_autonomas, public.especialidades, public.etiquetas, public.etiquetas_pregunta, public.examenes, public.lotes_importacion_preguntas, public.opciones_pregunta, public.preguntas, public.preguntas_examen, public.recursos_pregunta, public.soluciones_pregunta to authenticated;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (solo lectura; cada fila debe tener failures = 0). Tambien vale contra MAIN antes y despues de aplicar.
-- VERIFY-BEGIN
-- with t(tabla) as (values ('beneficios_plan'), ('capacidades_especialidad'), ('suscripciones'), ('comunidades_autonomas'), ('especialidades'),
--                          ('etiquetas'), ('etiquetas_pregunta'), ('examenes'), ('lotes_importacion_preguntas'), ('opciones_pregunta'),
--                          ('preguntas'), ('preguntas_examen'), ('recursos_pregunta'), ('soluciones_pregunta'))
-- select 'baseline_client_write_privilege' as check_name, count(*)::bigint as failures,
--        string_agg(r.rol || ' ' || p.priv || ' ' || t.tabla, ', ') as info
-- from t cross join unnest(array['anon', 'authenticated']) as r(rol) cross join unnest(array['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) as p(priv)
-- where to_regclass(format('public.%I', t.tabla)) is null
--    or has_table_privilege(r.rol::name, format('public.%I', t.tabla)::regclass, p.priv)
--    or (p.priv in ('INSERT', 'UPDATE') and has_any_column_privilege(r.rol::name, format('public.%I', t.tabla)::regclass, p.priv))
-- VERIFY-END

begin;

set local lock_timeout = '5s';

revoke insert, update, delete, truncate on table
  public.beneficios_plan,
  public.capacidades_especialidad,
  public.suscripciones,
  public.comunidades_autonomas,
  public.especialidades,
  public.etiquetas,
  public.etiquetas_pregunta,
  public.examenes,
  public.lotes_importacion_preguntas,
  public.opciones_pregunta,
  public.preguntas,
  public.preguntas_examen,
  public.recursos_pregunta,
  public.soluciones_pregunta
from anon, authenticated;

commit;

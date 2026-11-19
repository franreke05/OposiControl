-- C7 (seguridad, plan 2026-11-19): NINGUNA tabla (ni vista, ni tabla particionada) del esquema `public` admite escritura
-- directa de un cliente. `anon` y `authenticated` son los roles con los que PostgREST ejecuta las peticiones de la app con la
-- clave publica: todo cambio de datos pasa por Ktor (service_role) o por una RPC SECURITY DEFINER revisada. Un INSERT/UPDATE/
-- DELETE/TRUNCATE concedido a esos roles (o a PUBLIC, que ambos heredan), tambien por columnas, es un fallo aunque haya RLS:
-- RLS es la segunda capa.
--
-- DEUDA CONOCIDA (primera ejecucion, gate PG17 sobre la forma de MAIN 2026-10-14 + pendientes, 2026-11-19): 14 tablas heredadas
-- conservan grants de escritura de cliente (las de contenido de la epoca en que el panel escribia directo a Supabase, con RLS
-- `es_admin()`, y tres con grants completos tambien para anon). Se toleran EXACTAMENTE esas ternas (tabla, rol, privilegio)
-- para que el control vigile desde hoy cualquier grant NUEVO; quitarlas requiere una migracion REVOKE (decision del
-- propietario, ver acta docs/ledger/2026/11/2026-11-19-ss-seguridad.md). Al revocarlas, borrar su fila de `known_debt`.
--
-- Solo lee el catalogo (has_table_privilege): se ejecuta en el gate PG17 (scripts/db-pg17-gate.sh, tras assertions.sql) y,
-- en modo lectura, contra MAIN como VERIFY:  psql "$MAIN_RO_URL" -X -v ON_ERROR_STOP=1 -f scripts/db-assert-no-client-writes.sql
-- Falla (ERROR, codigo de salida != 0) listando cada `tabla rol privilegio` NO tolerado; sin error = conforme.
\set ON_ERROR_STOP 1
do $$
declare
  offenders text;
  tolerated integer;
begin
  create temporary table known_debt (tabla text, rol text, privs text[]) on commit drop;
  insert into known_debt values
    ('beneficios_plan',             'anon',          array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('beneficios_plan',             'authenticated', array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('capacidades_especialidad',    'anon',          array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('capacidades_especialidad',    'authenticated', array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('suscripciones',               'anon',          array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('suscripciones',               'authenticated', array['INSERT','UPDATE','DELETE','TRUNCATE']),
    ('comunidades_autonomas',       'authenticated', array['INSERT','UPDATE','DELETE']),
    ('especialidades',              'authenticated', array['INSERT','UPDATE','DELETE']),
    ('etiquetas',                   'authenticated', array['INSERT','UPDATE','DELETE']),
    ('etiquetas_pregunta',          'authenticated', array['INSERT','UPDATE','DELETE']),
    ('examenes',                    'authenticated', array['INSERT','UPDATE','DELETE']),
    ('lotes_importacion_preguntas', 'authenticated', array['INSERT','UPDATE','DELETE']),
    ('opciones_pregunta',           'authenticated', array['INSERT','UPDATE','DELETE']),
    ('preguntas',                   'authenticated', array['INSERT','UPDATE','DELETE']),
    ('preguntas_examen',            'authenticated', array['INSERT','UPDATE','DELETE']),
    ('recursos_pregunta',           'authenticated', array['INSERT','UPDATE','DELETE']),
    ('soluciones_pregunta',         'authenticated', array['INSERT','UPDATE','DELETE']);

  create temporary table client_writes on commit drop as
  select c.relname::text as tabla, r.rolname::text as rol, p.priv
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public'
    cross join (select rolname from pg_roles where rolname in ('anon', 'authenticated')) r
    cross join (values ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE')) p(priv)
   where c.relkind in ('r', 'p', 'v', 'm', 'f')
     and (has_table_privilege(r.rolname, c.oid, p.priv)
          -- un GRANT por columnas (p. ej. UPDATE (nombre)) tambien es escritura directa
          or (p.priv in ('INSERT', 'UPDATE') and has_any_column_privilege(r.rolname, c.oid, p.priv)));

  select string_agg(format('%s %s %s', w.tabla, w.rol, w.priv), ', ' order by w.tabla, w.rol, w.priv)
    into offenders
    from client_writes w
   where not exists (select 1 from known_debt d where d.tabla = w.tabla and d.rol = w.rol and w.priv = any (d.privs));
  if offenders is not null then
    raise exception 'ASSERT FAILED: client write privilege on public tables: %', offenders;
  end if;
  select count(*) into tolerated from client_writes;
  raise notice 'OK no new anon/authenticated write privilege on public tables (% known-debt grants tolerated)', tolerated;
end $$;

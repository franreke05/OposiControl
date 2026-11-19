-- C7 (seguridad, plan 2026-11-19): NINGUNA tabla (ni vista, ni tabla particionada) del esquema `public` admite escritura
-- directa de un cliente. `anon` y `authenticated` son los roles con los que PostgREST ejecuta las peticiones de la app con la
-- clave publica: todo cambio de datos pasa por Ktor (service_role) o por una RPC SECURITY DEFINER revisada. Un INSERT/UPDATE/
-- DELETE/TRUNCATE concedido a esos roles (o a PUBLIC, que ambos heredan), tambien por columnas, es un fallo aunque haya RLS:
-- RLS es la segunda capa.
--
-- SIN EXCEPCIONES (SI-1.4, 2026-11-19): la primera version (SS) toleraba 14 tablas heredadas porque la captura del baseline
-- (MAIN 2026-10-14) es anterior a 20261023100000/20261023100600, que en MAIN ya las dejaron en solo SELECT para clientes. La
-- pendiente 20261119100000_v1_client_write_revoke_baseline reproduce ese estado en el gate: ya no se tolera ninguna terna.
--
-- Solo lee el catalogo (has_table_privilege): se ejecuta en el gate PG17 (scripts/db-pg17-gate.sh, tras assertions.sql) y,
-- en modo lectura, contra MAIN como VERIFY:  psql "$MAIN_RO_URL" -X -v ON_ERROR_STOP=1 -f scripts/db-assert-no-client-writes.sql
-- Falla (ERROR, codigo de salida != 0) listando cada `tabla rol privilegio`; sin error = conforme.
\set ON_ERROR_STOP 1
do $$
declare
  offenders text;
begin
  select string_agg(format('%s %s %s', c.relname, r.rolname, p.priv), ', ' order by c.relname, r.rolname, p.priv)
    into offenders
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public'
    cross join (select rolname from pg_roles where rolname in ('anon', 'authenticated')) r
    cross join (values ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE')) p(priv)
   where c.relkind in ('r', 'p', 'v', 'm', 'f')
     and (has_table_privilege(r.rolname, c.oid, p.priv)
          -- un GRANT por columnas (p. ej. UPDATE (nombre)) tambien es escritura directa
          or (p.priv in ('INSERT', 'UPDATE') and has_any_column_privilege(r.rolname, c.oid, p.priv)));
  if offenders is not null then
    raise exception 'ASSERT FAILED: client write privilege on public tables: %', offenders;
  end if;
  raise notice 'OK no anon/authenticated write privilege on public tables (0 exceptions)';
end $$;

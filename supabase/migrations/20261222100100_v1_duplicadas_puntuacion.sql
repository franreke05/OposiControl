-- V1 (peticion 10 de contenido, 2026-12-22): the duplicate detector ignores punctuation that carries no meaning. Forward-only.
-- "Paciente febril, con tos." and "Paciente febril con tos" are the same question; "1,5 mg" and "15 mg", or "-5" and "5", are not.
-- New private.clave_duplicado_pregunta(text) (+ the two helpers for the options), used in the THREE places at once: admin_import_lote_duplicados, the
-- duplicates check and the link check (IMPORT_LINK_TARGET_INVALID) of admin_import_lote_preguntas. private.normalizar_texto_pregunta is NOT changed: the
-- stored lot fingerprints (import_lote_huella) depend on it.
-- admin_import_lote_duplicados returns one more column, respuesta_distinta (same text, other correct answer). An older server ignores it.
-- Requires 20261022102000. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate)
-- ROLLBACK-BEGIN
-- begin;
-- drop function if exists public.admin_import_lote_duplicados(uuid);
-- create or replace function public.admin_import_lote_duplicados(p_lote_id uuid)
--  returns table(staging_id uuid, origen text, pregunta_id uuid, codigo_pregunta text, staging_original_id uuid)
--  language sql
--  stable security definer
--  set search_path to ''
-- as $function$
--   with lote as (
--     select case e.tipo_examen when 'rafaga' then 'rafaga' when 'razonado' then 'razonada' when 'inmersivo' then 'inmersiva' end as tipo
--       from public.lotes_importacion_preguntas l
--       join public.examenes e on e.id = l.examen_id
--      where l.id = p_lote_id
--   ),
--   filas as (
--     select s.id, s.posicion,
--            private.normalizar_texto_pregunta(s.titulo) as titulo_n,
--            concat_ws(chr(31), private.normalizar_texto_pregunta(s.opcion_a), private.normalizar_texto_pregunta(s.opcion_b),
--                      private.normalizar_texto_pregunta(s.opcion_c), private.normalizar_texto_pregunta(s.opcion_d)) as opciones_n
--       from public.preguntas_parseadas_staging s
--      where s.lote_id = p_lote_id
--        and s.pregunta_id is null
--   ),
--   candidatas as (
--     select f.id as staging_id, p.id as pregunta_id, p.codigo_pregunta, f.opciones_n
--       from filas f
--       cross join lote
--       join public.preguntas p
--         on p.tipo_pregunta = lote.tipo
--        and p.activa
--        and private.normalizar_texto_pregunta(p.titulo) = f.titulo_n
--   )
--   select c.staging_id, 'banco'::text, c.pregunta_id, c.codigo_pregunta, null::uuid
--     from candidatas c
--    where c.opciones_n = (
--            select concat_ws(chr(31),
--                     private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'A')),
--                     private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'B')),
--                     private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'C')),
--                     private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'D')))
--              from public.opciones_pregunta o
--             where o.pregunta_id = c.pregunta_id)
--   union all
--   -- Entre paréntesis: sin ellos el ORDER BY del DISTINCT ON se aplicaría a toda la UNION y no compilaría.
--   (select distinct on (f2.id) f2.id, 'lote'::text, null::uuid, null::text, f1.id
--      from filas f1
--      join filas f2 on f2.titulo_n = f1.titulo_n and f2.opciones_n = f1.opciones_n and f2.posicion > f1.posicion
--     order by f2.id, f1.posicion)
-- $function$;
-- revoke all on function public.admin_import_lote_duplicados(uuid) from public, anon, authenticated;
-- grant execute on function public.admin_import_lote_duplicados(uuid) to service_role;
-- create or replace function public.admin_import_lote_preguntas(
--   p_lote_id uuid,
--   p_confirmar_examen_publicado boolean default false,
--   p_actor_id uuid default null)
--  returns jsonb
--  language plpgsql
--  security definer
--  set search_path to ''
-- as $function$
-- declare
--   v_lote record;
--   v_examen record;
--   v_tipo_pregunta text;
--   v_posiciones text;
--   v_a_publicar integer;
--   v_relaciones_cambiadas integer;
--   v_fila record;
--   v_creada jsonb;
--   v_nuevas integer := 0;
--   v_vinculadas integer := 0;
--   v_ya_vinculada boolean;
--   v_huella text;
--   v_hay_reserva boolean;
--   v_orden integer;
--   v_pregunta uuid;
--   v_reservas integer := 0;
--   v_problema text;
--   v_publicado boolean;
-- begin
--   if p_lote_id is null then
--     raise exception 'IMPORT_LOTE_ID_REQUIRED';
--   end if;
--
--   perform 1
--     from public.examenes e
--    where e.id = (select l.examen_id from public.lotes_importacion_preguntas l where l.id = p_lote_id)
--      for key share;
--
--   select l.id, l.examen_id, l.tipo_examen, l.estado, l.codigo_examen
--     into v_lote
--     from public.lotes_importacion_preguntas l
--    where l.id = p_lote_id
--      for update;
--   if not found then
--     raise exception 'IMPORT_LOTE_NOT_FOUND';
--   end if;
--
--   if v_lote.estado = 'importado' then
--     return private.import_lote_totales(p_lote_id) || jsonb_build_object('ejecutado', false, 'nuevas', 0, 'vinculadas', 0);
--   end if;
--   if v_lote.estado not in ('parseado', 'revisado', 'fallido') then
--     raise exception 'IMPORT_LOTE_STATE_INVALID';
--   end if;
--
--   perform 1
--     from public.preguntas_parseadas_staging s
--    where s.lote_id = p_lote_id
--    order by s.posicion
--      for update;
--
--   select e.id, e.tipo_examen, e.codigo_examen, e.es_oficial, e.publicado_en is not null as publicado
--     into v_examen
--     from public.examenes e
--    where e.id = v_lote.examen_id;
--   if not found then
--     raise exception 'IMPORT_EXAM_NOT_FOUND';
--   end if;
--   if v_lote.tipo_examen is distinct from v_examen.tipo_examen then
--     raise exception 'IMPORT_TYPE_MISMATCH';
--   end if;
--   -- FA37: the file header (CODIGO_EXAMEN) must name the exam the lot was created for
--   if v_lote.codigo_examen is not null and v_lote.codigo_examen is distinct from v_examen.codigo_examen then
--     raise exception 'IMPORT_EXAM_CODE_MISMATCH';
--   end if;
--   v_tipo_pregunta := case v_examen.tipo_examen
--                        when 'rafaga' then 'rafaga' when 'razonado' then 'razonada' when 'inmersivo' then 'inmersiva' end;
--   if v_tipo_pregunta is null then
--     raise exception 'IMPORT_EXAM_TYPE_UNKNOWN';
--   end if;
--
--   perform pg_advisory_xact_lock(hashtext('oposicontrol.import_lote'), hashtext(v_tipo_pregunta));
--
--   if exists (select 1 from public.preguntas_parseadas_staging s
--               where s.lote_id = p_lote_id and s.pregunta_id is null
--                 and s.estado_parseo not in ('ok', 'aprobada', 'omitida')) then
--     raise exception 'IMPORT_PENDING_REVIEW';
--   end if;
--
--   -- FA37: duplicate-lot guard. The fingerprint is the normalised content of the rows about to be published (block, text, options, answer, annulment, link decision).
--   v_huella := private.import_lote_huella(p_lote_id);
--   if v_huella is not null and exists (select 1 from public.lotes_importacion_preguntas o
--                                        where o.examen_id = v_lote.examen_id and o.id <> p_lote_id and o.estado = 'importado' and o.huella = v_huella) then
--     raise exception 'IMPORT_LOT_DUPLICATE'
--       using detail = (select o.id::text from public.lotes_importacion_preguntas o
--                        where o.examen_id = v_lote.examen_id and o.id <> p_lote_id and o.estado = 'importado' and o.huella = v_huella limit 1);
--   end if;
--
--   select string_agg(s.posicion::text, ',' order by s.posicion)
--     into v_posiciones
--     from public.preguntas_parseadas_staging s
--    where s.lote_id = p_lote_id and s.pregunta_id is null
--      and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is null
--      and (private.normalizar_texto_pregunta(s.titulo) = ''
--           or private.normalizar_texto_pregunta(s.opcion_a) = ''
--           or private.normalizar_texto_pregunta(s.opcion_b) = ''
--           or private.normalizar_texto_pregunta(s.opcion_c) = ''
--           or private.normalizar_texto_pregunta(s.opcion_d) = ''
--           or s.respuesta_correcta is null
--           or (v_tipo_pregunta in ('razonada', 'inmersiva')
--               and private.normalizar_texto_pregunta(s.razonamiento) = ''));
--   if v_posiciones is not null then
--     raise exception 'IMPORT_ROW_INCOMPLETE'
--       using detail = case when length(v_posiciones) <= 200 then v_posiciones
--                           else regexp_replace(left(v_posiciones, 200), ',[0-9]*$', '') end;
--   end if;
--
--   if exists (
--        select 1
--          from public.admin_import_lote_duplicados(p_lote_id) d
--          join public.preguntas_parseadas_staging s on s.id = d.staging_id
--         where d.origen = 'banco'
--           and s.estado_parseo in ('ok', 'aprobada')
--           and s.vincular_pregunta_id is null)
--      or exists (
--        select 1
--          from public.preguntas_parseadas_staging a
--          join public.preguntas_parseadas_staging b
--            on b.lote_id = a.lote_id and b.posicion > a.posicion
--         where a.lote_id = p_lote_id
--           and a.pregunta_id is null and b.pregunta_id is null
--           and a.estado_parseo in ('ok', 'aprobada') and b.estado_parseo in ('ok', 'aprobada')
--           and private.normalizar_texto_pregunta(a.titulo) = private.normalizar_texto_pregunta(b.titulo)
--           and private.normalizar_texto_pregunta(a.opcion_a) = private.normalizar_texto_pregunta(b.opcion_a)
--           and private.normalizar_texto_pregunta(a.opcion_b) = private.normalizar_texto_pregunta(b.opcion_b)
--           and private.normalizar_texto_pregunta(a.opcion_c) = private.normalizar_texto_pregunta(b.opcion_c)
--           and private.normalizar_texto_pregunta(a.opcion_d) = private.normalizar_texto_pregunta(b.opcion_d))
--   then
--     raise exception 'IMPORT_DUPLICATES_UNRESOLVED';
--   end if;
--
--   perform 1
--     from public.preguntas p
--    where p.id in (select s.vincular_pregunta_id
--                     from public.preguntas_parseadas_staging s
--                    where s.lote_id = p_lote_id and s.pregunta_id is null
--                      and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is not null)
--    order by p.id
--      for share;
--
--   if exists (
--     select 1
--       from public.preguntas_parseadas_staging s
--       left join public.preguntas p on p.id = s.vincular_pregunta_id
--      where s.lote_id = p_lote_id and s.pregunta_id is null
--        and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is not null
--        and (p.id is null or not p.activa
--          or p.tipo_pregunta <> v_tipo_pregunta
--          or private.normalizar_texto_pregunta(p.titulo)
--               is distinct from private.normalizar_texto_pregunta(s.titulo)
--          or (select concat_ws(chr(31),
--                private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'A')),
--                private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'B')),
--                private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'C')),
--                private.normalizar_texto_pregunta(max(o.texto_opcion) filter (where o.letra = 'D')))
--                from public.opciones_pregunta o where o.pregunta_id = p.id)
--               is distinct from concat_ws(chr(31),
--                private.normalizar_texto_pregunta(s.opcion_a),
--                private.normalizar_texto_pregunta(s.opcion_b),
--                private.normalizar_texto_pregunta(s.opcion_c),
--                private.normalizar_texto_pregunta(s.opcion_d)))) then
--     raise exception 'IMPORT_LINK_TARGET_INVALID';
--   end if;
--
--   perform 1 from public.examenes e where e.id = v_examen.id for no key update;
--
--   -- FA37: reserves / annulled / demo rules of an OFFICIAL exam (the exam is locked here, so the counts are stable).
--   v_hay_reserva := exists (select 1 from public.preguntas_parseadas_staging s
--                             where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'RESERVA');
--   if v_hay_reserva and not v_examen.es_oficial then
--     raise exception 'IMPORT_RESERVE_REQUIRES_OFFICIAL_EXAM';
--   end if;
--   -- linking a question that is already in this exam never moves it between MAIN and RESERVE
--   if exists (select 1 from public.preguntas_parseadas_staging s
--                join public.preguntas_examen pe on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
--               where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
--                 and (s.bloque = 'RESERVA') is distinct from pe.es_reserva) then
--     raise exception 'IMPORT_BLOCK_CONFLICT';
--   end if;
--   -- a demo question is a fixed evaluable MAIN question: never a reserve, never annulled
--   if exists (select 1 from public.preguntas_parseadas_staging s
--                join public.preguntas_examen pe on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
--               where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
--                 and pe.es_demo and (s.bloque = 'RESERVA' or s.anulada)) then
--     raise exception 'IMPORT_DEMO_CONFLICT';
--   end if;
--   -- new MAIN rows would be placed after the reserves already in the exam (reserves always come last)
--   if exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.es_reserva)
--      and exists (select 1 from public.preguntas_parseadas_staging s
--                   where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'PRINCIPAL'
--                     and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id)) then
--     raise exception 'IMPORT_MAIN_AFTER_RESERVE';
--   end if;
--   select coalesce(max(pe.orden_reserva), 0) into v_orden from public.preguntas_examen pe where pe.examen_id = v_examen.id;
--
--   -- Relaciones NUEVAS: las que ocupan una posición (cuentan para el tope de 200).
--   select count(*)::integer
--     into v_a_publicar
--     from public.preguntas_parseadas_staging s
--    where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
--      and not exists (select 1 from public.preguntas_examen pe
--                       where pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id);
--   if (select count(*) from public.preguntas_examen pe where pe.examen_id = v_examen.id) + v_a_publicar > 200 then
--     raise exception 'EXAM_QUESTION_LIMIT_REACHED';
--   end if;
--
--   -- Relaciones EXISTENTES cuya anulación cambia: alteran la puntuación de un examen ya en marcha.
--   select count(*)::integer
--     into v_relaciones_cambiadas
--     from public.preguntas_parseadas_staging s
--     join public.preguntas_examen pe
--       on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
--    where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
--      and (pe.anulada is distinct from s.anulada
--           or pe.motivo_anulacion is distinct from (case when s.anulada then nullif(btrim(s.motivo_anulacion), '') else null end));
--
--   if v_a_publicar + v_relaciones_cambiadas > 0
--      and (select e.publicado_en is not null and e.activo from public.examenes e where e.id = v_examen.id)
--      and not coalesce(p_confirmar_examen_publicado, false) then
--     raise exception 'IMPORT_EXAM_PUBLISHED_CONFIRMATION_REQUIRED';
--   end if;
--
--   for v_fila in
--     select s.id, s.titulo, s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d, s.respuesta_correcta,
--            s.razonamiento, s.fuente_texto, s.vincular_pregunta_id, s.anulada, s.motivo_anulacion, s.bloque
--       from public.preguntas_parseadas_staging s
--      where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
--      order by (s.bloque = 'RESERVA'), s.posicion
--   loop
--     if v_fila.vincular_pregunta_id is not null then
--       -- Vincular NO toca la pregunta global: sólo crea/actualiza la relación con ESTE examen.
--       select l.ya_vinculada into v_ya_vinculada
--         from public.admin_link_question_to_exam(v_examen.id, v_fila.vincular_pregunta_id, null,
--                                                 v_fila.anulada, v_fila.motivo_anulacion) as l;
--       v_pregunta := v_fila.vincular_pregunta_id;
--       update public.preguntas_parseadas_staging s
--          set pregunta_id = v_fila.vincular_pregunta_id,
--              estado_parseo = 'importada'
--        where s.id = v_fila.id;
--       if not coalesce(v_ya_vinculada, false) then
--         v_vinculadas := v_vinculadas + 1;
--       end if;
--     else
--       v_creada := public.admin_create_question(
--         gen_random_uuid(),
--         v_tipo_pregunta,
--         v_fila.titulo,
--         jsonb_build_array(
--           jsonb_build_object('letra', 'A', 'texto', v_fila.opcion_a, 'es_correcta', v_fila.respuesta_correcta = 'A'),
--           jsonb_build_object('letra', 'B', 'texto', v_fila.opcion_b, 'es_correcta', v_fila.respuesta_correcta = 'B'),
--           jsonb_build_object('letra', 'C', 'texto', v_fila.opcion_c, 'es_correcta', v_fila.respuesta_correcta = 'C'),
--           jsonb_build_object('letra', 'D', 'texto', v_fila.opcion_d, 'es_correcta', v_fila.respuesta_correcta = 'D')),
--         case when v_tipo_pregunta = 'rafaga' then null else v_fila.razonamiento end,
--         case when v_tipo_pregunta = 'rafaga' then null else v_fila.fuente_texto end,
--         null,
--         true,
--         v_examen.id,
--         null,
--         p_lote_id,
--         p_actor_id,
--         v_fila.anulada,
--         v_fila.motivo_anulacion);
--       v_pregunta := (v_creada ->> 'pregunta_id')::uuid;
--       update public.preguntas_parseadas_staging s
--          set pregunta_id = (v_creada ->> 'pregunta_id')::uuid,
--              codigo_pregunta_generado = v_creada ->> 'codigo_pregunta',
--              estado_parseo = 'importada'
--        where s.id = v_fila.id;
--       v_nuevas := v_nuevas + 1;
--     end if;
--     -- FA37: reserves are appended after every MAIN row (the loop order) and numbered in the lot order, continuing the exam's own numbering
--     if v_fila.bloque = 'RESERVA' and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta and pe.es_reserva) then
--       v_orden := v_orden + 1;
--       v_reservas := v_reservas + 1;
--       update public.preguntas_examen pe set es_reserva = true, orden_reserva = v_orden where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta;
--     end if;
--   end loop;
--
--   -- FA37: a lot that declares reserves, or lands in a PUBLISHED exam, must leave a coherent official exam (more annulled than reserves, order gaps...)
--   v_problema := private.official_rules_problem(v_examen.id);
--   v_publicado := v_examen.publicado;
--   if v_problema is not null and (v_hay_reserva or v_publicado) then
--     raise exception 'IMPORT_OFFICIAL_RULES_INVALID' using hint = v_problema;
--   end if;
--
--   update public.lotes_importacion_preguntas l
--      set estado = 'importado',
--          huella = v_huella,
--          total_importadas = (select count(*) from public.preguntas_parseadas_staging s
--                               where s.lote_id = l.id and s.pregunta_id is not null),
--          mensaje_error = null
--    where l.id = p_lote_id;
--
--   return private.import_lote_totales(p_lote_id)
--     || jsonb_build_object(
--          'ejecutado', true,
--          'nuevas', v_nuevas,
--          'vinculadas', v_vinculadas,
--          'anuladas', (select count(*) from public.preguntas_parseadas_staging s
--                        where s.lote_id = p_lote_id and s.pregunta_id is not null and s.anulada),
--          'reservas', v_reservas,
--          'huella', v_huella,
--          'problema', v_problema,
--          'avisos', to_jsonb(private.official_rules_warnings(v_examen.id)));
-- end;
-- $function$;
-- drop function if exists private.clave_duplicado_opciones_banco(uuid);
-- drop function if exists private.clave_duplicado_opciones(text, text, text, text);
-- drop function if exists private.clave_duplicado_gruesa(text);
-- drop function if exists private.clave_duplicado_pregunta(text);
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'clave_duplicado_missing_or_public' as check_name,
--        (select count(*) from (values ('private.clave_duplicado_pregunta(text)'), ('private.clave_duplicado_opciones(text,text,text,text)'), ('private.clave_duplicado_opciones_banco(uuid)'), ('private.clave_duplicado_gruesa(text)')) f(n)
--          where to_regprocedure(f.n) is null or has_function_privilege('anon', to_regprocedure(f.n), 'execute') or has_function_privilege('authenticated', to_regprocedure(f.n), 'execute'))::bigint as failures
-- union all
-- select 'import_functions_not_service_role_only',
--        (select count(*) from (values ('public.admin_import_lote_duplicados(uuid)'), ('public.admin_import_lote_preguntas(uuid,boolean,uuid)')) f(n)
--          where has_function_privilege('anon', f.n, 'execute') or has_function_privilege('authenticated', f.n, 'execute') or not has_function_privilege('service_role', f.n, 'execute'))::bigint
-- union all
-- select 'import_functions_not_using_the_key',
--        (select count(*) from (values ('public.admin_import_lote_duplicados(uuid)'), ('public.admin_import_lote_preguntas(uuid,boolean,uuid)')) f(n)
--          where position('clave_duplicado_pregunta' in pg_get_functiondef(f.n::regprocedure)) = 0)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('private.import_lote_huella(uuid)') is null or to_regprocedure('public.admin_import_lote_duplicados(uuid)') is null then
    raise exception using errcode = 'P0001', message = 'V1_CLAVE_DUPLICADO_PREFLIGHT', hint = 'apply 20261022102000 first';
  end if;
end
$$;

-- Punctuation becomes a space unless it belongs to a number: . , : keep when a digit follows and no letter precedes (1,5 / .5 / 1:2), quotes and ! keep right
-- after a digit (5', 5!). Everything else that may carry meaning (+ - / < > % = parentheses, units) is kept. A text made only of punctuation keeps its own text.
create function private.clave_duplicado_pregunta(p_texto text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select coalesce(nullif(btrim(regexp_replace(
           regexp_replace(n.t, '[;¿?¡«»“„‘…`´]|(?<![0-9])[!''"’”]|[.,:](?![0-9])|(?<=[[:alpha:]])[.,:]', ' ', 'g'), '\s+', ' ', 'g')), ''), n.t)
    from (select private.normalizar_texto_pregunta(replace(p_texto, chr(160), ' ')) as t) n
$$;
revoke all on function private.clave_duplicado_pregunta(text) from public, anon, authenticated;

-- Prefilter: two texts with the same exact key always share this one (it only removes characters the exact key may remove, everywhere). Never decides on its own.
create function private.clave_duplicado_gruesa(p_texto text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select translate(lower(coalesce(p_texto, '')),
                   ';¿?¡«»“„‘…`´!''"’”.,: ' || chr(9) || chr(10) || chr(11) || chr(12) || chr(13) || chr(133) || chr(160) || chr(5760) || chr(8192) || chr(8193) || chr(8194)
                   || chr(8195) || chr(8196) || chr(8197) || chr(8198) || chr(8199) || chr(8200) || chr(8201) || chr(8202) || chr(8232) || chr(8233) || chr(8239) || chr(8287) || chr(12288), '')
$$;
revoke all on function private.clave_duplicado_gruesa(text) from public, anon, authenticated;

create function private.clave_duplicado_opciones(p_a text, p_b text, p_c text, p_d text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select concat_ws(chr(31), private.clave_duplicado_pregunta(p_a), private.clave_duplicado_pregunta(p_b), private.clave_duplicado_pregunta(p_c), private.clave_duplicado_pregunta(p_d))
$$;
revoke all on function private.clave_duplicado_opciones(text, text, text, text) from public, anon, authenticated;

create function private.clave_duplicado_opciones_banco(p_pregunta uuid)
returns text
language sql
stable
set search_path = ''
as $$
  select private.clave_duplicado_opciones(max(o.texto_opcion) filter (where o.letra = 'A'), max(o.texto_opcion) filter (where o.letra = 'B'),
                                          max(o.texto_opcion) filter (where o.letra = 'C'), max(o.texto_opcion) filter (where o.letra = 'D'))
    from public.opciones_pregunta o where o.pregunta_id = p_pregunta
$$;
revoke all on function private.clave_duplicado_opciones_banco(uuid) from public, anon, authenticated;

drop function public.admin_import_lote_duplicados(uuid);
create function public.admin_import_lote_duplicados(p_lote_id uuid)
 returns table(staging_id uuid, origen text, pregunta_id uuid, codigo_pregunta text, staging_original_id uuid, respuesta_distinta boolean)
 language sql
 stable security definer
 set search_path to ''
as $function$
  with lote as (
    select case e.tipo_examen when 'rafaga' then 'rafaga' when 'razonado' then 'razonada' when 'inmersivo' then 'inmersiva' end as tipo
      from public.lotes_importacion_preguntas l
      join public.examenes e on e.id = l.examen_id
     where l.id = p_lote_id
  ),
  filas as materialized (
    select s.id, s.posicion, s.respuesta_correcta, private.clave_duplicado_gruesa(s.titulo) as titulo_g,
           private.clave_duplicado_pregunta(s.titulo) as titulo_n,
           private.clave_duplicado_opciones(s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d) as opciones_n
      from public.preguntas_parseadas_staging s
     where s.lote_id = p_lote_id
       and s.pregunta_id is null
  ),
  banco as materialized (
    -- cheap key first (no regular expression over the whole bank); the exact key only for the few that share it
    select p.id, p.codigo_pregunta, p.titulo, private.clave_duplicado_gruesa(p.titulo) as titulo_g
      from public.preguntas p
     where p.activa and p.tipo_pregunta = (select lote.tipo from lote)
  ),
  -- materialized on purpose: otherwise the planner hashes the exact keys of EVERY bank question
  candidatas as materialized (
    select f.id as staging_id, f.respuesta_correcta, f.titulo_n, f.opciones_n, b.id, b.codigo_pregunta, b.titulo
      from filas f join banco b on b.titulo_g = f.titulo_g
  )
  select b.staging_id, 'banco'::text, b.id, b.codigo_pregunta, null::uuid,
         coalesce((select o.letra from public.soluciones_pregunta sp join public.opciones_pregunta o on o.id = sp.opcion_correcta_id
                    where sp.pregunta_id = b.id) is distinct from b.respuesta_correcta, true)
    from candidatas b
   where private.clave_duplicado_pregunta(b.titulo) = b.titulo_n
     and b.opciones_n = private.clave_duplicado_opciones_banco(b.id)
  union all
  (select distinct on (f2.id) f2.id, 'lote'::text, null::uuid, null::text, f1.id, f1.respuesta_correcta is distinct from f2.respuesta_correcta
     from filas f1
     join filas f2 on f2.titulo_n = f1.titulo_n and f2.opciones_n = f1.opciones_n and f2.posicion > f1.posicion
    order by f2.id, f1.posicion)
$function$;
revoke all on function public.admin_import_lote_duplicados(uuid) from public, anon, authenticated;
grant execute on function public.admin_import_lote_duplicados(uuid) to service_role;

create or replace function public.admin_import_lote_preguntas(
  p_lote_id uuid,
  p_confirmar_examen_publicado boolean default false,
  p_actor_id uuid default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_lote record;
  v_examen record;
  v_tipo_pregunta text;
  v_posiciones text;
  v_a_publicar integer;
  v_relaciones_cambiadas integer;
  v_fila record;
  v_creada jsonb;
  v_nuevas integer := 0;
  v_vinculadas integer := 0;
  v_ya_vinculada boolean;
  v_huella text;
  v_hay_reserva boolean;
  v_orden integer;
  v_pregunta uuid;
  v_reservas integer := 0;
  v_problema text;
  v_publicado boolean;
begin
  if p_lote_id is null then
    raise exception 'IMPORT_LOTE_ID_REQUIRED';
  end if;

  perform 1
    from public.examenes e
   where e.id = (select l.examen_id from public.lotes_importacion_preguntas l where l.id = p_lote_id)
     for key share;

  select l.id, l.examen_id, l.tipo_examen, l.estado, l.codigo_examen
    into v_lote
    from public.lotes_importacion_preguntas l
   where l.id = p_lote_id
     for update;
  if not found then
    raise exception 'IMPORT_LOTE_NOT_FOUND';
  end if;

  if v_lote.estado = 'importado' then
    return private.import_lote_totales(p_lote_id) || jsonb_build_object('ejecutado', false, 'nuevas', 0, 'vinculadas', 0);
  end if;
  if v_lote.estado not in ('parseado', 'revisado', 'fallido') then
    raise exception 'IMPORT_LOTE_STATE_INVALID';
  end if;

  perform 1
    from public.preguntas_parseadas_staging s
   where s.lote_id = p_lote_id
   order by s.posicion
     for update;

  select e.id, e.tipo_examen, e.codigo_examen, e.es_oficial, e.publicado_en is not null as publicado
    into v_examen
    from public.examenes e
   where e.id = v_lote.examen_id;
  if not found then
    raise exception 'IMPORT_EXAM_NOT_FOUND';
  end if;
  if v_lote.tipo_examen is distinct from v_examen.tipo_examen then
    raise exception 'IMPORT_TYPE_MISMATCH';
  end if;
  -- FA37: the file header (CODIGO_EXAMEN) must name the exam the lot was created for
  if v_lote.codigo_examen is not null and v_lote.codigo_examen is distinct from v_examen.codigo_examen then
    raise exception 'IMPORT_EXAM_CODE_MISMATCH';
  end if;
  v_tipo_pregunta := case v_examen.tipo_examen
                       when 'rafaga' then 'rafaga' when 'razonado' then 'razonada' when 'inmersivo' then 'inmersiva' end;
  if v_tipo_pregunta is null then
    raise exception 'IMPORT_EXAM_TYPE_UNKNOWN';
  end if;

  perform pg_advisory_xact_lock(hashtext('oposicontrol.import_lote'), hashtext(v_tipo_pregunta));

  if exists (select 1 from public.preguntas_parseadas_staging s
              where s.lote_id = p_lote_id and s.pregunta_id is null
                and s.estado_parseo not in ('ok', 'aprobada', 'omitida')) then
    raise exception 'IMPORT_PENDING_REVIEW';
  end if;

  -- FA37: duplicate-lot guard. The fingerprint is the normalised content of the rows about to be published (block, text, options, answer, annulment, link decision).
  v_huella := private.import_lote_huella(p_lote_id);
  if v_huella is not null and exists (select 1 from public.lotes_importacion_preguntas o
                                       where o.examen_id = v_lote.examen_id and o.id <> p_lote_id and o.estado = 'importado' and o.huella = v_huella) then
    raise exception 'IMPORT_LOT_DUPLICATE'
      using detail = (select o.id::text from public.lotes_importacion_preguntas o
                       where o.examen_id = v_lote.examen_id and o.id <> p_lote_id and o.estado = 'importado' and o.huella = v_huella limit 1);
  end if;

  select string_agg(s.posicion::text, ',' order by s.posicion)
    into v_posiciones
    from public.preguntas_parseadas_staging s
   where s.lote_id = p_lote_id and s.pregunta_id is null
     and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is null
     and (private.normalizar_texto_pregunta(s.titulo) = ''
          or private.normalizar_texto_pregunta(s.opcion_a) = ''
          or private.normalizar_texto_pregunta(s.opcion_b) = ''
          or private.normalizar_texto_pregunta(s.opcion_c) = ''
          or private.normalizar_texto_pregunta(s.opcion_d) = ''
          or s.respuesta_correcta is null
          or (v_tipo_pregunta in ('razonada', 'inmersiva')
              and private.normalizar_texto_pregunta(s.razonamiento) = ''));
  if v_posiciones is not null then
    raise exception 'IMPORT_ROW_INCOMPLETE'
      using detail = case when length(v_posiciones) <= 200 then v_posiciones
                          else regexp_replace(left(v_posiciones, 200), ',[0-9]*$', '') end;
  end if;

  if exists (
       select 1
         from public.admin_import_lote_duplicados(p_lote_id) d
         join public.preguntas_parseadas_staging s on s.id = d.staging_id
        where d.origen = 'banco'
          and s.estado_parseo in ('ok', 'aprobada')
          and s.vincular_pregunta_id is null)
     or exists (
       select 1
         from public.preguntas_parseadas_staging a
         join public.preguntas_parseadas_staging b
           on b.lote_id = a.lote_id and b.posicion > a.posicion
        where a.lote_id = p_lote_id
          and a.pregunta_id is null and b.pregunta_id is null
          and a.estado_parseo in ('ok', 'aprobada') and b.estado_parseo in ('ok', 'aprobada')
          and private.clave_duplicado_pregunta(a.titulo) = private.clave_duplicado_pregunta(b.titulo)
          and private.clave_duplicado_opciones(a.opcion_a, a.opcion_b, a.opcion_c, a.opcion_d) = private.clave_duplicado_opciones(b.opcion_a, b.opcion_b, b.opcion_c, b.opcion_d))
  then
    raise exception 'IMPORT_DUPLICATES_UNRESOLVED';
  end if;

  perform 1
    from public.preguntas p
   where p.id in (select s.vincular_pregunta_id
                    from public.preguntas_parseadas_staging s
                   where s.lote_id = p_lote_id and s.pregunta_id is null
                     and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is not null)
   order by p.id
     for share;

  if exists (
    select 1
      from public.preguntas_parseadas_staging s
      left join public.preguntas p on p.id = s.vincular_pregunta_id
     where s.lote_id = p_lote_id and s.pregunta_id is null
       and s.estado_parseo in ('ok', 'aprobada') and s.vincular_pregunta_id is not null
       and (p.id is null or not p.activa
         or p.tipo_pregunta <> v_tipo_pregunta
         or private.clave_duplicado_pregunta(p.titulo) is distinct from private.clave_duplicado_pregunta(s.titulo)
         or private.clave_duplicado_opciones_banco(p.id)
              is distinct from private.clave_duplicado_opciones(s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d))) then
    raise exception 'IMPORT_LINK_TARGET_INVALID';
  end if;

  perform 1 from public.examenes e where e.id = v_examen.id for no key update;

  -- FA37: reserves / annulled / demo rules of an OFFICIAL exam (the exam is locked here, so the counts are stable).
  v_hay_reserva := exists (select 1 from public.preguntas_parseadas_staging s
                            where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'RESERVA');
  if v_hay_reserva and not v_examen.es_oficial then
    raise exception 'IMPORT_RESERVE_REQUIRES_OFFICIAL_EXAM';
  end if;
  -- linking a question that is already in this exam never moves it between MAIN and RESERVE
  if exists (select 1 from public.preguntas_parseadas_staging s
               join public.preguntas_examen pe on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
              where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
                and (s.bloque = 'RESERVA') is distinct from pe.es_reserva) then
    raise exception 'IMPORT_BLOCK_CONFLICT';
  end if;
  -- a demo question is a fixed evaluable MAIN question: never a reserve, never annulled
  if exists (select 1 from public.preguntas_parseadas_staging s
               join public.preguntas_examen pe on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
              where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
                and pe.es_demo and (s.bloque = 'RESERVA' or s.anulada)) then
    raise exception 'IMPORT_DEMO_CONFLICT';
  end if;
  -- new MAIN rows would be placed after the reserves already in the exam (reserves always come last)
  if exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.es_reserva)
     and exists (select 1 from public.preguntas_parseadas_staging s
                  where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'PRINCIPAL'
                    and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id)) then
    raise exception 'IMPORT_MAIN_AFTER_RESERVE';
  end if;
  select coalesce(max(pe.orden_reserva), 0) into v_orden from public.preguntas_examen pe where pe.examen_id = v_examen.id;

  -- Relaciones NUEVAS: las que ocupan una posición (cuentan para el tope de 200).
  select count(*)::integer
    into v_a_publicar
    from public.preguntas_parseadas_staging s
   where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
     and not exists (select 1 from public.preguntas_examen pe
                      where pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id);
  if (select count(*) from public.preguntas_examen pe where pe.examen_id = v_examen.id) + v_a_publicar > 200 then
    raise exception 'EXAM_QUESTION_LIMIT_REACHED';
  end if;

  -- Relaciones EXISTENTES cuya anulación cambia: alteran la puntuación de un examen ya en marcha.
  select count(*)::integer
    into v_relaciones_cambiadas
    from public.preguntas_parseadas_staging s
    join public.preguntas_examen pe
      on pe.examen_id = v_examen.id and pe.pregunta_id = s.vincular_pregunta_id
   where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
     and (pe.anulada is distinct from s.anulada
          or pe.motivo_anulacion is distinct from (case when s.anulada then nullif(btrim(s.motivo_anulacion), '') else null end));

  if v_a_publicar + v_relaciones_cambiadas > 0
     and (select e.publicado_en is not null and e.activo from public.examenes e where e.id = v_examen.id)
     and not coalesce(p_confirmar_examen_publicado, false) then
    raise exception 'IMPORT_EXAM_PUBLISHED_CONFIRMATION_REQUIRED';
  end if;

  for v_fila in
    select s.id, s.titulo, s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d, s.respuesta_correcta,
           s.razonamiento, s.fuente_texto, s.vincular_pregunta_id, s.anulada, s.motivo_anulacion, s.bloque
      from public.preguntas_parseadas_staging s
     where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada')
     order by (s.bloque = 'RESERVA'), s.posicion
  loop
    if v_fila.vincular_pregunta_id is not null then
      -- Vincular NO toca la pregunta global: sólo crea/actualiza la relación con ESTE examen.
      select l.ya_vinculada into v_ya_vinculada
        from public.admin_link_question_to_exam(v_examen.id, v_fila.vincular_pregunta_id, null,
                                                v_fila.anulada, v_fila.motivo_anulacion) as l;
      v_pregunta := v_fila.vincular_pregunta_id;
      update public.preguntas_parseadas_staging s
         set pregunta_id = v_fila.vincular_pregunta_id,
             estado_parseo = 'importada'
       where s.id = v_fila.id;
      if not coalesce(v_ya_vinculada, false) then
        v_vinculadas := v_vinculadas + 1;
      end if;
    else
      v_creada := public.admin_create_question(
        gen_random_uuid(),
        v_tipo_pregunta,
        v_fila.titulo,
        jsonb_build_array(
          jsonb_build_object('letra', 'A', 'texto', v_fila.opcion_a, 'es_correcta', v_fila.respuesta_correcta = 'A'),
          jsonb_build_object('letra', 'B', 'texto', v_fila.opcion_b, 'es_correcta', v_fila.respuesta_correcta = 'B'),
          jsonb_build_object('letra', 'C', 'texto', v_fila.opcion_c, 'es_correcta', v_fila.respuesta_correcta = 'C'),
          jsonb_build_object('letra', 'D', 'texto', v_fila.opcion_d, 'es_correcta', v_fila.respuesta_correcta = 'D')),
        case when v_tipo_pregunta = 'rafaga' then null else v_fila.razonamiento end,
        case when v_tipo_pregunta = 'rafaga' then null else v_fila.fuente_texto end,
        null,
        true,
        v_examen.id,
        null,
        p_lote_id,
        p_actor_id,
        v_fila.anulada,
        v_fila.motivo_anulacion);
      v_pregunta := (v_creada ->> 'pregunta_id')::uuid;
      update public.preguntas_parseadas_staging s
         set pregunta_id = (v_creada ->> 'pregunta_id')::uuid,
             codigo_pregunta_generado = v_creada ->> 'codigo_pregunta',
             estado_parseo = 'importada'
       where s.id = v_fila.id;
      v_nuevas := v_nuevas + 1;
    end if;
    -- FA37: reserves are appended after every MAIN row (the loop order) and numbered in the lot order, continuing the exam's own numbering
    if v_fila.bloque = 'RESERVA' and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta and pe.es_reserva) then
      v_orden := v_orden + 1;
      v_reservas := v_reservas + 1;
      update public.preguntas_examen pe set es_reserva = true, orden_reserva = v_orden where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta;
    end if;
  end loop;

  -- FA37: a lot that declares reserves, or lands in a PUBLISHED exam, must leave a coherent official exam (more annulled than reserves, order gaps...)
  v_problema := private.official_rules_problem(v_examen.id);
  v_publicado := v_examen.publicado;
  if v_problema is not null and (v_hay_reserva or v_publicado) then
    raise exception 'IMPORT_OFFICIAL_RULES_INVALID' using hint = v_problema;
  end if;

  update public.lotes_importacion_preguntas l
     set estado = 'importado',
         huella = v_huella,
         total_importadas = (select count(*) from public.preguntas_parseadas_staging s
                              where s.lote_id = l.id and s.pregunta_id is not null),
         mensaje_error = null
   where l.id = p_lote_id;

  return private.import_lote_totales(p_lote_id)
    || jsonb_build_object(
         'ejecutado', true,
         'nuevas', v_nuevas,
         'vinculadas', v_vinculadas,
         'anuladas', (select count(*) from public.preguntas_parseadas_staging s
                       where s.lote_id = p_lote_id and s.pregunta_id is not null and s.anulada),
         'reservas', v_reservas,
         'huella', v_huella,
         'problema', v_problema,
         'avisos', to_jsonb(private.official_rules_warnings(v_examen.id)));
end;
$function$;

commit;

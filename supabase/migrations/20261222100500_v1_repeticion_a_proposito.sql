-- V1 (peticion 8 de contenido, 2026-12-22): keep the SAME question twice on purpose. The official exam repeats a question: the importer creates a second,
-- independent question with the same text. Forward-only.
-- * preguntas_parseadas_staging.repetida_a_proposito: the reviewer's decision for one row. Such a row is not a duplicate and is never linked (CHECK).
-- * preguntas.repetida_a_proposito: the copy created that way. While its original is active the detector shows only the original, so a later import still finds ONE candidate, not two.
-- * admin_import_lote_duplicados / admin_import_lote_preguntas: same bodies plus that mark. No key, unique index or exam rule changes: they are two questions.
-- Correcting one does NOT correct the other. Requires 20261222100300. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate): the previous functions and no marks. The copies already created stay as ordinary questions.
-- ROLLBACK-BEGIN
-- begin;
-- create or replace function public.admin_import_lote_duplicados(p_lote_id uuid)
--  returns table(staging_id uuid, origen text, pregunta_id uuid, codigo_pregunta text, staging_original_id uuid, respuesta_distinta boolean)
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
--   filas as materialized (
--     select s.id, s.posicion, s.respuesta_correcta, private.clave_duplicado_gruesa(s.titulo) as titulo_g,
--            private.clave_duplicado_pregunta(s.titulo) as titulo_n,
--            private.clave_duplicado_opciones(s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d) as opciones_n
--       from public.preguntas_parseadas_staging s
--      where s.lote_id = p_lote_id
--        and s.pregunta_id is null
--   ),
--   banco as materialized (
--     -- cheap key first (no regular expression over the whole bank); the exact key only for the few that share it
--     select p.id, p.codigo_pregunta, p.titulo, private.clave_duplicado_gruesa(p.titulo) as titulo_g
--       from public.preguntas p
--      where p.activa and p.tipo_pregunta = (select lote.tipo from lote)
--   ),
--   -- materialized on purpose: otherwise the planner hashes the exact keys of EVERY bank question
--   candidatas as materialized (
--     select f.id as staging_id, f.respuesta_correcta, f.titulo_n, f.opciones_n, b.id, b.codigo_pregunta, b.titulo
--       from filas f join banco b on b.titulo_g = f.titulo_g
--   )
--   select b.staging_id, 'banco'::text, b.id, b.codigo_pregunta, null::uuid,
--          coalesce((select o.letra from public.soluciones_pregunta sp join public.opciones_pregunta o on o.id = sp.opcion_correcta_id
--                     where sp.pregunta_id = b.id) is distinct from b.respuesta_correcta, true)
--     from candidatas b
--    where private.clave_duplicado_pregunta(b.titulo) = b.titulo_n
--      and b.opciones_n = private.clave_duplicado_opciones_banco(b.id)
--   union all
--   (select distinct on (f2.id) f2.id, 'lote'::text, null::uuid, null::text, f1.id, f1.respuesta_correcta is distinct from f2.respuesta_correcta
--      from filas f1
--      join filas f2 on f2.titulo_n = f1.titulo_n and f2.opciones_n = f1.opciones_n and f2.posicion > f1.posicion
--     order by f2.id, f1.posicion)
-- $function$;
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
--           and private.clave_duplicado_pregunta(a.titulo) = private.clave_duplicado_pregunta(b.titulo)
--           and private.clave_duplicado_opciones(a.opcion_a, a.opcion_b, a.opcion_c, a.opcion_d) = private.clave_duplicado_opciones(b.opcion_a, b.opcion_b, b.opcion_c, b.opcion_d))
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
--          or private.clave_duplicado_pregunta(p.titulo) is distinct from private.clave_duplicado_pregunta(s.titulo)
--          or private.clave_duplicado_opciones_banco(p.id)
--               is distinct from private.clave_duplicado_opciones(s.opcion_a, s.opcion_b, s.opcion_c, s.opcion_d))) then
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
--   -- SUSTITUYE_A: the target is a MAIN question of this lot (its position in the file) that is not skipped, and each one is replaced by one reserve at most
--   select string_agg(s.posicion::text, ',' order by s.posicion)
--     into v_posiciones
--     from public.preguntas_parseadas_staging s
--    where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'RESERVA' and s.sustituye_a_posicion is not null
--      and ((select count(*) from public.preguntas_parseadas_staging t
--             where t.lote_id = p_lote_id and t.posicion = s.sustituye_a_posicion and t.bloque = 'PRINCIPAL' and t.estado_parseo in ('ok', 'aprobada', 'importada')) <> 1
--        or exists (select 1 from public.preguntas_parseadas_staging o
--                    where o.lote_id = p_lote_id and o.id <> s.id and o.bloque = 'RESERVA' and o.estado_parseo in ('ok', 'aprobada', 'importada')
--                      and o.sustituye_a_posicion = s.sustituye_a_posicion));
--   if v_posiciones is not null then
--     raise exception 'IMPORT_RESERVE_TARGET_INVALID' using detail = left(v_posiciones, 200);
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
--   -- the reserves come after every MAIN row, so all the targets already have their question
--   begin
--     update public.preguntas_examen pe
--        set sustituye_a_pregunta_id = t.pregunta_id
--       from public.preguntas_parseadas_staging s
--       join public.preguntas_parseadas_staging t on t.lote_id = s.lote_id and t.posicion = s.sustituye_a_posicion and t.bloque = 'PRINCIPAL'
--      where s.lote_id = p_lote_id and s.bloque = 'RESERVA' and s.estado_parseo = 'importada'
--        and pe.examen_id = v_examen.id and pe.pregunta_id = s.pregunta_id and pe.es_reserva;
--   exception when unique_violation then
--     raise exception 'IMPORT_RESERVE_TARGET_INVALID' using hint = 'another reserve of the exam already replaces that question';
--   end;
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
-- alter table public.preguntas_parseadas_staging drop constraint if exists staging_repetida_sin_vinculo;
-- alter table public.preguntas_parseadas_staging drop column if exists repetida_a_proposito;
-- alter table public.preguntas drop column if exists repetida_a_proposito;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'repeticion_columns' as check_name, abs((select count(*) from information_schema.columns where table_schema = 'public' and column_name = 'repetida_a_proposito'
--          and table_name in ('preguntas', 'preguntas_parseadas_staging') and is_nullable = 'NO') - 2)::bigint as failures
-- union all
-- select 'repeticion_linked_rows', (select count(*) from public.preguntas_parseadas_staging s where s.repetida_a_proposito and s.vincular_pregunta_id is not null)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('private.reservas_aplicables(uuid)') is null then
    raise exception using errcode = 'P0001', message = 'V1_REPETICION_PREFLIGHT', hint = 'apply 20261222100300 first';
  end if;
end
$$;

alter table public.preguntas add column if not exists repetida_a_proposito boolean not null default false;
comment on column public.preguntas.repetida_a_proposito is 'Deliberate second copy of another question (an official exam that repeats it). Hidden from the import duplicate detector while the original is active.';
alter table public.preguntas_parseadas_staging add column if not exists repetida_a_proposito boolean not null default false;
alter table public.preguntas_parseadas_staging drop constraint if exists staging_repetida_sin_vinculo;
alter table public.preguntas_parseadas_staging add constraint staging_repetida_sin_vinculo check (not (repetida_a_proposito and vincular_pregunta_id is not null));

create or replace function public.admin_import_lote_duplicados(p_lote_id uuid)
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
       and not s.repetida_a_proposito
  ),
  banco as materialized (
    -- cheap key first (no regular expression over the whole bank); the exact key only for the few that share it
    select p.id, p.codigo_pregunta, p.titulo, p.repetida_a_proposito, private.clave_duplicado_gruesa(p.titulo) as titulo_g
      from public.preguntas p
     where p.activa and p.tipo_pregunta = (select lote.tipo from lote)
  ),
  -- materialized on purpose: otherwise the planner hashes the exact keys of EVERY bank question
  candidatas as materialized (
    select f.id as staging_id, f.respuesta_correcta, f.titulo_n, f.opciones_n, b.id, b.codigo_pregunta, b.titulo, b.repetida_a_proposito
      from filas f join banco b on b.titulo_g = f.titulo_g
  )
  select b.staging_id, 'banco'::text, b.id, b.codigo_pregunta, null::uuid,
         coalesce((select o.letra from public.soluciones_pregunta sp join public.opciones_pregunta o on o.id = sp.opcion_correcta_id
                    where sp.pregunta_id = b.id) is distinct from b.respuesta_correcta, true)
    from candidatas b
   where private.clave_duplicado_pregunta(b.titulo) = b.titulo_n
     and b.opciones_n = private.clave_duplicado_opciones_banco(b.id)
     -- a deliberate copy is hidden only while its original is active and still says the same
     and not (b.repetida_a_proposito and exists (
           select 1 from candidatas o
            where o.staging_id = b.staging_id and not o.repetida_a_proposito
              and private.clave_duplicado_pregunta(o.titulo) = o.titulo_n
              and o.opciones_n = private.clave_duplicado_opciones_banco(o.id)))
  union all
  (select distinct on (f2.id) f2.id, 'lote'::text, null::uuid, null::text, f1.id, f1.respuesta_correcta is distinct from f2.respuesta_correcta
     from filas f1
     join filas f2 on f2.titulo_n = f1.titulo_n and f2.opciones_n = f1.opciones_n and f2.posicion > f1.posicion
    order by f2.id, f1.posicion)
$function$;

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
          and not a.repetida_a_proposito and not b.repetida_a_proposito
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
  -- SUSTITUYE_A: the target is a MAIN question of this lot (its position in the file) that is not skipped, and each one is replaced by one reserve at most
  select string_agg(s.posicion::text, ',' order by s.posicion)
    into v_posiciones
    from public.preguntas_parseadas_staging s
   where s.lote_id = p_lote_id and s.pregunta_id is null and s.estado_parseo in ('ok', 'aprobada') and s.bloque = 'RESERVA' and s.sustituye_a_posicion is not null
     and ((select count(*) from public.preguntas_parseadas_staging t
            where t.lote_id = p_lote_id and t.posicion = s.sustituye_a_posicion and t.bloque = 'PRINCIPAL' and t.estado_parseo in ('ok', 'aprobada', 'importada')) <> 1
       or exists (select 1 from public.preguntas_parseadas_staging o
                   where o.lote_id = p_lote_id and o.id <> s.id and o.bloque = 'RESERVA' and o.estado_parseo in ('ok', 'aprobada', 'importada')
                     and o.sustituye_a_posicion = s.sustituye_a_posicion));
  if v_posiciones is not null then
    raise exception 'IMPORT_RESERVE_TARGET_INVALID' using detail = left(v_posiciones, 200);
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
           s.razonamiento, s.fuente_texto, s.vincular_pregunta_id, s.anulada, s.motivo_anulacion, s.bloque, s.repetida_a_proposito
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
      -- The mark hides the copy from the detector, so it needs an unmarked original: the last copy left alone is an ordinary question.
      if v_fila.repetida_a_proposito then
        update public.preguntas p
           set repetida_a_proposito = true
         where p.id = v_pregunta
           and exists (select 1 from public.preguntas o
                        where o.activa and not o.repetida_a_proposito and o.id <> p.id and o.tipo_pregunta = v_tipo_pregunta
                          and private.clave_duplicado_gruesa(o.titulo) = private.clave_duplicado_gruesa(v_fila.titulo)
                          and private.clave_duplicado_opciones_banco(o.id) = private.clave_duplicado_opciones(v_fila.opcion_a, v_fila.opcion_b, v_fila.opcion_c, v_fila.opcion_d));
      end if;
    end if;
    -- FA37: reserves are appended after every MAIN row (the loop order) and numbered in the lot order, continuing the exam's own numbering
    if v_fila.bloque = 'RESERVA' and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta and pe.es_reserva) then
      v_orden := v_orden + 1;
      v_reservas := v_reservas + 1;
      update public.preguntas_examen pe set es_reserva = true, orden_reserva = v_orden where pe.examen_id = v_examen.id and pe.pregunta_id = v_pregunta;
    end if;
  end loop;

  -- the reserves come after every MAIN row, so all the targets already have their question
  begin
    update public.preguntas_examen pe
       set sustituye_a_pregunta_id = t.pregunta_id
      from public.preguntas_parseadas_staging s
      join public.preguntas_parseadas_staging t on t.lote_id = s.lote_id and t.posicion = s.sustituye_a_posicion and t.bloque = 'PRINCIPAL'
     where s.lote_id = p_lote_id and s.bloque = 'RESERVA' and s.estado_parseo = 'importada'
       and pe.examen_id = v_examen.id and pe.pregunta_id = s.pregunta_id and pe.es_reserva;
  exception when unique_violation then
    raise exception 'IMPORT_RESERVE_TARGET_INVALID' using hint = 'another reserve of the exam already replaces that question';
  end;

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

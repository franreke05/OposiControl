-- V1 (peticion 3 de contenido, 2026-12-22): questions with THREE options (A, B, C) besides the usual four. Forward-only.
-- * private.validar_opciones_pregunta: 3 or 4 options; three are always A, B and C.
-- * private.aplicar_opciones_pregunta: going from four to three deletes D only if the question is in no attempt nor daily-challenge answer (QUESTION_OPTION_IN_USE).
-- * preguntas_parseadas_staging.num_opciones (3 or 4, default 4): a missing D is still an error unless the file or the reviewer says three.
-- * private.clave_duplicado_opciones: an absent D and an empty D are the same. Keys of four-option questions do not change.
-- The penalty "1/(n-1)" already counts the options of each question. PRODUCT: publish no three-option question until the installed app has been checked with one.
-- Requires 20261222100500. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate): refuses while a three-option question exists (the previous functions could not edit it).
-- ROLLBACK-BEGIN
-- begin;
-- do $rb$
-- begin
--   if exists (select 1 from public.opciones_pregunta o group by o.pregunta_id having count(*) = 3) then
--     raise exception using errcode = 'P0001', message = 'V1_TRES_OPCIONES_ROLLBACK_IN_USE';
--   end if;
-- end
-- $rb$;
-- create or replace function private.validar_opciones_pregunta(p_opciones jsonb)
-- returns table (letra text, texto text, posicion integer, es_correcta boolean)
-- language plpgsql
-- immutable
-- set search_path = ''
-- as $$
-- declare
--   v_elemento jsonb;
--   v_letra text;
--   v_texto text;
--   v_vistas text[] := '{}';
--   v_correctas integer := 0;
-- begin
--   if p_opciones is null or jsonb_typeof(p_opciones) <> 'array' or jsonb_array_length(p_opciones) <> 4 then
--     raise exception 'QUESTION_OPTIONS_INVALID';
--   end if;
--   for v_elemento in select e.value from jsonb_array_elements(p_opciones) as e loop
--     if jsonb_typeof(v_elemento) <> 'object'
--        or jsonb_typeof(v_elemento -> 'letra') is distinct from 'string'
--        or jsonb_typeof(v_elemento -> 'texto') is distinct from 'string'
--        or jsonb_typeof(v_elemento -> 'es_correcta') is distinct from 'boolean' then
--       raise exception 'QUESTION_OPTIONS_INVALID';
--     end if;
--     v_letra := upper(btrim(v_elemento ->> 'letra'));
--     v_texto := btrim(v_elemento ->> 'texto');
--     if v_letra not in ('A', 'B', 'C', 'D') or v_letra = any (v_vistas) or v_texto = '' then
--       raise exception 'QUESTION_OPTIONS_INVALID';
--     end if;
--     v_vistas := v_vistas || v_letra;
--     if (v_elemento ->> 'es_correcta')::boolean then
--       v_correctas := v_correctas + 1;
--     end if;
--     letra := v_letra;
--     texto := v_texto;
--     posicion := ascii(v_letra) - 64;
--     es_correcta := (v_elemento ->> 'es_correcta')::boolean;
--     return next;
--   end loop;
--   if v_correctas <> 1 then
--     raise exception 'QUESTION_CORRECT_ANSWER_INVALID';
--   end if;
-- end;
-- $$;
-- create or replace function private.aplicar_opciones_pregunta(p_pregunta_id uuid, p_opciones jsonb, p_razonamiento text)
-- returns void
-- language plpgsql
-- set search_path = ''
-- as $$
-- declare
--   v_opcion record;
--   v_correcta_id uuid;
-- begin
--   for v_opcion in select * from private.validar_opciones_pregunta(p_opciones) loop
--     insert into public.opciones_pregunta as o (pregunta_id, letra, texto_opcion, posicion)
--     values (p_pregunta_id, v_opcion.letra, v_opcion.texto, v_opcion.posicion)
--     on conflict (pregunta_id, letra) do update
--        set texto_opcion = excluded.texto_opcion
--      where o.texto_opcion is distinct from excluded.texto_opcion;
--     if v_opcion.es_correcta then
--       select o.id into v_correcta_id
--         from public.opciones_pregunta o
--        where o.pregunta_id = p_pregunta_id
--          and o.letra = v_opcion.letra;
--     end if;
--   end loop;
--
--   insert into public.soluciones_pregunta as s (pregunta_id, opcion_correcta_id, razonamiento)
--   values (p_pregunta_id, v_correcta_id, coalesce(p_razonamiento, ''))
--   on conflict (pregunta_id) do update
--      set opcion_correcta_id = excluded.opcion_correcta_id,
--          razonamiento = coalesce(p_razonamiento, s.razonamiento)
--    where s.opcion_correcta_id is distinct from excluded.opcion_correcta_id
--       or (p_razonamiento is not null and s.razonamiento is distinct from p_razonamiento);
-- end;
-- $$;
-- create or replace function private.clave_duplicado_opciones(p_a text, p_b text, p_c text, p_d text)
-- returns text
-- language sql
-- immutable
-- parallel safe
-- set search_path = ''
-- as $$
--   select concat_ws(chr(31), private.clave_duplicado_pregunta(p_a), private.clave_duplicado_pregunta(p_b), private.clave_duplicado_pregunta(p_c), private.clave_duplicado_pregunta(p_d))
-- $$;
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
--           and not a.repetida_a_proposito and not b.repetida_a_proposito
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
--            s.razonamiento, s.fuente_texto, s.vincular_pregunta_id, s.anulada, s.motivo_anulacion, s.bloque, s.repetida_a_proposito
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
--       -- The mark hides the copy from the detector, so it needs an unmarked original: the last copy left alone is an ordinary question.
--       if v_fila.repetida_a_proposito then
--         update public.preguntas p
--            set repetida_a_proposito = true
--          where p.id = v_pregunta
--            and exists (select 1 from public.preguntas o
--                         where o.activa and not o.repetida_a_proposito and o.id <> p.id and o.tipo_pregunta = v_tipo_pregunta
--                           and private.clave_duplicado_gruesa(o.titulo) = private.clave_duplicado_gruesa(v_fila.titulo)
--                           and private.clave_duplicado_opciones_banco(o.id) = private.clave_duplicado_opciones(v_fila.opcion_a, v_fila.opcion_b, v_fila.opcion_c, v_fila.opcion_d));
--       end if;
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
-- alter table public.preguntas_parseadas_staging drop column if exists num_opciones;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'num_opciones_column' as check_name, abs((select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'preguntas_parseadas_staging'
--          and column_name = 'num_opciones' and is_nullable = 'NO') - 1)::bigint as failures
-- union all
-- select 'options_with_a_gap', (select count(*) from (select o.pregunta_id from public.opciones_pregunta o group by o.pregunta_id having max(o.posicion) <> count(*)) g)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'preguntas_parseadas_staging' and column_name = 'repetida_a_proposito') then
    raise exception using errcode = 'P0001', message = 'V1_TRES_OPCIONES_PREFLIGHT', hint = 'apply 20261222100500 first';
  end if;
end
$$;

alter table public.preguntas_parseadas_staging add column if not exists num_opciones smallint not null default 4 check (num_opciones in (3, 4));

create or replace function private.validar_opciones_pregunta(p_opciones jsonb)
returns table (letra text, texto text, posicion integer, es_correcta boolean)
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_elemento jsonb;
  v_letra text;
  v_texto text;
  v_vistas text[] := '{}';
  v_correctas integer := 0;
begin
  if p_opciones is null or jsonb_typeof(p_opciones) <> 'array' or jsonb_array_length(p_opciones) not in (3, 4) then
    raise exception 'QUESTION_OPTIONS_INVALID';
  end if;
  for v_elemento in select e.value from jsonb_array_elements(p_opciones) as e loop
    if jsonb_typeof(v_elemento) <> 'object'
       or jsonb_typeof(v_elemento -> 'letra') is distinct from 'string'
       or jsonb_typeof(v_elemento -> 'texto') is distinct from 'string'
       or jsonb_typeof(v_elemento -> 'es_correcta') is distinct from 'boolean' then
      raise exception 'QUESTION_OPTIONS_INVALID';
    end if;
    v_letra := upper(btrim(v_elemento ->> 'letra'));
    v_texto := btrim(v_elemento ->> 'texto');
    if v_letra not in ('A', 'B', 'C', 'D') or v_letra = any (v_vistas) or v_texto = '' then
      raise exception 'QUESTION_OPTIONS_INVALID';
    end if;
    v_vistas := v_vistas || v_letra;
    if (v_elemento ->> 'es_correcta')::boolean then
      v_correctas := v_correctas + 1;
    end if;
    letra := v_letra;
    texto := v_texto;
    posicion := ascii(v_letra) - 64;
    es_correcta := (v_elemento ->> 'es_correcta')::boolean;
    return next;
  end loop;
  -- three options are always A, B and C
  if not v_vistas @> array['A', 'B', 'C'] then
    raise exception 'QUESTION_OPTIONS_INVALID';
  end if;
  if v_correctas <> 1 then
    raise exception 'QUESTION_CORRECT_ANSWER_INVALID';
  end if;
end;
$$;

create or replace function private.aplicar_opciones_pregunta(p_pregunta_id uuid, p_opciones jsonb, p_razonamiento text)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_opcion record;
  v_correcta_id uuid;
begin
  for v_opcion in select * from private.validar_opciones_pregunta(p_opciones) loop
    insert into public.opciones_pregunta as o (pregunta_id, letra, texto_opcion, posicion)
    values (p_pregunta_id, v_opcion.letra, v_opcion.texto, v_opcion.posicion)
    on conflict (pregunta_id, letra) do update
       set texto_opcion = excluded.texto_opcion
     where o.texto_opcion is distinct from excluded.texto_opcion;
    if v_opcion.es_correcta then
      select o.id into v_correcta_id
        from public.opciones_pregunta o
       where o.pregunta_id = p_pregunta_id
         and o.letra = v_opcion.letra;
    end if;
  end loop;

  insert into public.soluciones_pregunta as s (pregunta_id, opcion_correcta_id, razonamiento)
  values (p_pregunta_id, v_correcta_id, coalesce(p_razonamiento, ''))
  on conflict (pregunta_id) do update
     set opcion_correcta_id = excluded.opcion_correcta_id,
         razonamiento = coalesce(p_razonamiento, s.razonamiento)
   where s.opcion_correcta_id is distinct from excluded.opcion_correcta_id
      or (p_razonamiento is not null and s.razonamiento is distinct from p_razonamiento);

  -- From four options to three: D goes only if nobody has seen the question yet. Attempts keep the option they showed, so history is never rewritten.
  if jsonb_array_length(p_opciones) = 3 and exists (select 1 from public.opciones_pregunta o where o.pregunta_id = p_pregunta_id and o.letra = 'D') then
    -- waits for an attempt that is starting now (its foreign key holds the question) and stops new ones until this commits
    perform 1 from public.preguntas p where p.id = p_pregunta_id for update;
    if exists (select 1 from public.preguntas_intento pi where pi.pregunta_id = p_pregunta_id)
       or exists (select 1 from public.respuestas_intento r where r.pregunta_id = p_pregunta_id)
       or exists (select 1 from public.respuestas_reto_diario r where r.pregunta_id = p_pregunta_id)
       or exists (select 1 from public.reto_oportunidades_pendientes r where r.pregunta_id = p_pregunta_id)
       or exists (select 1 from public.reto_reintentos_pago r where r.pregunta_id = p_pregunta_id) then
      raise exception 'QUESTION_OPTION_IN_USE';
    end if;
    delete from public.opciones_pregunta o where o.pregunta_id = p_pregunta_id and o.letra = 'D';
  end if;
end;
$$;

create or replace function private.clave_duplicado_opciones(p_a text, p_b text, p_c text, p_d text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select concat_ws(chr(31), private.clave_duplicado_pregunta(p_a), private.clave_duplicado_pregunta(p_b), private.clave_duplicado_pregunta(p_c), nullif(private.clave_duplicado_pregunta(p_d), ''))
$$;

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
          or (private.normalizar_texto_pregunta(s.opcion_d) = '') is distinct from (s.num_opciones = 3)
          or s.respuesta_correcta is null
          or (s.num_opciones = 3 and s.respuesta_correcta = 'D')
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
           s.razonamiento, s.fuente_texto, s.vincular_pregunta_id, s.anulada, s.motivo_anulacion, s.bloque, s.repetida_a_proposito, s.num_opciones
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
          jsonb_build_object('letra', 'C', 'texto', v_fila.opcion_c, 'es_correcta', v_fila.respuesta_correcta = 'C'))
          || case when v_fila.num_opciones = 4 then
               jsonb_build_array(jsonb_build_object('letra', 'D', 'texto', v_fila.opcion_d, 'es_correcta', v_fila.respuesta_correcta = 'D'))
             else '[]'::jsonb end,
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

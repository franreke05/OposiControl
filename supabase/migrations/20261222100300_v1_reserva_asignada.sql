-- V1 (peticion 4 de contenido, 2026-12-22): choose WHICH annulled question a reserve replaces (Valencia 2011: 64 replaces 24, 65 replaces 25). Forward-only.
-- preguntas_examen.sustituye_a_pregunta_id (optional, reserves only, a MAIN question of the same exam, never repeated) and preguntas_parseadas_staging.sustituye_a_posicion
-- (SUSTITUYE_A in the file: the position of the question IN THE FILE). An assigned reserve replaces only ITS question; annulled questions without one take the unassigned
-- reserves in order. Without assignments nothing changes. Attempts already started keep their frozen snapshot. Practice (20261114200100) freezes only MAIN questions: unchanged.
-- admin_set_exam_question_flags gains an 8-argument overload; the 7-argument one (server 1.3) keeps working and keeps the assignment.
-- Requires 20261222100000 and 20261222100100. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate; the assignments are lost)
-- ROLLBACK-BEGIN
-- begin;
-- drop function if exists public.admin_set_exam_question_flags(uuid, uuid, uuid, boolean, text, boolean, integer, uuid);
-- drop trigger if exists trg_preguntas_examen_reserva_destino on public.preguntas_examen;
-- drop trigger if exists trg_preguntas_examen_destino_reserva on public.preguntas_examen;
-- drop function if exists private.tg_reserva_destino();
-- drop function if exists private.tg_destino_reserva();
-- create or replace function private.official_rules_problem(p_examen uuid)
-- returns text
-- language plpgsql
-- stable
-- security definer
-- set search_path = ''
-- as $$
-- declare
--   v_res integer;
--   v_min_ord integer;
--   v_max_ord integer;
--   v_main integer;
--   v_main_pos integer;
--   v_res_pos integer;
-- begin
--   if not exists (select 1 from public.examenes e where e.id = p_examen) then
--     return null;
--   end if;
--   select count(*) filter (where pe.es_reserva),
--          min(pe.orden_reserva), max(pe.orden_reserva),
--          count(*) filter (where not pe.es_reserva),
--          max(pe.posicion) filter (where not pe.es_reserva),
--          min(pe.posicion) filter (where pe.es_reserva)
--     into v_res, v_min_ord, v_max_ord, v_main, v_main_pos, v_res_pos
--   from public.preguntas_examen pe where pe.examen_id = p_examen;
--   if exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_demo and (pe.anulada or pe.es_reserva)) then
--     return 'DEMO_CONFLICT';
--   end if;
--   if v_res > 0 and v_main = 0 then
--     return 'RESERVE_WITHOUT_MAIN';
--   end if;
--   if v_res > 0 and (v_min_ord <> 1 or v_max_ord <> v_res) then
--     return 'RESERVE_ORDER_GAPS';
--   end if;
--   if v_res > 0 and v_res_pos <= v_main_pos then
--     return 'RESERVE_BEFORE_MAIN';
--   end if;
--   return null;
-- end;
-- $$;
-- create or replace function private.official_rules_warnings(p_examen uuid)
-- returns text[]
-- language sql
-- stable
-- security definer
-- set search_path = ''
-- as $$
--   select coalesce(array_remove(array[
--     case when (select count(*) from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_reserva) > private.config_int('max_reservas_oficiales', 3) then 'MORE_RESERVES_THAN_MAX' end,
--     case when exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_reserva and pe.anulada) then 'ANNULLED_RESERVE_SKIPPED' end,
--     case when private.official_rule_effective(p_examen) = 'REEMPLAZO_POR_RESERVA'
--           and (select count(*) filter (where not pe.es_reserva and pe.anulada) > count(*) filter (where pe.es_reserva and not pe.anulada)
--                  from public.preguntas_examen pe where pe.examen_id = p_examen) then 'ANNULLED_WITHOUT_RESERVE' end], null), '{}')
-- $$;
-- create or replace function private.app_congelar_preguntas_intento(p_intento_id uuid, p_examen_id uuid, p_solo_demo boolean)
-- returns integer
-- language plpgsql
-- set search_path = ''
-- as $$
-- declare
--   v_n integer;
--   v_preguntas uuid[];
--   v_hashes text[];
--   v_contenidos jsonb[];
--   v_soluciones jsonb[];
--   v_roles text[];
--   v_anuladas boolean[];
--   v_sustituye integer[];
--   v_bound integer;
--   v_regla text;
--   v_num integer;
--   v_den integer;
--   v_a integer;
--   v_r integer;
--   v_k integer;
--   v_rac boolean;
--   v_demo uuid[];
-- begin
--   -- ATTEMPT_FREEZE_KEEPS_ANNULLED + ATTEMPT_CONTENT_REVISIONS + OFFICIAL_RULES: every active question is frozen with its ROLE and its annulment state at start.
--   -- A DEMO attempt ignores the official rules (rol null = the legacy live rule) over exactly the EFFECTIVE demo set (explicit when complete, else automatic; F14). No set = nothing frozen.
--   if not exists (select 1 from public.preguntas_intento pi where pi.intento_id = p_intento_id) then
--     if p_solo_demo then
--       v_demo := private.demo_preguntas_efectivas(p_examen_id);
--     end if;
--     select private.official_rule_effective(p_examen_id), e.penalizacion_num, e.penalizacion_den, e.penalizacion_racional into v_regla, v_num, v_den, v_rac from public.examenes e where e.id = p_examen_id;
--     select count(*) filter (where not pe.es_reserva and pe.anulada), count(*) filter (where pe.es_reserva and not pe.anulada)
--       into v_a, v_r
--     from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
--     where pe.examen_id = p_examen_id and p.activa;
--     v_k := case when not p_solo_demo and v_regla = 'REEMPLAZO_POR_RESERVA' then least(v_a, v_r) else 0 end;
--
--     select array_agg(c.pregunta_id order by c.ord),
--            array_agg(encode(sha256(convert_to(c.contenido::text || '|' || coalesce(c.solucion::text, 'null'), 'UTF8')), 'hex') order by c.ord),
--            array_agg(c.contenido order by c.ord),
--            array_agg(c.solucion order by c.ord),
--            array_agg(c.rol order by c.ord),
--            array_agg(c.anul order by c.ord),
--            array_agg(c.sust order by c.ord)
--       into v_preguntas, v_hashes, v_contenidos, v_soluciones, v_roles, v_anuladas, v_sustituye
--     from (
--       with q as (
--         select pe.pregunta_id, pe.es_reserva, pe.anulada, pe.orden_reserva,
--                row_number() over (order by (pe.es_reserva), pe.posicion, pe.pregunta_id) as ord
--         from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
--         where pe.examen_id = p_examen_id and p.activa
--           and (not p_solo_demo or (pe.pregunta_id = any(v_demo) and pe.anulada is not true))
--       ), ann as (
--         select q.ord, row_number() over (order by q.ord) as rk from q where not q.es_reserva and q.anulada
--       ), res as (
--         select q.pregunta_id, row_number() over (order by q.orden_reserva) as rk from q where q.es_reserva and not q.anulada
--       )
--       select q.pregunta_id, q.ord,
--              private.app_revision_pregunta_contenido(q.pregunta_id) as contenido,
--              private.app_revision_pregunta_solucion(q.pregunta_id) as solucion,
--              case when p_solo_demo then null
--                   when not q.es_reserva then 'PRINCIPAL'
--                   when exists (select 1 from res where res.pregunta_id = q.pregunta_id and res.rk <= v_k) then 'RESERVA_ACTIVA'
--                   else 'RESERVA_NO_USADA' end as rol,
--              case when p_solo_demo then null else q.anulada end as anul,
--              case when not p_solo_demo and q.es_reserva
--                        and exists (select 1 from res where res.pregunta_id = q.pregunta_id and res.rk <= v_k)
--                   then (select a.ord from ann a where a.rk = (select r.rk from res r where r.pregunta_id = q.pregunta_id))::integer end as sust
--       from q
--     ) c;
--
--     if v_preguntas is not null then
--       -- Statement 1: reuse or create the immutable revisions (reserves included: their review must not drift).
--       insert into public.revisiones_pregunta (pregunta_id, hash_contenido, contenido, solucion)
--       select u.pregunta_id, u.hash, u.contenido, u.solucion
--       from unnest(v_preguntas, v_hashes, v_contenidos, v_soluciones) as u(pregunta_id, hash, contenido, solucion)
--       on conflict (pregunta_id, hash_contenido) do nothing;
--
--       -- Statement 2 (new snapshot: sees the revision a concurrent start committed).
--       insert into public.preguntas_intento (intento_id, pregunta_id, posicion, revision_pregunta_id, rol, anulada_al_inicio, sustituye_a_posicion)
--       select p_intento_id, u.pregunta_id, u.ord::integer, r.id, u.rol, u.anul, u.sust
--       from unnest(v_preguntas, v_hashes, v_roles, v_anuladas, v_sustituye) with ordinality as u(pregunta_id, hash, rol, anul, sust, ord)
--       join public.revisiones_pregunta r on r.pregunta_id = u.pregunta_id and r.hash_contenido = u.hash;
--       get diagnostics v_bound = row_count;
--       if v_bound <> cardinality(v_preguntas) then
--         raise exception 'APP_START_ATTEMPT_RETRY' using errcode = '40001', detail = 'revision binding incomplete';
--       end if;
--       if not p_solo_demo then
--         update public.intentos_examen
--            set regla_anuladas = v_regla, penalizacion_num = v_num, penalizacion_den = v_den, penalizacion_racional = v_rac,
--                reservas_usadas = v_k, total_anuladas = v_a,
--                anuladas_sin_reserva = case when v_regla = 'REEMPLAZO_POR_RESERVA' then greatest(v_a - v_r, 0) else 0 end
--          where id = p_intento_id;
--       end if;
--     end if;
--   end if;
--   -- The result is the number of EVALUABLE questions that can be answered: the non-annulled main questions plus the activated reserves.
--   select count(*) into v_n
--   from public.preguntas_intento pi
--   where pi.intento_id = p_intento_id
--     and ((pi.rol is null and not exists (select 1 from public.preguntas_examen pe
--                                           where pe.examen_id = p_examen_id and pe.pregunta_id = pi.pregunta_id and pe.anulada))
--          or (pi.rol in ('PRINCIPAL', 'RESERVA_ACTIVA') and not coalesce(pi.anulada_al_inicio, false)));
--   return v_n;
-- end;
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
-- drop function if exists private.reservas_aplicables(uuid);
-- alter table public.preguntas_parseadas_staging drop column if exists sustituye_a_posicion;
-- alter table public.preguntas_examen drop column if exists sustituye_a_pregunta_id;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'reserve_target_columns_missing' as check_name,
--        (2 - (select count(*) from information_schema.columns c where c.table_schema = 'public'
--               and (c.table_name, c.column_name) in (('preguntas_examen', 'sustituye_a_pregunta_id'), ('preguntas_parseadas_staging', 'sustituye_a_posicion'))))::bigint as failures
-- union all
-- select 'reserve_target_functions_missing_or_public',
--        (select count(*) from (values ('private.reservas_aplicables(uuid)'), ('private.app_congelar_preguntas_intento(uuid,uuid,boolean)'), ('public.admin_set_exam_question_flags(uuid,uuid,uuid,boolean,text,boolean,integer,uuid)')) f(n)
--          where to_regprocedure(f.n) is null or has_function_privilege('anon', to_regprocedure(f.n), 'execute') or has_function_privilege('authenticated', to_regprocedure(f.n), 'execute'))::bigint
-- union all
-- select 'reserve_target_not_a_main',
--        (select count(*) from public.preguntas_examen r join public.preguntas_examen t on t.examen_id = r.examen_id and t.pregunta_id = r.sustituye_a_pregunta_id where t.es_reserva or not r.es_reserva)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('private.clave_duplicado_pregunta(text)') is null
     or position('NOT_ENOUGH' in pg_get_functiondef('private.official_rules_problem(uuid)'::regprocedure)) > 0 then
    raise exception using errcode = 'P0001', message = 'V1_RESERVA_ASIGNADA_PREFLIGHT', hint = 'apply 20261222100000 and 20261222100100 first';
  end if;
end
$$;

alter table public.preguntas_examen add column sustituye_a_pregunta_id uuid;
alter table public.preguntas_examen add constraint preguntas_examen_sustituye_chk
  check (sustituye_a_pregunta_id is null or (es_reserva and sustituye_a_pregunta_id <> pregunta_id));
-- unlinking the replaced question from the exam only clears the assignment
alter table public.preguntas_examen add constraint preguntas_examen_sustituye_fk
  foreign key (examen_id, sustituye_a_pregunta_id) references public.preguntas_examen (examen_id, pregunta_id) on delete set null (sustituye_a_pregunta_id);
create unique index ux_preguntas_examen_sustituye on public.preguntas_examen (examen_id, sustituye_a_pregunta_id) where sustituye_a_pregunta_id is not null;
alter table public.preguntas_parseadas_staging add column sustituye_a_posicion integer
  constraint preguntas_parseadas_staging_sustituye_chk check (sustituye_a_posicion is null or sustituye_a_posicion >= 1);

-- a reserve that becomes a main question loses its assignment; a main question that becomes a reserve can no longer be replaced
create function private.tg_reserva_destino()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not new.es_reserva then
    new.sustituye_a_pregunta_id := null;
  end if;
  return new;
end;
$$;
revoke all on function private.tg_reserva_destino() from public, anon, authenticated;
create trigger trg_preguntas_examen_reserva_destino before update of es_reserva on public.preguntas_examen
  for each row when (old.es_reserva and not new.es_reserva) execute function private.tg_reserva_destino();
create function private.tg_destino_reserva()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.preguntas_examen pe set sustituye_a_pregunta_id = null where pe.examen_id = new.examen_id and pe.sustituye_a_pregunta_id = new.pregunta_id;
  return null;
end;
$$;
revoke all on function private.tg_destino_reserva() from public, anon, authenticated;
create trigger trg_preguntas_examen_destino_reserva after update of es_reserva on public.preguntas_examen
  for each row when (new.es_reserva and not old.es_reserva) execute function private.tg_destino_reserva();

-- The one pairing rule, shared by the attempt start and the warnings: usable reserve -> annulled main question it replaces.
create function private.reservas_aplicables(p_examen uuid)
returns table (reserva_id uuid, principal_id uuid)
language sql
stable
security definer
set search_path = ''
as $$
  with q as (
    select pe.pregunta_id, pe.es_reserva, pe.posicion, pe.orden_reserva, pe.sustituye_a_pregunta_id
      from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
     where pe.examen_id = p_examen and p.activa and (pe.es_reserva <> coalesce(pe.anulada, false))
  ), fijas as (
    select r.pregunta_id as reserva, m.pregunta_id as principal
      from q r join q m on m.pregunta_id = r.sustituye_a_pregunta_id and not m.es_reserva
     where r.es_reserva
  ), libres as (
    select q.pregunta_id, row_number() over (order by q.orden_reserva) as rk from q where q.es_reserva and q.sustituye_a_pregunta_id is null
  ), pendientes as (
    select q.pregunta_id, row_number() over (order by q.posicion, q.pregunta_id) as rk from q where not q.es_reserva and not exists (select 1 from fijas where fijas.principal = q.pregunta_id)
  )
  select fijas.reserva, fijas.principal from fijas
  union all
  select l.pregunta_id, p.pregunta_id from libres l join pendientes p on p.rk = l.rk
$$;
revoke all on function private.reservas_aplicables(uuid) from public, anon, authenticated;

create or replace function private.official_rules_problem(p_examen uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_res integer;
  v_min_ord integer;
  v_max_ord integer;
  v_main integer;
  v_main_pos integer;
  v_res_pos integer;
begin
  if not exists (select 1 from public.examenes e where e.id = p_examen) then
    return null;
  end if;
  select count(*) filter (where pe.es_reserva),
         min(pe.orden_reserva), max(pe.orden_reserva),
         count(*) filter (where not pe.es_reserva),
         max(pe.posicion) filter (where not pe.es_reserva),
         min(pe.posicion) filter (where pe.es_reserva)
    into v_res, v_min_ord, v_max_ord, v_main, v_main_pos, v_res_pos
  from public.preguntas_examen pe where pe.examen_id = p_examen;
  if exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_demo and (pe.anulada or pe.es_reserva)) then
    return 'DEMO_CONFLICT';
  end if;
  if v_res > 0 and v_main = 0 then
    return 'RESERVE_WITHOUT_MAIN';
  end if;
  if v_res > 0 and (v_min_ord <> 1 or v_max_ord <> v_res) then
    return 'RESERVE_ORDER_GAPS';
  end if;
  if v_res > 0 and v_res_pos <= v_main_pos then
    return 'RESERVE_BEFORE_MAIN';
  end if;
  if exists (select 1 from public.preguntas_examen r join public.preguntas_examen t on t.examen_id = r.examen_id and t.pregunta_id = r.sustituye_a_pregunta_id
              where r.examen_id = p_examen and t.es_reserva) then
    return 'RESERVE_TARGET_INVALID';
  end if;
  return null;
end;
$$;
revoke all on function private.official_rules_problem(uuid) from public, anon, authenticated;

create or replace function private.official_rules_warnings(p_examen uuid)
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_remove(array[
    case when (select count(*) from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_reserva) > private.config_int('max_reservas_oficiales', 3) then 'MORE_RESERVES_THAN_MAX' end,
    case when exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_reserva and pe.anulada) then 'ANNULLED_RESERVE_SKIPPED' end,
    case when private.official_rule_effective(p_examen) = 'REEMPLAZO_POR_RESERVA'
          and (select count(*) from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
                where pe.examen_id = p_examen and p.activa and not pe.es_reserva and pe.anulada) > (select count(*) from private.reservas_aplicables(p_examen)) then 'ANNULLED_WITHOUT_RESERVE' end,
    case when exists (select 1 from public.preguntas_examen r join public.preguntas_examen t on t.examen_id = r.examen_id and t.pregunta_id = r.sustituye_a_pregunta_id
                       where r.examen_id = p_examen and t.anulada is not true) then 'RESERVE_TARGET_NOT_ANNULLED' end], null), '{}')
$$;
revoke all on function private.official_rules_warnings(uuid) from public, anon, authenticated;

create or replace function private.app_congelar_preguntas_intento(p_intento_id uuid, p_examen_id uuid, p_solo_demo boolean)
returns integer
language plpgsql
set search_path = ''
as $$
declare
  v_n integer;
  v_preguntas uuid[];
  v_hashes text[];
  v_contenidos jsonb[];
  v_soluciones jsonb[];
  v_roles text[];
  v_anuladas boolean[];
  v_sustituye integer[];
  v_bound integer;
  v_regla text;
  v_num integer;
  v_den integer;
  v_a integer;
  v_k integer;
  v_rac boolean;
  v_demo uuid[];
begin
  -- ATTEMPT_FREEZE_KEEPS_ANNULLED + ATTEMPT_CONTENT_REVISIONS + OFFICIAL_RULES: every active question is frozen with its ROLE and its annulment state at start.
  -- A DEMO attempt ignores the official rules (rol null = the legacy live rule) over exactly the EFFECTIVE demo set (explicit when complete, else automatic; F14). No set = nothing frozen.
  if not exists (select 1 from public.preguntas_intento pi where pi.intento_id = p_intento_id) then
    if p_solo_demo then
      v_demo := private.demo_preguntas_efectivas(p_examen_id);
    end if;
    select private.official_rule_effective(p_examen_id), e.penalizacion_num, e.penalizacion_den, e.penalizacion_racional into v_regla, v_num, v_den, v_rac from public.examenes e where e.id = p_examen_id;
    select count(*) filter (where not pe.es_reserva and pe.anulada)
      into v_a
    from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
    where pe.examen_id = p_examen_id and p.activa;
    v_k := case when not p_solo_demo and v_regla = 'REEMPLAZO_POR_RESERVA' then (select count(*) from private.reservas_aplicables(p_examen_id)) else 0 end;

    select array_agg(c.pregunta_id order by c.ord),
           array_agg(encode(sha256(convert_to(c.contenido::text || '|' || coalesce(c.solucion::text, 'null'), 'UTF8')), 'hex') order by c.ord),
           array_agg(c.contenido order by c.ord),
           array_agg(c.solucion order by c.ord),
           array_agg(c.rol order by c.ord),
           array_agg(c.anul order by c.ord),
           array_agg(c.sust order by c.ord)
      into v_preguntas, v_hashes, v_contenidos, v_soluciones, v_roles, v_anuladas, v_sustituye
    from (
      with q as (
        select pe.pregunta_id, pe.es_reserva, pe.anulada, pe.orden_reserva,
               row_number() over (order by (pe.es_reserva), pe.posicion, pe.pregunta_id) as ord
        from public.preguntas_examen pe join public.preguntas p on p.id = pe.pregunta_id
        where pe.examen_id = p_examen_id and p.activa
          and (not p_solo_demo or (pe.pregunta_id = any(v_demo) and pe.anulada is not true))
      ), apl as materialized (
        -- which reserve replaces which annulled question: the explicit assignments first, the rest in order
        select ra.reserva_id, (select a.ord from q a where a.pregunta_id = ra.principal_id)::integer as sust
          from private.reservas_aplicables(p_examen_id) ra where v_k > 0
      )
      select q.pregunta_id, q.ord,
             private.app_revision_pregunta_contenido(q.pregunta_id) as contenido,
             private.app_revision_pregunta_solucion(q.pregunta_id) as solucion,
             case when p_solo_demo then null
                  when not q.es_reserva then 'PRINCIPAL'
                  when exists (select 1 from apl where apl.reserva_id = q.pregunta_id) then 'RESERVA_ACTIVA'
                  else 'RESERVA_NO_USADA' end as rol,
             case when p_solo_demo then null else q.anulada end as anul,
             case when not p_solo_demo and q.es_reserva then (select apl.sust from apl where apl.reserva_id = q.pregunta_id) end as sust
      from q
    ) c;

    if v_preguntas is not null then
      -- Statement 1: reuse or create the immutable revisions (reserves included: their review must not drift).
      insert into public.revisiones_pregunta (pregunta_id, hash_contenido, contenido, solucion)
      select u.pregunta_id, u.hash, u.contenido, u.solucion
      from unnest(v_preguntas, v_hashes, v_contenidos, v_soluciones) as u(pregunta_id, hash, contenido, solucion)
      on conflict (pregunta_id, hash_contenido) do nothing;

      -- Statement 2 (new snapshot: sees the revision a concurrent start committed).
      insert into public.preguntas_intento (intento_id, pregunta_id, posicion, revision_pregunta_id, rol, anulada_al_inicio, sustituye_a_posicion)
      select p_intento_id, u.pregunta_id, u.ord::integer, r.id, u.rol, u.anul, u.sust
      from unnest(v_preguntas, v_hashes, v_roles, v_anuladas, v_sustituye) with ordinality as u(pregunta_id, hash, rol, anul, sust, ord)
      join public.revisiones_pregunta r on r.pregunta_id = u.pregunta_id and r.hash_contenido = u.hash;
      get diagnostics v_bound = row_count;
      if v_bound <> cardinality(v_preguntas) then
        raise exception 'APP_START_ATTEMPT_RETRY' using errcode = '40001', detail = 'revision binding incomplete';
      end if;
      if not p_solo_demo then
        update public.intentos_examen
           set regla_anuladas = v_regla, penalizacion_num = v_num, penalizacion_den = v_den, penalizacion_racional = v_rac,
               reservas_usadas = v_k, total_anuladas = v_a,
               anuladas_sin_reserva = case when v_regla = 'REEMPLAZO_POR_RESERVA' then greatest(v_a - v_k, 0) else 0 end
         where id = p_intento_id;
      end if;
    end if;
  end if;
  -- The result is the number of EVALUABLE questions that can be answered: the non-annulled main questions plus the activated reserves.
  select count(*) into v_n
  from public.preguntas_intento pi
  where pi.intento_id = p_intento_id
    and ((pi.rol is null and not exists (select 1 from public.preguntas_examen pe
                                          where pe.examen_id = p_examen_id and pe.pregunta_id = pi.pregunta_id and pe.anulada))
         or (pi.rol in ('PRINCIPAL', 'RESERVA_ACTIVA') and not coalesce(pi.anulada_al_inicio, false)));
  return v_n;
end;
$$;
revoke all on function private.app_congelar_preguntas_intento(uuid, uuid, boolean) from public, anon, authenticated;

-- flags + assignment in ONE transaction. p_sustituye_a null = no assignment (in order, as always).
create function public.admin_set_exam_question_flags(
  p_actor uuid, p_examen uuid, p_pregunta uuid, p_anulada boolean, p_motivo text, p_es_reserva boolean, p_orden_reserva integer, p_sustituye_a uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_res jsonb;
  v_antes uuid;
begin
  if p_sustituye_a is not null and p_es_reserva is not true then
    raise exception using errcode = 'P0001', message = 'FLAGS_TARGET_INVALID';
  end if;
  v_res := public.admin_set_exam_question_flags(p_actor, p_examen, p_pregunta, p_anulada, p_motivo, p_es_reserva, p_orden_reserva);
  if not p_es_reserva then
    return v_res;
  end if;
  if p_sustituye_a is not null and not exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.pregunta_id = p_sustituye_a and not pe.es_reserva) then
    raise exception using errcode = 'P0001', message = 'FLAGS_TARGET_INVALID';
  end if;
  if p_sustituye_a is not null and exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.sustituye_a_pregunta_id = p_sustituye_a and pe.pregunta_id <> p_pregunta) then
    raise exception using errcode = 'P0001', message = 'FLAGS_TARGET_TAKEN';
  end if;
  select pe.sustituye_a_pregunta_id into v_antes from public.preguntas_examen pe where pe.examen_id = p_examen and pe.pregunta_id = p_pregunta;
  if v_antes is distinct from p_sustituye_a then
    update public.preguntas_examen pe set sustituye_a_pregunta_id = p_sustituye_a where pe.examen_id = p_examen and pe.pregunta_id = p_pregunta;
    insert into public.auditoria_log (usuario_id, accion, tabla_afectada, registro_id, antes, despues)
    values (p_actor, 'pregunta_examen_reserva_asignada', 'preguntas_examen', p_examen,
            jsonb_build_object('pregunta', p_pregunta, 'sustituyeA', v_antes), jsonb_build_object('pregunta', p_pregunta, 'sustituyeA', p_sustituye_a));
    v_res := v_res || jsonb_build_object('changed', true);
  end if;
  return v_res || jsonb_build_object('problema', private.official_rules_problem(p_examen), 'avisos', to_jsonb(private.official_rules_warnings(p_examen)));
end;
$$;
revoke all on function public.admin_set_exam_question_flags(uuid, uuid, uuid, boolean, text, boolean, integer, uuid) from public, anon, authenticated;
grant execute on function public.admin_set_exam_question_flags(uuid, uuid, uuid, boolean, text, boolean, integer, uuid) to service_role;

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

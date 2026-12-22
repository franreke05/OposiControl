-- V1 (peticion 1 de contenido, 2026-12-22): "Vincular todas". One transaction links every pending row of a lot whose duplicate is a question of the bank. Forward-only.
-- New public.admin_import_lote_vincular_duplicadas(uuid) -> jsonb {"vinculadas", "saltadas": [{"posicion", "motivo"}]}, service_role only.
-- It writes ONLY estado_parseo, error_parseo and vincular_pregunta_id: never anulada, motivo_anulacion or bloque. Never touched: omitted, imported and already
-- linked rows (not listed). Skipped with a reason: CON_ERROR, ANULADA_SIN_MOTIVO, VARIAS_CANDIDATAS, RESPUESTA_DISTINTA, REPETIDA_EN_LOTE (the same question would
-- enter the exam twice). Repeating the call links nothing more. Requires 20261222100100. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate): drops the function; the links already made stay (they are ordinary links).
-- ROLLBACK-BEGIN
-- begin;
-- drop function if exists public.admin_import_lote_vincular_duplicadas(uuid);
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'vincular_duplicadas_not_service_role_only' as check_name,
--        (case when to_regprocedure('public.admin_import_lote_vincular_duplicadas(uuid)') is null
--                or has_function_privilege('anon', to_regprocedure('public.admin_import_lote_vincular_duplicadas(uuid)'), 'execute')
--                or has_function_privilege('authenticated', to_regprocedure('public.admin_import_lote_vincular_duplicadas(uuid)'), 'execute')
--                or not has_function_privilege('service_role', to_regprocedure('public.admin_import_lote_vincular_duplicadas(uuid)'), 'execute') then 1 else 0 end)::bigint as failures;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('private.clave_duplicado_pregunta(text)') is null then
    raise exception using errcode = 'P0001', message = 'V1_VINCULAR_DUPLICADAS_PREFLIGHT', hint = 'apply 20261222100100 first';
  end if;
end
$$;

create function public.admin_import_lote_vincular_duplicadas(p_lote_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_estado text;
  v_fila record;
  v_motivo text;
  v_vinculadas integer := 0;
  v_saltadas jsonb := '[]'::jsonb;
begin
  if p_lote_id is null then
    raise exception 'IMPORT_LOTE_ID_REQUIRED';
  end if;
  select l.estado into v_estado from public.lotes_importacion_preguntas l where l.id = p_lote_id for update;
  if not found then
    raise exception 'IMPORT_LOTE_NOT_FOUND';
  end if;
  if v_estado not in ('parseado', 'revisado', 'fallido') then
    raise exception 'IMPORT_LOTE_STATE_INVALID';
  end if;
  perform 1 from public.preguntas_parseadas_staging s where s.lote_id = p_lote_id order by s.posicion for update;

  for v_fila in
    with d as materialized (
      select * from public.admin_import_lote_duplicados(p_lote_id)
    )
    select s.id, s.posicion, s.estado_parseo, s.error_parseo, s.anulada, s.motivo_anulacion,
           count(*) as candidatas, (array_agg(d.pregunta_id order by d.pregunta_id))[1] as pregunta_id, bool_or(d.respuesta_distinta) as respuesta_distinta,
           exists (select 1 from d r join public.preguntas_parseadas_staging o on o.id = r.staging_original_id
                    where r.staging_id = s.id and r.origen = 'lote' and o.estado_parseo <> 'omitida') as repetida
      from public.preguntas_parseadas_staging s
      join d on d.staging_id = s.id and d.origen = 'banco'
     where s.lote_id = p_lote_id and s.pregunta_id is null and s.vincular_pregunta_id is null
       and s.estado_parseo not in ('omitida', 'importada')
     group by s.id, s.posicion, s.estado_parseo, s.error_parseo, s.anulada, s.motivo_anulacion
     order by s.posicion
  loop
    v_motivo := case
      when v_fila.estado_parseo = 'error' then 'CON_ERROR'
      -- A warning about the text itself (a lost question, a possible annulment, a page number, the reserve target) is for a person. Tag and
      -- discarded-explanation warnings do not matter when the bank question is used. The texts are pinned by AdminV1ImportRulesTest.
      when v_fila.estado_parseo = 'advertencia' and v_fila.error_parseo ~ '(con forma de pregunta|parece una clave|Posible pie o número|SUSTITUYE_A: la pregunta)' then 'CON_ADVERTENCIA'
      when v_fila.anulada and nullif(btrim(coalesce(v_fila.motivo_anulacion, '')), '') is null then 'ANULADA_SIN_MOTIVO'
      when v_fila.candidatas > 1 then 'VARIAS_CANDIDATAS'
      when v_fila.respuesta_distinta then 'RESPUESTA_DISTINTA'
      when v_fila.repetida or exists (select 1 from public.preguntas_parseadas_staging o
                                       where o.lote_id = p_lote_id and o.id <> v_fila.id and o.estado_parseo <> 'omitida'
                                         and o.vincular_pregunta_id = v_fila.pregunta_id) then 'REPETIDA_EN_LOTE'
    end;
    if v_motivo is null then
      update public.preguntas_parseadas_staging s
         set estado_parseo = 'aprobada', error_parseo = null, vincular_pregunta_id = v_fila.pregunta_id
       where s.id = v_fila.id;
      v_vinculadas := v_vinculadas + 1;
    else
      v_saltadas := v_saltadas || jsonb_build_object('posicion', v_fila.posicion, 'motivo', v_motivo);
    end if;
  end loop;
  return jsonb_build_object('vinculadas', v_vinculadas, 'saltadas', v_saltadas);
end;
$$;
revoke all on function public.admin_import_lote_vincular_duplicadas(uuid) from public, anon, authenticated;
grant execute on function public.admin_import_lote_vincular_duplicadas(uuid) to service_role;

commit;

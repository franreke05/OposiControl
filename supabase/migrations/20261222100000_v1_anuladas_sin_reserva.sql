-- V1 (peticion 2 de contenido, 2026-12-22): an official exam may have MORE annulled questions than usable reserves. Forward-only.
-- Before: private.official_rules_problem returned REEMPLAZO_NOT_ENOUGH_RESERVES, which blocked importing, publishing and flagging annulled questions.
-- After: it is a WARNING (ANNULLED_WITHOUT_RESERVE). The attempt already supports it: it activates least(annulled, reserves) and the rest do not score
-- (intentos_examen.anuladas_sin_reserva, last body in 20261108100300). Every other problem keeps blocking. Requires 20261022101300.
-- DEPLOY ORDER: migration, then the server and the panel (only texts). An older panel shows the unknown warning code as a generic warning.
--
-- ROLLBACK (manual, executed verbatim by the gate). A published exam that already relies on it is refused on its next edit after the rollback.
-- ROLLBACK-BEGIN
-- begin;
-- create or replace function private.official_rules_problem(p_examen uuid)
-- returns text
-- language plpgsql
-- stable
-- security definer
-- set search_path = ''
-- as $$
-- declare
--   v_regla text;
--   v_ann integer;
--   v_res integer;
--   v_res_act integer;
--   v_min_ord integer;
--   v_max_ord integer;
--   v_main integer;
--   v_main_pos integer;
--   v_res_pos integer;
-- begin
--   if not exists (select 1 from public.examenes e where e.id = p_examen) then
--     return null;
--   end if;
--   v_regla := private.official_rule_effective(p_examen);
--   select count(*) filter (where not pe.es_reserva and pe.anulada),
--          count(*) filter (where pe.es_reserva),
--          count(*) filter (where pe.es_reserva and not pe.anulada),
--          min(pe.orden_reserva), max(pe.orden_reserva),
--          count(*) filter (where not pe.es_reserva),
--          max(pe.posicion) filter (where not pe.es_reserva),
--          min(pe.posicion) filter (where pe.es_reserva)
--     into v_ann, v_res, v_res_act, v_min_ord, v_max_ord, v_main, v_main_pos, v_res_pos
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
--   if v_regla = 'REEMPLAZO_POR_RESERVA' and v_ann > v_res_act then
--     return 'REEMPLAZO_NOT_ENOUGH_RESERVES';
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
--     case when exists (select 1 from public.preguntas_examen pe where pe.examen_id = p_examen and pe.es_reserva and pe.anulada) then 'ANNULLED_RESERVE_SKIPPED' end], null), '{}')
-- $$;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'annulled_without_reserve_still_blocks' as check_name,
--        (case when position('REEMPLAZO_NOT_ENOUGH_RESERVES' in pg_get_functiondef('private.official_rules_problem(uuid)'::regprocedure)) > 0 then 1 else 0 end)::bigint as failures
-- union all
-- select 'annulled_without_reserve_not_warned',
--        (case when position('ANNULLED_WITHOUT_RESERVE' in pg_get_functiondef('private.official_rules_warnings(uuid)'::regprocedure)) = 0 then 1 else 0 end)::bigint
-- union all
-- select 'official_rules_reachable_by_clients',
--        (select count(*) from (values ('private.official_rules_problem(uuid)'), ('private.official_rules_warnings(uuid)')) f(n)
--          where has_function_privilege('anon', f.n, 'execute') or has_function_privilege('authenticated', f.n, 'execute'))::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('private.official_rules_problem(uuid)') is null
     or to_regprocedure('private.official_rules_warnings(uuid)') is null
     or not exists (select 1 from information_schema.columns c where c.table_schema = 'public' and c.table_name = 'intentos_examen' and c.column_name = 'anuladas_sin_reserva') then
    raise exception using errcode = 'P0001', message = 'V1_ANULADAS_SIN_RESERVA_PREFLIGHT', hint = 'apply 20261022101300 first';
  end if;
end
$$;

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
          and (select count(*) filter (where not pe.es_reserva and pe.anulada) > count(*) filter (where pe.es_reserva and not pe.anulada)
                 from public.preguntas_examen pe where pe.examen_id = p_examen) then 'ANNULLED_WITHOUT_RESERVE' end], null), '{}')
$$;
revoke all on function private.official_rules_warnings(uuid) from public, anon, authenticated;

commit;

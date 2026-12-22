-- V1 (peticion 5 de contenido, 2026-12-22): a joint catalogue entry "Ceuta y Melilla" for exams called for both cities. Forward-only.
-- * One more row of public.comunidades_autonomas: ES-CE-ML (not an ISO code: ISO has one code per city). An exam carries it like any other community.
-- * It is NOT where a person opposes: a profile, a target community or a tag segment with it is refused (22023 UNKNOWN_COMMUNITY, the existing error).
-- * public.app_my_exams_collection: filtering by Ceuta or by Melilla also returns the joint exams. The catalogue filter does the same in Ktor.
-- Exams already published under Ceuta or Melilla are not touched. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate): refuses while an exam uses the joint entry (move it to Ceuta or Melilla first).
-- ROLLBACK-BEGIN
-- begin;
-- do $rb$
-- begin
--   if exists (select 1 from public.examenes e join public.comunidades_autonomas ca on ca.id = e.comunidad_id where ca.codigo = 'ES-CE-ML') then
--     raise exception using errcode = 'P0001', message = 'V1_CEUTA_Y_MELILLA_ROLLBACK_IN_USE';
--   end if;
-- end
-- $rb$;
-- drop trigger if exists trg_comunidad_solo_examen on public.perfiles_usuario;
-- drop trigger if exists trg_comunidad_solo_examen on public.comunidades_objetivo_usuario;
-- drop trigger if exists trg_comunidad_solo_examen on public.etiquetas_comunidad;
-- drop function if exists private.tg_comunidad_solo_examen();
-- delete from public.comunidades_autonomas where codigo = 'ES-CE-ML';
-- create or replace function public.app_my_exams_collection(
--   p_usuario_id uuid,
--   p_tipo_examen text,
--   p_comunidad_id uuid,
--   p_anio integer,
--   p_despues_en timestamp with time zone,
--   p_despues_id uuid,
--   p_limite integer,
--   p_con_grupos boolean,
--   p_especialidad_id uuid
-- )
-- returns jsonb
-- language plpgsql
-- stable
-- security definer
-- set search_path = ''
-- as $$
-- declare
--   v_ahora constant timestamp with time zone := now();
--   v_limite constant integer := least(greatest(coalesce(p_limite, 21), 1), 51);
--   v_resultado jsonb;
-- begin
--   if (p_despues_en is null) <> (p_despues_id is null) then
--     raise exception 'APP_MY_EXAMS_CURSOR_INCOMPLETE' using errcode = '22023';
--   end if;
--
--   with concedidos as (
--     select cd.examen_id, max(cd.valido_desde) as en
--     from public.contenido_desbloqueado_usuario cd
--     where cd.usuario_id = p_usuario_id and cd.examen_id is not null
--       and cd.valido_desde <= v_ahora and (cd.valido_hasta is null or cd.valido_hasta > v_ahora)
--     group by cd.examen_id
--   ),
--   intentados as (
--     select distinct on (ie.examen_id)
--            ie.examen_id, ie.id, ie.estado, ie.total_respondidas, ie.total_preguntas, ie.actualizado_en as en
--     from public.intentos_examen ie
--     where ie.usuario_id = p_usuario_id and ie.examen_id is not null
--       and ie.origen_intento = 'examen' and ie.creado_por_comando is not null and not ie.es_demo
--     order by ie.examen_id, ie.actualizado_en desc, ie.id desc
--   ),
--   coleccion as materialized (
--     select e.id, e.titulo, e.tipo_examen, e.tipo_acceso, e.turno_acceso, e.especialidad_id, e.demo_disponible, e.portada_storage_path,
--            ca.codigo as comunidad_codigo,
--            greatest(c.en, i.en) as orden_en,
--            i.id as intento_id, i.estado as intento_estado,
--            i.total_respondidas as intento_respondidas, i.total_preguntas as intento_preguntas
--     from concedidos c
--     full join intentados i on i.examen_id = c.examen_id
--     join public.examenes e on e.id = coalesce(c.examen_id, i.examen_id)
--     left join public.comunidades_autonomas ca on ca.id = e.comunidad_id
--     where e.activo and e.publicado_en is not null and e.publicado_en <= v_ahora
--       and (p_tipo_examen is null or e.tipo_examen = p_tipo_examen)
--       and (p_comunidad_id is null or e.comunidad_id = p_comunidad_id)
--       and (p_anio is null or e.anio = p_anio)
--       and (p_especialidad_id is null or e.especialidad_id = p_especialidad_id)
--   )
--   select jsonb_build_object(
--     'items', coalesce((
--       select jsonb_agg(
--                jsonb_build_object(
--                  'orden_en', pagina.orden_en,
--                  'examenes', jsonb_build_object(
--                    'id', pagina.id,
--                    'titulo', pagina.titulo,
--                    'tipo_examen', pagina.tipo_examen,
--                    'tipo_acceso', pagina.tipo_acceso,
--                    'turno_acceso', pagina.turno_acceso,
--                    'especialidad_id', pagina.especialidad_id,
--                    'demo_disponible', pagina.demo_disponible,
--                    'portada_storage_path', pagina.portada_storage_path,
--                    'comunidades_autonomas', case when pagina.comunidad_codigo is not null
--                                                  then jsonb_build_object('codigo', pagina.comunidad_codigo) end),
--                  'intento', case when pagina.intento_id is not null
--                                  then jsonb_build_object(
--                                    'id', pagina.intento_id,
--                                    'estado', pagina.intento_estado,
--                                    'total_respondidas', pagina.intento_respondidas,
--                                    'total_preguntas', pagina.intento_preguntas) end)
--                order by pagina.orden_en desc, pagina.id desc)
--       from (
--         select k.*
--         from coleccion k
--         where p_despues_en is null or (k.orden_en, k.id) < (p_despues_en, p_despues_id)
--         order by k.orden_en desc, k.id desc
--         limit v_limite
--       ) pagina), '[]'::jsonb),
--     'grupos', case when p_con_grupos then coalesce((
--       select jsonb_agg(jsonb_build_object('comunidad_codigo', g.comunidad_codigo, 'total', g.total)
--                        order by g.comunidad_codigo)
--       from (
--         select k.comunidad_codigo, count(*) as total
--         from coleccion k
--         where k.comunidad_codigo is not null
--         group by k.comunidad_codigo
--       ) g), '[]'::jsonb) end)
--   into v_resultado;
--
--   return v_resultado;
-- end;
-- $$;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'joint_community_row' as check_name, abs((select count(*) from public.comunidades_autonomas where codigo = 'ES-CE-ML' and activa) - 1)::bigint as failures
-- union all
-- select 'joint_community_in_a_profile', ((select count(*) from public.perfiles_usuario p join public.comunidades_autonomas ca on ca.id = p.comunidad_principal_id where ca.codigo = 'ES-CE-ML')
--        + (select count(*) from public.comunidades_objetivo_usuario o join public.comunidades_autonomas ca on ca.id = o.comunidad_id where ca.codigo = 'ES-CE-ML'))::bigint
-- union all
-- select 'joint_community_triggers', abs((select count(*) from pg_trigger where tgname = 'trg_comunidad_solo_examen') - 3)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  -- an empty catalog (a fresh or test database) has nothing to join yet
  if exists (select 1 from public.comunidades_autonomas) and (select count(*) from public.comunidades_autonomas where codigo in ('ES-CE', 'ES-ML')) <> 2 then
    raise exception using errcode = 'P0001', message = 'V1_CEUTA_Y_MELILLA_PREFLIGHT', hint = 'Ceuta (ES-CE) and Melilla (ES-ML) must exist';
  end if;
end
$$;

insert into public.comunidades_autonomas (codigo, nombre, slug, posicion)
select 'ES-CE-ML', 'Ceuta y Melilla', 'ceuta-y-melilla', 20
 where not exists (select 1 from public.comunidades_autonomas where codigo = 'ES-CE-ML');

-- Argument 0 = the column that holds the community.
create or replace function private.tg_comunidad_solo_examen()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (select 1 from public.comunidades_autonomas ca where ca.id = (to_jsonb(new) ->> tg_argv[0])::uuid and ca.codigo = 'ES-CE-ML') then
    raise exception using errcode = '22023', message = 'UNKNOWN_COMMUNITY';
  end if;
  return new;
end;
$$;
revoke all on function private.tg_comunidad_solo_examen() from public, anon, authenticated;

drop trigger if exists trg_comunidad_solo_examen on public.perfiles_usuario;
create trigger trg_comunidad_solo_examen before insert or update of comunidad_principal_id on public.perfiles_usuario
  for each row when (new.comunidad_principal_id is not null) execute function private.tg_comunidad_solo_examen('comunidad_principal_id');
drop trigger if exists trg_comunidad_solo_examen on public.comunidades_objetivo_usuario;
create trigger trg_comunidad_solo_examen before insert or update of comunidad_id on public.comunidades_objetivo_usuario
  for each row execute function private.tg_comunidad_solo_examen('comunidad_id');
drop trigger if exists trg_comunidad_solo_examen on public.etiquetas_comunidad;
create trigger trg_comunidad_solo_examen before insert or update of comunidad_id on public.etiquetas_comunidad
  for each row execute function private.tg_comunidad_solo_examen('comunidad_id');

create or replace function public.app_my_exams_collection(
  p_usuario_id uuid,
  p_tipo_examen text,
  p_comunidad_id uuid,
  p_anio integer,
  p_despues_en timestamp with time zone,
  p_despues_id uuid,
  p_limite integer,
  p_con_grupos boolean,
  p_especialidad_id uuid
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_ahora constant timestamp with time zone := now();
  v_limite constant integer := least(greatest(coalesce(p_limite, 21), 1), 51);
  v_resultado jsonb;
begin
  if (p_despues_en is null) <> (p_despues_id is null) then
    raise exception 'APP_MY_EXAMS_CURSOR_INCOMPLETE' using errcode = '22023';
  end if;

  with concedidos as (
    select cd.examen_id, max(cd.valido_desde) as en
    from public.contenido_desbloqueado_usuario cd
    where cd.usuario_id = p_usuario_id and cd.examen_id is not null
      and cd.valido_desde <= v_ahora and (cd.valido_hasta is null or cd.valido_hasta > v_ahora)
    group by cd.examen_id
  ),
  intentados as (
    select distinct on (ie.examen_id)
           ie.examen_id, ie.id, ie.estado, ie.total_respondidas, ie.total_preguntas, ie.actualizado_en as en
    from public.intentos_examen ie
    where ie.usuario_id = p_usuario_id and ie.examen_id is not null
      and ie.origen_intento = 'examen' and ie.creado_por_comando is not null and not ie.es_demo
    order by ie.examen_id, ie.actualizado_en desc, ie.id desc
  ),
  coleccion as materialized (
    select e.id, e.titulo, e.tipo_examen, e.tipo_acceso, e.turno_acceso, e.especialidad_id, e.demo_disponible, e.portada_storage_path,
           ca.codigo as comunidad_codigo,
           greatest(c.en, i.en) as orden_en,
           i.id as intento_id, i.estado as intento_estado,
           i.total_respondidas as intento_respondidas, i.total_preguntas as intento_preguntas
    from concedidos c
    full join intentados i on i.examen_id = c.examen_id
    join public.examenes e on e.id = coalesce(c.examen_id, i.examen_id)
    left join public.comunidades_autonomas ca on ca.id = e.comunidad_id
    where e.activo and e.publicado_en is not null and e.publicado_en <= v_ahora
      and (p_tipo_examen is null or e.tipo_examen = p_tipo_examen)
      and (p_comunidad_id is null or e.comunidad_id = p_comunidad_id
           or (ca.codigo = 'ES-CE-ML' and exists (select 1 from public.comunidades_autonomas f where f.id = p_comunidad_id and f.codigo in ('ES-CE', 'ES-ML'))))
      and (p_anio is null or e.anio = p_anio)
      and (p_especialidad_id is null or e.especialidad_id = p_especialidad_id)
  )
  select jsonb_build_object(
    'items', coalesce((
      select jsonb_agg(
               jsonb_build_object(
                 'orden_en', pagina.orden_en,
                 'examenes', jsonb_build_object(
                   'id', pagina.id,
                   'titulo', pagina.titulo,
                   'tipo_examen', pagina.tipo_examen,
                   'tipo_acceso', pagina.tipo_acceso,
                   'turno_acceso', pagina.turno_acceso,
                   'especialidad_id', pagina.especialidad_id,
                   'demo_disponible', pagina.demo_disponible,
                   'portada_storage_path', pagina.portada_storage_path,
                   'comunidades_autonomas', case when pagina.comunidad_codigo is not null
                                                 then jsonb_build_object('codigo', pagina.comunidad_codigo) end),
                 'intento', case when pagina.intento_id is not null
                                 then jsonb_build_object(
                                   'id', pagina.intento_id,
                                   'estado', pagina.intento_estado,
                                   'total_respondidas', pagina.intento_respondidas,
                                   'total_preguntas', pagina.intento_preguntas) end)
               order by pagina.orden_en desc, pagina.id desc)
      from (
        select k.*
        from coleccion k
        where p_despues_en is null or (k.orden_en, k.id) < (p_despues_en, p_despues_id)
        order by k.orden_en desc, k.id desc
        limit v_limite
      ) pagina), '[]'::jsonb),
    'grupos', case when p_con_grupos then coalesce((
      select jsonb_agg(jsonb_build_object('comunidad_codigo', g.comunidad_codigo, 'total', g.total)
                       order by g.comunidad_codigo)
      from (
        select k.comunidad_codigo, count(*) as total
        from coleccion k
        where k.comunidad_codigo is not null
        group by k.comunidad_codigo
      ) g), '[]'::jsonb) end)
  into v_resultado;

  return v_resultado;
end;
$$;

commit;

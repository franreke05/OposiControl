-- V1 (peticion 6 de contenido, 2026-12-22): an optional STATEMENT IMAGE for a question of ANY type. Forward-only.
-- * recursos_pregunta.es_enunciado: an image with a mandatory alternative text (descripcion); at most one active per question, a new one archives the previous one.
-- * public.validar_recurso_solo_pregunta_inmersiva and public.validar_recurso_inmersivo (two triggers with the same rule): the statement image is allowed in every type; the other resources still need an immersive question.
-- * The type of a question is not locked by its statement image (private.tg_preguntas_bloquear_cambio_tipo, public.admin_update_question).
-- * private.app_revision_pregunta_contenido: the image travels in "recursos" with "enunciado": true and "alt", so an attempt freezes it like the text.
-- PRODUCT: the installed app does not paint it inside the statement yet; publish nothing that depends on it until it does.
-- Requires 20261222100600. DEPLOY ORDER: migration, then server, then panel.
--
-- ROLLBACK (manual, executed verbatim by the gate): refuses while a statement image exists (active or archived).
-- ROLLBACK-BEGIN
-- begin;
-- do $rb$
-- begin
--   if exists (select 1 from public.recursos_pregunta where es_enunciado) then
--     raise exception using errcode = 'P0001', message = 'V1_IMAGEN_ENUNCIADO_ROLLBACK_IN_USE';
--   end if;
-- end
-- $rb$;
-- CREATE OR REPLACE FUNCTION public.validar_recurso_solo_pregunta_inmersiva()
--  RETURNS trigger
--  LANGUAGE plpgsql
--  SET search_path TO 'public'
-- AS $function$
-- declare
--     v_tipo_pregunta text;
-- begin
--     select tipo_pregunta into v_tipo_pregunta
--     from public.preguntas
--     where id = new.pregunta_id;
--
--     if v_tipo_pregunta <> 'inmersiva' then
--         raise exception 'Solo las preguntas inmersivas pueden tener recursos';
--     end if;
--
--     return new;
-- end;
-- $function$;
-- CREATE OR REPLACE FUNCTION public.validar_recurso_inmersivo()
--  RETURNS trigger
--  LANGUAGE plpgsql
--  SET search_path TO ''
-- AS $function$
-- DECLARE
--     v_tipo text;
-- BEGIN
--     SELECT tipo_pregunta
--       INTO v_tipo
--     FROM public.preguntas
--     WHERE id = NEW.pregunta_id;
--
--     IF v_tipo <> 'inmersiva' THEN
--         RAISE EXCEPTION
--             'Solo las preguntas inmersivas pueden tener recursos';
--     END IF;
--
--     RETURN NEW;
-- END;
-- $function$;
-- create or replace function private.tg_preguntas_bloquear_cambio_tipo()
-- returns trigger
-- language plpgsql
-- set search_path = ''
-- as $$
-- begin
--   if exists (select 1 from public.preguntas_examen pe where pe.pregunta_id = new.id) then
--     raise exception 'QUESTION_TYPE_LOCKED_BY_EXAMS';
--   end if;
--   if old.tipo_pregunta is distinct from new.tipo_pregunta
--      and old.tipo_pregunta = 'inmersiva'
--      and exists (select 1 from public.recursos_pregunta rp where rp.pregunta_id = new.id) then
--     raise exception 'QUESTION_TYPE_LOCKED_BY_RESOURCES';
--   end if;
--   return new;
-- end;
-- $$;
-- create or replace function public.admin_update_question(p_pregunta_id uuid, p_cambios jsonb)
-- returns void
-- language plpgsql
-- security definer
-- set search_path = ''
-- as $$
-- declare
--   v_c jsonb := coalesce(p_cambios, '{}'::jsonb);
--   v_actual record;
--   v_titulo text;
--   v_tipo text;
--   v_fuente text;
--   v_dificultad text;
--   v_activa boolean;
--   v_razonamiento text;   -- null = no tocar
-- begin
--   -- Revisión C (Q2-2): dos comprobaciones separadas; jsonb_object_keys sobre un array lanza 22023
--   -- y PostgreSQL no garantiza el cortocircuito de un OR.
--   if jsonb_typeof(v_c) <> 'object' then
--     raise exception 'QUESTION_PATCH_INVALID';
--   end if;
--   if exists (select 1 from jsonb_object_keys(v_c) as k(clave)
--               where k.clave not in ('titulo', 'tipo_pregunta', 'fuente_texto', 'dificultad', 'activa', 'opciones', 'razonamiento')) then
--     raise exception 'QUESTION_PATCH_INVALID';
--   end if;
--
--   -- Cerrojo de la pregunta primero (orden pregunta -> examen, igual que M1, M3 y M4).
--   select p.titulo, p.tipo_pregunta, p.fuente_texto, p.dificultad, p.activa
--     into v_actual
--     from public.preguntas p
--    where p.id = p_pregunta_id
--      for no key update;
--   if not found then
--     raise exception 'QUESTION_NOT_FOUND';
--   end if;
--
--   v_titulo := v_actual.titulo;
--   if v_c ? 'titulo' then
--     if jsonb_typeof(v_c -> 'titulo') is distinct from 'string' or btrim(v_c ->> 'titulo') = '' then
--       raise exception 'QUESTION_STATEMENT_REQUIRED';
--     end if;
--     v_titulo := btrim(v_c ->> 'titulo');
--   end if;
--
--   v_tipo := v_actual.tipo_pregunta;
--   if v_c ? 'tipo_pregunta' then
--     v_tipo := private.normalizar_tipo_pregunta(v_c ->> 'tipo_pregunta');
--   end if;
--
--   v_fuente := v_actual.fuente_texto;
--   if v_c ? 'fuente_texto' then
--     if jsonb_typeof(v_c -> 'fuente_texto') not in ('string', 'null') then
--       raise exception 'QUESTION_PATCH_INVALID';
--     end if;
--     v_fuente := nullif(btrim(v_c ->> 'fuente_texto'), '');
--   end if;
--
--   v_dificultad := v_actual.dificultad;
--   if v_c ? 'dificultad' then
--     if jsonb_typeof(v_c -> 'dificultad') not in ('string', 'null') then
--       raise exception 'QUESTION_PATCH_INVALID';
--     end if;
--     v_dificultad := private.normalizar_dificultad_pregunta(v_c ->> 'dificultad');
--   end if;
--
--   v_activa := v_actual.activa;
--   if v_c ? 'activa' then
--     if jsonb_typeof(v_c -> 'activa') is distinct from 'boolean' then
--       raise exception 'QUESTION_PATCH_INVALID';
--     end if;
--     v_activa := (v_c ->> 'activa')::boolean;
--   end if;
--
--   if v_c ? 'razonamiento' then
--     if jsonb_typeof(v_c -> 'razonamiento') not in ('string', 'null') then
--       raise exception 'QUESTION_PATCH_INVALID';
--     end if;
--     v_razonamiento := coalesce(v_c ->> 'razonamiento', '');
--   end if;
--
--   if v_c ? 'opciones' then
--     perform 1 from private.validar_opciones_pregunta(v_c -> 'opciones');   -- JSON null o forma mala: QUESTION_OPTIONS_INVALID
--   end if;
--
--   -- D-13 / C-06: las mismas guardas y códigos que M3, bajo el cerrojo de la pregunta (M4 vincula con FOR SHARE sobre ella).
--   if v_tipo is distinct from v_actual.tipo_pregunta then
--     if exists (select 1 from public.preguntas_examen pe where pe.pregunta_id = p_pregunta_id) then
--       raise exception 'QUESTION_TYPE_LOCKED_BY_EXAMS';
--     end if;
--     if v_actual.tipo_pregunta = 'inmersiva'
--        and exists (select 1 from public.recursos_pregunta rp where rp.pregunta_id = p_pregunta_id) then
--       raise exception 'QUESTION_TYPE_LOCKED_BY_RESOURCES';
--     end if;
--   end if;
--
--   update public.preguntas p
--      set titulo = v_titulo,
--          tipo_pregunta = v_tipo,
--          fuente_texto = v_fuente,
--          dificultad = v_dificultad,
--          activa = v_activa
--    where p.id = p_pregunta_id
--      and (p.titulo, p.tipo_pregunta, p.fuente_texto, p.dificultad, p.activa)
--          is distinct from (v_titulo, v_tipo, v_fuente, v_dificultad, v_activa);
--
--   if v_c ? 'opciones' then
--     perform private.aplicar_opciones_pregunta(p_pregunta_id, v_c -> 'opciones', v_razonamiento);
--   elsif v_c ? 'razonamiento' then
--     update public.soluciones_pregunta s
--        set razonamiento = v_razonamiento
--      where s.pregunta_id = p_pregunta_id
--        and s.razonamiento is distinct from v_razonamiento;
--     if not found and not exists (select 1 from public.soluciones_pregunta s where s.pregunta_id = p_pregunta_id) then
--       raise exception 'QUESTION_SOLUTION_MISSING';
--     end if;
--   end if;
-- end;
-- $$;
-- create or replace function private.app_revision_pregunta_contenido(p_pregunta_id uuid)
-- returns jsonb
-- language sql
-- stable
-- set search_path = ''
-- as $$
--   select jsonb_build_object(
--     'v', 1,
--     'codigo', p.codigo_pregunta,
--     'tipo', p.tipo_pregunta,
--     'titulo', p.titulo,
--     'opciones', coalesce((
--       select jsonb_agg(jsonb_build_object('id', o.id, 'letra', o.letra, 'texto', o.texto_opcion, 'posicion', o.posicion)
--                        order by o.posicion, o.id)
--       from public.opciones_pregunta o where o.pregunta_id = p.id), '[]'::jsonb),
--     -- V1 media only (imagen, audio, video), active, stored in Storage. The object path is internal: Ktor never
--     -- serialises it; it signs it on demand for the owner of an attempt bound to this revision.
--     'recursos', coalesce((
--       select jsonb_agg(jsonb_build_object(
--                'id', r.id, 'tipo', r.tipo_recurso, 'titulo', r.titulo, 'posicion', r.posicion,
--                'bucket', r.bucket_storage, 'ruta', r.ruta_storage,
--                'mime', r.metadatos -> 'mime', 'bytes', r.metadatos -> 'bytes',
--                'durationMs', r.metadatos -> 'durationMs', 'envelope', r.metadatos -> 'envelope')
--              order by r.posicion, r.id)
--       from public.recursos_pregunta r
--       where r.pregunta_id = p.id and r.activo and r.tipo_recurso in ('imagen', 'audio', 'video')
--         and r.ruta_storage is not null), '[]'::jsonb),
--     'etiquetas', coalesce((
--       select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre) order by ep.creado_en, ep.etiqueta_id)
--       from public.etiquetas_pregunta ep join public.etiquetas e on e.id = ep.etiqueta_id
--       where ep.pregunta_id = p.id), '[]'::jsonb))
--   from public.preguntas p
--   where p.id = p_pregunta_id
-- $$;
-- drop index if exists public.ux_recursos_pregunta_enunciado;
-- alter table public.recursos_pregunta drop constraint if exists recursos_pregunta_enunciado_chk;
-- alter table public.recursos_pregunta drop column if exists es_enunciado;
-- commit;
-- ROLLBACK-END
--
-- VERIFY (read only; every row must have failures = 0)
-- VERIFY-BEGIN
-- select 'es_enunciado_column' as check_name, abs((select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'recursos_pregunta'
--          and column_name = 'es_enunciado' and is_nullable = 'NO') - 1)::bigint as failures
-- union all
-- select 'constraint_and_index', abs((select count(*) from pg_constraint where conrelid = 'public.recursos_pregunta'::regclass and conname = 'recursos_pregunta_enunciado_chk' and convalidated)
--          + (select count(*) from pg_class where relname = 'ux_recursos_pregunta_enunciado') - 2)::bigint
-- union all
-- select 'revision_reads_the_flag', (case when pg_get_functiondef('private.app_revision_pregunta_contenido(uuid)'::regprocedure) like '%es_enunciado%' then 0 else 1 end)::bigint;
-- VERIFY-END

begin;

set local lock_timeout = '5s';

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'preguntas_parseadas_staging' and column_name = 'num_opciones') then
    raise exception using errcode = 'P0001', message = 'V1_IMAGEN_ENUNCIADO_PREFLIGHT', hint = 'apply 20261222100600 first';
  end if;
end
$$;

alter table public.recursos_pregunta add column if not exists es_enunciado boolean not null default false;
alter table public.recursos_pregunta drop constraint if exists recursos_pregunta_enunciado_chk;
alter table public.recursos_pregunta add constraint recursos_pregunta_enunciado_chk
  check (not es_enunciado or (tipo_recurso = 'imagen' and btrim(coalesce(descripcion, '')) <> ''));
create unique index if not exists ux_recursos_pregunta_enunciado on public.recursos_pregunta (pregunta_id) where es_enunciado and activo;

CREATE OR REPLACE FUNCTION public.validar_recurso_solo_pregunta_inmersiva()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
    v_tipo_pregunta text;
begin
    -- the statement image is allowed in every type; a new one replaces the previous one (archived, never deleted)
    if new.es_enunciado then
        if new.activo then
            perform 1 from public.preguntas where id = new.pregunta_id for update;
            update public.recursos_pregunta set activo = false
             where pregunta_id = new.pregunta_id and es_enunciado and activo and id <> new.id;
        end if;
        return new;
    end if;

    select tipo_pregunta into v_tipo_pregunta
    from public.preguntas
    where id = new.pregunta_id;

    if v_tipo_pregunta <> 'inmersiva' then
        raise exception 'Solo las preguntas inmersivas pueden tener recursos';
    end if;

    return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.validar_recurso_inmersivo()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
    v_tipo text;
BEGIN
    SELECT tipo_pregunta
      INTO v_tipo
    FROM public.preguntas
    WHERE id = NEW.pregunta_id;

    IF v_tipo <> 'inmersiva' AND NOT NEW.es_enunciado THEN
        RAISE EXCEPTION
            'Solo las preguntas inmersivas pueden tener recursos';
    END IF;

    RETURN NEW;
END;
$function$;

create or replace function private.tg_preguntas_bloquear_cambio_tipo()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if exists (select 1 from public.preguntas_examen pe where pe.pregunta_id = new.id) then
    raise exception 'QUESTION_TYPE_LOCKED_BY_EXAMS';
  end if;
  if old.tipo_pregunta is distinct from new.tipo_pregunta
     and old.tipo_pregunta = 'inmersiva'
     and exists (select 1 from public.recursos_pregunta rp where rp.pregunta_id = new.id and not rp.es_enunciado) then
    raise exception 'QUESTION_TYPE_LOCKED_BY_RESOURCES';
  end if;
  return new;
end;
$$;

create or replace function public.admin_update_question(p_pregunta_id uuid, p_cambios jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c jsonb := coalesce(p_cambios, '{}'::jsonb);
  v_actual record;
  v_titulo text;
  v_tipo text;
  v_fuente text;
  v_dificultad text;
  v_activa boolean;
  v_razonamiento text;   -- null = no tocar
begin
  -- Revisión C (Q2-2): dos comprobaciones separadas; jsonb_object_keys sobre un array lanza 22023
  -- y PostgreSQL no garantiza el cortocircuito de un OR.
  if jsonb_typeof(v_c) <> 'object' then
    raise exception 'QUESTION_PATCH_INVALID';
  end if;
  if exists (select 1 from jsonb_object_keys(v_c) as k(clave)
              where k.clave not in ('titulo', 'tipo_pregunta', 'fuente_texto', 'dificultad', 'activa', 'opciones', 'razonamiento')) then
    raise exception 'QUESTION_PATCH_INVALID';
  end if;

  -- Cerrojo de la pregunta primero (orden pregunta -> examen, igual que M1, M3 y M4).
  select p.titulo, p.tipo_pregunta, p.fuente_texto, p.dificultad, p.activa
    into v_actual
    from public.preguntas p
   where p.id = p_pregunta_id
     for no key update;
  if not found then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  v_titulo := v_actual.titulo;
  if v_c ? 'titulo' then
    if jsonb_typeof(v_c -> 'titulo') is distinct from 'string' or btrim(v_c ->> 'titulo') = '' then
      raise exception 'QUESTION_STATEMENT_REQUIRED';
    end if;
    v_titulo := btrim(v_c ->> 'titulo');
  end if;

  v_tipo := v_actual.tipo_pregunta;
  if v_c ? 'tipo_pregunta' then
    v_tipo := private.normalizar_tipo_pregunta(v_c ->> 'tipo_pregunta');
  end if;

  v_fuente := v_actual.fuente_texto;
  if v_c ? 'fuente_texto' then
    if jsonb_typeof(v_c -> 'fuente_texto') not in ('string', 'null') then
      raise exception 'QUESTION_PATCH_INVALID';
    end if;
    v_fuente := nullif(btrim(v_c ->> 'fuente_texto'), '');
  end if;

  v_dificultad := v_actual.dificultad;
  if v_c ? 'dificultad' then
    if jsonb_typeof(v_c -> 'dificultad') not in ('string', 'null') then
      raise exception 'QUESTION_PATCH_INVALID';
    end if;
    v_dificultad := private.normalizar_dificultad_pregunta(v_c ->> 'dificultad');
  end if;

  v_activa := v_actual.activa;
  if v_c ? 'activa' then
    if jsonb_typeof(v_c -> 'activa') is distinct from 'boolean' then
      raise exception 'QUESTION_PATCH_INVALID';
    end if;
    v_activa := (v_c ->> 'activa')::boolean;
  end if;

  if v_c ? 'razonamiento' then
    if jsonb_typeof(v_c -> 'razonamiento') not in ('string', 'null') then
      raise exception 'QUESTION_PATCH_INVALID';
    end if;
    v_razonamiento := coalesce(v_c ->> 'razonamiento', '');
  end if;

  if v_c ? 'opciones' then
    perform 1 from private.validar_opciones_pregunta(v_c -> 'opciones');   -- JSON null o forma mala: QUESTION_OPTIONS_INVALID
  end if;

  -- D-13 / C-06: las mismas guardas y códigos que M3, bajo el cerrojo de la pregunta (M4 vincula con FOR SHARE sobre ella).
  if v_tipo is distinct from v_actual.tipo_pregunta then
    if exists (select 1 from public.preguntas_examen pe where pe.pregunta_id = p_pregunta_id) then
      raise exception 'QUESTION_TYPE_LOCKED_BY_EXAMS';
    end if;
    if v_actual.tipo_pregunta = 'inmersiva'
       and exists (select 1 from public.recursos_pregunta rp where rp.pregunta_id = p_pregunta_id and not rp.es_enunciado) then
      raise exception 'QUESTION_TYPE_LOCKED_BY_RESOURCES';
    end if;
  end if;

  update public.preguntas p
     set titulo = v_titulo,
         tipo_pregunta = v_tipo,
         fuente_texto = v_fuente,
         dificultad = v_dificultad,
         activa = v_activa
   where p.id = p_pregunta_id
     and (p.titulo, p.tipo_pregunta, p.fuente_texto, p.dificultad, p.activa)
         is distinct from (v_titulo, v_tipo, v_fuente, v_dificultad, v_activa);

  if v_c ? 'opciones' then
    perform private.aplicar_opciones_pregunta(p_pregunta_id, v_c -> 'opciones', v_razonamiento);
  elsif v_c ? 'razonamiento' then
    update public.soluciones_pregunta s
       set razonamiento = v_razonamiento
     where s.pregunta_id = p_pregunta_id
       and s.razonamiento is distinct from v_razonamiento;
    if not found and not exists (select 1 from public.soluciones_pregunta s where s.pregunta_id = p_pregunta_id) then
      raise exception 'QUESTION_SOLUTION_MISSING';
    end if;
  end if;
end;
$$;
-- same grants as today, stated here so that a database rebuilt from scratch never exposes it to clients
revoke all on function public.admin_update_question(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.admin_update_question(uuid, jsonb) to service_role;

create or replace function private.app_revision_pregunta_contenido(p_pregunta_id uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'v', 1,
    'codigo', p.codigo_pregunta,
    'tipo', p.tipo_pregunta,
    'titulo', p.titulo,
    'opciones', coalesce((
      select jsonb_agg(jsonb_build_object('id', o.id, 'letra', o.letra, 'texto', o.texto_opcion, 'posicion', o.posicion)
                       order by o.posicion, o.id)
      from public.opciones_pregunta o where o.pregunta_id = p.id), '[]'::jsonb),
    -- V1 media only (imagen, audio, video), active, stored in Storage. The object path is internal: Ktor never
    -- serialises it; it signs it on demand for the owner of an attempt bound to this revision.
    'recursos', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'tipo', r.tipo_recurso, 'titulo', r.titulo, 'posicion', r.posicion,
               'bucket', r.bucket_storage, 'ruta', r.ruta_storage,
               'mime', r.metadatos -> 'mime', 'bytes', r.metadatos -> 'bytes',
               'durationMs', r.metadatos -> 'durationMs', 'envelope', r.metadatos -> 'envelope')
             -- only the statement image carries these keys: the revision of every other question stays identical
             || case when r.es_enunciado then jsonb_build_object('enunciado', true, 'alt', r.descripcion) else '{}'::jsonb end
             order by r.posicion, r.id)
      from public.recursos_pregunta r
      where r.pregunta_id = p.id and r.activo and r.tipo_recurso in ('imagen', 'audio', 'video')
        and r.ruta_storage is not null), '[]'::jsonb),
    'etiquetas', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre) order by ep.creado_en, ep.etiqueta_id)
      from public.etiquetas_pregunta ep join public.etiquetas e on e.id = ep.etiqueta_id
      where ep.pregunta_id = p.id), '[]'::jsonb))
  from public.preguntas p
  where p.id = p_pregunta_id
$$;

commit;

-- =====================================================================
--  HORAS EXTRA · Base de datos para Supabase  (versión 3.0)
--
--  Sirve tanto para instalar desde cero como para ACTUALIZAR una
--  instalación anterior: no borra ningún dato.
--
--  Dónde:  Supabase → SQL Editor → New query → pega TODO → Run
--
--  Instalación nueva:
--    1) crea la cuenta de administración en Authentication → Users
--    2) cambia aquí el valor marcado con  ◀◀
--  Actualización: puedes dejar el valor ◀◀ como está.
--
--  Versión 3.0: cada persona entra con su CLAVE PERSONAL y solo ve sus
--  propios datos (más medias del equipo, sin nombres). La clave del
--  equipo desaparece: al ejecutar este archivo deja de funcionar.
--
--  Todo se ejecuta como una sola transacción: si algo falla, no cambia nada.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;


-- ---------------------------------------------------------------------
-- 1. Cuenta de administración
--    El rol se guarda en app_metadata, que el propio usuario NO puede
--    modificar. Las reglas de acceso lo leen del token de sesión.
-- ---------------------------------------------------------------------
do $$
declare
  v_correo text := lower(trim('admin@ejemplo.com'));             -- ◀◀ 1. correo del administrador
begin
  update auth.users
     set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb) || '{"rol":"admin"}'::jsonb
   where email = v_correo;
  if not found then
    if exists (select 1 from auth.users where raw_app_meta_data ->> 'rol' = 'admin') then
      raise notice 'Se mantiene la cuenta de administración que ya existía.';
    else
      raise exception 'No hay ninguna cuenta con el correo %. Créala primero en Authentication → Users y escríbelo en la línea marcada con ◀◀ 1.', v_correo;
    end if;
  end if;
end $$;


-- ---------------------------------------------------------------------
-- 2. Tablas
-- ---------------------------------------------------------------------
create table if not exists public.enfermeros (
  id        bigint generated always as identity primary key,
  nombre    text not null check (char_length(btrim(nombre)) between 1 and 80),
  activo    boolean not null default true,          -- false = archivado (oculto, conserva sus horas)
  creado_en timestamptz not null default now()
);

create table if not exists public.registros (
  id           bigint generated always as identity primary key,
  enfermero_id bigint not null references public.enfermeros(id) on delete cascade,
  fecha        date not null,
  horas        numeric(6,2) not null check (horas > 0 and horas <= 999),
  nota         text check (nota is null or char_length(nota) <= 200),
  creado_en    timestamptz not null default now()
);
-- Tipo de turno: M mañana (7 h), T tarde (7 h), N noche (10 h), H (14 h).
-- Vacío si se apuntó otra cantidad de horas, o en registros de versiones anteriores
-- (en esos se deduce de las horas: 10 h = noche, 14 h = H).
alter table public.registros add column if not exists turno text;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'registros_turno_check') then
    alter table public.registros add constraint registros_turno_check check (turno is null or turno in ('M', 'T', 'N', 'H'));
  end if;
end $$;
create index if not exists registros_enfermero_fecha on public.registros (enfermero_id, fecha);
create index if not exists registros_fecha           on public.registros (fecha);

-- Objetivo de horas de cada periodo. El periodo va del 1 de febrero al 31 de enero
-- y se identifica por el año en que empieza (2026 = 1 feb 2026 → 31 ene 2027).
-- Un periodo sin fila propia hereda el objetivo del anterior.
create table if not exists public.topes (
  anio  int primary key check (anio between 2000 and 2100),
  horas numeric(6,2) not null check (horas > 0 and horas <= 2000)
);

-- Claves personales: una por persona. Las genera la base de datos al azar (12 signos,
-- unos 60 bits) y solo se guarda su huella SHA-256: ni la administración puede volver a verlas.
create table if not exists public.claves_personales (
  enfermero_id bigint primary key references public.enfermeros(id) on delete cascade,
  clave_hash   text not null unique,
  creada_en    timestamptz not null default now()
);

-- Festivos de A Coruña (nacionales + Galicia + locales). La app los carga sola
-- para cada año nuevo y la administración puede añadir o quitar días.
create table if not exists public.festivos (
  fecha  date primary key,
  nombre text not null check (char_length(btrim(nombre)) between 1 and 80)
);

-- Qué años de calendario ya están cargados y si alguien los ha revisado
-- contra el calendario oficial (los que la app calcula sola salen sin revisar).
create table if not exists public.festivos_anios (
  anio     int primary key check (anio between 2000 and 2100),
  revisado boolean not null default false
);


-- ---------------------------------------------------------------------
-- 3. ¿Quién es administrador?  → lo dice el token, no el navegador
-- ---------------------------------------------------------------------
create or replace function public.es_admin()
returns boolean
language sql stable
set search_path = ''
as $$
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'rol') = 'admin', false);
$$;


-- ---------------------------------------------------------------------
-- 4. RLS (Row Level Security, seguridad a nivel de fila)
--    Las tablas solo se pueden tocar directamente con sesión de admin.
--    El resto del equipo NO accede a las tablas: cada persona lee SOLO lo suyo
--    a través de panel_personal(), con su clave personal.
-- ---------------------------------------------------------------------
alter table public.enfermeros     enable row level security;
alter table public.registros      enable row level security;
alter table public.topes          enable row level security;
alter table public.claves_personales enable row level security;   -- sin políticas: nadie entra por la API
alter table public.festivos       enable row level security;
alter table public.festivos_anios enable row level security;

revoke all on public.enfermeros, public.registros, public.topes, public.claves_personales,
              public.festivos, public.festivos_anios from anon;
revoke all on public.claves_personales from authenticated;

-- Permiso de la API sobre las tablas para las sesiones iniciadas. Algunos proyectos de Supabase
-- no lo dan solo al crear tablas; sin él, la administración no podría escribir.
-- Quién puede hacer qué lo siguen decidiendo las políticas RLS de abajo (solo admin).
grant select, insert, update, delete on public.enfermeros, public.registros, public.topes,
                                        public.festivos, public.festivos_anios to authenticated;
grant usage, select on sequence public.enfermeros_id_seq, public.registros_id_seq to authenticated;

do $$
declare t text;
begin
  foreach t in array array['enfermeros', 'registros', 'topes', 'festivos', 'festivos_anios'] loop
    execute format('drop policy if exists "admin gestiona" on public.%I', t);
    execute format('create policy "admin gestiona" on public.%I for all to authenticated
                    using ((select public.es_admin())) with check ((select public.es_admin()))', t);
  end loop;
end $$;


-- ---------------------------------------------------------------------
-- 5. Lectura del panel de un periodo (1 feb de p_anio → 31 ene de p_anio + 1)
--    _panel() arma los datos; no se puede llamar desde fuera.
--    panel_personal() da a cada persona SOLO lo suyo (con su clave personal).
--    panel_admin()  la expone a la sesión de administración (incluye archivados).
-- ---------------------------------------------------------------------
create or replace function public._panel(p_anio int, p_archivados boolean)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  with v as (select make_date(p_anio, 2, 1) as ini, make_date(p_anio + 1, 2, 1) as fin)
  select jsonb_build_object(
    'anio', p_anio,
    'tope', coalesce(
      (select t.horas from public.topes t where t.anio <= p_anio order by t.anio desc limit 1),
      (select t.horas from public.topes t where t.anio >  p_anio order by t.anio asc  limit 1)),
    'enfermeros', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre, 'activo', e.activo)
                       order by e.nombre)
        from public.enfermeros e
       where p_archivados or e.activo), '[]'::jsonb),
    'registros', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'enfermero_id', r.enfermero_id,
                                          'fecha', r.fecha, 'horas', r.horas, 'turno', r.turno, 'nota', r.nota)
                       order by r.fecha, r.id)
        from public.registros r
        join public.enfermeros e on e.id = r.enfermero_id
       where (p_archivados or e.activo)
         and r.fecha >= v.ini and r.fecha < v.fin), '[]'::jsonb),
    'festivos', coalesce((
      select jsonb_agg(jsonb_build_object('fecha', f.fecha, 'nombre', f.nombre) order by f.fecha)
        from public.festivos f
       where f.fecha >= v.ini and f.fecha < v.fin), '[]'::jsonb),
    'calendarios', coalesce((
      select jsonb_agg(jsonb_build_object('anio', c.anio, 'revisado', c.revisado) order by c.anio)
        from public.festivos_anios c
       where c.anio between p_anio - 1 and p_anio + 1), '[]'::jsonb)
  )
  from v;
$$;

-- Huella de una clave personal: sin guiones ni espacios y en mayúsculas, así da igual cómo se escriba.
create or replace function public._hash_clave(p_clave text)
returns text
language sql immutable
set search_path = ''
as $$
  select encode(extensions.digest(upper(regexp_replace(coalesce(p_clave, ''), '[^A-Za-z0-9]', '', 'g')), 'sha256'), 'hex');
$$;

-- Datos de UNA persona: sus horas, sus turnos y los festivos, más medias del equipo SIN nombres.
-- Las medias solo se dan si el equipo tiene al menos 3 personas (con menos, se podrían deducir
-- las horas de otra persona).
create or replace function public._panel_persona(p_anio int, p_id bigint)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  with v as (select make_date(p_anio, 2, 1) as ini, make_date(p_anio + 1, 2, 1) as fin),
  tope as (select coalesce(
      (select t.horas from public.topes t where t.anio <= p_anio order by t.anio desc limit 1),
      (select t.horas from public.topes t where t.anio >  p_anio order by t.anio asc  limit 1)) as horas),
  -- festivo: los de la lista, más el 24 y el 31 de diciembre y el 5 de enero (días de la unidad)
  regs as (
    select r.enfermero_id, r.id, r.fecha, r.horas,
           (f.fecha is not null or to_char(r.fecha, 'MM-DD') in ('12-24', '12-31', '01-05')) as es_fest,
           ((extract(isodow from r.fecha) in (5, 6) and coalesce(r.turno, case when r.horas = 10 then 'N' end) = 'N')
             or (extract(isodow from r.fecha) = 7 and coalesce(r.turno, case when r.horas = 10 then 'N' else 'D' end) <> 'N')) as es_plus
      from public.registros r
      join public.enfermeros e on e.id = r.enfermero_id and e.activo
      left join public.festivos f on f.fecha = r.fecha
      cross join v
     where r.fecha >= v.ini and r.fecha < v.fin),
  por_persona as (
    select e.id,
           coalesce(sum(r.horas), 0)                          as h,
           count(distinct r.fecha) filter (where r.es_fest)   as f,
           count(r.id) filter (where r.es_plus)               as w
      from public.enfermeros e
      left join regs r on r.enfermero_id = e.id
     where e.activo
     group by e.id)
  select jsonb_build_object(
    'anio', p_anio,
    'yo', p_id,
    'tope', (select horas from tope),
    'enfermeros', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre, 'activo', e.activo))
        from public.enfermeros e where e.id = p_id), '[]'::jsonb),
    'registros', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'enfermero_id', r.enfermero_id,
                                          'fecha', r.fecha, 'horas', r.horas, 'turno', r.turno, 'nota', r.nota)
                       order by r.fecha, r.id)
        from public.registros r
       where r.enfermero_id = p_id
         and r.fecha >= v.ini and r.fecha < v.fin), '[]'::jsonb),
    'festivos', coalesce((
      select jsonb_agg(jsonb_build_object('fecha', f.fecha, 'nombre', f.nombre) order by f.fecha)
        from public.festivos f
       where f.fecha >= v.ini and f.fecha < v.fin), '[]'::jsonb),
    'calendarios', coalesce((
      select jsonb_agg(jsonb_build_object('anio', c.anio, 'revisado', c.revisado) order by c.anio)
        from public.festivos_anios c
       where c.anio between p_anio - 1 and p_anio + 1), '[]'::jsonb),
    'equipo', (
      select case when count(*) >= 3 then jsonb_build_object(
               'personas', count(*),
               'media_h',  round(avg(h), 1),
               'media_f',  round(avg(f), 1),
               'media_w',  round(avg(w), 1),
               'llegados', count(*) filter (where h >= coalesce((select horas from tope), 105)))
             end
        from por_persona)
  )
  from v;
$$;

-- Lo que llama la app con la clave personal de cada uno.
create or replace function public.panel_personal(p_clave text, p_anio int)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  select c.enfermero_id into v_id
    from public.claves_personales c
    join public.enfermeros e on e.id = c.enfermero_id and e.activo     -- archivar a alguien anula su clave
   where c.clave_hash = public._hash_clave(p_clave);
  if v_id is null then
    perform pg_sleep(1);                       -- frena los intentos a ciegas
    raise exception 'clave incorrecta' using errcode = '28P01';
  end if;
  if p_anio is null or p_anio not between 2000 and 2099 then
    raise exception 'año fuera de rango' using errcode = '22023';
  end if;
  return public._panel_persona(p_anio, v_id);
end;
$$;

create or replace function public.panel_admin(p_anio int)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  if p_anio is null or p_anio not between 2000 and 2099 then
    raise exception 'año fuera de rango' using errcode = '22023';
  end if;
  -- además: quién tiene ya clave personal (solo la fecha; la clave no se puede volver a ver)
  return public._panel(p_anio, true) || jsonb_build_object('claves', coalesce((
    select jsonb_object_agg(c.enfermero_id::text, c.creada_en) from public.claves_personales c), '{}'::jsonb));
end;
$$;


-- ---------------------------------------------------------------------
-- 6. Claves personales (solo admin)
--    crear_clave_personal() genera una clave nueva al azar, guarda su huella y la
--    devuelve UNA vez para dársela a esa persona. Si ya tenía una, la anterior deja de valer.
-- ---------------------------------------------------------------------
create or replace function public.crear_clave_personal(p_enfermero bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_alfa constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';     -- 32 signos: sin 0/O ni 1/I
  v_azar bytea := extensions.gen_random_bytes(12);
  v_clave text := '';
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  if not exists (select 1 from public.enfermeros e where e.id = p_enfermero and e.activo) then
    raise exception 'esa persona no existe o está archivada' using errcode = '22023';
  end if;
  for i in 0..11 loop
    v_clave := v_clave || substr(v_alfa, get_byte(v_azar, i) % 32 + 1, 1);
  end loop;
  insert into public.claves_personales (enfermero_id, clave_hash)
  values (p_enfermero, public._hash_clave(v_clave))
  on conflict (enfermero_id) do update set clave_hash = excluded.clave_hash, creada_en = now();
  return substr(v_clave, 1, 4) || '-' || substr(v_clave, 5, 4) || '-' || substr(v_clave, 9, 4);
end;
$$;

create or replace function public.quitar_clave_personal(p_enfermero bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  delete from public.claves_personales c where c.enfermero_id = p_enfermero;
end;
$$;

-- La clave del equipo (versiones 1 y 2) se retira: ya no se puede ver la lista completa sin ser administrador.
drop function if exists public.panel_lectura(text, int);
drop function if exists public.cambiar_clave_lectura(text);
drop table if exists public.ajustes;

-- ---------------------------------------------------------------------
-- 6b. Ping: lo usa el aviso automático de GitHub (ping-supabase.yml) para
--     que Supabase no pause el proyecto por falta de actividad.
--     Hace una consulta real a las tablas y solo devuelve la hora:
--     no muestra ningún dato, así que puede llamarlo cualquiera.
-- ---------------------------------------------------------------------
create or replace function public.ping()
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform 1 from public.enfermeros limit 1;
  perform 1 from public.registros  limit 1;
  return now();
end;
$$;


-- ---------------------------------------------------------------------
-- 7. Quién puede llamar a cada función
--    (Supabase concede EXECUTE a anon y authenticated por defecto: se retira aquí)
-- ---------------------------------------------------------------------
revoke execute on function public._panel(int, boolean)          from public, anon, authenticated;
revoke execute on function public._panel_persona(int, bigint)   from public, anon, authenticated;
revoke execute on function public._hash_clave(text)             from public, anon, authenticated;
revoke execute on function public.panel_personal(text, int)     from public;
grant  execute on function public.panel_personal(text, int)     to anon, authenticated;
revoke execute on function public.panel_admin(int)              from public, anon;
grant  execute on function public.panel_admin(int)              to authenticated;
revoke execute on function public.crear_clave_personal(bigint)  from public, anon;
grant  execute on function public.crear_clave_personal(bigint)  to authenticated;
revoke execute on function public.quitar_clave_personal(bigint) from public, anon;
grant  execute on function public.quitar_clave_personal(bigint) to authenticated;
revoke execute on function public.ping()                        from public;
grant  execute on function public.ping()                        to anon, authenticated;


-- ---------------------------------------------------------------------
-- 8. Valores iniciales
-- ---------------------------------------------------------------------

-- Objetivo de 105 h para el periodo en curso.
insert into public.topes (anio, horas)
values ((extract(year from current_date) - case when extract(month from current_date) = 1 then 1 else 0 end)::int, 105)
on conflict (anio) do nothing;

-- La versión 1 ponía 120 h por defecto: se cambian a 105.
update public.topes set horas = 105 where horas = 120;

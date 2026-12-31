-- =====================================================================
--  HORAS EXTRA · Base de datos para Supabase  (versión 4.1)
--
--  Sirve tanto para instalar desde cero como para ACTUALIZAR una
--  instalación anterior: no borra ningún dato.
--
--  Dónde:  Supabase → SQL Editor → New query → pega TODO → Run
--
--  Instalación nueva:
--    1) crea la cuenta de administración en Authentication → Users
--    2) cambia aquí los dos valores marcados con  ◀◀
--  Actualización: puedes dejar los valores ◀◀ como están.
--
--  Versión 4.0: VARIAS UNIDADES en la misma app. Cada persona, cada festivo
--  y cada objetivo pertenece a una unidad, y cada unidad tiene sus propios
--  turnos, periodo y reglas. Hay dos tipos de administración:
--    · general:   ve todas las unidades, las crea y nombra responsables;
--    · de unidad: solo ve y cambia las unidades que se le han dado.
--  Todo lo que ya había pasa a la primera unidad. Las claves personales
--  siguen valiendo. La app anterior sigue funcionando con esa primera
--  unidad mientras no se publique la nueva (salvo cambiar festivos).
--
--  Versión 4.1: seguridad y cuentas.
--    · recuperar la contraseña con un código de un solo uso (apartado 8b);
--    · eliminar del todo una unidad archivada;
--    · solo se nombra responsable a cuentas con el correo confirmado;
--    · medias del equipo a partir de 5 personas (antes 3);
--    · una clave personal equivocada ya no tiene ocupada la base de datos 1 segundo.
--
--  ¿Has olvidado la contraseña de la administración general y no te llega el
--  correo? Ejecuta solo esta línea en el SQL Editor, con tu correo, y usa el
--  código en la app («He olvidado mi contraseña» → «Tengo un código»):
--      select public.codigo_recuperacion('tu-correo@ejemplo.com');
--
--  Todo se ejecuta como una sola transacción: si algo falla, no cambia nada.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;


-- ---------------------------------------------------------------------
-- 1. Cuenta de administración general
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
-- Tipo de turno: el código de uno de los turnos de la unidad (por ejemplo M, T, N o H).
-- Vacío si se apuntó otra cantidad de horas, o en registros de versiones anteriores
-- (en esos se deduce de las horas, si solo hay un turno en la unidad con esas horas).
alter table public.registros add column if not exists turno text;
alter table public.registros drop constraint if exists registros_turno_check;
alter table public.registros add constraint registros_turno_check check (turno is null or turno ~ '^[A-Z0-9]{1,3}$');
create index if not exists registros_enfermero_fecha on public.registros (enfermero_id, fecha);
create index if not exists registros_fecha           on public.registros (fecha);

-- Objetivo de horas de cada periodo. El periodo dura un año, empieza el día 1 del mes que
-- diga la unidad y se identifica por el año en que empieza (2026 = 1 feb 2026 → 31 ene 2027).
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

-- Festivos de cada unidad (nacionales + Galicia + locales). La app los carga sola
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
-- (La unidad a la que pertenece cada fila se añade en el apartado 4.)


-- ---------------------------------------------------------------------
-- 3. Unidades y quién administra cada una
-- ---------------------------------------------------------------------

-- Ajustes con los que nace una unidad:
--   turnos       código, nombre, horas, si es de noche y si está oculto (ya no se usa, pero hay horas apuntadas)
--   inicio_mes   mes en que empieza el periodo (2 = febrero)
--   plus_noche   días en que la noche se cobra más   (1 = lunes … 7 = domingo; la noche cuenta para el día en que empieza)
--   plus_dia     días en que los turnos de día se cobran más
--   especiales   días que en la unidad se cobran como festivo cada año, aunque no lo sean
--   calendario   qué festivos carga la app sola: 'coruna' (Galicia + locales de A Coruña) o 'galicia' (sin locales)
create or replace function public._config_base()
returns jsonb
language sql immutable
set search_path = ''
as $$
  select '{
    "turnos": [
      {"c": "M", "n": "Mañana", "h": 7,  "noche": false, "oculto": false},
      {"c": "T", "n": "Tarde",  "h": 7,  "noche": false, "oculto": false},
      {"c": "N", "n": "Noche",  "h": 10, "noche": true,  "oculto": false},
      {"c": "H", "n": "H",      "h": 14, "noche": false, "oculto": false}
    ],
    "inicio_mes": 2,
    "plus_noche": [5, 6],
    "plus_dia": [7],
    "especiales": [
      {"md": "12-24", "nombre": "Nochebuena"},
      {"md": "12-31", "nombre": "Nochevieja"},
      {"md": "01-05", "nombre": "Víspera de Reyes"}
    ],
    "calendario": "coruna"
  }'::jsonb;
$$;

create table if not exists public.unidades (
  id        bigint generated always as identity primary key,
  nombre    text not null check (char_length(btrim(nombre)) between 1 and 80),
  activa    boolean not null default true,          -- false = archivada (sus claves personales dejan de valer)
  config    jsonb not null default public._config_base(),
  creada_en timestamptz not null default now()
);

-- Responsables de unidad. La administración general no necesita estar aquí.
create table if not exists public.administradores (
  usuario_id uuid   not null references auth.users(id) on delete cascade,
  unidad_id  bigint not null references public.unidades(id) on delete cascade,
  creado_en  timestamptz not null default now(),
  primary key (usuario_id, unidad_id)
);

create index if not exists administradores_unidad on public.administradores (unidad_id);

-- Códigos para poner una contraseña nueva: uno por cuenta, de un solo uso y con caducidad.
-- Igual que las claves personales, solo se guarda su huella.
create table if not exists public.codigos_recuperacion (
  usuario_id  uuid primary key references auth.users(id) on delete cascade,
  codigo_hash text not null unique,
  caduca_en   timestamptz not null
);

-- La primera unidad (solo si no hay ninguna): a ella pasa todo lo que ya existía.
insert into public.unidades (nombre)
select 'Urgencias pediátricas'                                   -- ◀◀ 2. nombre de la primera unidad
 where not exists (select 1 from public.unidades);

-- ¿Es administración general? → lo dice el token, no el navegador
create or replace function public.es_admin()
returns boolean
language sql stable
set search_path = ''
as $$
  select coalesce((auth.jwt() -> 'app_metadata' ->> 'rol') = 'admin', false);
$$;

-- Unidades que puede administrar quien pregunta. Se mira en la tabla cada vez,
-- así que quitar a alguien de una unidad tiene efecto al momento.
create or replace function public.mis_unidades()
returns setof bigint
language sql stable
security definer
set search_path = ''
as $$
  select u.id
    from public.unidades u
   where public.es_admin()
      or (u.activa and exists (select 1 from public.administradores a
                                where a.unidad_id = u.id and a.usuario_id = auth.uid()));
$$;

-- Unidad que se usa si la app no dice cuál: la primera de las que administra.
create or replace function public._unidad_defecto()
returns bigint
language sql stable
security definer
set search_path = ''
as $$
  select u.id from public.unidades u
   where u.id in (select public.mis_unidades())
   order by u.activa desc, u.id limit 1;
$$;


-- ---------------------------------------------------------------------
-- 4. Cada fila, en su unidad
--    Las horas (registros) no lo necesitan: van con la persona.
-- ---------------------------------------------------------------------
do $$
declare
  t text;
  v_primera bigint := (select min(id) from public.unidades);
begin
  foreach t in array array['enfermeros', 'topes', 'festivos', 'festivos_anios'] loop
    execute format('alter table public.%I add column if not exists unidad_id bigint references public.unidades(id)', t);
    execute format('update public.%I set unidad_id = $1 where unidad_id is null', t) using v_primera;
    execute format('alter table public.%I alter column unidad_id set not null, alter column unidad_id set default public._unidad_defecto()', t);
  end loop;
  -- El objetivo y los festivos eran únicos por año o por día; ahora lo son dentro de cada unidad.
  for t in select x.tabla from (values ('topes'), ('festivos'), ('festivos_anios')) x(tabla)
            where not exists (select 1 from pg_constraint k
                                join pg_attribute a on a.attrelid = k.conrelid and a.attnum = any(k.conkey)
                               where k.conrelid = format('public.%I', x.tabla)::regclass and k.contype = 'p' and a.attname = 'unidad_id') loop
    execute format('alter table public.%I drop constraint %I, add constraint %I primary key (unidad_id, %I)',
                   t, t || '_pkey', t || '_pkey', case t when 'festivos' then 'fecha' else 'anio' end);
  end loop;
end $$;
create index if not exists enfermeros_unidad on public.enfermeros (unidad_id);


-- ---------------------------------------------------------------------
-- 5. RLS (Row Level Security, seguridad a nivel de fila)
--    Las tablas solo se pueden tocar directamente con sesión de administración,
--    y cada responsable solo alcanza las filas de sus unidades.
--    El resto del equipo NO accede a las tablas: cada persona lee SOLO lo suyo
--    a través de panel_personal(), con su clave personal.
-- ---------------------------------------------------------------------
alter table public.enfermeros        enable row level security;
alter table public.registros         enable row level security;
alter table public.topes             enable row level security;
alter table public.festivos          enable row level security;
alter table public.festivos_anios    enable row level security;
alter table public.claves_personales enable row level security;   -- estas cuatro, sin políticas:
alter table public.unidades          enable row level security;   -- nadie entra por la API,
alter table public.administradores   enable row level security;   -- solo a través de las funciones
alter table public.codigos_recuperacion enable row level security;

revoke all on public.enfermeros, public.registros, public.topes, public.claves_personales,
              public.festivos, public.festivos_anios, public.unidades, public.administradores,
              public.codigos_recuperacion from anon;
revoke all on public.claves_personales, public.unidades, public.administradores, public.codigos_recuperacion from authenticated;
-- Supabase da también estos permisos por defecto. La app no los usa y RLS no los limita.
revoke truncate, trigger, references on public.enfermeros, public.registros, public.topes,
                                        public.festivos, public.festivos_anios from authenticated;

-- Permiso de la API sobre las tablas para las sesiones iniciadas. Algunos proyectos de Supabase
-- no lo dan solo al crear tablas; sin él, la administración no podría escribir.
-- Quién puede hacer qué lo siguen decidiendo las políticas RLS de abajo.
grant select, insert, update, delete on public.enfermeros, public.registros, public.topes,
                                        public.festivos, public.festivos_anios to authenticated;
grant usage, select on sequence public.enfermeros_id_seq, public.registros_id_seq to authenticated;

do $$
declare t text;
begin
  foreach t in array array['enfermeros', 'topes', 'festivos', 'festivos_anios'] loop
    execute format('drop policy if exists "admin gestiona" on public.%I', t);
    execute format('create policy "admin gestiona" on public.%I for all to authenticated
                    using (unidad_id in (select public.mis_unidades()))
                    with check (unidad_id in (select public.mis_unidades()))', t);
  end loop;
end $$;
drop policy if exists "admin gestiona" on public.registros;
create policy "admin gestiona" on public.registros for all to authenticated
  using      (enfermero_id in (select e.id from public.enfermeros e where e.unidad_id in (select public.mis_unidades())))
  with check (enfermero_id in (select e.id from public.enfermeros e where e.unidad_id in (select public.mis_unidades())));


-- ---------------------------------------------------------------------
-- 6. Lectura del panel de un periodo
--    El periodo p_anio va del día 1 del mes de inicio de ese año hasta un año después.
--    Si p_anio llega vacío, se usa el periodo en curso.
--    _panel() y _panel_persona() arman los datos; no se pueden llamar desde fuera.
--    panel_personal() da a cada persona SOLO lo suyo (con su clave personal).
--    panel_admin()  da una unidad a quien la administra (incluye archivados).
-- ---------------------------------------------------------------------
drop function if exists public.panel_admin(int);
drop function if exists public._panel(int, boolean);

-- Ajustes de una unidad; si a una le falta alguno, vale el de partida.
create or replace function public._config(p_unidad bigint)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  select public._config_base() || u.config from public.unidades u where u.id = p_unidad;
$$;

create or replace function public._inicio(p_unidad bigint, p_anio int)
returns date
language sql stable
security definer
set search_path = ''
as $$
  select make_date(p_anio, (public._config(p_unidad) ->> 'inicio_mes')::int, 1);
$$;

-- Comprueba el periodo pedido, o devuelve el que está en curso (con la hora de España).
create or replace function public._periodo(p_unidad bigint, p_anio int)
returns int
language plpgsql stable
security definer
set search_path = ''
as $$
declare
  v_hoy date := (now() at time zone 'Europe/Madrid')::date;
  v_anio int := extract(year from v_hoy);
begin
  if p_anio is null then
    return case when v_hoy >= public._inicio(p_unidad, v_anio) then v_anio else v_anio - 1 end;
  end if;
  if p_anio not between 2000 and 2099 then
    raise exception 'año fuera de rango' using errcode = '22023';
  end if;
  return p_anio;
end;
$$;

create or replace function public._tope(p_unidad bigint, p_anio int)
returns numeric
language sql stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select t.horas from public.topes t where t.unidad_id = p_unidad and t.anio <= p_anio order by t.anio desc limit 1),
    (select t.horas from public.topes t where t.unidad_id = p_unidad and t.anio >  p_anio order by t.anio asc  limit 1));
$$;

-- Lo que es igual para la administración y para cada persona: la unidad, el objetivo y los festivos.
create or replace function public._panel_comun(p_unidad bigint, p_anio int)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'anio', p_anio,
    'unidad', (select jsonb_build_object('id', u.id, 'nombre', u.nombre, 'activa', u.activa, 'config', public._config(u.id))
                 from public.unidades u where u.id = p_unidad),
    'tope', public._tope(p_unidad, p_anio),
    'festivos', coalesce((
      select jsonb_agg(jsonb_build_object('fecha', f.fecha, 'nombre', f.nombre) order by f.fecha)
        from public.festivos f
       where f.unidad_id = p_unidad
         and f.fecha >= public._inicio(p_unidad, p_anio) and f.fecha < public._inicio(p_unidad, p_anio + 1)), '[]'::jsonb),
    'calendarios', coalesce((
      select jsonb_agg(jsonb_build_object('anio', c.anio, 'revisado', c.revisado) order by c.anio)
        from public.festivos_anios c
       where c.unidad_id = p_unidad and c.anio between p_anio - 1 and p_anio + 1), '[]'::jsonb));
$$;

create or replace function public._panel(p_unidad bigint, p_anio int)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  select public._panel_comun(p_unidad, p_anio) || jsonb_build_object(
    'enfermeros', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id, 'nombre', e.nombre, 'activo', e.activo)
                       order by e.nombre)
        from public.enfermeros e
       where e.unidad_id = p_unidad), '[]'::jsonb),
    'registros', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'enfermero_id', r.enfermero_id,
                                          'fecha', r.fecha, 'horas', r.horas, 'turno', r.turno, 'nota', r.nota)
                       order by r.fecha, r.id)
        from public.registros r
        join public.enfermeros e on e.id = r.enfermero_id
       where e.unidad_id = p_unidad
         and r.fecha >= public._inicio(p_unidad, p_anio) and r.fecha < public._inicio(p_unidad, p_anio + 1)), '[]'::jsonb),
    -- quién tiene ya clave personal (solo la fecha; la clave no se puede volver a ver)
    'claves', coalesce((
      select jsonb_object_agg(c.enfermero_id::text, c.creada_en)
        from public.claves_personales c
        join public.enfermeros e on e.id = c.enfermero_id
       where e.unidad_id = p_unidad), '{}'::jsonb));
$$;

-- Huella de una clave personal: sin guiones ni espacios y en mayúsculas, así da igual cómo se escriba.
create or replace function public._hash_clave(p_clave text)
returns text
language sql immutable
set search_path = ''
as $$
  select encode(extensions.digest(upper(regexp_replace(coalesce(p_clave, ''), '[^A-Za-z0-9]', '', 'g')), 'sha256'), 'hex');
$$;

-- Datos de UNA persona: sus horas, sus turnos y los festivos, más medias de SU unidad SIN nombres.
-- Las medias solo se dan si la unidad tiene al menos 5 personas (con menos, se podrían deducir
-- las horas de otra persona).
create or replace function public._panel_persona(p_anio int, p_id bigint)
returns jsonb
language sql stable
security definer
set search_path = ''
as $$
  with v as (
    select e.unidad_id as u, public._config(e.unidad_id) as cfg,
           public._inicio(e.unidad_id, p_anio) as ini, public._inicio(e.unidad_id, p_anio + 1) as fin
      from public.enfermeros e where e.id = p_id),
  turnos as (
    select t ->> 'c' as c, (t ->> 'h')::numeric as h, coalesce((t ->> 'noche')::boolean, false) as noche
      from v, jsonb_array_elements(v.cfg -> 'turnos') t),
  -- turno que se deduce de las horas: solo si hay un único turno con esas horas
  deducido as (select h, bool_and(noche) as noche from turnos group by h having count(*) = 1),
  regs as (
    select r.enfermero_id, r.id, r.fecha, r.horas,
           (f.fecha is not null
             or exists (select 1 from jsonb_array_elements(v.cfg -> 'especiales') x where x ->> 'md' = to_char(r.fecha, 'MM-DD'))) as es_fest,
           (case when coalesce(case when r.turno is null then d.noche else t.noche end, false)
                 then v.cfg -> 'plus_noche' else v.cfg -> 'plus_dia' end)
             @> to_jsonb(extract(isodow from r.fecha)::int) as es_plus
      from v
      join public.enfermeros e on e.unidad_id = v.u and e.activo
      join public.registros r on r.enfermero_id = e.id and r.fecha >= v.ini and r.fecha < v.fin
      left join public.festivos f on f.unidad_id = v.u and f.fecha = r.fecha
      left join turnos t on t.c = r.turno
      left join deducido d on d.h = r.horas),
  por_persona as (
    select e.id,
           coalesce(sum(r.horas), 0)                          as h,
           count(distinct r.fecha) filter (where r.es_fest)   as f,
           count(r.id) filter (where r.es_plus)               as w
      from v
      join public.enfermeros e on e.unidad_id = v.u and e.activo
      left join regs r on r.enfermero_id = e.id
     group by e.id)
  select public._panel_comun(v.u, p_anio) || jsonb_build_object(
    'yo', p_id,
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
    'equipo', (
      select case when count(*) >= 5 then jsonb_build_object(
               'personas', count(*),
               'media_h',  round(avg(h), 1),
               'media_f',  round(avg(f), 1),
               'media_w',  round(avg(w), 1),
               'llegados', count(*) filter (where h >= coalesce(public._tope(v.u, p_anio), 105)))
             end
        from por_persona)
  )
  from v;
$$;

-- Lo que llama la app con la clave personal de cada uno. La clave ya dice de qué unidad es.
create or replace function public.panel_personal(p_clave text, p_anio int default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
  v_unidad bigint;
begin
  select e.id, e.unidad_id into v_id, v_unidad
    from public.claves_personales c
    join public.enfermeros e on e.id = c.enfermero_id and e.activo     -- archivar a alguien anula su clave
    join public.unidades u on u.id = e.unidad_id and u.activa          -- y archivar la unidad, las de todos
   where c.clave_hash = public._hash_clave(p_clave);
  if v_id is null then
    -- Sin espera: con 60 bits al azar no se puede acertar probando, y una espera aquí dejaría
    -- que cualquiera ocupase todas las conexiones a base de mandar claves falsas.
    raise exception 'clave incorrecta' using errcode = '28P01';
  end if;
  return public._panel_persona(public._periodo(v_unidad, p_anio), v_id);
end;
$$;

-- Lo que llama la app con sesión de administración. Sin p_unidad, la primera que administra.
create or replace function public.panel_admin(p_anio int default null, p_unidad bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_unidad bigint := coalesce(p_unidad, public._unidad_defecto());
  v_general boolean := public.es_admin();
begin
  if v_unidad is null or v_unidad not in (select public.mis_unidades()) then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  return public._panel(v_unidad, public._periodo(v_unidad, p_anio)) || jsonb_build_object(
    'general', v_general,
    'unidades', (
      select jsonb_agg(jsonb_build_object('id', u.id, 'nombre', u.nombre, 'activa', u.activa)
               || case when v_general then jsonb_build_object(
                    'personas', (select count(*) from public.enfermeros e where e.unidad_id = u.id and e.activo),
                    'admins', coalesce((select jsonb_agg(jsonb_build_object('id', a.usuario_id, 'correo', s.email) order by s.email)
                                          from public.administradores a join auth.users s on s.id = a.usuario_id
                                         where a.unidad_id = u.id), '[]'::jsonb)) else '{}'::jsonb end
               order by u.activa desc, u.nombre)
        from public.unidades u where u.id in (select public.mis_unidades())));
end;
$$;


-- ---------------------------------------------------------------------
-- 7. Claves personales (solo quien administra la unidad de esa persona)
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
  if not exists (select 1 from public.enfermeros e
                  where e.id = p_enfermero and e.unidad_id in (select public.mis_unidades())) then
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
  if not exists (select 1 from public.enfermeros e
                  where e.id = p_enfermero and e.unidad_id in (select public.mis_unidades())) then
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
-- 7b. Ping: lo usa el aviso automático de GitHub (ping-supabase.yml) para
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
-- 8. Gestión de unidades
-- ---------------------------------------------------------------------

-- Revisa los ajustes de una unidad y los devuelve limpios (solo los campos conocidos).
create or replace function public._config_valida(p_config jsonb, p_unidad bigint default null)
returns jsonb
language plpgsql stable
security definer
set search_path = ''
as $$
declare
  v jsonb := public._config_base() || coalesce(p_config, '{}'::jsonb);
  t jsonb;
  v_turnos jsonb := '[]'::jsonb;
  v_esp jsonb := '[]'::jsonb;
  v_falta text;
begin
  if jsonb_typeof(v -> 'turnos') <> 'array' or jsonb_array_length(v -> 'turnos') not between 1 and 12 then
    raise exception 'La unidad necesita entre 1 y 12 turnos.' using errcode = '22023';
  end if;
  for t in select * from jsonb_array_elements(v -> 'turnos') loop
    if coalesce(t ->> 'c', '') !~ '^[A-Z0-9]{1,3}$' then
      raise exception 'La abreviatura de un turno son de 1 a 3 letras o números.' using errcode = '22023';
    end if;
    if char_length(btrim(coalesce(t ->> 'n', ''))) not between 1 and 30 then
      raise exception 'Cada turno necesita un nombre de hasta 30 letras.' using errcode = '22023';
    end if;
    if coalesce(jsonb_typeof(t -> 'h'), '') <> 'number' or (t ->> 'h')::numeric <= 0 or (t ->> 'h')::numeric > 24 then
      raise exception 'Las horas de un turno van de más de 0 a 24.' using errcode = '22023';
    end if;
    v_turnos := v_turnos || jsonb_build_array(jsonb_build_object('c', t ->> 'c', 'n', btrim(t ->> 'n'), 'h', round((t ->> 'h')::numeric, 2),
      'noche', coalesce((t ->> 'noche')::boolean, false), 'oculto', coalesce((t ->> 'oculto')::boolean, false)));
  end loop;
  if (select count(*) <> count(distinct x ->> 'c') from jsonb_array_elements(v_turnos) x) then
    raise exception 'Hay dos turnos con la misma abreviatura.' using errcode = '22023';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_turnos) x where not (x ->> 'oculto')::boolean) then
    raise exception 'Tiene que quedar al menos un turno.' using errcode = '22023';
  end if;
  -- un turno con horas apuntadas no puede desaparecer: se perdería si era de noche o de día
  select r.turno into v_falta
    from public.registros r join public.enfermeros e on e.id = r.enfermero_id
   where e.unidad_id = p_unidad and r.turno is not null
     and not exists (select 1 from jsonb_array_elements(v_turnos) x where x ->> 'c' = r.turno) limit 1;
  if v_falta is not null then
    raise exception 'El turno % tiene horas apuntadas: se puede ocultar, pero no quitar.', v_falta using errcode = '22023';
  end if;
  if coalesce(v ->> 'inicio_mes', '') !~ '^([1-9]|1[0-2])$' then
    raise exception 'El mes de inicio no es válido.' using errcode = '22023';
  end if;
  if jsonb_typeof(v -> 'plus_noche') <> 'array' or jsonb_typeof(v -> 'plus_dia') <> 'array'
     or exists (select 1 from jsonb_array_elements_text((v -> 'plus_noche') || (v -> 'plus_dia')) d where d !~ '^[1-7]$') then
    raise exception 'Los días que se cobran más no son válidos.' using errcode = '22023';
  end if;
  if jsonb_typeof(v -> 'especiales') <> 'array' or jsonb_array_length(v -> 'especiales') > 40 then
    raise exception 'La lista de días de la unidad no es válida.' using errcode = '22023';
  end if;
  for t in select * from jsonb_array_elements(v -> 'especiales') loop
    if coalesce(t ->> 'md', '') !~ '^(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$' or t ->> 'md' in ('02-30', '02-31', '04-31', '06-31', '09-31', '11-31')
       or char_length(btrim(coalesce(t ->> 'nombre', ''))) not between 1 and 80 then
      raise exception 'Un día de la unidad no es válido.' using errcode = '22023';
    end if;
    v_esp := v_esp || jsonb_build_array(jsonb_build_object('md', t ->> 'md', 'nombre', btrim(t ->> 'nombre')));
  end loop;
  if coalesce(v ->> 'calendario', '') not in ('coruna', 'galicia') then
    raise exception 'El calendario de festivos no es válido.' using errcode = '22023';
  end if;
  return jsonb_build_object('turnos', v_turnos, 'inicio_mes', (v ->> 'inicio_mes')::int,
    'plus_noche', v -> 'plus_noche', 'plus_dia', v -> 'plus_dia', 'especiales', v_esp, 'calendario', v ->> 'calendario');
end;
$$;

-- Unidad nueva (solo administración general). Si se copia de otra, lleva sus ajustes,
-- sus festivos y su objetivo de horas, pero ninguna persona ni ninguna hora.
create or replace function public.crear_unidad(p_nombre text, p_copiar_de bigint default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  if exists (select 1 from public.unidades u where lower(btrim(u.nombre)) = lower(btrim(p_nombre))) then
    raise exception 'Ya hay una unidad con ese nombre.' using errcode = '22023';
  end if;
  if p_copiar_de is not null and not exists (select 1 from public.unidades u where u.id = p_copiar_de) then
    raise exception 'La unidad que quieres copiar no existe.' using errcode = '22023';
  end if;
  insert into public.unidades (nombre, config)
  values (btrim(p_nombre), coalesce(public._config(p_copiar_de), public._config_base()))
  returning id into v_id;
  insert into public.topes (unidad_id, anio, horas)
  values (v_id, public._periodo(v_id, null), coalesce(public._tope(p_copiar_de, public._periodo(v_id, null)), 105));
  insert into public.festivos (unidad_id, fecha, nombre)
  select v_id, f.fecha, f.nombre from public.festivos f where f.unidad_id = p_copiar_de;
  insert into public.festivos_anios (unidad_id, anio, revisado)
  select v_id, c.anio, c.revisado from public.festivos_anios c where c.unidad_id = p_copiar_de;
  return v_id;
end;
$$;

-- Nombre y ajustes de una unidad (administración general o responsable de esa unidad).
create or replace function public.guardar_unidad(p_unidad bigint, p_nombre text, p_config jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_unidad is null or p_unidad not in (select public.mis_unidades()) then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  if exists (select 1 from public.unidades u where u.id <> p_unidad and lower(btrim(u.nombre)) = lower(btrim(p_nombre))) then
    raise exception 'Ya hay una unidad con ese nombre.' using errcode = '22023';
  end if;
  update public.unidades u set nombre = btrim(p_nombre), config = public._config_valida(p_config, p_unidad) where u.id = p_unidad;
end;
$$;

-- Archivar o recuperar una unidad (solo administración general). No borra nada.
create or replace function public.activar_unidad(p_unidad bigint, p_activa boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  if not p_activa and not exists (select 1 from public.unidades u where u.activa and u.id <> p_unidad) then
    raise exception 'Es la única unidad activa: no se puede archivar.' using errcode = '22023';
  end if;
  update public.unidades u set activa = p_activa where u.id = p_unidad;
end;
$$;

-- Eliminar una unidad con todo lo suyo (solo administración general). No se puede deshacer:
-- por eso tiene que estar archivada antes y hay que repetir su nombre.
create or replace function public.eliminar_unidad(p_unidad bigint, p_nombre text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.unidades;
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  select * into v from public.unidades u where u.id = p_unidad for update;
  if v.id is null then
    raise exception 'Esa unidad ya no existe.' using errcode = '22023';
  end if;
  if v.activa then
    raise exception 'Archiva la unidad antes de eliminarla.' using errcode = '22023';
  end if;
  if lower(btrim(coalesce(p_nombre, ''))) <> lower(btrim(v.nombre)) then
    raise exception 'El nombre no coincide: no se ha borrado nada.' using errcode = '22023';
  end if;
  delete from public.enfermeros     e where e.unidad_id = p_unidad;     -- y con ellos, sus horas y sus claves
  delete from public.topes          t where t.unidad_id = p_unidad;
  delete from public.festivos       f where f.unidad_id = p_unidad;
  delete from public.festivos_anios c where c.unidad_id = p_unidad;
  delete from public.unidades       u where u.id = p_unidad;            -- y con ella, sus responsables (no sus cuentas)
end;
$$;

-- Nombrar o quitar responsables (solo administración general). La cuenta tiene que existir ya
-- en Authentication → Users, con el correo confirmado: aquí solo se le da acceso a la unidad.
create or replace function public.dar_responsable(p_unidad bigint, p_correo text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_usuario uuid;
  v_confirmado boolean;
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  select s.id, s.email_confirmed_at is not null into v_usuario, v_confirmado from auth.users s where lower(s.email) = lower(btrim(p_correo)) limit 1;
  if v_usuario is null then
    raise exception 'No hay ninguna cuenta con ese correo. Créala primero en Supabase: Authentication → Users → Add user.' using errcode = '22023';
  end if;
  -- sin confirmar, podría haberla creado otra persona con un correo que no es suyo
  if not v_confirmado then
    raise exception 'Esa cuenta no tiene el correo confirmado. Bórrala en Supabase y créala tú con «Auto Confirm User» marcado.' using errcode = '22023';
  end if;
  insert into public.administradores (usuario_id, unidad_id) values (v_usuario, p_unidad) on conflict do nothing;
end;
$$;

create or replace function public.quitar_responsable(p_unidad bigint, p_usuario uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  delete from public.administradores a where a.unidad_id = p_unidad and a.usuario_id = p_usuario;
end;
$$;


-- ---------------------------------------------------------------------
-- 8b. Recuperar la contraseña sin correo
--     La app puede mandar un enlace por correo, pero el envío gratuito de Supabase solo
--     llega a los miembros del proyecto. Para lo demás están estos códigos:
--       codigo_recuperacion()         a mano, en el SQL Editor (sirve para cualquier cuenta que administre algo);
--       crear_codigo_recuperacion()   desde la app: la administración general, para un responsable;
--       restablecer_clave()           desde la app: canjea el código y pone la contraseña nueva.
-- ---------------------------------------------------------------------
create or replace function public.codigo_recuperacion(p_correo text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_alfa constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';     -- 32 signos: sin 0/O ni 1/I
  v_azar bytea := extensions.gen_random_bytes(16);                -- 16 signos: 80 bits
  v_codigo text := '';
  v_usuario uuid;
begin
  select s.id into v_usuario from auth.users s
   where lower(s.email) = lower(btrim(p_correo))
     and (s.raw_app_meta_data ->> 'rol' = 'admin' or exists (select 1 from public.administradores a where a.usuario_id = s.id))
   limit 1;
  if v_usuario is null then
    raise exception 'Ninguna cuenta con ese correo administra una unidad.' using errcode = '22023';
  end if;
  for i in 0..15 loop
    v_codigo := v_codigo || substr(v_alfa, get_byte(v_azar, i) % 32 + 1, 1);
  end loop;
  insert into public.codigos_recuperacion (usuario_id, codigo_hash, caduca_en)
  values (v_usuario, public._hash_clave(v_codigo), now() + interval '24 hours')
  on conflict (usuario_id) do update set codigo_hash = excluded.codigo_hash, caduca_en = excluded.caduca_en;
  return regexp_replace(v_codigo, '(.{4})(?=.)', '\1-', 'g');
end;
$$;

-- Para un responsable. No vale para otra administración general: así, quien consiga
-- entrar en una de esas cuentas no puede quedarse con las demás.
create or replace function public.crear_codigo_recuperacion(p_usuario uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_correo text;
begin
  if not public.es_admin() then
    raise exception 'solo administración' using errcode = '42501';
  end if;
  select s.email into v_correo from auth.users s
   where s.id = p_usuario
     and coalesce(s.raw_app_meta_data ->> 'rol', '') <> 'admin'
     and exists (select 1 from public.administradores a where a.usuario_id = s.id);
  if v_correo is null then
    raise exception 'Solo se puede crear un código para responsables de una unidad.' using errcode = '22023';
  end if;
  return public.codigo_recuperacion(v_correo);
end;
$$;

-- Canjea un código: pone la contraseña nueva, cierra las sesiones que hubiera abiertas y devuelve el correo.
create or replace function public.restablecer_clave(p_codigo text, p_nueva text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_usuario uuid;
  v_correo text;
begin
  if char_length(coalesce(p_nueva, '')) < 10 or octet_length(p_nueva) > 72 then      -- 72 es el máximo que admite Supabase
    raise exception 'La contraseña necesita entre 10 y 72 caracteres.' using errcode = '22023';
  end if;
  delete from public.codigos_recuperacion c
   where c.codigo_hash = public._hash_clave(p_codigo) and c.caduca_en > now()
  returning c.usuario_id into v_usuario;
  if v_usuario is null then
    raise exception 'El código no es correcto o ya no vale. Pide uno nuevo.' using errcode = '22023';
  end if;
  update auth.users s
     set encrypted_password = extensions.crypt(p_nueva, extensions.gen_salt('bf', 10)), updated_at = now()
   where s.id = v_usuario
  returning s.email into v_correo;
  delete from auth.sessions x where x.user_id = v_usuario;
  return v_correo;
end;
$$;


-- ---------------------------------------------------------------------
-- 9. Quién puede llamar a cada función
--    (Supabase concede EXECUTE a anon y authenticated por defecto: se retira aquí)
-- ---------------------------------------------------------------------
do $$
declare f text;
begin
  -- internas: nadie desde fuera
  foreach f in array array['_config_base()', '_config(bigint)', '_config_valida(jsonb, bigint)', '_inicio(bigint, int)', '_periodo(bigint, int)',
                           '_tope(bigint, int)', '_panel_comun(bigint, int)', '_panel(bigint, int)', '_panel_persona(int, bigint)', '_hash_clave(text)',
                           'codigo_recuperacion(text)'] loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
  end loop;
  -- con sesión iniciada; cada una comprueba por dentro qué puede hacer esa cuenta
  foreach f in array array['es_admin()', 'mis_unidades()', '_unidad_defecto()', 'panel_admin(int, bigint)', 'crear_clave_personal(bigint)', 'quitar_clave_personal(bigint)',
                           'crear_unidad(text, bigint)', 'guardar_unidad(bigint, text, jsonb)', 'activar_unidad(bigint, boolean)', 'eliminar_unidad(bigint, text)',
                           'dar_responsable(bigint, text)', 'quitar_responsable(bigint, uuid)', 'crear_codigo_recuperacion(uuid)'] loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  -- cualquiera
  foreach f in array array['panel_personal(text, int)', 'restablecer_clave(text, text)', 'ping()'] loop
    execute format('revoke execute on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);
  end loop;
end $$;


-- ---------------------------------------------------------------------
-- 10. Valores iniciales
-- ---------------------------------------------------------------------

-- Objetivo de 105 h para las unidades que no tengan ninguno.
insert into public.topes (unidad_id, anio, horas)
select u.id, public._periodo(u.id, null), 105
  from public.unidades u
 where not exists (select 1 from public.topes t where t.unidad_id = u.id);

-- Que la API vea las funciones nuevas sin esperar.
notify pgrst, 'reload schema';

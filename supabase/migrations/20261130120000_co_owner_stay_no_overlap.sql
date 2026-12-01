-- Un departamento, un grupo a la vez.
-- Antes, el copropietario podía registrar un ingreso encima de una reserva de RentaMar (o de
-- otro ingreso suyo) y se superaba la capacidad del departamento. Ahora los dos canales se
-- miran entre sí:
--   1. register_co_owner_stay rechaza si el horario pisa una reserva o un ingreso existente.
--   2. Un trigger sobre booking_holds rechaza la reserva (por cualquier canal: web, afiliado,
--      panel) si pisa un ingreso del copropietario.
--   3. El calendario público muestra ocupadas las noches de los ingresos del copropietario.
--
-- Las reservas guardan días; los ingresos, fecha y hora. Para compararlos, la reserva se pasa
-- a hora con el check-in/check-out de la propiedad, en hora de Bolivia. Rangos semiabiertos:
-- salir a las 12:00 y entrar a las 12:00 no choca.

-- Copia congelada del departamento, como el resto de la fila. Las estadías viejas quedan en
-- null (ninguna cuenta estaba vinculada) y no bloquean nada.
alter table public.co_owner_stays
  add column if not exists property_id uuid references public.properties (id) on delete set null;

update public.co_owner_stays s
set property_id = a.property_id
from public.co_owner_accounts a
where a.id = s.account_id and s.property_id is null and a.property_id is not null;

create index if not exists co_owner_stays_property_id_idx
  on public.co_owner_stays (property_id, check_in_at);

-- ---------- 1. Ingreso del copropietario ----------

create or replace function public.register_co_owner_stay(
  p_full_name text,
  p_document_id text,
  p_phone text,
  p_check_in_at timestamptz,
  p_check_out_at timestamptz,
  p_adults int,
  p_minors int
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_account_id uuid;
  v_username text;
  v_property_name text;
  v_room_count int;
  v_max_guests int;
  v_property_id uuid;
  v_stay_id uuid;
begin
  select a.id, a.username, a.property_name, a.room_count, a.max_guests, a.property_id
    into v_account_id, v_username, v_property_name, v_room_count, v_max_guests, v_property_id
  from public.co_owner_accounts a
  where a.id = auth.uid() and a.is_active;
  if not found then
    raise exception 'CO_OWNER_INACTIVE' using errcode = 'P0001';
  end if;

  -- Sin vínculo no hay contra qué cruzar, y dejarlo pasar es justo el hueco que se cierra acá.
  if v_property_id is null then
    raise exception 'CO_OWNER_NO_PROPERTY' using errcode = 'P0001';
  end if;

  if p_check_out_at is null or p_check_in_at is null or p_check_out_at <= p_check_in_at then
    raise exception 'INVALID_STAY_RANGE' using errcode = 'P0001';
  end if;

  if coalesce(p_adults, 0) < 1 or coalesce(p_minors, 0) < 0 then
    raise exception 'INVALID_GUEST_COUNT' using errcode = 'P0001';
  end if;

  -- p_adults = titular + acompañantes, así que el cupo se mide sobre p_adults - 1.
  if p_adults - 1 > v_max_guests then
    raise exception 'GUEST_LIMIT_EXCEEDED' using errcode = 'P0001';
  end if;

  if length(btrim(coalesce(p_full_name, ''))) = 0
     or length(btrim(coalesce(p_document_id, ''))) = 0
     or length(btrim(coalesce(p_phone, ''))) = 0 then
    raise exception 'MISSING_GUEST_DATA' using errcode = 'P0001';
  end if;

  -- Mismo candado que create_booking_with_hold: dos registros en el mismo segundo no pasan
  -- los dos.
  perform pg_advisory_xact_lock(hashtext(v_property_id::text));

  -- Mismo criterio de "ocupado" que el calendario público (get_property_availability).
  if exists (
    select 1
    from public.booking_holds h
    join public.properties p on p.id = h.property_id
    where h.property_id = v_property_id
      and (h.status = 'converted' or (h.status = 'active' and h.expires_at > now()))
      and tstzrange(
            (lower(h.stay_range) + p.check_in_time) at time zone 'America/La_Paz',
            (upper(h.stay_range) + p.check_out_time) at time zone 'America/La_Paz',
            '[)'
          ) && tstzrange(p_check_in_at, p_check_out_at, '[)')
  ) or exists (
    select 1
    from public.co_owner_stays s
    where s.property_id = v_property_id
      and tstzrange(s.check_in_at, s.check_out_at, '[)')
          && tstzrange(p_check_in_at, p_check_out_at, '[)')
  ) then
    raise exception 'STAY_OVERLAP' using errcode = 'P0001';
  end if;

  insert into public.co_owner_stays (
    account_id, username, property_name, room_count, property_id,
    full_name, document_id, phone, check_in_at, check_out_at, adults, minors
  ) values (
    v_account_id, v_username, v_property_name, v_room_count, v_property_id,
    btrim(p_full_name), btrim(p_document_id), btrim(p_phone),
    p_check_in_at, p_check_out_at, p_adults, coalesce(p_minors, 0)
  )
  returning id into v_stay_id;

  return jsonb_build_object('stayId', v_stay_id);
end;
$$;

revoke all on function public.register_co_owner_stay(
  text, text, text, timestamptz, timestamptz, int, int
) from public, anon;
grant execute on function public.register_co_owner_stay(
  text, text, text, timestamptz, timestamptz, int, int
) to authenticated, service_role;

-- ---------- 2. Reservas de RentaMar ----------
-- Todas las vías de reserva (web, afiliado, panel, cambio de fechas) pasan por booking_holds,
-- así que un solo trigger cubre las trece funciones que la tocan.

create or replace function public.tg_assert_hold_not_co_owner_stay()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.status not in ('active', 'converted') then
    return new;
  end if;

  -- Pasar de active a converted al confirmar el pago, sin mover fechas, no es una ocupación
  -- nueva: ya se revisó cuando se creó.
  if tg_op = 'UPDATE'
     and old.status in ('active', 'converted')
     and old.property_id = new.property_id
     and old.stay_range = new.stay_range then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtext(new.property_id::text));

  if exists (
    select 1
    from public.co_owner_stays s
    join public.properties p on p.id = new.property_id
    where s.property_id = new.property_id
      and tstzrange(s.check_in_at, s.check_out_at, '[)') && tstzrange(
            (lower(new.stay_range) + p.check_in_time) at time zone 'America/La_Paz',
            (upper(new.stay_range) + p.check_out_time) at time zone 'America/La_Paz',
            '[)'
          )
  ) then
    raise exception 'CO_OWNER_STAY_CONFLICT' using errcode = 'P0001';
  end if;

  return new;
end;
$$;

revoke all on function public.tg_assert_hold_not_co_owner_stay() from public, anon, authenticated;

create trigger booking_holds_assert_no_co_owner_stay
  before insert or update of status, stay_range, property_id
  on public.booking_holds
  for each row execute function public.tg_assert_hold_not_co_owner_stay();

-- ---------- 3. Calendario público ----------
-- Las noches del ingreso del copropietario se ven ocupadas. Es aproximado al día; el trigger
-- de arriba es el que decide con la hora exacta.

create or replace function public.get_property_availability(
  p_property_id uuid,
  p_from date,
  p_to date
)
returns table (stay_range daterange)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select h.stay_range
  from public.booking_holds h
  where h.property_id = p_property_id
    and (h.status = 'converted' or (h.status = 'active' and h.expires_at > now()))
    and h.stay_range && daterange(p_from, p_to, '[)')
  union all
  select b.stay_range
  from public.availability_blocks b
  where b.property_id = p_property_id
    and b.status = 'active'
    and b.stay_range && daterange(p_from, p_to, '[)')
  union all
  select r.stay_range
  from (
    select daterange(
      (s.check_in_at at time zone 'America/La_Paz')::date,
      (s.check_out_at at time zone 'America/La_Paz')::date,
      '[)'
    ) as stay_range
    from public.co_owner_stays s
    where s.property_id = p_property_id
  ) r
  where not isempty(r.stay_range)
    and r.stay_range && daterange(p_from, p_to, '[)');
$$;

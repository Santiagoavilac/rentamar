-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260914212020): se aplicó directo y faltaba en el repo.

create table public.access_vehicle_plates (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid references public.bookings(id) on delete cascade,
  stay_id uuid references public.co_owner_stays(id) on delete cascade,
  plate text not null,
  noted_by uuid not null references auth.users(id),
  noted_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint access_vehicle_plates_target check (num_nonnulls(booking_id, stay_id) = 1)
);
create unique index access_vehicle_plates_booking_key on public.access_vehicle_plates (booking_id) where booking_id is not null;
create unique index access_vehicle_plates_stay_key on public.access_vehicle_plates (stay_id) where stay_id is not null;

alter table public.access_vehicle_plates enable row level security;

create function public.set_access_vehicle_plate(
  p_booking_id uuid, p_stay_id uuid, p_plate text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_plate text := nullif(btrim(coalesce(p_plate, '')), '');
  v_id uuid;
begin
  if not (public.is_guard() or public.is_staff()) then
    raise exception 'FORBIDDEN' using errcode = 'P0001';
  end if;
  if num_nonnulls(p_booking_id, p_stay_id) <> 1 then
    raise exception 'VALIDATION_ERROR' using errcode = 'P0001';
  end if;
  if v_plate is null or length(v_plate) > 20 then
    raise exception 'VALIDATION_ERROR' using errcode = 'P0001';
  end if;

  if p_booking_id is not null then
    perform 1 from public.bookings where id = p_booking_id;
    if not found then raise exception 'BOOKING_NOT_FOUND' using errcode = 'P0002'; end if;
  else
    perform 1 from public.co_owner_stays where id = p_stay_id;
    if not found then raise exception 'STAY_NOT_FOUND' using errcode = 'P0002'; end if;
  end if;

  if p_booking_id is not null then
    insert into public.access_vehicle_plates (booking_id, stay_id, plate, noted_by)
    values (p_booking_id, null, upper(v_plate), auth.uid())
    on conflict (booking_id) where booking_id is not null
      do update set plate = excluded.plate, noted_by = excluded.noted_by, updated_at = now()
    returning id into v_id;
  else
    insert into public.access_vehicle_plates (booking_id, stay_id, plate, noted_by)
    values (null, p_stay_id, upper(v_plate), auth.uid())
    on conflict (stay_id) where stay_id is not null
      do update set plate = excluded.plate, noted_by = excluded.noted_by, updated_at = now()
    returning id into v_id;
  end if;

  return jsonb_build_object('id', v_id, 'plate', upper(v_plate));
end;
$$;

grant execute on function public.set_access_vehicle_plate(uuid, uuid, text) to authenticated;

create or replace view public.access_entries_view as
with reservas as (
  select
    case when b.channel = 'affiliate' then 'afiliado' else 'alquiler' end as f_source,
    b.id as f_entry_id,
    b.guest_name as f_titular,
    coalesce(b.guest_document_id, b.affiliate_document_id) as f_document_id,
    p.name as f_lugar,
    b.check_in as f_check_in,
    b.check_out as f_check_out,
    b.guests as f_guest_count,
    (
      select coalesce(
        jsonb_agg(
          jsonb_build_object(
            'nombre', c.full_name,
            'carnet', c.document_id,
            'registrado', k.id is not null,
            'manilla', coalesce(k.wristband_delivered, false)
          )
          order by c.sort_order, c.full_name
        ),
        '[]'::jsonb
      )
      from public.booking_companions c
      left join public.access_checkins k
        on k.booking_id = b.id and k.person_ref = c.id
      where c.booking_id = b.id
    ) as f_people
  from public.bookings b
  join public.properties p on p.id = b.property_id
  where b.status not in ('cancelled', 'expired', 'draft')
),
estadias as (
  select
    'copropietario' as f_source,
    s.id as f_entry_id,
    s.full_name as f_titular,
    s.document_id as f_document_id,
    s.property_name as f_lugar,
    (s.check_in_at at time zone 'America/La_Paz')::date as f_check_in,
    (s.check_out_at at time zone 'America/La_Paz')::date as f_check_out,
    (s.adults + s.minors) as f_guest_count,
    (
      select coalesce(
        jsonb_agg(
          jsonb_build_object(
            'nombre', g.full_name,
            'carnet', g.document_id,
            'registrado', k.id is not null,
            'manilla', coalesce(k.wristband_delivered, false)
          )
          order by g.sort_order, g.full_name
        ),
        '[]'::jsonb
      )
      from public.co_owner_stay_guests g
      left join public.access_checkins k
        on k.stay_id = s.id and k.person_ref = g.id
      where g.stay_id = s.id
    ) as f_people
  from public.co_owner_stays s
),
todos as (
  select * from reservas
  union all
  select * from estadias
)
select
  t.f_source as source,
  t.f_entry_id as entry_id,
  t.f_titular as titular,
  t.f_document_id as document_id,
  t.f_lugar as lugar,
  t.f_check_in as check_in,
  t.f_check_out as check_out,
  t.f_guest_count as guest_count,
  (a.id is not null) as approved,
  a.approved_at,
  a.qr_token,
  t.f_people as people,
  (titular_k.id is not null) as titular_checked_in,
  coalesce(conteo.total, 0)::int as checked_in_count,
  v.plate
from todos t
left join public.access_approvals a
  on (t.f_source = 'copropietario' and a.stay_id = t.f_entry_id)
  or (t.f_source <> 'copropietario' and a.booking_id = t.f_entry_id)
left join public.access_vehicle_plates v
  on (t.f_source = 'copropietario' and v.stay_id = t.f_entry_id)
  or (t.f_source <> 'copropietario' and v.booking_id = t.f_entry_id)
left join public.access_checkins titular_k
  on titular_k.person_ref is null
 and ((t.f_source = 'copropietario' and titular_k.stay_id = t.f_entry_id)
   or (t.f_source <> 'copropietario' and titular_k.booking_id = t.f_entry_id))
left join lateral (
  select count(*) as total
  from public.access_checkins k
  where (t.f_source = 'copropietario' and k.stay_id = t.f_entry_id)
     or (t.f_source <> 'copropietario' and k.booking_id = t.f_entry_id)
) conteo on true;

revoke all on public.access_entries_view from public, anon, authenticated;

drop function public.list_access_entries(date, text);

create function public.list_access_entries(p_date date default null, p_search text default null)
returns table(
  source text, entry_id uuid, titular text, document_id text, lugar text,
  check_in date, check_out date, guest_count integer, approved boolean,
  approved_at timestamptz, people jsonb, titular_checked_in boolean, checked_in_count integer,
  plate text
)
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_search text := nullif(btrim(coalesce(p_search, '')), '');
  v_date date := p_date;
begin
  if not (public.is_guard() or public.is_staff()) then
    raise exception 'FORBIDDEN' using errcode = 'P0001';
  end if;

  if v_search is not null then
    v_date := null;
  end if;

  return query
  select
    v.source, v.entry_id, v.titular, v.document_id, v.lugar, v.check_in, v.check_out,
    v.guest_count, v.approved, v.approved_at, v.people, v.titular_checked_in, v.checked_in_count,
    v.plate
  from public.access_entries_view v
  where (v_date is null or (v.check_in <= v_date and v.check_out >= v_date))
    and (
      v_search is null
      or v.titular ilike '%' || v_search || '%'
      or coalesce(v.document_id, '') ilike '%' || v_search || '%'
      or exists (
        select 1
        from jsonb_array_elements(v.people) e
        where (e ->> 'nombre') ilike '%' || v_search || '%'
           or (e ->> 'carnet') ilike '%' || v_search || '%'
      )
    )
  order by v.approved asc, v.check_in asc, v.titular asc;
end;
$$;

grant execute on function public.list_access_entries(date, text) to authenticated;

drop function public.get_access_entry_by_qr_token(text);

create function public.get_access_entry_by_qr_token(p_token text)
returns table(
  source text, entry_id uuid, titular text, document_id text, lugar text,
  check_in date, check_out date, guest_count integer, approved boolean,
  approved_at timestamptz, people jsonb, titular_checked_in boolean, checked_in_count integer,
  plate text
)
language plpgsql
stable
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_token text := nullif(btrim(coalesce(p_token, '')), '');
begin
  if not (public.is_guard() or public.is_staff()) then
    raise exception 'FORBIDDEN' using errcode = 'P0001';
  end if;
  if v_token is null then
    raise exception 'VALIDATION_ERROR' using errcode = 'P0001';
  end if;

  return query
  select
    v.source, v.entry_id, v.titular, v.document_id, v.lugar, v.check_in, v.check_out,
    v.guest_count, v.approved, v.approved_at, v.people, v.titular_checked_in, v.checked_in_count,
    v.plate
  from public.access_entries_view v
  where v.qr_token = v_token
  limit 1;
end;
$$;

grant execute on function public.get_access_entry_by_qr_token(text) to authenticated;
;

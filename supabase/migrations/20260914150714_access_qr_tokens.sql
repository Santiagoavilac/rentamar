-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260914150714): se aplicó directo y faltaba en el repo.

-- Token de QR por aprobación de acceso: uno por reserva/estadía aprobada, se rota solo
-- porque approve_access borra e inserta de nuevo la fila cada vez que se aprueba.
alter table public.access_approvals
  add column if not exists qr_token text;

update public.access_approvals
set qr_token = replace(gen_random_uuid()::text, '-', '')
where qr_token is null;

alter table public.access_approvals
  alter column qr_token set default replace(gen_random_uuid()::text, '-', ''),
  alter column qr_token set not null;

create unique index if not exists access_approvals_qr_token_key on public.access_approvals (qr_token);

-- Extrae la unión de list_access_entries a una vista, para no duplicar la consulta en la
-- nueva función de búsqueda por QR.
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
  coalesce(conteo.total, 0)::int as checked_in_count
from todos t
left join public.access_approvals a
  on (t.f_source = 'copropietario' and a.stay_id = t.f_entry_id)
  or (t.f_source <> 'copropietario' and a.booking_id = t.f_entry_id)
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

-- Misma función de siempre, ahora leyendo de la vista compartida. Mismo contrato,
-- mismo chequeo de permisos, mismo orden.
create or replace function public.list_access_entries(p_date date default null, p_search text default null)
returns table(
  source text, entry_id uuid, titular text, document_id text, lugar text,
  check_in date, check_out date, guest_count integer, approved boolean,
  approved_at timestamptz, people jsonb, titular_checked_in boolean, checked_in_count integer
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
    v.guest_count, v.approved, v.approved_at, v.people, v.titular_checked_in, v.checked_in_count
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

-- Atajo del guardia: busca una sola entrada por el token del QR en vez de nombre/carnet.
-- Mismo permiso que list_access_entries (guard o staff); no devuelve el token en sí.
create or replace function public.get_access_entry_by_qr_token(p_token text)
returns table(
  source text, entry_id uuid, titular text, document_id text, lugar text,
  check_in date, check_out date, guest_count integer, approved boolean,
  approved_at timestamptz, people jsonb, titular_checked_in boolean, checked_in_count integer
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
    v.guest_count, v.approved, v.approved_at, v.people, v.titular_checked_in, v.checked_in_count
  from public.access_entries_view v
  where v.qr_token = v_token
  limit 1;
end;
$$;

grant execute on function public.get_access_entry_by_qr_token(text) to authenticated;
;

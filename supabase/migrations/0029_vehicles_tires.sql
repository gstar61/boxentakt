-- Boxentakt: Reifengröße im Termin (optional) und Fahrzeuge in der Kundenkartei.
-- Jeder Termin mit Kennzeichen pflegt automatisch das Fahrzeug des Kunden (Klasse, Modell, Reifengröße, zuletzt gesehen).
alter table public.appointments add column tire_size text check (length(tire_size) <= 30);

create table public.customer_vehicles (
  id uuid primary key default gen_random_uuid(),
  salon_id uuid not null references public.salons on delete cascade,
  customer_id uuid not null references public.customers on delete cascade,
  license_plate text not null check (length(license_plate) between 3 and 12),
  vehicle_class text not null default 'pkw' check (vehicle_class in ('pkw', 'suv', 'transporter')),
  vehicle_info text check (length(vehicle_info) <= 120),
  tire_size text check (length(tire_size) <= 30),
  note text check (length(note) <= 300),
  last_seen_at timestamptz not null default now(),
  unique (customer_id, license_plate)
);
create index on public.customer_vehicles (salon_id, license_plate);
alter table public.customer_vehicles enable row level security;
create policy customer_vehicles_member on public.customer_vehicles for all to authenticated
  using (public.is_member(salon_id)) with check (public.is_member(salon_id));

-- Termin -> Fahrzeug des Kunden anlegen/aktualisieren (leere Angaben überschreiben nichts)
create or replace function public.appointments_remember_vehicle() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.license_plate is null or length(new.license_plate) < 3 then return null; end if;
  insert into public.customer_vehicles (salon_id, customer_id, license_plate, vehicle_class, vehicle_info, tire_size, last_seen_at)
  values (new.salon_id, new.customer_id, new.license_plate, coalesce(new.vehicle_class, 'pkw'), new.vehicle_info, new.tire_size, lower(new.during))
  on conflict (customer_id, license_plate) do update set
    vehicle_class = excluded.vehicle_class,
    vehicle_info = coalesce(excluded.vehicle_info, public.customer_vehicles.vehicle_info),
    tire_size = coalesce(excluded.tire_size, public.customer_vehicles.tire_size),
    last_seen_at = greatest(public.customer_vehicles.last_seen_at, excluded.last_seen_at);
  return null;
end $$;
create trigger appointments_remember_vehicle
  after insert or update of license_plate, vehicle_class, vehicle_info, tire_size, customer_id on public.appointments
  for each row execute function public.appointments_remember_vehicle();

-- vorhandene Termine übernehmen (neuester Stand je Kunde und Kennzeichen)
insert into public.customer_vehicles (salon_id, customer_id, license_plate, vehicle_class, vehicle_info, last_seen_at)
select distinct on (a.customer_id, a.license_plate) a.salon_id, a.customer_id, a.license_plate, coalesce(a.vehicle_class, 'pkw'), a.vehicle_info, lower(a.during)
  from public.appointments a
 where a.license_plate is not null and length(a.license_plate) between 3 and 12
 order by a.customer_id, a.license_plate, lower(a.during) desc
on conflict do nothing;

-- Online-Buchung: Reifengröße als 12. Parameter (optional)
drop function public.book_services(text, uuid[], uuid, timestamptz, text, text, text, text, text, text, text);
create or replace function public.book_services(p_slug text, p_services uuid[], p_staff uuid, p_start timestamptz, p_name text, p_phone text, p_email text, p_note text,
  p_plate text default null, p_class text default 'pkw', p_vehicle text default null, p_tire text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.salons; b public.salon_billing; v_local timestamp; v_end timestamptz; v_range tstzrange; v_minutes int; v_names text;
  v_staff uuid; v_staff_name text; v_customer uuid; v_appt public.appointments; v_phone_norm text; v_deposit int; v_price int;
  v_extra_min int := 0; v_extra_cents int := 0; v_by_place boolean;
begin
  select * into s from public.salons where slug = p_slug;
  if not found then raise exception 'salon_not_found'; end if;
  if not public.salon_bookable(s.id) then raise exception 'not_bookable'; end if;
  if p_services is null or cardinality(p_services) = 0 or cardinality(p_services) > 4
     or cardinality(p_services) <> (select count(distinct x) from unnest(p_services) x) then raise exception 'service_not_found'; end if;
  if (select count(*) from public.services where id = any(p_services) and salon_id = s.id and active) <> cardinality(p_services)
    then raise exception 'service_not_found'; end if;
  select sum(sv.duration_min), string_agg(sv.name, ' + ' order by o.n)
    into v_minutes, v_names
    from unnest(p_services) with ordinality o(id, n) join public.services sv on sv.id = o.id;
  select * into b from public.salon_billing where salon_id = s.id;

  p_class := lower(btrim(coalesce(p_class, 'pkw')));
  if p_class not in ('pkw', 'suv', 'transporter') then raise exception 'invalid_vehicle'; end if;
  p_plate := upper(regexp_replace(btrim(coalesce(p_plate, '')), '\s+', ' ', 'g'));
  if p_plate !~ '^[A-ZÄÖÜ0-9][A-ZÄÖÜ0-9 -]{2,11}$' then raise exception 'invalid_plate'; end if;
  p_vehicle := nullif(left(btrim(coalesce(p_vehicle, '')), 120), '');
  p_tire := nullif(left(upper(regexp_replace(btrim(coalesce(p_tire, '')), '\s+', ' ', 'g')), 30), '');
  v_extra_min := coalesce((s.class_extra -> p_class ->> 'min')::int, 0);
  v_extra_cents := coalesce((s.class_extra -> p_class ->> 'cents')::int, 0);
  v_minutes := v_minutes + v_extra_min;

  p_name := btrim(coalesce(p_name, '')); p_phone := nullif(btrim(coalesce(p_phone, '')), '');
  p_email := nullif(lower(btrim(coalesce(p_email, ''))), ''); p_note := nullif(btrim(coalesce(p_note, '')), '');
  if length(p_name) < 2 or length(p_name) > 100 then raise exception 'invalid_name'; end if;
  if p_phone is null or length(regexp_replace(p_phone, '\D', '', 'g')) < 6 then raise exception 'invalid_phone'; end if;
  if p_email is not null and p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid_email'; end if;
  v_phone_norm := nullif(regexp_replace(regexp_replace(p_phone, '\D', '', 'g'), '^(00)?49', '0'), '');

  if coalesce(b.charges_enabled, false) and s.deposit_percent > 0 and p_email is null then raise exception 'email_required'; end if;

  if (select count(*) from public.appointments a
      where a.salon_id = s.id and a.source = 'online' and a.created_at > now() - interval '10 minutes') >= 20
    then raise exception 'rate_limited'; end if;
  if (select count(*) from public.appointments a join public.customers c on c.id = a.customer_id
      where a.salon_id = s.id and c.phone_norm = v_phone_norm and a.status = 'gebucht' and lower(a.during) > now()) >= 3
    then raise exception 'too_many'; end if;

  if p_start < now() + interval '15 minutes' or p_start > now() + make_interval(days => s.booking_days)
    then raise exception 'outside_window'; end if;
  v_local := p_start at time zone s.timezone;
  if (extract(epoch from v_local::time)::int / 60) % s.slot_step <> 0 then raise exception 'invalid_time'; end if;
  v_end := p_start + make_interval(mins => v_minutes);
  v_range := tstzrange(p_start, v_end);
  if not exists (select 1 from public.day_intervals(s.id, v_local::date) h
                 where v_local::time >= h.opens
                   and (v_end at time zone s.timezone) <= v_local::date + h.closes)
    then raise exception 'closed'; end if;

  perform public.release_expired_holds();

  -- Mitarbeiter: nach Plätzen geplant -> bevorzugt ein freier, sonst der erste; sonst muss einer frei sein
  v_by_place := public.plans_by_place(s.id, p_services);
  select st.id, st.name into v_staff, v_staff_name from public.staff st
   where st.salon_id = s.id and st.active and (p_staff is null or st.id = p_staff)
     and (v_by_place or (
          not exists (select 1 from public.appointments a where a.staff_id = st.id and a.status <> 'storniert' and a.during && v_range)
      and not exists (select 1 from public.absences ab where ab.salon_id = s.id
                      and (ab.staff_id is null or ab.staff_id = st.id) and ab.during && v_range)))
   order by (exists (select 1 from public.appointments a where a.staff_id = st.id and a.status <> 'storniert' and a.during && v_range)
             or exists (select 1 from public.absences ab where ab.salon_id = s.id
                        and (ab.staff_id is null or ab.staff_id = st.id) and ab.during && v_range)),
            st.sort, st.name
   limit 1;
  if v_staff is null then raise exception 'slot_taken'; end if;

  select sum(coalesce(sp.price_cents, sv.price_cents)) into v_price
    from public.services sv left join public.staff_prices sp on sp.service_id = sv.id and sp.staff_id = v_staff
   where sv.id = any(p_services);
  v_price := v_price + v_extra_cents;
  v_deposit := case when coalesce(b.charges_enabled, false) and s.deposit_percent > 0
                    then greatest(round(v_price * s.deposit_percent / 100.0)::int, 50) end;

  select c.id into v_customer from public.customers c
   where c.salon_id = s.id and c.phone_norm = v_phone_norm order by c.created_at limit 1;
  if v_customer is null then
    insert into public.customers (salon_id, name, phone, email)
    values (s.id, p_name, p_phone, p_email) returning id into v_customer;
  else
    update public.customers set name = p_name, email = coalesce(p_email, email) where id = v_customer;
  end if;

  -- Plätze vergibt der Trigger; ist keiner frei, kommt exclusion_violation
  begin
    insert into public.appointments (salon_id, staff_id, service_id, service_ids, customer_id, service_name, price_cents, during, source, note,
                                     deposit_cents, payment_status, payment_expires_at, license_plate, vehicle_class, vehicle_info, tire_size)
    values (s.id, v_staff, p_services[1], p_services, v_customer, v_names, v_price, v_range, 'online', p_note,
            v_deposit, case when v_deposit is not null then 'pending' end,
            case when v_deposit is not null then now() + interval '35 minutes' end,
            p_plate, p_class, p_vehicle, p_tire)
    returning * into v_appt;
  exception when exclusion_violation then
    raise exception 'slot_taken';
  end;

  return jsonb_build_object('id', v_appt.id, 'cancel_token', v_appt.cancel_token, 'salon_slug', s.slug,
    'salon_name', s.name, 'salon_address', s.address, 'salon_phone', s.phone, 'owner_email', s.owner_email, 'salon_logo', s.logo_url,
    'timezone', s.timezone, 'staff_name', v_staff_name, 'service_name', v_names,
    'price_cents', v_price, 'starts_at', p_start, 'ends_at', v_end, 'deposit_cents', v_deposit,
    'license_plate', p_plate, 'vehicle_class', p_class);
end $$;

revoke all on function public.book_services(text, uuid[], uuid, timestamptz, text, text, text, text, text, text, text, text) from public;
grant execute on function public.book_services(text, uuid[], uuid, timestamptz, text, text, text, text, text, text, text, text) to anon, authenticated;

-- Boxentakt: Startkatalog für neue Betriebe um Batterie, Klima und Reifenreparatur erweitert.
-- Bestehende Betriebe bleiben unverändert (die Leistungen lassen sich dort selbst anlegen).
create or replace function public.create_salon(p_name text, p_slug text, p_staff_name text)
returns text language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid()); v_email text; v_salon uuid;
begin
  select lower(u.email) into v_email from auth.users u where u.id = v_uid and u.email_confirmed_at is not null;
  if v_email is null then raise exception 'not_confirmed'; end if;
  p_name := btrim(coalesce(p_name, '')); p_slug := lower(btrim(coalesce(p_slug, ''))); p_staff_name := btrim(coalesce(p_staff_name, ''));
  if length(p_name) < 2 or length(p_name) > 80 then raise exception 'invalid_name'; end if;
  if not public.slug_available(p_slug) then raise exception 'slug_taken'; end if;
  if (select count(*) from public.salon_members m where m.user_id = v_uid and m.role = 'owner' and m.active) >= 3 then raise exception 'too_many_salons'; end if;

  insert into public.salons (slug, name, owner_email) values (p_slug, p_name, v_email) returning id into v_salon;
  insert into public.salon_members (salon_id, user_id, role) values (v_salon, v_uid, 'owner');
  insert into public.staff (salon_id, name, sort) values (v_salon, coalesce(nullif(p_staff_name, ''), 'Werkstatt'), 1);
  insert into public.opening_hours (salon_id, weekday, opens, closes)
  select v_salon, d, '08:00', '17:00' from generate_series(1, 5) d;
  insert into public.resources (salon_id, name, kind, sort) values (v_salon, 'Hebebühne 1', 'buehne', 1);
  insert into public.services (salon_id, name, duration_min, price_cents, sort, resource_kinds) values
    (v_salon, 'Räderwechsel (Sommer/Winter)', 45, 4900, 1, '{buehne}'),
    (v_salon, 'Räderwechsel mit Einlagerung', 45, 5900, 2, '{buehne}'),
    (v_salon, 'Ölwechsel inkl. Filter', 60, 8900, 3, '{buehne}'),
    (v_salon, 'Inspektion', 120, 14900, 4, '{buehne}'),
    (v_salon, 'HU/AU', 60, 12900, 5, '{}'),
    (v_salon, 'Bremsencheck', 30, 0, 6, '{buehne}'),
    (v_salon, 'Achsvermessung', 60, 8900, 7, '{}'),
    (v_salon, 'Reifenreparatur', 30, 2900, 8, '{buehne}'),
    (v_salon, 'Batterie prüfen und tauschen (zzgl. Batterie)', 30, 2900, 9, '{}'),
    (v_salon, 'Klimaservice', 60, 8900, 10, '{}');
  return p_slug;
end $$;

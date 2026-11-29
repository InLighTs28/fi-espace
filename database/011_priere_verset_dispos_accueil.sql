-- FI space — 011 : rôles Pilote / Copilote et pointage réservé, mur de prière, verset de la semaine,
-- disponibilités, anniversaires (jour et mois seulement), parcours d'accueil des nouveaux. À appliquer APRÈS 010. Ré-exécutable.

-- 1) Rôles « Pilote FI » et « Copilote FI » ; le pointage (présences) leur est réservé avec les responsables FI.
alter table public.org_roles drop constraint if exists org_roles_system_key;
alter table public.org_roles add constraint org_roles_system_key
  check (system_key is null or system_key in ('admin', 'pilot', 'copilot', 'fi_leader', 'deputy', 'member'));

create or replace function public.create_default_roles(target_org uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare leader text[] := array['manage_members','manage_attendance','manage_followups','manage_events','manage_tasks',
  'view_all_events','view_stats','send_reminders','manage_documents','manage_worship','manage_moments'];
begin
  insert into public.org_roles (organization_id, name, color, position, permissions, system_key) values
    (target_org, 'Administrateur', '#d9932b', 40, array['administrator'], 'admin'),
    (target_org, 'Pilote FI', '#b0412e', 36, leader, 'pilot'),
    (target_org, 'Copilote FI', '#c4782f', 34, leader, 'copilot'),
    (target_org, 'Responsable FI', '#0f7a55', 30, leader, 'fi_leader'),
    (target_org, 'Responsable adjoint', '#1798a8', 20, array['view_all_events'], 'deputy'),
    (target_org, 'Membre', '#8a918b', 10, '{}', 'member')
  on conflict do nothing;
end $$;
revoke execute on function public.create_default_roles(uuid) from public, anon, authenticated;

-- Retire le pointage des rôles qui n'y ont pas droit, puis ajoute les rôles manquants aux FI existantes.
update public.org_roles set permissions = array_remove(permissions, 'manage_attendance')
  where 'manage_attendance' = any(permissions) and coalesce(system_key, '') not in ('pilot', 'copilot', 'fi_leader');
insert into public.org_roles (organization_id, name, color, position, permissions, system_key)
select o.id, v.name, v.color, v.position, l.permissions, v.key
from public.organizations o
cross join (values ('Pilote FI', '#b0412e', 36, 'pilot'), ('Copilote FI', '#c4782f', 34, 'copilot')) as v(name, color, position, key)
join public.org_roles l on l.organization_id = o.id and l.system_key = 'fi_leader'
where not exists (select 1 from public.org_roles r where r.organization_id = o.id and r.system_key = v.key)
  and not exists (select 1 from public.org_roles r where r.organization_id = o.id and r.name = v.name);

create or replace function public.guard_attendance_perm()
returns trigger language plpgsql set search_path = public
as $$
begin
  if 'manage_attendance' = any(new.permissions) and coalesce(new.system_key, '') not in ('pilot', 'copilot', 'fi_leader') then
    raise exception 'Le pointage des présences est réservé aux responsables, pilotes et copilotes de la FI';
  end if;
  return new;
end $$;
revoke execute on function public.guard_attendance_perm() from public, anon, authenticated;
drop trigger if exists org_roles_attendance_guard on public.org_roles;
create trigger org_roles_attendance_guard before insert or update on public.org_roles
  for each row execute function public.guard_attendance_perm();

-- 2) Mur de prière. La liste passe par list_prayers() : l'auteur d'un sujet anonyme n'est jamais renvoyé aux autres.
create table if not exists public.prayer_requests (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  body text not null,
  anonymous boolean not null default false,
  visibility text not null default 'all',
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  answered_at timestamptz,
  answered_note text,
  constraint prayer_len check (char_length(body) between 1 and 500 and char_length(coalesce(answered_note, '')) <= 300),
  constraint prayer_visibility check (visibility in ('all', 'team'))
);
create index if not exists prayer_requests_org_idx on public.prayer_requests(organization_id, created_at desc);
alter table public.prayer_requests enable row level security;

create table if not exists public.prayer_marks (
  request_id uuid not null references public.prayer_requests(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (request_id, user_id)
);
alter table public.prayer_marks enable row level security;

create or replace function public.can_read_prayer(target_org uuid, vis text)
returns boolean language sql stable security definer set search_path = public
as $$
  select public.is_org_member(target_org)
     and (vis = 'all' or public.has_perm(target_org, 'view_all_events') or public.has_perm(target_org, 'manage_events'))
$$;
revoke execute on function public.can_read_prayer(uuid, text) from public, anon;
grant execute on function public.can_read_prayer(uuid, text) to authenticated;

create or replace function public.guard_prayer()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if tg_table_name = 'prayer_requests' then
    if tg_op = 'INSERT' then
      if auth.uid() is not null then new.created_by := auth.uid(); end if;
    elsif new.created_by is distinct from old.created_by or new.organization_id is distinct from old.organization_id
       or new.created_at is distinct from old.created_at then
      raise exception 'Modification non autorisée';
    end if;
  else
    if not exists (select 1 from public.prayer_requests p where p.id = new.request_id and p.organization_id = new.organization_id
                   and public.can_read_prayer(p.organization_id, p.visibility)) then
      raise exception 'Sujet de prière introuvable';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.guard_prayer() from public, anon, authenticated;
drop trigger if exists prayer_requests_guard on public.prayer_requests;
create trigger prayer_requests_guard before insert or update on public.prayer_requests for each row execute function public.guard_prayer();
drop trigger if exists prayer_marks_guard on public.prayer_marks;
create trigger prayer_marks_guard before insert on public.prayer_marks for each row execute function public.guard_prayer();

drop policy if exists "own prayers read" on public.prayer_requests;
create policy "own prayers read" on public.prayer_requests for select to authenticated
  using (created_by = (select auth.uid()) or public.has_perm(organization_id, 'manage_members'));
drop policy if exists "add prayers" on public.prayer_requests;
create policy "add prayers" on public.prayer_requests for insert to authenticated
  with check (public.is_org_member(organization_id) and (visibility = 'all' or public.can_read_prayer(organization_id, visibility)));
drop policy if exists "edit own prayers" on public.prayer_requests;
create policy "edit own prayers" on public.prayer_requests for update to authenticated
  using (created_by = (select auth.uid()) and public.is_org_member(organization_id))
  with check (created_by = (select auth.uid()));
drop policy if exists "delete prayers" on public.prayer_requests;
create policy "delete prayers" on public.prayer_requests for delete to authenticated
  using (created_by = (select auth.uid()) and public.is_org_member(organization_id) or public.has_perm(organization_id, 'manage_members'));

drop policy if exists "own marks" on public.prayer_marks;
create policy "own marks" on public.prayer_marks for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.is_org_member(organization_id));
grant select, insert, update, delete on public.prayer_requests, public.prayer_marks to authenticated;
revoke all on public.prayer_requests, public.prayer_marks from anon;

create or replace function public.list_prayers(target_org uuid)
returns table (id uuid, body text, anonymous boolean, author_name text, mine boolean, prayed integer, i_prayed boolean,
               visibility text, created_at timestamptz, answered_at timestamptz, answered_note text)
language sql stable security definer set search_path = public
as $$
  select p.id, p.body, p.anonymous,
         case when p.anonymous and p.created_by is distinct from (select auth.uid()) then null
              else (select ur.display_name from public.user_roles ur where ur.user_id = p.created_by and ur.organization_id = p.organization_id) end,
         p.created_by = (select auth.uid()),
         (select count(*)::int from public.prayer_marks m where m.request_id = p.id),
         exists (select 1 from public.prayer_marks m where m.request_id = p.id and m.user_id = (select auth.uid())),
         p.visibility, p.created_at, p.answered_at, p.answered_note
  from public.prayer_requests p
  where p.organization_id = target_org and public.can_read_prayer(p.organization_id, p.visibility)
  order by p.answered_at is not null, p.created_at desc
  limit 300
$$;
revoke execute on function public.list_prayers(uuid) from public, anon;
grant execute on function public.list_prayers(uuid) to authenticated;

-- 3) Verset de la semaine.
create table if not exists public.fi_verses (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  week_start date not null,
  reference text not null,
  verse_text text not null,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (organization_id, week_start),
  constraint fi_verses_len check (char_length(reference) between 1 and 60 and char_length(verse_text) between 1 and 600),
  constraint fi_verses_monday check (extract(isodow from week_start) = 1)
);
alter table public.fi_verses enable row level security;
drop policy if exists "read verses" on public.fi_verses;
create policy "read verses" on public.fi_verses for select to authenticated using (public.is_org_member(organization_id));
drop policy if exists "manage verses" on public.fi_verses;
create policy "manage verses" on public.fi_verses for all to authenticated
  using (public.has_perm(organization_id, 'manage_documents')) with check (public.has_perm(organization_id, 'manage_documents'));
grant select, insert, update, delete on public.fi_verses to authenticated;
revoke all on public.fi_verses from anon;

-- 4) Disponibilités par date (oui / peut-être / non). Chacun gère les siennes ; le planning les voit toutes.
create table if not exists public.event_availability (
  event_id uuid not null references public.fi_events(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  answer text not null,
  updated_at timestamptz not null default now(),
  primary key (event_id, user_id),
  constraint event_availability_answer check (answer in ('yes', 'maybe', 'no'))
);
alter table public.event_availability enable row level security;
create or replace function public.check_availability()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id)
     or not public.can_read_event(new.event_id) then
    raise exception 'Rencontre introuvable';
  end if;
  new.updated_at := now();
  return new;
end $$;
revoke execute on function public.check_availability() from public, anon, authenticated;
drop trigger if exists event_availability_check on public.event_availability;
create trigger event_availability_check before insert or update on public.event_availability for each row execute function public.check_availability();

drop policy if exists "read availability" on public.event_availability;
create policy "read availability" on public.event_availability for select to authenticated
  using (user_id = (select auth.uid()) or public.has_perm(organization_id, 'manage_events'));
drop policy if exists "own availability" on public.event_availability;
create policy "own availability" on public.event_availability for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.is_org_member(organization_id));
grant select, insert, update, delete on public.event_availability to authenticated;
revoke all on public.event_availability from anon;

-- 5) Anniversaires (jour et mois uniquement, facultatif) et parcours d'accueil des nouveaux.
alter table public.fi_members add column if not exists birth_day text;
alter table public.fi_members drop constraint if exists fi_members_birth_day;
alter table public.fi_members add constraint fi_members_birth_day
  check (birth_day is null or birth_day ~ '^(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$');
alter table public.fi_members add column if not exists welcome_stage text;
alter table public.fi_members drop constraint if exists fi_members_welcome_stage;
alter table public.fi_members add constraint fi_members_welcome_stage
  check (welcome_stage is null or welcome_stage in ('contact', 'tutor', 'outing', 'integrated'));
alter table public.fi_members add column if not exists welcome_started date;

-- Chacun peut renseigner (ou effacer) son propre anniversaire sur sa fiche.
create or replace function public.set_my_birthday(target_org uuid, mmdd text)
returns boolean language plpgsql security definer set search_path = public
as $$
declare n int;
begin
  if not public.is_org_member(target_org) then raise exception 'Accès refusé'; end if;
  update public.fi_members set birth_day = nullif(mmdd, '') where organization_id = target_org and user_id = (select auth.uid());
  get diagnostics n = row_count;
  return n > 0;
end $$;
revoke execute on function public.set_my_birthday(uuid, text) from public, anon;
grant execute on function public.set_my_birthday(uuid, text) to authenticated;

-- Prénoms et jour d'anniversaire des membres suivis (rien d'autre), pour toute la FI.
create or replace function public.upcoming_birthdays(target_org uuid)
returns table (member_id uuid, display_name text, birth_day text, mine boolean)
language sql stable security definer set search_path = public
as $$
  select m.id, m.display_name, m.birth_day, m.user_id = (select auth.uid())
  from public.fi_members m
  where m.organization_id = target_org and m.birth_day is not null and m.status <> 'former' and public.is_org_member(target_org)
$$;
revoke execute on function public.upcoming_birthdays(uuid) from public, anon;
grant execute on function public.upcoming_birthdays(uuid) to authenticated;

-- 6) Nouveaux types de messages et mises à jour en direct.
alter table public.reminder_log drop constraint if exists reminder_log_kind_check;
alter table public.reminder_log add constraint reminder_log_kind_check
  check (kind in ('event', 'task', 'followup', 'digest', 'manual', 'test', 'service_ask', 'service_due', 'service_new',
                  'moment', 'document', 'prayer', 'verse', 'birthday', 'availability'));
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['prayer_requests', 'prayer_marks', 'fi_verses', 'event_availability'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

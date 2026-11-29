-- FI space — INSTALLATION COMPLÈTE (généré par scripts/build-install-sql.mjs, ne pas modifier à la main).
-- Contient, dans l'ordre : 001_schema.sql, 002_auth_invitations.sql, 003_tuteurs_photos_notifications.sql, 004_roles_membres_evenements.sql, 005_abonnement_agenda.sql, 006_durcissement.sql, 007_documents.sql, 008_services_guide.sql, 009_chants_souvenirs_notifications.sql, 010_planificateur.sql, 011_priere_verset_dispos_accueil.sql.
-- Supabase → SQL Editor → New query → coller tout ce fichier → Run. À exécuter UNE seule fois :
-- tout s'applique d'un bloc (ou rien en cas d'erreur), et le script refuse de tourner sur une base déjà installée.

begin;

do $guard$ begin
  if to_regclass('public.org_roles') is not null then
    raise exception 'FI space est déjà installé sur cette base : rien n''a été modifié.';
  end if;
end $guard$;

-- ════════════════ 001_schema.sql ════════════════
-- FI space V1 — Supabase/PostgreSQL schema.
-- Apply to a new Supabase project. Bootstrap the first admin as described in README.md.
create table if not exists public.organizations (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.user_roles (
  user_id uuid not null references auth.users(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  role text not null check (role in ('admin','fi_leader','deputy')),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (user_id, organization_id)
);

create table if not exists public.fi_members (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  display_name text not null,
  status text not null default 'active' check (status in ('active','occasional','to_contact','former')),
  availability text,
  referent_user_id uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.fi_events (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  title text not null,
  starts_at timestamptz not null,
  ends_at timestamptz,
  location text,
  notes text,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.attendance (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  event_id uuid not null references public.fi_events(id) on delete cascade,
  member_id uuid not null references public.fi_members(id) on delete cascade,
  state text not null check (state in ('present','absent','excused','unknown')),
  recorded_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  unique (event_id, member_id)
);

-- Keep follow-up notes deliberately brief and limited to FI leaders/admins.
create table if not exists public.follow_ups (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  contact_label text not null,
  next_action text not null,
  owner_user_id uuid references auth.users(id) on delete set null,
  due_at date,
  status text not null default 'open' check (status in ('open','planned','done')),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.tasks (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  title text not null,
  description text,
  assigned_to uuid references auth.users(id) on delete set null,
  due_at date,
  status text not null default 'todo' check (status in ('todo','in_progress','done')),
  completed_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists fi_members_org_idx on public.fi_members(organization_id);
create index if not exists fi_events_org_date_idx on public.fi_events(organization_id, starts_at);
create index if not exists attendance_org_event_idx on public.attendance(organization_id, event_id);
create index if not exists follow_ups_org_due_idx on public.follow_ups(organization_id, due_at);
create index if not exists tasks_org_owner_due_idx on public.tasks(organization_id, assigned_to, due_at);

create or replace function public.current_fi_role(target_org uuid)
returns text language sql stable security definer set search_path = public
as $$
  select ur.role from public.user_roles ur
  where ur.user_id = (select auth.uid()) and ur.organization_id = target_org and ur.active = true
  limit 1
$$;

create or replace function public.is_fi_admin(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce(public.current_fi_role(target_org) = 'admin', false) $$;

create or replace function public.is_fi_leader(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce(public.current_fi_role(target_org) in ('admin','fi_leader'), false) $$;

create or replace function public.touch_updated_at()
returns trigger language plpgsql set search_path = public
as $$ begin new.updated_at = now(); return new; end $$;

drop trigger if exists fi_members_touch on public.fi_members;
create trigger fi_members_touch before update on public.fi_members for each row execute function public.touch_updated_at();
drop trigger if exists follow_ups_touch on public.follow_ups;
create trigger follow_ups_touch before update on public.follow_ups for each row execute function public.touch_updated_at();
drop trigger if exists tasks_touch on public.tasks;
create trigger tasks_touch before update on public.tasks for each row execute function public.touch_updated_at();

-- A deputy may change task progress only, and only for tasks assigned to them.
create or replace function public.guard_deputy_task_update()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if public.current_fi_role(old.organization_id) = 'deputy' then
    if old.assigned_to is distinct from (select auth.uid())
      or new.organization_id is distinct from old.organization_id
      or new.title is distinct from old.title
      or new.description is distinct from old.description
      or new.assigned_to is distinct from old.assigned_to
      or new.due_at is distinct from old.due_at
      or new.created_by is distinct from old.created_by
      or new.created_at is distinct from old.created_at then
      raise exception 'Deputies may only update progress on tasks assigned to them';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists tasks_guard_deputy on public.tasks;
create trigger tasks_guard_deputy before update on public.tasks for each row execute function public.guard_deputy_task_update();

alter table public.organizations enable row level security;
alter table public.user_roles enable row level security;
alter table public.fi_members enable row level security;
alter table public.fi_events enable row level security;
alter table public.attendance enable row level security;
alter table public.follow_ups enable row level security;
alter table public.tasks enable row level security;

drop policy if exists "users read own organization" on public.organizations;
create policy "users read own organization" on public.organizations for select to authenticated
  using (exists(select 1 from public.user_roles ur where ur.organization_id=id and ur.user_id=(select auth.uid()) and ur.active));
drop policy if exists "admins update organization" on public.organizations;
create policy "admins update organization" on public.organizations for update to authenticated
  using (public.is_fi_admin(id)) with check (public.is_fi_admin(id));

drop policy if exists "read own role or admin manages roles" on public.user_roles;
create policy "read own role or admin manages roles" on public.user_roles for select to authenticated
  using (user_id=(select auth.uid()) or public.is_fi_admin(organization_id));
drop policy if exists "admins insert roles" on public.user_roles;
create policy "admins insert roles" on public.user_roles for insert to authenticated
  with check (public.is_fi_admin(organization_id));
drop policy if exists "admins update roles" on public.user_roles;
create policy "admins update roles" on public.user_roles for update to authenticated
  using (public.is_fi_admin(organization_id)) with check (public.is_fi_admin(organization_id));
drop policy if exists "admins delete roles" on public.user_roles;
create policy "admins delete roles" on public.user_roles for delete to authenticated
  using (public.is_fi_admin(organization_id));

drop policy if exists "leaders manage members" on public.fi_members;
create policy "leaders manage members" on public.fi_members for all to authenticated
  using (public.is_fi_leader(organization_id)) with check (public.is_fi_leader(organization_id));
drop policy if exists "leaders manage events" on public.fi_events;
create policy "leaders manage events" on public.fi_events for all to authenticated
  using (public.is_fi_leader(organization_id)) with check (public.is_fi_leader(organization_id));
drop policy if exists "leaders manage attendance" on public.attendance;
create policy "leaders manage attendance" on public.attendance for all to authenticated
  using (public.is_fi_leader(organization_id)) with check (public.is_fi_leader(organization_id));
drop policy if exists "leaders manage followups" on public.follow_ups;
create policy "leaders manage followups" on public.follow_ups for all to authenticated
  using (public.is_fi_leader(organization_id)) with check (public.is_fi_leader(organization_id));
drop policy if exists "organization reads events" on public.fi_events;
create policy "organization reads events" on public.fi_events for select to authenticated
  using (public.current_fi_role(organization_id) in ('admin','fi_leader','deputy'));

drop policy if exists "leaders manage all tasks; deputies read assigned" on public.tasks;
create policy "leaders manage all tasks; deputies read assigned" on public.tasks for select to authenticated
  using (public.is_fi_leader(organization_id) or (public.current_fi_role(organization_id)='deputy' and assigned_to=(select auth.uid())));
drop policy if exists "leaders create tasks" on public.tasks;
create policy "leaders create tasks" on public.tasks for insert to authenticated
  with check (public.is_fi_leader(organization_id));
drop policy if exists "leaders or assigned deputy update tasks" on public.tasks;
create policy "leaders or assigned deputy update tasks" on public.tasks for update to authenticated
  using (public.is_fi_leader(organization_id) or (public.current_fi_role(organization_id)='deputy' and assigned_to=(select auth.uid())))
  with check (public.is_fi_leader(organization_id) or (public.current_fi_role(organization_id)='deputy' and assigned_to=(select auth.uid())));
drop policy if exists "leaders delete tasks" on public.tasks;
create policy "leaders delete tasks" on public.tasks for delete to authenticated
  using (public.is_fi_leader(organization_id));

grant usage on schema public to authenticated;
grant select, insert, update, delete on public.organizations, public.user_roles, public.fi_members,
  public.fi_events, public.attendance, public.follow_ups, public.tasks to authenticated;

-- ════════════════ 002_auth_invitations.sql ════════════════
-- FI space V1 — 002 : comptes sur invitation, annuaire interne, intégrité et durcissement.
-- À appliquer APRÈS 001_schema.sql, dans Supabase → SQL Editor. Ré-exécutable sans effet de bord.

-- 1) Informations minimales sur les comptes responsables.
--    display_name : nom affiché dans l'application ; email : visible des seuls administrateurs.
alter table public.user_roles add column if not exists display_name text;
alter table public.user_roles add column if not exists email text;
alter table public.user_roles add column if not exists invited_by uuid references auth.users(id) on delete set null;
alter table public.user_roles drop constraint if exists user_roles_len;
alter table public.user_roles add constraint user_roles_len
  check (char_length(coalesce(display_name, '')) <= 80 and char_length(coalesce(email, '')) <= 254);

-- 2) Limites de longueur : l'application n'est pas un dossier personnel.
alter table public.fi_members drop constraint if exists fi_members_len;
alter table public.fi_members add constraint fi_members_len
  check (char_length(display_name) <= 80 and char_length(coalesce(availability, '')) <= 80);
alter table public.fi_events drop constraint if exists fi_events_len;
alter table public.fi_events add constraint fi_events_len
  check (char_length(title) <= 120 and char_length(coalesce(location, '')) <= 120 and char_length(coalesce(notes, '')) <= 200);
alter table public.follow_ups drop constraint if exists follow_ups_len;
alter table public.follow_ups add constraint follow_ups_len
  check (char_length(contact_label) <= 60 and char_length(next_action) <= 160);
alter table public.tasks drop constraint if exists tasks_len;
alter table public.tasks add constraint tasks_len
  check (char_length(title) <= 120 and char_length(coalesce(description, '')) <= 200);

-- 3) Appartenance active d'un compte à une organisation.
create or replace function public.is_org_user(target_org uuid, target_user uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.user_roles ur
                 where ur.organization_id = target_org and ur.user_id = target_user and ur.active)
$$;

-- 4) Annuaire des responsables d'une organisation (pour choisir un référent ou un assigné).
--    Réservé aux administrateurs et responsables FI ; l'e-mail n'est renvoyé qu'aux administrateurs.
create or replace function public.list_org_people(target_org uuid)
returns table (user_id uuid, display_name text, email text, role text, active boolean)
language sql stable security definer set search_path = public
as $$
  select ur.user_id,
         coalesce(nullif(ur.display_name, ''), 'Responsable'),
         case when public.is_fi_admin(target_org) then ur.email end,
         ur.role,
         ur.active
  from public.user_roles ur
  where ur.organization_id = target_org
    and public.is_fi_leader(target_org)
    and (ur.active or public.is_fi_admin(target_org))
  order by ur.active desc, ur.display_name
$$;
revoke execute on function public.list_org_people(uuid) from public, anon;
grant execute on function public.list_org_people(uuid) to authenticated;

-- 5) Intégrité : une ligne ne peut pas référencer une rencontre, un membre ou un compte
--    d'une autre organisation.
create or replace function public.check_org_refs()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if tg_table_name = 'attendance' then
    if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id)
       or not exists (select 1 from public.fi_members m where m.id = new.member_id and m.organization_id = new.organization_id) then
      raise exception 'Rencontre ou membre hors de cette organisation';
    end if;
  elsif tg_table_name = 'fi_members' then
    if new.referent_user_id is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.referent_user_id) then
          raise exception 'Le référent doit être un responsable actif de cette organisation';
        end if;
      elsif new.referent_user_id is distinct from old.referent_user_id
            and not public.is_org_user(new.organization_id, new.referent_user_id) then
        raise exception 'Le référent doit être un responsable actif de cette organisation';
      end if;
    end if;
  elsif tg_table_name = 'follow_ups' then
    if new.owner_user_id is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.owner_user_id) then
          raise exception 'Le responsable du suivi doit être un responsable actif de cette organisation';
        end if;
      elsif new.owner_user_id is distinct from old.owner_user_id
            and not public.is_org_user(new.organization_id, new.owner_user_id) then
        raise exception 'Le responsable du suivi doit être un responsable actif de cette organisation';
      end if;
    end if;
  elsif tg_table_name = 'tasks' then
    if new.assigned_to is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.assigned_to) then
          raise exception 'La tâche doit être attribuée à un responsable actif de cette organisation';
        end if;
      elsif new.assigned_to is distinct from old.assigned_to
            and not public.is_org_user(new.organization_id, new.assigned_to) then
        raise exception 'La tâche doit être attribuée à un responsable actif de cette organisation';
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists attendance_org_refs on public.attendance;
create trigger attendance_org_refs before insert or update on public.attendance
  for each row execute function public.check_org_refs();
drop trigger if exists fi_members_org_refs on public.fi_members;
create trigger fi_members_org_refs before insert or update on public.fi_members
  for each row execute function public.check_org_refs();
drop trigger if exists follow_ups_org_refs on public.follow_ups;
create trigger follow_ups_org_refs before insert or update on public.follow_ups
  for each row execute function public.check_org_refs();
drop trigger if exists tasks_org_refs on public.tasks;
create trigger tasks_org_refs before insert or update on public.tasks
  for each row execute function public.check_org_refs();

-- 6) Auteur et horodatage fixés par le serveur (non falsifiables depuis le navigateur).
alter table public.fi_events alter column created_by set default auth.uid();
alter table public.follow_ups alter column created_by set default auth.uid();
alter table public.tasks alter column created_by set default auth.uid();
alter table public.attendance alter column recorded_by set default auth.uid();

create or replace function public.stamp_author()
returns trigger language plpgsql set search_path = public
as $$
begin
  if auth.uid() is not null then
    if tg_table_name = 'attendance' then
      new.recorded_by := auth.uid();
      new.updated_at := now();
    elsif tg_op = 'INSERT' then
      new.created_by := auth.uid();
    end if;
  end if;
  return new;
end $$;

drop trigger if exists fi_events_stamp on public.fi_events;
create trigger fi_events_stamp before insert on public.fi_events
  for each row execute function public.stamp_author();
drop trigger if exists follow_ups_stamp on public.follow_ups;
create trigger follow_ups_stamp before insert on public.follow_ups
  for each row execute function public.stamp_author();
drop trigger if exists tasks_stamp on public.tasks;
create trigger tasks_stamp before insert on public.tasks
  for each row execute function public.stamp_author();
drop trigger if exists attendance_stamp on public.attendance;
create trigger attendance_stamp before insert or update on public.attendance
  for each row execute function public.stamp_author();

-- 7) Date de fin de tâche tenue à jour automatiquement.
create or replace function public.set_task_completed_at()
returns trigger language plpgsql set search_path = public
as $$
begin
  if new.status = 'done' then
    if tg_op = 'INSERT' then
      new.completed_at := coalesce(new.completed_at, now());
    elsif old.status is distinct from 'done' then
      new.completed_at := now();
    end if;
  else
    new.completed_at := null;
  end if;
  return new;
end $$;
drop trigger if exists tasks_completed_at on public.tasks;
create trigger tasks_completed_at before insert or update on public.tasks
  for each row execute function public.set_task_completed_at();

-- 8) Une organisation garde toujours au moins un administrateur actif.
--    Ne s'applique qu'aux requêtes d'utilisateurs connectés (pas au tableau de bord Supabase).
create or replace function public.guard_last_admin()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is not null and old.role = 'admin' and old.active then
    if tg_op = 'DELETE' or new.role <> 'admin' or not new.active
       or new.organization_id is distinct from old.organization_id then
      if not exists (select 1 from public.user_roles ur
                     where ur.organization_id = old.organization_id and ur.role = 'admin'
                       and ur.active and ur.user_id <> old.user_id) then
        raise exception 'Impossible de retirer le dernier administrateur de l''organisation';
      end if;
    end if;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
drop trigger if exists user_roles_guard_last_admin on public.user_roles;
create trigger user_roles_guard_last_admin before update or delete on public.user_roles
  for each row execute function public.guard_last_admin();

-- 9) Aucun accès pour les visiteurs non connectés (le rôle anon reçoit des droits par défaut sur Supabase).
revoke all on public.organizations, public.user_roles, public.fi_members, public.fi_events,
  public.attendance, public.follow_ups, public.tasks from anon;

-- ════════════════ 003_tuteurs_photos_notifications.sql ════════════════
-- FI space V1 — 003 : tuteurs, photos de profil, préférences et journal des rappels e-mail.
-- À appliquer APRÈS 002, dans Supabase → SQL Editor. Ré-exécutable.

-- 1) « Référent » devient « tuteur ».
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'fi_members' and column_name = 'referent_user_id') then
    alter table public.fi_members rename column referent_user_id to tutor_user_id;
  end if;
end $$;

create or replace function public.check_org_refs()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if tg_table_name = 'attendance' then
    if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id)
       or not exists (select 1 from public.fi_members m where m.id = new.member_id and m.organization_id = new.organization_id) then
      raise exception 'Rencontre ou membre hors de cette organisation';
    end if;
  elsif tg_table_name = 'fi_members' then
    if new.tutor_user_id is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.tutor_user_id) then
          raise exception 'Le tuteur doit être un responsable actif de cette organisation';
        end if;
      elsif new.tutor_user_id is distinct from old.tutor_user_id
            and not public.is_org_user(new.organization_id, new.tutor_user_id) then
        raise exception 'Le tuteur doit être un responsable actif de cette organisation';
      end if;
    end if;
  elsif tg_table_name = 'follow_ups' then
    if new.owner_user_id is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.owner_user_id) then
          raise exception 'Le tuteur du suivi doit être un responsable actif de cette organisation';
        end if;
      elsif new.owner_user_id is distinct from old.owner_user_id
            and not public.is_org_user(new.organization_id, new.owner_user_id) then
        raise exception 'Le tuteur du suivi doit être un responsable actif de cette organisation';
      end if;
    end if;
  elsif tg_table_name = 'tasks' then
    if new.assigned_to is not null then
      if tg_op = 'INSERT' then
        if not public.is_org_user(new.organization_id, new.assigned_to) then
          raise exception 'La tâche doit être attribuée à un responsable actif de cette organisation';
        end if;
      elsif new.assigned_to is distinct from old.assigned_to
            and not public.is_org_user(new.organization_id, new.assigned_to) then
        raise exception 'La tâche doit être attribuée à un responsable actif de cette organisation';
      end if;
    end if;
  end if;
  return new;
end $$;

-- 2) Photo de profil des membres (fichier dans le stockage privé « member-photos »).
--    Chemin imposé : <organization_id>/<member_id>.jpg — lisible uniquement par les responsables de la FI.
alter table public.fi_members add column if not exists photo_path text;
alter table public.fi_members drop constraint if exists fi_members_photo_path;
alter table public.fi_members add constraint fi_members_photo_path
  check (photo_path is null or photo_path = organization_id::text || '/' || id::text || '.jpg');

create or replace function public.try_uuid(t text)
returns uuid language plpgsql immutable
as $$ begin return t::uuid; exception when others then return null; end $$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('member-photos', 'member-photos', false, 524288, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = 524288, allowed_mime_types = array['image/jpeg'];

drop policy if exists "fi leaders read member photos" on storage.objects;
create policy "fi leaders read member photos" on storage.objects for select to authenticated
  using (bucket_id = 'member-photos' and public.is_fi_leader(public.try_uuid((storage.foldername(name))[1])));
drop policy if exists "fi leaders add member photos" on storage.objects;
create policy "fi leaders add member photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-photos' and public.is_fi_leader(public.try_uuid((storage.foldername(name))[1])));
drop policy if exists "fi leaders replace member photos" on storage.objects;
create policy "fi leaders replace member photos" on storage.objects for update to authenticated
  using (bucket_id = 'member-photos' and public.is_fi_leader(public.try_uuid((storage.foldername(name))[1])))
  with check (bucket_id = 'member-photos' and public.is_fi_leader(public.try_uuid((storage.foldername(name))[1])));
drop policy if exists "fi leaders delete member photos" on storage.objects;
create policy "fi leaders delete member photos" on storage.objects for delete to authenticated
  using (bucket_id = 'member-photos' and public.is_fi_leader(public.try_uuid((storage.foldername(name))[1])));

-- 3) Préférences de rappels par e-mail (chacun gère les siennes ; absence de ligne = tout activé).
create table if not exists public.notification_prefs (
  user_id uuid not null references auth.users(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  event_reminders boolean not null default true,
  task_reminders boolean not null default true,
  weekly_digest boolean not null default true,
  updated_at timestamptz not null default now(),
  primary key (user_id, organization_id)
);
alter table public.notification_prefs enable row level security;
drop trigger if exists notification_prefs_touch on public.notification_prefs;
create trigger notification_prefs_touch before update on public.notification_prefs
  for each row execute function public.touch_updated_at();

drop policy if exists "own notification prefs" on public.notification_prefs;
create policy "own notification prefs" on public.notification_prefs for all to authenticated
  using (user_id = (select auth.uid()) and public.current_fi_role(organization_id) is not null)
  with check (user_id = (select auth.uid()) and public.current_fi_role(organization_id) is not null);

-- 4) Journal des rappels envoyés (évite les doublons ; écrit uniquement par la fonction serveur).
create table if not exists public.reminder_log (
  id bigint generated always as identity primary key,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  kind text not null check (kind in ('event','task','followup','digest','manual','test')),
  ref_key text not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  sent_at timestamptz not null default now(),
  unique (kind, ref_key, user_id)
);
create index if not exists reminder_log_org_idx on public.reminder_log(organization_id, sent_at desc);
alter table public.reminder_log enable row level security;
drop policy if exists "admins read reminder log" on public.reminder_log;
create policy "admins read reminder log" on public.reminder_log for select to authenticated
  using (public.is_fi_admin(organization_id));

grant select, insert, update, delete on public.notification_prefs to authenticated;
grant select on public.reminder_log to authenticated;
revoke all on public.notification_prefs, public.reminder_log from anon;

-- ════════════════ 004_roles_membres_evenements.sql ════════════════
-- FI space V1 — 004 : rôles personnalisables (façon Discord), comptes membres, événements ciblés,
-- création du premier administrateur. À appliquer APRÈS 003, dans Supabase → SQL Editor. Ré-exécutable.
--
-- Principe : chaque compte d'une FI (table user_roles = appartenance) reçoit un ou plusieurs rôles (org_roles).
-- Chaque rôle a une couleur, une position et une liste de permissions. Les droits d'un compte sont l'union
-- des permissions de ses rôles ; « administrator » donne tout. Toutes les règles RLS s'appuient sur has_perm().

-- ───────── 1) Rôles et attribution ─────────
create table if not exists public.org_roles (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  name text not null,
  color text not null default '#8a918b',
  position integer not null default 0,
  permissions text[] not null default '{}',
  system_key text,
  created_at timestamptz not null default now(),
  unique (organization_id, name),
  unique (id, organization_id),
  constraint org_roles_name_len check (char_length(btrim(name)) between 1 and 40),
  constraint org_roles_color check (color ~ '^#[0-9a-fA-F]{6}$'),
  constraint org_roles_perms check (permissions <@ array['administrator','manage_members','manage_attendance',
    'manage_followups','manage_events','manage_tasks','view_all_events','view_stats','send_reminders']::text[]),
  constraint org_roles_system_key check (system_key is null or system_key in ('admin','fi_leader','deputy','member'))
);
create unique index if not exists org_roles_system_uniq on public.org_roles(organization_id, system_key) where system_key is not null;

create table if not exists public.account_roles (
  user_id uuid not null,
  organization_id uuid not null,
  role_id uuid not null,
  created_at timestamptz not null default now(),
  primary key (user_id, role_id),
  foreign key (user_id, organization_id) references public.user_roles(user_id, organization_id) on delete cascade,
  foreign key (role_id, organization_id) references public.org_roles(id, organization_id) on delete cascade
);
create index if not exists account_roles_org_idx on public.account_roles(organization_id, user_id);

-- ───────── 2) Fonctions de droits ─────────
create or replace function public.is_org_member(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.user_roles ur
                 where ur.user_id = (select auth.uid()) and ur.organization_id = target_org and ur.active)
$$;

create or replace function public.my_permissions(target_org uuid)
returns text[] language sql stable security definer set search_path = public
as $$
  select coalesce(array_agg(distinct p order by p), '{}')
  from public.user_roles ur
  join public.account_roles ar on ar.user_id = ur.user_id and ar.organization_id = ur.organization_id
  join public.org_roles r on r.id = ar.role_id
  cross join lateral unnest(r.permissions) as p
  where ur.user_id = (select auth.uid()) and ur.organization_id = target_org and ur.active
$$;

create or replace function public.has_perm(target_org uuid, perm text)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.user_roles ur
    join public.account_roles ar on ar.user_id = ur.user_id and ar.organization_id = ur.organization_id
    join public.org_roles r on r.id = ar.role_id
    where ur.user_id = (select auth.uid()) and ur.organization_id = target_org and ur.active
      and ('administrator' = any(r.permissions) or perm = any(r.permissions)))
$$;

-- Fonctions des migrations précédentes, désormais fondées sur les permissions.
create or replace function public.current_fi_role(target_org uuid)
returns text language sql stable security definer set search_path = public
as $$
  select case when not public.is_org_member(target_org) then null
              when public.has_perm(target_org, 'administrator') then 'admin'
              when cardinality(public.my_permissions(target_org)) > 0 then 'staff'
              else 'member' end
$$;
create or replace function public.is_fi_admin(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select public.has_perm(target_org, 'administrator') $$;
create or replace function public.is_fi_leader(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select public.has_perm(target_org, 'manage_members') $$;
-- Voir la liste des membres : nécessaire pour gérer membres, présences, suivis ou statistiques.
create or replace function public.can_see_members(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select public.has_perm(target_org, 'manage_members') or public.has_perm(target_org, 'manage_attendance')
          or public.has_perm(target_org, 'manage_followups') or public.has_perm(target_org, 'view_stats') $$;
create or replace function public.is_staff(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$ select cardinality(public.my_permissions(target_org)) > 0 $$;

-- ───────── 3) Comptes membres et événements ciblés ─────────
alter table public.fi_members add column if not exists user_id uuid references auth.users(id) on delete set null;
create unique index if not exists fi_members_org_user_uniq on public.fi_members(organization_id, user_id) where user_id is not null;

alter table public.fi_events add column if not exists audience text not null default 'all';
alter table public.fi_events drop constraint if exists fi_events_audience;
alter table public.fi_events add constraint fi_events_audience check (audience in ('all', 'team', 'selected'));

create table if not exists public.event_participants (
  event_id uuid not null references public.fi_events(id) on delete cascade,
  member_id uuid not null references public.fi_members(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  primary key (event_id, member_id)
);
create index if not exists event_participants_member_idx on public.event_participants(member_id);

create or replace function public.is_event_participant(target_event uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.event_participants ep
                 join public.fi_members m on m.id = ep.member_id
                 join public.user_roles ur on ur.user_id = m.user_id and ur.organization_id = m.organization_id and ur.active
                 where ep.event_id = target_event and m.user_id = (select auth.uid()))
$$;

-- Intégrité inter-organisations (ajoute les participants et le lien compte ↔ membre).
create or replace function public.check_org_refs()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if tg_table_name in ('attendance', 'event_participants') then
    if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id)
       or not exists (select 1 from public.fi_members m where m.id = new.member_id and m.organization_id = new.organization_id) then
      raise exception 'Rencontre ou membre hors de cette organisation';
    end if;
  elsif tg_table_name = 'fi_members' then
    if new.tutor_user_id is not null and (tg_op = 'INSERT' or new.tutor_user_id is distinct from old.tutor_user_id)
       and not public.is_org_user(new.organization_id, new.tutor_user_id) then
      raise exception 'Le tuteur doit être un responsable actif de cette organisation';
    end if;
    if (tg_op = 'INSERT' and new.user_id is not null) or (tg_op = 'UPDATE' and new.user_id is distinct from old.user_id) then
      if auth.uid() is not null and not public.has_perm(new.organization_id, 'administrator') then
        raise exception 'Seul un administrateur peut lier un compte à un membre';
      end if;
      if new.user_id is not null and not exists (select 1 from public.user_roles ur
                                                  where ur.user_id = new.user_id and ur.organization_id = new.organization_id) then
        raise exception 'Le compte lié doit appartenir à cette organisation';
      end if;
    end if;
  elsif tg_table_name = 'follow_ups' then
    if new.owner_user_id is not null and (tg_op = 'INSERT' or new.owner_user_id is distinct from old.owner_user_id)
       and not public.is_org_user(new.organization_id, new.owner_user_id) then
      raise exception 'Le tuteur du suivi doit être un responsable actif de cette organisation';
    end if;
  elsif tg_table_name = 'tasks' then
    if new.assigned_to is not null and (tg_op = 'INSERT' or new.assigned_to is distinct from old.assigned_to)
       and not public.is_org_user(new.organization_id, new.assigned_to) then
      raise exception 'La tâche doit être attribuée à un compte actif de cette organisation';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists event_participants_org_refs on public.event_participants;
create trigger event_participants_org_refs before insert or update on public.event_participants
  for each row execute function public.check_org_refs();

-- Sans la permission « gérer les tâches », on ne peut changer que l'avancement de ses propres tâches.
create or replace function public.guard_deputy_task_update()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is not null and not public.has_perm(old.organization_id, 'manage_tasks') then
    if old.assigned_to is distinct from (select auth.uid())
      or new.organization_id is distinct from old.organization_id
      or new.title is distinct from old.title
      or new.description is distinct from old.description
      or new.assigned_to is distinct from old.assigned_to
      or new.due_at is distinct from old.due_at
      or new.created_by is distinct from old.created_by
      or new.created_at is distinct from old.created_at then
      raise exception 'Vous ne pouvez modifier que l''avancement de vos propres tâches';
    end if;
  end if;
  return new;
end $$;

-- ───────── 4) Rôles par défaut, reprise des anciens rôles, premier administrateur ─────────
create or replace function public.create_default_roles(target_org uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.org_roles (organization_id, name, color, position, permissions, system_key) values
    (target_org, 'Administrateur', '#d9932b', 40, array['administrator'], 'admin'),
    (target_org, 'Responsable FI', '#0f7a55', 30, array['manage_members','manage_attendance','manage_followups',
      'manage_events','manage_tasks','view_all_events','view_stats','send_reminders'], 'fi_leader'),
    (target_org, 'Responsable adjoint', '#1798a8', 20, array['view_all_events'], 'deputy'),
    (target_org, 'Membre', '#8a918b', 10, '{}', 'member')
  on conflict do nothing;
end $$;
revoke execute on function public.create_default_roles(uuid) from public, anon, authenticated;

create or replace function public.organizations_default_roles()
returns trigger language plpgsql security definer set search_path = public
as $$ begin perform public.create_default_roles(new.id); return new; end $$;
drop trigger if exists organizations_default_roles on public.organizations;
create trigger organizations_default_roles after insert on public.organizations
  for each row execute function public.organizations_default_roles();

do $$
declare o record;
begin
  for o in select id from public.organizations loop perform public.create_default_roles(o.id); end loop;
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'user_roles' and column_name = 'role') then
    execute $q$
      insert into public.account_roles (user_id, organization_id, role_id)
      select ur.user_id, ur.organization_id, r.id from public.user_roles ur
      join public.org_roles r on r.organization_id = ur.organization_id and r.system_key = ur.role
      on conflict do nothing $q$;
  end if;
end $$;

drop trigger if exists user_roles_guard_last_admin on public.user_roles;
drop function if exists public.guard_last_admin();
alter table public.user_roles drop column if exists role;

-- Création du premier administrateur (à lancer UNE fois dans le SQL Editor, jamais depuis le site) :
--   select public.bootstrap_first_admin('votre@adresse.fr', 'Nom de votre FI', 'Votre prénom');
create or replace function public.bootstrap_first_admin(admin_email text, org_name text, admin_name text default null)
returns uuid language plpgsql security definer set search_path = public
as $$
declare uid uuid; org uuid;
begin
  select id into uid from auth.users where lower(email) = lower(btrim(admin_email));
  if uid is null then
    raise exception 'Aucun compte pour % : créez-le d''abord dans Authentication → Users', admin_email;
  end if;
  insert into public.organizations (name) values (btrim(org_name)) returning id into org;
  insert into public.user_roles (user_id, organization_id, display_name, email)
    values (uid, org, coalesce(nullif(btrim(admin_name), ''), split_part(admin_email, '@', 1)), lower(btrim(admin_email)));
  insert into public.account_roles (user_id, organization_id, role_id)
    select uid, org, r.id from public.org_roles r where r.organization_id = org and r.system_key = 'admin';
  return org;
end $$;
revoke execute on function public.bootstrap_first_admin(text, text, text) from public, anon, authenticated;

-- ───────── 5) Toujours au moins un administrateur actif ─────────
create or replace function public.org_has_admin(target_org uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.user_roles ur
                 join public.account_roles ar on ar.user_id = ur.user_id and ar.organization_id = ur.organization_id
                 join public.org_roles r on r.id = ar.role_id
                 where ur.organization_id = target_org and ur.active and 'administrator' = any(r.permissions))
$$;

create or replace function public.guard_org_admin()
returns trigger language plpgsql security definer set search_path = public
as $$
declare org uuid;
begin
  if auth.uid() is null then return null; end if; -- tableau de bord Supabase / fonctions serveur
  org := case when tg_op = 'DELETE' then old.organization_id else new.organization_id end;
  if exists (select 1 from public.organizations where id = org) and not public.org_has_admin(org) then
    raise exception 'Il doit toujours rester au moins un administrateur actif dans la FI';
  end if;
  return null;
end $$;
drop trigger if exists user_roles_guard_admin on public.user_roles;
create trigger user_roles_guard_admin after update or delete on public.user_roles
  for each row execute function public.guard_org_admin();
drop trigger if exists account_roles_guard_admin on public.account_roles;
create trigger account_roles_guard_admin after update or delete on public.account_roles
  for each row execute function public.guard_org_admin();
drop trigger if exists org_roles_guard_admin on public.org_roles;
create trigger org_roles_guard_admin after update or delete on public.org_roles
  for each row execute function public.guard_org_admin();

-- ───────── 6) Annuaire (rôles inclus) ─────────
drop function if exists public.list_org_people(uuid);
create function public.list_org_people(target_org uuid)
returns table (user_id uuid, display_name text, email text, active boolean, role_ids uuid[], member_id uuid)
language sql stable security definer set search_path = public
as $$
  select ur.user_id,
         coalesce(nullif(ur.display_name, ''), 'Compte'),
         case when public.is_fi_admin(target_org) then ur.email end,
         ur.active,
         coalesce((select array_agg(ar.role_id) from public.account_roles ar
                   where ar.user_id = ur.user_id and ar.organization_id = target_org), '{}'),
         (select m.id from public.fi_members m where m.organization_id = target_org and m.user_id = ur.user_id limit 1)
  from public.user_roles ur
  where ur.organization_id = target_org
    and (public.can_see_members(target_org) or public.has_perm(target_org, 'manage_tasks'))
    and (ur.active or public.is_fi_admin(target_org))
  order by ur.active desc, ur.display_name
$$;
revoke execute on function public.list_org_people(uuid) from public, anon;
grant execute on function public.list_org_people(uuid) to authenticated;

-- ───────── 7) Règles d'accès (RLS) par permission ─────────
alter table public.org_roles enable row level security;
alter table public.account_roles enable row level security;
alter table public.event_participants enable row level security;

drop policy if exists "members read roles" on public.org_roles;
create policy "members read roles" on public.org_roles for select to authenticated
  using (public.is_org_member(organization_id));
drop policy if exists "admins create roles" on public.org_roles;
create policy "admins create roles" on public.org_roles for insert to authenticated
  with check (public.is_fi_admin(organization_id) and system_key is null);
drop policy if exists "admins edit roles" on public.org_roles;
create policy "admins edit roles" on public.org_roles for update to authenticated
  using (public.is_fi_admin(organization_id)) with check (public.is_fi_admin(organization_id));
drop policy if exists "admins delete custom roles" on public.org_roles;
create policy "admins delete custom roles" on public.org_roles for delete to authenticated
  using (public.is_fi_admin(organization_id) and system_key is null);

create or replace function public.guard_system_role_key()
returns trigger language plpgsql set search_path = public
as $$
begin
  if new.system_key is distinct from old.system_key or new.organization_id is distinct from old.organization_id then
    raise exception 'Ce champ d''un rôle ne peut pas être modifié';
  end if;
  return new;
end $$;
drop trigger if exists org_roles_guard_key on public.org_roles;
create trigger org_roles_guard_key before update on public.org_roles
  for each row execute function public.guard_system_role_key();

drop policy if exists "read own or admin reads account roles" on public.account_roles;
create policy "read own or admin reads account roles" on public.account_roles for select to authenticated
  using (user_id = (select auth.uid()) or public.is_fi_admin(organization_id));
drop policy if exists "admins assign roles" on public.account_roles;
create policy "admins assign roles" on public.account_roles for insert to authenticated
  with check (public.is_fi_admin(organization_id));
drop policy if exists "admins remove roles" on public.account_roles;
create policy "admins remove roles" on public.account_roles for delete to authenticated
  using (public.is_fi_admin(organization_id));

-- Membres
drop policy if exists "leaders manage members" on public.fi_members;
drop policy if exists "read members" on public.fi_members;
create policy "read members" on public.fi_members for select to authenticated
  using (public.can_see_members(organization_id) or (user_id = (select auth.uid()) and public.is_org_member(organization_id)));
drop policy if exists "manage members insert" on public.fi_members;
create policy "manage members insert" on public.fi_members for insert to authenticated
  with check (public.has_perm(organization_id, 'manage_members'));
drop policy if exists "manage members update" on public.fi_members;
create policy "manage members update" on public.fi_members for update to authenticated
  using (public.has_perm(organization_id, 'manage_members')) with check (public.has_perm(organization_id, 'manage_members'));
drop policy if exists "manage members delete" on public.fi_members;
create policy "manage members delete" on public.fi_members for delete to authenticated
  using (public.has_perm(organization_id, 'manage_members'));

-- Événements : l'équipe (« voir tous les événements ») voit tout ; un membre voit les événements
-- ouverts à tous et ceux où il est invité.
drop policy if exists "leaders manage events" on public.fi_events;
drop policy if exists "organization reads events" on public.fi_events;
drop policy if exists "read events" on public.fi_events;
create policy "read events" on public.fi_events for select to authenticated
  using (public.has_perm(organization_id, 'view_all_events') or public.has_perm(organization_id, 'manage_events')
         or (public.is_org_member(organization_id)
             and (audience = 'all' or (audience = 'selected' and public.is_event_participant(id)))));
drop policy if exists "manage events insert" on public.fi_events;
create policy "manage events insert" on public.fi_events for insert to authenticated
  with check (public.has_perm(organization_id, 'manage_events'));
drop policy if exists "manage events update" on public.fi_events;
create policy "manage events update" on public.fi_events for update to authenticated
  using (public.has_perm(organization_id, 'manage_events')) with check (public.has_perm(organization_id, 'manage_events'));
drop policy if exists "manage events delete" on public.fi_events;
create policy "manage events delete" on public.fi_events for delete to authenticated
  using (public.has_perm(organization_id, 'manage_events'));

drop policy if exists "read participants" on public.event_participants;
create policy "read participants" on public.event_participants for select to authenticated
  using (public.has_perm(organization_id, 'view_all_events') or public.has_perm(organization_id, 'manage_events')
         or exists (select 1 from public.fi_members m where m.id = member_id and m.user_id = (select auth.uid())));
drop policy if exists "manage participants" on public.event_participants;
create policy "manage participants" on public.event_participants for all to authenticated
  using (public.has_perm(organization_id, 'manage_events')) with check (public.has_perm(organization_id, 'manage_events'));

-- Présences
drop policy if exists "leaders manage attendance" on public.attendance;
drop policy if exists "read attendance" on public.attendance;
create policy "read attendance" on public.attendance for select to authenticated
  using (public.has_perm(organization_id, 'manage_attendance') or public.has_perm(organization_id, 'view_stats'));
drop policy if exists "manage attendance" on public.attendance;
create policy "manage attendance" on public.attendance for all to authenticated
  using (public.has_perm(organization_id, 'manage_attendance')) with check (public.has_perm(organization_id, 'manage_attendance'));

-- Suivis
drop policy if exists "leaders manage followups" on public.follow_ups;
drop policy if exists "manage followups" on public.follow_ups;
create policy "manage followups" on public.follow_ups for all to authenticated
  using (public.has_perm(organization_id, 'manage_followups')) with check (public.has_perm(organization_id, 'manage_followups'));

-- Tâches
drop policy if exists "leaders manage all tasks; deputies read assigned" on public.tasks;
drop policy if exists "leaders create tasks" on public.tasks;
drop policy if exists "leaders or assigned deputy update tasks" on public.tasks;
drop policy if exists "leaders delete tasks" on public.tasks;
drop policy if exists "read tasks" on public.tasks;
create policy "read tasks" on public.tasks for select to authenticated
  using (public.has_perm(organization_id, 'manage_tasks')
         or (assigned_to = (select auth.uid()) and public.is_org_member(organization_id)));
drop policy if exists "create tasks" on public.tasks;
create policy "create tasks" on public.tasks for insert to authenticated
  with check (public.has_perm(organization_id, 'manage_tasks'));
drop policy if exists "update tasks" on public.tasks;
create policy "update tasks" on public.tasks for update to authenticated
  using (public.has_perm(organization_id, 'manage_tasks') or (assigned_to = (select auth.uid()) and public.is_org_member(organization_id)))
  with check (public.has_perm(organization_id, 'manage_tasks') or (assigned_to = (select auth.uid()) and public.is_org_member(organization_id)));
drop policy if exists "delete tasks" on public.tasks;
create policy "delete tasks" on public.tasks for delete to authenticated
  using (public.has_perm(organization_id, 'manage_tasks'));

-- Photos des membres
drop policy if exists "fi leaders read member photos" on storage.objects;
create policy "fi leaders read member photos" on storage.objects for select to authenticated
  using (bucket_id = 'member-photos' and public.can_see_members(public.try_uuid((storage.foldername(name))[1])));
drop policy if exists "fi leaders add member photos" on storage.objects;
create policy "fi leaders add member photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-photos' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_members'));
drop policy if exists "fi leaders replace member photos" on storage.objects;
create policy "fi leaders replace member photos" on storage.objects for update to authenticated
  using (bucket_id = 'member-photos' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_members'))
  with check (bucket_id = 'member-photos' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_members'));
drop policy if exists "fi leaders delete member photos" on storage.objects;
create policy "fi leaders delete member photos" on storage.objects for delete to authenticated
  using (bucket_id = 'member-photos' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_members'));

grant select, insert, update, delete on public.org_roles, public.account_roles, public.event_participants to authenticated;
revoke all on public.org_roles, public.account_roles, public.event_participants from anon;

-- ════════════════ 005_abonnement_agenda.sql ════════════════
-- FI space V1 — 005 : abonnement d'agenda personnel (iPhone, Android, Google Agenda, Outlook).
-- Chaque compte peut obtenir un lien secret ; l'agenda du téléphone l'interroge régulièrement et affiche
-- automatiquement les événements que ce compte a le droit de voir. À appliquer APRÈS 004. Ré-exécutable.

create table if not exists public.calendar_tokens (
  user_id uuid not null,
  organization_id uuid not null,
  token uuid not null unique default gen_random_uuid(),
  created_at timestamptz not null default now(),
  primary key (user_id, organization_id),
  foreign key (user_id, organization_id) references public.user_roles(user_id, organization_id) on delete cascade
);
alter table public.calendar_tokens enable row level security;

drop policy if exists "own calendar token" on public.calendar_tokens;
create policy "own calendar token" on public.calendar_tokens for select to authenticated
  using (user_id = (select auth.uid()) and public.is_org_member(organization_id));
drop policy if exists "delete own calendar token" on public.calendar_tokens;
create policy "delete own calendar token" on public.calendar_tokens for delete to authenticated
  using (user_id = (select auth.uid()));

-- Renvoie le lien secret du compte connecté (le crée au besoin) ; renew = true en génère un nouveau
-- (l'ancien lien cesse alors de fonctionner).
create or replace function public.my_calendar_token(target_org uuid, renew boolean default false)
returns uuid language plpgsql volatile security definer set search_path = public
as $$
declare t uuid;
begin
  if not public.is_org_member(target_org) then raise exception 'Accès refusé'; end if;
  if renew then
    delete from public.calendar_tokens where user_id = (select auth.uid()) and organization_id = target_org;
  end if;
  insert into public.calendar_tokens (user_id, organization_id) values ((select auth.uid()), target_org)
    on conflict (user_id, organization_id) do nothing;
  select token into t from public.calendar_tokens where user_id = (select auth.uid()) and organization_id = target_org;
  return t;
end $$;
revoke execute on function public.my_calendar_token(uuid, boolean) from public, anon;
grant execute on function public.my_calendar_token(uuid, boolean) to authenticated;

-- Événements visibles pour le titulaire d'un lien (utilisée uniquement par la fonction serveur calendar-feed).
create or replace function public.calendar_feed_events(feed_token uuid)
returns table (id uuid, title text, starts_at timestamptz, ends_at timestamptz, location text, notes text, org_name text)
language sql stable security definer set search_path = public
as $$
  with holder as (
    select ct.user_id, ct.organization_id from public.calendar_tokens ct
    join public.user_roles ur on ur.user_id = ct.user_id and ur.organization_id = ct.organization_id and ur.active
    where ct.token = feed_token
  ), perms as (
    select coalesce(array_agg(distinct p), '{}') as list from holder h
    join public.account_roles ar on ar.user_id = h.user_id and ar.organization_id = h.organization_id
    join public.org_roles r on r.id = ar.role_id
    cross join lateral unnest(r.permissions) p
  )
  select e.id, e.title, e.starts_at, e.ends_at, e.location, e.notes, o.name
  from holder h
  join public.fi_events e on e.organization_id = h.organization_id
  join public.organizations o on o.id = h.organization_id
  cross join perms
  where e.starts_at >= now() - interval '30 days' and e.starts_at <= now() + interval '365 days'
    and ( perms.list && array['administrator','view_all_events','manage_events']
          or e.audience = 'all'
          or (e.audience = 'selected' and exists (
                select 1 from public.event_participants ep join public.fi_members m on m.id = ep.member_id
                where ep.event_id = e.id and m.user_id = h.user_id)) )
  order by e.starts_at
$$;
revoke execute on function public.calendar_feed_events(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.calendar_feed_events(uuid) to service_role;
  end if;
end $$;

grant select, delete on public.calendar_tokens to authenticated;
revoke all on public.calendar_tokens from anon;

-- ════════════════ 006_durcissement.sql ════════════════
-- FI space V1 — 006 : durcissement suite à l'audit de sécurité Supabase. À appliquer APRÈS 005. Ré-exécutable.

-- 1) Chemin de recherche figé pour la seule fonction qui ne l'avait pas.
alter function public.try_uuid(text) set search_path = public;

-- 2) Fonctions de déclencheur : jamais appelables directement (les déclencheurs continuent de fonctionner).
revoke execute on function public.check_org_refs(), public.guard_deputy_task_update(), public.guard_org_admin(),
  public.organizations_default_roles(), public.guard_system_role_key(), public.stamp_author(),
  public.set_task_completed_at(), public.touch_updated_at()
  from public, anon, authenticated;

-- 3) Fonctions internes, utilisées uniquement par d'autres fonctions du serveur.
revoke execute on function public.is_org_user(uuid, uuid), public.org_has_admin(uuid), public.is_staff(uuid)
  from public, anon, authenticated;

-- 4) Fonctions de droits utilisées par les règles d'accès : réservées aux comptes connectés
--    (elles ne renseignent que sur les droits de la personne connectée elle-même).
revoke execute on function public.has_perm(uuid, text), public.is_fi_admin(uuid), public.is_fi_leader(uuid),
  public.is_org_member(uuid), public.current_fi_role(uuid), public.my_permissions(uuid),
  public.can_see_members(uuid), public.is_event_participant(uuid), public.try_uuid(text)
  from public, anon;
grant execute on function public.has_perm(uuid, text), public.is_fi_admin(uuid), public.is_fi_leader(uuid),
  public.is_org_member(uuid), public.current_fi_role(uuid), public.my_permissions(uuid),
  public.can_see_members(uuid), public.is_event_participant(uuid), public.try_uuid(text)
  to authenticated;

-- ════════════════ 007_documents.sql ════════════════
-- FI space V1 — 007 : documents (comptes rendus, guides, plannings…) importables et exportables.
-- Fichiers rangés dans le stockage privé « fi-documents » : <organization_id>/<document_id>/<nom du fichier>.
-- À appliquer APRÈS 006. Ré-exécutable.

-- 1) Nouvelle permission « Gérer les documents », donnée par défaut aux responsables FI.
alter table public.org_roles drop constraint if exists org_roles_perms;
alter table public.org_roles add constraint org_roles_perms check (permissions <@ array['administrator','manage_members',
  'manage_attendance','manage_followups','manage_events','manage_tasks','view_all_events','view_stats','send_reminders',
  'manage_documents']::text[]);

create or replace function public.create_default_roles(target_org uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.org_roles (organization_id, name, color, position, permissions, system_key) values
    (target_org, 'Administrateur', '#d9932b', 40, array['administrator'], 'admin'),
    (target_org, 'Responsable FI', '#0f7a55', 30, array['manage_members','manage_attendance','manage_followups',
      'manage_events','manage_tasks','view_all_events','view_stats','send_reminders','manage_documents'], 'fi_leader'),
    (target_org, 'Responsable adjoint', '#1798a8', 20, array['view_all_events'], 'deputy'),
    (target_org, 'Membre', '#8a918b', 10, '{}', 'member')
  on conflict do nothing;
end $$;
revoke execute on function public.create_default_roles(uuid) from public, anon, authenticated;

update public.org_roles set permissions = array_append(permissions, 'manage_documents')
  where system_key = 'fi_leader' and not ('manage_documents' = any(permissions));

-- 2) Table des documents.
create table if not exists public.fi_documents (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  title text not null,
  category text not null default 'autre',
  description text,
  doc_date date,
  audience text not null default 'team',
  file_path text,
  file_name text,
  mime_type text,
  size_bytes integer,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint fi_documents_category check (category in ('compte_rendu', 'guide', 'planning', 'formation', 'autre')),
  constraint fi_documents_audience check (audience in ('team', 'all')),
  constraint fi_documents_len check (char_length(title) between 1 and 120 and char_length(coalesce(description, '')) <= 200
    and char_length(coalesce(file_name, '')) <= 160),
  constraint fi_documents_size check (size_bytes is null or size_bytes between 0 and 10485760),
  constraint fi_documents_path check (file_path is null or file_path like organization_id::text || '/' || id::text || '/%')
);
create index if not exists fi_documents_org_idx on public.fi_documents(organization_id, doc_date desc nulls last);
alter table public.fi_documents enable row level security;

drop trigger if exists fi_documents_stamp on public.fi_documents;
create trigger fi_documents_stamp before insert on public.fi_documents
  for each row execute function public.stamp_author();

-- Lecture : « tout le monde » = tous les comptes de la FI ; « équipe » = ceux qui voient tous les événements
-- ou gèrent les documents.
create or replace function public.can_read_document_row(target_org uuid, doc_audience text)
returns boolean language sql stable security definer set search_path = public
as $$
  select public.has_perm(target_org, 'manage_documents') or public.has_perm(target_org, 'view_all_events')
         or (doc_audience = 'all' and public.is_org_member(target_org))
$$;
revoke execute on function public.can_read_document_row(uuid, text) from public, anon;
grant execute on function public.can_read_document_row(uuid, text) to authenticated;

drop policy if exists "read documents" on public.fi_documents;
create policy "read documents" on public.fi_documents for select to authenticated
  using (public.can_read_document_row(organization_id, audience));
drop policy if exists "manage documents insert" on public.fi_documents;
create policy "manage documents insert" on public.fi_documents for insert to authenticated
  with check (public.has_perm(organization_id, 'manage_documents'));
drop policy if exists "manage documents update" on public.fi_documents;
create policy "manage documents update" on public.fi_documents for update to authenticated
  using (public.has_perm(organization_id, 'manage_documents')) with check (public.has_perm(organization_id, 'manage_documents'));
drop policy if exists "manage documents delete" on public.fi_documents;
create policy "manage documents delete" on public.fi_documents for delete to authenticated
  using (public.has_perm(organization_id, 'manage_documents'));

-- 3) Stockage privé des fichiers (10 Mo maximum par fichier).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fi-documents', 'fi-documents', false, 10485760, array[
  'application/pdf', 'application/msword', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'application/vnd.ms-excel', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'application/vnd.ms-powerpoint', 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'application/vnd.oasis.opendocument.text', 'application/vnd.oasis.opendocument.spreadsheet',
  'text/plain', 'text/markdown', 'text/csv', 'image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Un fichier n'est lisible que par ceux qui peuvent lire la fiche du document correspondante.
create or replace function public.can_read_document_file(object_name text)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.fi_documents d
                 where d.file_path = object_name and public.can_read_document_row(d.organization_id, d.audience))
$$;
revoke execute on function public.can_read_document_file(text) from public, anon;
grant execute on function public.can_read_document_file(text) to authenticated;

drop policy if exists "fi read documents files" on storage.objects;
create policy "fi read documents files" on storage.objects for select to authenticated
  using (bucket_id = 'fi-documents' and public.can_read_document_file(name));
drop policy if exists "fi add documents files" on storage.objects;
create policy "fi add documents files" on storage.objects for insert to authenticated
  with check (bucket_id = 'fi-documents' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_documents'));
drop policy if exists "fi replace documents files" on storage.objects;
create policy "fi replace documents files" on storage.objects for update to authenticated
  using (bucket_id = 'fi-documents' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_documents'))
  with check (bucket_id = 'fi-documents' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_documents'));
drop policy if exists "fi delete documents files" on storage.objects;
create policy "fi delete documents files" on storage.objects for delete to authenticated
  using (bucket_id = 'fi-documents' and public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_documents'));

grant select, insert, update, delete on public.fi_documents to authenticated;
revoke all on public.fi_documents from anon;

-- ════════════════ 008_services_guide.sql ════════════════
-- FI space — 008 : types d'activités, programmation des services (conduite de prière, conduite du temps de FI…)
-- avec confirmation, comptes rendus rattachés au planning, guide de la FI modifiable, agenda enrichi.
-- À appliquer APRÈS 007. Ré-exécutable.

-- 1) Type d'activité et date de dernière modification des événements (l'agenda abonné voit les changements).
alter table public.fi_events add column if not exists kind text not null default 'rencontre';
alter table public.fi_events drop constraint if exists fi_events_kind;
alter table public.fi_events add constraint fi_events_kind
  check (kind in ('rencontre', 'priere', 'jeune', 'sortie', 'bilan', 'formation', 'autre'));
alter table public.fi_events add column if not exists updated_at timestamptz not null default now();

create or replace function public.touch_updated_at()
returns trigger language plpgsql set search_path = public
as $$ begin new.updated_at := now(); return new; end $$;
revoke execute on function public.touch_updated_at() from public, anon, authenticated;
drop trigger if exists fi_events_touch on public.fi_events;
create trigger fi_events_touch before update on public.fi_events for each row execute function public.touch_updated_at();

-- 2) Lecture d'un événement : mêmes règles que la politique « read events ».
create or replace function public.can_read_event(target_event uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.fi_events e
                 where e.id = target_event
                   and (public.has_perm(e.organization_id, 'view_all_events') or public.has_perm(e.organization_id, 'manage_events')
                        or (public.is_org_member(e.organization_id)
                            and (e.audience = 'all' or (e.audience = 'selected' and public.is_event_participant(e.id))))))
$$;
revoke execute on function public.can_read_event(uuid) from public, anon;
grant execute on function public.can_read_event(uuid) to authenticated;

-- 3) Services d'une rencontre : qui conduit la prière, le temps de FI, la louange, l'accueil…
create table if not exists public.event_services (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  event_id uuid not null references public.fi_events(id) on delete cascade,
  service text not null default 'conduite_priere',
  label text,
  assigned_to uuid references auth.users(id) on delete set null,
  assignee_name text,
  status text not null default 'pending',
  note text,
  responded_at timestamptz,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint event_services_kind check (service in ('conduite_priere', 'conduite_fi', 'louange', 'partage', 'accueil', 'autre')),
  constraint event_services_status check (status in ('pending', 'confirmed', 'declined')),
  constraint event_services_len check (char_length(coalesce(label, '')) <= 60 and char_length(coalesce(assignee_name, '')) <= 80
    and char_length(coalesce(note, '')) <= 200)
);
create index if not exists event_services_event_idx on public.event_services(event_id);
create index if not exists event_services_user_idx on public.event_services(assigned_to) where assigned_to is not null;
alter table public.event_services enable row level security;

-- Cohérence et garde-fous :
--  · l'événement et la personne doivent appartenir à la même FI ;
--  · le nom affiché suit le compte choisi ;
--  · sans « gérer le planning », on peut seulement : confirmer / décliner / se retirer de son service,
--    ou se proposer pour un service libre (il est alors confirmé d'office).
create or replace function public.guard_event_service()
returns trigger language plpgsql security definer set search_path = public
as $$
declare me uuid := auth.uid(); manager boolean;
begin
  if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id) then
    raise exception 'Rencontre hors de cette organisation';
  end if;
  manager := me is null or public.has_perm(new.organization_id, 'manage_events');

  if tg_op = 'UPDATE' and not manager then
    if new.organization_id is distinct from old.organization_id or new.event_id is distinct from old.event_id
       or new.service is distinct from old.service or new.label is distinct from old.label
       or new.created_by is distinct from old.created_by or new.created_at is distinct from old.created_at then
      raise exception 'Seuls les responsables du planning peuvent modifier ce service';
    end if;
    if old.assigned_to = me then
      if new.assigned_to is null then               -- se retirer : le service redevient libre
        new.assignee_name := null; new.status := 'pending'; new.responded_at := null;
      elsif new.assigned_to = me and new.status in ('confirmed', 'declined') then
        new.responded_at := now();
      else
        raise exception 'Vous pouvez seulement confirmer, décliner ou vous retirer de votre service';
      end if;
    elsif old.assigned_to is null and old.assignee_name is null and new.assigned_to = me then
      new.status := 'confirmed'; new.responded_at := now();   -- se proposer pour un service libre
    else
      raise exception 'Ce service est déjà attribué à une autre personne';
    end if;
  end if;

  if new.assigned_to is not null then
    if (tg_op = 'INSERT' or new.assigned_to is distinct from old.assigned_to) then
      if not public.is_org_user(new.organization_id, new.assigned_to) then
        raise exception 'Le service doit être confié à un compte actif de cette organisation';
      end if;
      if manager and new.assigned_to is distinct from me then
        new.status := 'pending'; new.responded_at := null;    -- une nouvelle personne doit confirmer
      end if;
    end if;
    select ur.display_name into new.assignee_name from public.user_roles ur
      where ur.user_id = new.assigned_to and ur.organization_id = new.organization_id;
  end if;
  if tg_op = 'UPDATE' then new.updated_at := now(); end if;
  return new;
end $$;
revoke execute on function public.guard_event_service() from public, anon, authenticated;
drop trigger if exists event_services_guard on public.event_services;
create trigger event_services_guard before insert or update on public.event_services
  for each row execute function public.guard_event_service();
drop trigger if exists event_services_stamp on public.event_services;
create trigger event_services_stamp before insert on public.event_services
  for each row execute function public.stamp_author();

drop policy if exists "read services" on public.event_services;
create policy "read services" on public.event_services for select to authenticated
  using (public.can_read_event(event_id));
drop policy if exists "manage services insert" on public.event_services;
create policy "manage services insert" on public.event_services for insert to authenticated
  with check (public.has_perm(organization_id, 'manage_events'));
drop policy if exists "manage services delete" on public.event_services;
create policy "manage services delete" on public.event_services for delete to authenticated
  using (public.has_perm(organization_id, 'manage_events'));
drop policy if exists "update services" on public.event_services;
create policy "update services" on public.event_services for update to authenticated
  using (public.has_perm(organization_id, 'manage_events')
         or (public.can_read_event(event_id) and public.is_org_member(organization_id)
             and (assigned_to = (select auth.uid()) or (assigned_to is null and assignee_name is null))))
  with check (public.has_perm(organization_id, 'manage_events')
              or assigned_to = (select auth.uid()) or (assigned_to is null and assignee_name is null));

grant select, insert, update, delete on public.event_services to authenticated;
revoke all on public.event_services from anon;

-- 4) Documents : rattachement à une date du planning et compte rendu rédigé directement dans l'application.
alter table public.fi_documents add column if not exists event_id uuid references public.fi_events(id) on delete set null;
alter table public.fi_documents add column if not exists body text;
alter table public.fi_documents drop constraint if exists fi_documents_body;
alter table public.fi_documents add constraint fi_documents_body check (char_length(coalesce(body, '')) <= 50000);
create index if not exists fi_documents_event_idx on public.fi_documents(event_id) where event_id is not null;

create or replace function public.check_document_event()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.event_id is not null and not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id) then
    raise exception 'Rencontre hors de cette organisation';
  end if;
  return new;
end $$;
revoke execute on function public.check_document_event() from public, anon, authenticated;
drop trigger if exists fi_documents_event on public.fi_documents;
create trigger fi_documents_event before insert or update on public.fi_documents
  for each row execute function public.check_document_event();

-- 5) Guide de la FI (but de l'application, fonctionnement des temps de prière, de la famille d'impact…).
create table if not exists public.fi_guide (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  slug text not null,
  title text not null,
  body text not null default '',
  position integer not null default 0,
  updated_by uuid default auth.uid() references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  unique (organization_id, slug),
  constraint fi_guide_len check (slug ~ '^[a-z0-9-]{1,40}$' and char_length(title) between 1 and 80 and char_length(body) <= 20000)
);
alter table public.fi_guide enable row level security;
create or replace function public.stamp_guide()
returns trigger language plpgsql set search_path = public
as $$ begin new.updated_at := now(); if auth.uid() is not null then new.updated_by := auth.uid(); end if; return new; end $$;
revoke execute on function public.stamp_guide() from public, anon, authenticated;
drop trigger if exists fi_guide_stamp on public.fi_guide;
create trigger fi_guide_stamp before insert or update on public.fi_guide for each row execute function public.stamp_guide();

drop policy if exists "read guide" on public.fi_guide;
create policy "read guide" on public.fi_guide for select to authenticated
  using (public.is_org_member(organization_id));
drop policy if exists "manage guide" on public.fi_guide;
create policy "manage guide" on public.fi_guide for all to authenticated
  using (public.has_perm(organization_id, 'manage_documents')) with check (public.has_perm(organization_id, 'manage_documents'));
grant select, insert, update, delete on public.fi_guide to authenticated;
revoke all on public.fi_guide from anon;

-- 6) Journal des rappels : nouveaux types (demande de confirmation, service à assurer).
alter table public.reminder_log drop constraint if exists reminder_log_kind_check;
alter table public.reminder_log add constraint reminder_log_kind_check
  check (kind in ('event', 'task', 'followup', 'digest', 'manual', 'test', 'service_ask', 'service_due'));

-- Libellé lisible d'un service (utilisé par l'agenda).
create or replace function public.service_label(svc text, lbl text)
returns text language sql immutable set search_path = public
as $$
  select coalesce(nullif(lbl, ''), case svc when 'conduite_priere' then 'Conduite de la prière' when 'conduite_fi' then 'Conduite du temps de FI'
    when 'louange' then 'Louange' when 'partage' then 'Temps de partage' when 'accueil' then 'Accueil' else 'Service' end)
$$;

-- 7) Flux d'agenda : type, date de modification, programme des services et service de la personne abonnée.
drop function if exists public.calendar_feed_events(uuid);
create function public.calendar_feed_events(feed_token uuid)
returns table (id uuid, title text, starts_at timestamptz, ends_at timestamptz, location text, notes text, org_name text,
               kind text, updated_at timestamptz, services text, my_service text)
language sql stable security definer set search_path = public
as $$
  with holder as (
    select ct.user_id, ct.organization_id from public.calendar_tokens ct
    join public.user_roles ur on ur.user_id = ct.user_id and ur.organization_id = ct.organization_id and ur.active
    where ct.token = feed_token
  ), perms as (
    select coalesce(array_agg(distinct p), '{}') as list from holder h
    join public.account_roles ar on ar.user_id = h.user_id and ar.organization_id = h.organization_id
    join public.org_roles r on r.id = ar.role_id
    cross join lateral unnest(r.permissions) p
  )
  select e.id, e.title, e.starts_at, e.ends_at, e.location, e.notes, o.name, e.kind,
         greatest(e.updated_at, coalesce((select max(s.updated_at) from public.event_services s where s.event_id = e.id), e.updated_at)),
         (select string_agg(public.service_label(s.service, s.label) || ' : ' || coalesce(s.assignee_name, 'à pourvoir')
                            || case s.status when 'confirmed' then ' (confirmé)' when 'declined' then ' (indisponible)' else '' end,
                            E'\n' order by s.created_at)
            from public.event_services s where s.event_id = e.id),
         (select string_agg(public.service_label(s.service, s.label), ', ') from public.event_services s
            where s.event_id = e.id and s.assigned_to = h.user_id and s.status <> 'declined')
  from holder h
  join public.fi_events e on e.organization_id = h.organization_id
  join public.organizations o on o.id = h.organization_id
  cross join perms
  where e.starts_at >= now() - interval '30 days' and e.starts_at <= now() + interval '365 days'
    and ( perms.list && array['administrator','view_all_events','manage_events']
          or e.audience = 'all'
          or (e.audience = 'selected' and exists (
                select 1 from public.event_participants ep join public.fi_members m on m.id = ep.member_id
                where ep.event_id = e.id and m.user_id = h.user_id)) )
  order by e.starts_at
$$;
revoke execute on function public.calendar_feed_events(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.calendar_feed_events(uuid) to service_role;
  end if;
end $$;

-- 8) Mises à jour en direct dans l'application (Supabase Realtime, filtré par les mêmes règles RLS).
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['fi_events', 'event_services', 'tasks', 'fi_documents'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- ════════════════ 009_chants_souvenirs_notifications.sql ════════════════
-- FI space — 009 : répertoire de chants et listes par date, souvenirs (photos / vidéos), fiches des comptes rendus,
-- tâches récurrentes, notifications par appareil. À appliquer APRÈS 008. Ré-exécutable.
-- Les secrets (clé privée des notifications, secret du planificateur) ne sont PAS dans ce fichier :
-- ils sont rangés dans le coffre Supabase (Vault) — voir MISE-EN-SERVICE.md.

-- 1) Nouvelles permissions : « Gérer les chants » et « Modérer les souvenirs » (données aux responsables FI).
alter table public.org_roles drop constraint if exists org_roles_perms;
alter table public.org_roles add constraint org_roles_perms check (permissions <@ array['administrator','manage_members',
  'manage_attendance','manage_followups','manage_events','manage_tasks','view_all_events','view_stats','send_reminders',
  'manage_documents','manage_worship','manage_moments']::text[]);

create or replace function public.create_default_roles(target_org uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.org_roles (organization_id, name, color, position, permissions, system_key) values
    (target_org, 'Administrateur', '#d9932b', 40, array['administrator'], 'admin'),
    (target_org, 'Responsable FI', '#0f7a55', 30, array['manage_members','manage_attendance','manage_followups',
      'manage_events','manage_tasks','view_all_events','view_stats','send_reminders','manage_documents','manage_worship','manage_moments'], 'fi_leader'),
    (target_org, 'Responsable adjoint', '#1798a8', 20, array['view_all_events'], 'deputy'),
    (target_org, 'Membre', '#8a918b', 10, '{}', 'member')
  on conflict do nothing;
end $$;
revoke execute on function public.create_default_roles(uuid) from public, anon, authenticated;
update public.org_roles set permissions = permissions || array['manage_worship']
  where system_key = 'fi_leader' and not ('manage_worship' = any(permissions));
update public.org_roles set permissions = permissions || array['manage_moments']
  where system_key = 'fi_leader' and not ('manage_moments' = any(permissions));

-- 2) Répertoire de chants (paroles saisies par la FI, liens vers les enregistrements).
create table if not exists public.fi_songs (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  title text not null,
  artist text,
  song_key text,
  themes text[] not null default '{}',
  link text,
  lyrics text,
  notes text,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint fi_songs_len check (char_length(title) between 1 and 120 and char_length(coalesce(artist, '')) <= 120
    and char_length(coalesce(song_key, '')) <= 12 and char_length(coalesce(lyrics, '')) <= 20000 and char_length(coalesce(notes, '')) <= 500
    and coalesce(array_length(themes, 1), 0) <= 10),
  constraint fi_songs_link check (link is null or (link ~ '^https://' and char_length(link) <= 500))
);
create index if not exists fi_songs_org_idx on public.fi_songs(organization_id, title);
alter table public.fi_songs enable row level security;
drop trigger if exists fi_songs_stamp on public.fi_songs;
create trigger fi_songs_stamp before insert on public.fi_songs for each row execute function public.stamp_author();
drop trigger if exists fi_songs_touch on public.fi_songs;
create trigger fi_songs_touch before update on public.fi_songs for each row execute function public.touch_updated_at();

drop policy if exists "read songs" on public.fi_songs;
create policy "read songs" on public.fi_songs for select to authenticated using (public.is_org_member(organization_id));
drop policy if exists "manage songs" on public.fi_songs;
create policy "manage songs" on public.fi_songs for all to authenticated
  using (public.has_perm(organization_id, 'manage_worship')) with check (public.has_perm(organization_id, 'manage_worship'));
grant select, insert, update, delete on public.fi_songs to authenticated;
revoke all on public.fi_songs from anon;

-- Liste de chants d'une date. Modifiable par « Gérer les chants » ou par la personne qui conduit la louange / le temps de FI ce jour-là.
create table if not exists public.event_songs (
  event_id uuid not null references public.fi_events(id) on delete cascade,
  song_id uuid not null references public.fi_songs(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  position integer not null default 0,
  primary key (event_id, song_id)
);
alter table public.event_songs enable row level security;

create or replace function public.can_edit_setlist(target_event uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.fi_events e where e.id = target_event
                   and (public.has_perm(e.organization_id, 'manage_worship')
                        or exists (select 1 from public.event_services s
                                   where s.event_id = e.id and s.assigned_to = (select auth.uid())
                                     and s.service in ('louange', 'conduite_fi') and s.status <> 'declined'
                                     and public.is_org_member(e.organization_id))))
$$;
revoke execute on function public.can_edit_setlist(uuid) from public, anon;
grant execute on function public.can_edit_setlist(uuid) to authenticated;

create or replace function public.check_event_song()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id)
     or not exists (select 1 from public.fi_songs s where s.id = new.song_id and s.organization_id = new.organization_id) then
    raise exception 'Chant ou rencontre hors de cette organisation';
  end if;
  return new;
end $$;
revoke execute on function public.check_event_song() from public, anon, authenticated;
drop trigger if exists event_songs_check on public.event_songs;
create trigger event_songs_check before insert or update on public.event_songs for each row execute function public.check_event_song();

drop policy if exists "read setlists" on public.event_songs;
create policy "read setlists" on public.event_songs for select to authenticated using (public.can_read_event(event_id));
drop policy if exists "edit setlists" on public.event_songs;
create policy "edit setlists" on public.event_songs for all to authenticated
  using (public.can_edit_setlist(event_id)) with check (public.can_edit_setlist(event_id));
grant select, insert, update, delete on public.event_songs to authenticated;
revoke all on public.event_songs from anon;

-- 3) Souvenirs : moments partagés avec photos et vidéos (stockage privé « fi-moments »).
create table if not exists public.fi_moments (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  title text not null,
  description text,
  moment_date date not null default current_date,
  event_id uuid references public.fi_events(id) on delete set null,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint fi_moments_len check (char_length(title) between 1 and 120 and char_length(coalesce(description, '')) <= 1000)
);
create index if not exists fi_moments_org_idx on public.fi_moments(organization_id, moment_date desc);
alter table public.fi_moments enable row level security;

create table if not exists public.fi_moment_media (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  moment_id uuid not null references public.fi_moments(id) on delete cascade,
  file_path text not null unique,
  mime_type text not null,
  size_bytes integer,
  created_by uuid default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint fi_moment_media_type check (mime_type in ('image/jpeg', 'image/png', 'image/webp', 'image/gif', 'video/mp4', 'video/quicktime', 'video/webm')),
  constraint fi_moment_media_size check (size_bytes is null or size_bytes between 0 and 52428800),
  constraint fi_moment_media_path check (file_path like organization_id::text || '/' || moment_id::text || '/%')
);
create index if not exists fi_moment_media_moment_idx on public.fi_moment_media(moment_id);
alter table public.fi_moment_media enable row level security;

create or replace function public.stamp_owner()
returns trigger language plpgsql set search_path = public
as $$ begin if auth.uid() is not null then new.created_by := auth.uid(); end if; return new; end $$;
revoke execute on function public.stamp_owner() from public, anon, authenticated;
drop trigger if exists fi_moments_stamp on public.fi_moments;
create trigger fi_moments_stamp before insert on public.fi_moments for each row execute function public.stamp_owner();
drop trigger if exists fi_moment_media_stamp on public.fi_moment_media;
create trigger fi_moment_media_stamp before insert on public.fi_moment_media for each row execute function public.stamp_owner();

create or replace function public.check_moment_refs()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if tg_table_name = 'fi_moments' then
    if new.event_id is not null and not exists (select 1 from public.fi_events e where e.id = new.event_id and e.organization_id = new.organization_id) then
      raise exception 'Rencontre hors de cette organisation';
    end if;
  elsif not exists (select 1 from public.fi_moments m where m.id = new.moment_id and m.organization_id = new.organization_id) then
    raise exception 'Souvenir hors de cette organisation';
  end if;
  return new;
end $$;
revoke execute on function public.check_moment_refs() from public, anon, authenticated;
drop trigger if exists fi_moments_refs on public.fi_moments;
create trigger fi_moments_refs before insert or update on public.fi_moments for each row execute function public.check_moment_refs();
drop trigger if exists fi_moment_media_refs on public.fi_moment_media;
create trigger fi_moment_media_refs before insert or update on public.fi_moment_media for each row execute function public.check_moment_refs();

-- Tout le monde dans la FI voit et partage ; chacun modifie ses propres souvenirs ; « Modérer les souvenirs » peut tout retirer.
drop policy if exists "read moments" on public.fi_moments;
create policy "read moments" on public.fi_moments for select to authenticated using (public.is_org_member(organization_id));
drop policy if exists "add moments" on public.fi_moments;
create policy "add moments" on public.fi_moments for insert to authenticated with check (public.is_org_member(organization_id));
drop policy if exists "edit own moments" on public.fi_moments;
create policy "edit own moments" on public.fi_moments for update to authenticated
  using (public.is_org_member(organization_id) and (created_by = (select auth.uid()) or public.has_perm(organization_id, 'manage_moments')))
  with check (public.is_org_member(organization_id));
drop policy if exists "delete moments" on public.fi_moments;
create policy "delete moments" on public.fi_moments for delete to authenticated
  using (created_by = (select auth.uid()) and public.is_org_member(organization_id) or public.has_perm(organization_id, 'manage_moments'));

drop policy if exists "read moment media" on public.fi_moment_media;
create policy "read moment media" on public.fi_moment_media for select to authenticated using (public.is_org_member(organization_id));
drop policy if exists "add moment media" on public.fi_moment_media;
create policy "add moment media" on public.fi_moment_media for insert to authenticated
  with check (public.is_org_member(organization_id) and exists (select 1 from public.fi_moments m where m.id = moment_id
              and (m.created_by = (select auth.uid()) or public.has_perm(m.organization_id, 'manage_moments'))));
drop policy if exists "delete moment media" on public.fi_moment_media;
create policy "delete moment media" on public.fi_moment_media for delete to authenticated
  using (created_by = (select auth.uid()) and public.is_org_member(organization_id) or public.has_perm(organization_id, 'manage_moments'));
grant select, insert, update, delete on public.fi_moments, public.fi_moment_media to authenticated;
revoke all on public.fi_moments, public.fi_moment_media from anon;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fi-moments', 'fi-moments', false, 52428800, array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'video/mp4', 'video/quicktime', 'video/webm'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create or replace function public.can_add_moment_file(object_name text)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.fi_moments m
                 where m.organization_id = public.try_uuid((storage.foldername(object_name))[1])
                   and m.id = public.try_uuid((storage.foldername(object_name))[2])
                   and public.is_org_member(m.organization_id)
                   and (m.created_by = (select auth.uid()) or public.has_perm(m.organization_id, 'manage_moments')))
$$;
create or replace function public.can_read_moment_file(object_name text)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.fi_moment_media x where x.file_path = object_name and public.is_org_member(x.organization_id))
$$;
revoke execute on function public.can_add_moment_file(text), public.can_read_moment_file(text) from public, anon;
grant execute on function public.can_add_moment_file(text), public.can_read_moment_file(text) to authenticated;

drop policy if exists "fi read moment files" on storage.objects;
create policy "fi read moment files" on storage.objects for select to authenticated
  using (bucket_id = 'fi-moments' and public.can_read_moment_file(name));
drop policy if exists "fi add moment files" on storage.objects;
create policy "fi add moment files" on storage.objects for insert to authenticated
  with check (bucket_id = 'fi-moments' and public.can_add_moment_file(name));
drop policy if exists "fi delete moment files" on storage.objects;
create policy "fi delete moment files" on storage.objects for delete to authenticated
  using (bucket_id = 'fi-moments' and (owner = (select auth.uid())
         or public.has_perm(public.try_uuid((storage.foldername(name))[1]), 'manage_moments')));

-- 4) Comptes rendus : importés en Word / PDF ; le texte extrait sert à la recherche et aux fiches (flash cards).
alter table public.fi_documents add column if not exists cards jsonb not null default '[]'::jsonb;
alter table public.fi_documents drop constraint if exists fi_documents_cards;
alter table public.fi_documents add constraint fi_documents_cards
  check (jsonb_typeof(cards) = 'array' and jsonb_array_length(cards) <= 150 and pg_column_size(cards) <= 200000);

-- 5) Tâches récurrentes : quand une tâche récurrente est terminée, la suivante est créée automatiquement.
alter table public.tasks add column if not exists recurrence text;
alter table public.tasks drop constraint if exists tasks_recurrence;
alter table public.tasks add constraint tasks_recurrence check (recurrence is null or recurrence in ('weekly', 'biweekly', 'monthly'));

create or replace function public.spawn_recurring_task()
returns trigger language plpgsql security definer set search_path = public
as $$
declare next_due date;
begin
  if new.status = 'done' and old.status is distinct from 'done' and new.recurrence is not null then
    next_due := coalesce(new.due_at, current_date) + case new.recurrence when 'weekly' then interval '7 days'
                  when 'biweekly' then interval '14 days' else interval '1 month' end;
    insert into public.tasks (organization_id, title, description, assigned_to, due_at, status, recurrence, created_by)
    values (new.organization_id, new.title, new.description,
            case when new.assigned_to is not null and public.is_org_user(new.organization_id, new.assigned_to) then new.assigned_to end,
            next_due, 'todo', new.recurrence, new.created_by);
    new.recurrence := null; -- la répétition passe à la nouvelle tâche
  end if;
  return new;
end $$;
revoke execute on function public.spawn_recurring_task() from public, anon, authenticated;
drop trigger if exists tasks_recurring on public.tasks;
create trigger tasks_recurring before update on public.tasks for each row execute function public.spawn_recurring_task();

-- Sans « gérer les tâches », on ne peut toujours changer que l'avancement de ses propres tâches (répétition comprise).
create or replace function public.guard_deputy_task_update()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is not null and not public.has_perm(old.organization_id, 'manage_tasks') then
    if old.assigned_to is distinct from (select auth.uid())
      or new.organization_id is distinct from old.organization_id
      or new.title is distinct from old.title
      or new.description is distinct from old.description
      or new.assigned_to is distinct from old.assigned_to
      or new.due_at is distinct from old.due_at
      or (new.recurrence is distinct from old.recurrence and not (new.status = 'done' and new.recurrence is null))
      or new.created_by is distinct from old.created_by
      or new.created_at is distinct from old.created_at then
      raise exception 'Vous ne pouvez modifier que l''avancement de vos propres tâches';
    end if;
  end if;
  return new;
end $$;

-- 6) Notifications sur chaque appareil (Web Push), avec des préférences propres à l'appareil.
create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth_key text not null,
  device_label text,
  prefs jsonb not null default '{"services": true, "events": true, "tasks": true, "documents": true, "moments": true}'::jsonb,
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  constraint push_len check (endpoint ~ '^https://' and char_length(endpoint) <= 1000 and char_length(p256dh) <= 200
    and char_length(auth_key) <= 100 and char_length(coalesce(device_label, '')) <= 60 and jsonb_typeof(prefs) = 'object')
);
alter table public.push_subscriptions enable row level security;
drop policy if exists "own devices" on public.push_subscriptions;
create policy "own devices" on public.push_subscriptions for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and public.is_org_member(organization_id));
grant select, insert, update, delete on public.push_subscriptions to authenticated;
revoke all on public.push_subscriptions from anon;

alter table public.reminder_log drop constraint if exists reminder_log_kind_check;
alter table public.reminder_log add constraint reminder_log_kind_check
  check (kind in ('event', 'task', 'followup', 'digest', 'manual', 'test', 'service_ask', 'service_due', 'service_new', 'moment', 'document'));

-- Lecture d'un secret du coffre, réservée aux fonctions serveur (clé service_role).
create or replace function public.server_secret(secret_name text)
returns text language sql stable security definer set search_path = public
as $$ select decrypted_secret from vault.decrypted_secrets where name = secret_name limit 1 $$;
revoke execute on function public.server_secret(text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.server_secret(text) to service_role;
  end if;
end $$;

-- 7) Mises à jour en direct pour les nouvelles tables.
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['fi_songs', 'event_songs', 'fi_moments', 'fi_moment_media'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- ════════════════ 010_planificateur.sql ════════════════
-- FI space — 010 : planificateur des rappels (toutes les heures à hh:05).
-- Prérequis (une seule fois, dans le coffre Supabase — jamais dans ce dépôt) :
--   select vault.create_secret('<secret aléatoire>', 'cron_secret');
--   select vault.create_secret('https://<projet>.supabase.co/functions/v1/send-reminders', 'reminders_url');
--   (+ 'vapid_public' / 'vapid_private' pour les notifications sur les appareils)
-- Le secret est lu au moment de l'appel : il n'apparaît ni ici ni dans la définition de la tâche planifiée.

create extension if not exists pg_cron;
create schema if not exists extensions;
create extension if not exists pg_net with schema extensions;

create or replace function public.run_reminders()
returns bigint language plpgsql security definer set search_path = public
as $$
declare url text; key text;
begin
  select decrypted_secret into url from vault.decrypted_secrets where name = 'reminders_url';
  select decrypted_secret into key from vault.decrypted_secrets where name = 'cron_secret';
  if url is null or key is null then return null; end if;
  return net.http_post(url := url, body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', key), timeout_milliseconds := 60000);
end $$;
revoke execute on function public.run_reminders() from public, anon, authenticated;

do $$
begin
  if exists (select 1 from cron.job where jobname = 'fi-space-rappels') then
    perform cron.unschedule('fi-space-rappels');
  end if;
  perform cron.schedule('fi-space-rappels', '5 * * * *', 'select public.run_reminders();');
end $$;

-- ════════════════ 011_priere_verset_dispos_accueil.sql ════════════════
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

commit;

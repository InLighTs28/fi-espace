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

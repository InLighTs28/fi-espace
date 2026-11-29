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

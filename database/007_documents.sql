-- FI Espace V1 — 007 : documents (comptes rendus, guides, plannings…) importables et exportables.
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

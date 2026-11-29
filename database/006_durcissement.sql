-- FI Espace V1 — 006 : durcissement suite à l'audit de sécurité Supabase. À appliquer APRÈS 005. Ré-exécutable.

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

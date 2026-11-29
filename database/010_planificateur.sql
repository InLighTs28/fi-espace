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

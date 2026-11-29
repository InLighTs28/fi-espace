// FI space — Edge Function « calendar-feed » : agenda personnel au format iCalendar (.ics).
// L'application Agenda du téléphone (iPhone, Android/Google Agenda, Outlook…) s'abonne à
//   https://<projet>.supabase.co/functions/v1/calendar-feed?token=<lien secret>
// et se met à jour toute seule. Le lien secret est propre à chaque compte (table calendar_tokens) ;
// il ne donne accès qu'aux événements que ce compte peut voir, et peut être renouvelé depuis « Mon compte ».
// Déploiement : supabase functions deploy calendar-feed --no-verify-jwt
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const text = (s: unknown) => String(s ?? "").replace(/\\/g, "\\\\").replace(/;/g, "\\;").replace(/,/g, "\\,").replace(/\r?\n/g, "\\n");
const stamp = (d: Date) => d.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
// Les lignes iCalendar ne doivent pas dépasser 75 octets : on replie les longues lignes.
const fold = (line: string) => {
  const out: string[] = [];
  let rest = line;
  while (new TextEncoder().encode(rest).length > 74) {
    let cut = 74;
    while (new TextEncoder().encode(rest.slice(0, cut)).length > 74) cut--;
    out.push(rest.slice(0, cut));
    rest = " " + rest.slice(cut);
  }
  out.push(rest);
  return out.join("\r\n");
};

Deno.serve(async (req) => {
  if (req.method !== "GET" && req.method !== "HEAD") return new Response("Méthode non autorisée", { status: 405 });
  const token = new URL(req.url).searchParams.get("token") ?? "";
  if (!UUID_RE.test(token)) return new Response("Lien d'agenda invalide", { status: 400 });

  const { data, error } = await admin.rpc("calendar_feed_events", { feed_token: token });
  if (error) return new Response("Agenda momentanément indisponible", { status: 503 });

  const events = (data ?? []) as Array<{ id: string; title: string; starts_at: string; ends_at: string | null; location: string | null; notes: string | null;
    org_name: string; kind: string | null; updated_at: string | null; services: string | null; my_service: string | null }>;
  const now = stamp(new Date());
  const KIND: Record<string, string> = { priere: "🙏 ", jeune: "🕊 ", sortie: "☀ ", bilan: "◔ ", formation: "📖 " };
  const site = Deno.env.get("SITE_URL") || "https://inlights28.github.io/fi-espace/";
  const lines = [
    "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//FI space//FR", "CALSCALE:GREGORIAN", "METHOD:PUBLISH",
    `X-WR-CALNAME:${text(events[0]?.org_name ?? "FI space")}`, "X-WR-TIMEZONE:Europe/Paris",
    // Demande aux agendas de revenir chercher les changements souvent (chaque application décide au final).
    "REFRESH-INTERVAL;VALUE=DURATION:PT15M", "X-PUBLISHED-TTL:PT15M",
  ];
  for (const e of events) {
    const start = new Date(e.starts_at);
    const end = e.ends_at ? new Date(e.ends_at) : new Date(+start + 90 * 60e3);
    const changed = e.updated_at ? new Date(e.updated_at) : new Date();
    // « ⭐ Vous : Conduite de la prière · FI — rencontre » quand la personne abonnée est programmée.
    const summary = `${e.my_service ? `⭐ Vous : ${e.my_service} · ` : ""}${KIND[e.kind ?? ""] ?? ""}${e.title}`;
    const desc = [e.notes, e.services ? `Programme :\n${e.services}` : "", `Détails et confirmation : ${site}`].filter(Boolean).join("\n\n");
    lines.push("BEGIN:VEVENT", `UID:${e.id}@fi-espace`, `DTSTAMP:${now}`, `LAST-MODIFIED:${stamp(changed)}`,
      `SEQUENCE:${Math.floor(+changed / 1000) - 1767225600}`, `DTSTART:${stamp(start)}`, `DTEND:${stamp(end)}`, `SUMMARY:${text(summary)}`);
    if (e.location) lines.push(`LOCATION:${text(e.location)}`);
    lines.push(`DESCRIPTION:${text(desc)}`);
    lines.push("BEGIN:VALARM", "ACTION:DISPLAY", `DESCRIPTION:${text(e.title)}`, "TRIGGER:-PT2H", "END:VALARM");
    if (e.my_service) lines.push("BEGIN:VALARM", "ACTION:DISPLAY", `DESCRIPTION:${text(`Demain : ${e.my_service} (${e.title})`)}`, "TRIGGER:-P1D", "END:VALARM");
    lines.push("END:VEVENT");
  }
  lines.push("END:VCALENDAR");

  // Lien inconnu ou révoqué : agenda vide (on ne révèle pas si le lien a existé).
  return new Response(lines.map(fold).join("\r\n") + "\r\n", {
    headers: { "Content-Type": "text/calendar; charset=utf-8", "Cache-Control": "private, max-age=300", "Content-Disposition": 'inline; filename="fi-espace.ics"' },
  });
});

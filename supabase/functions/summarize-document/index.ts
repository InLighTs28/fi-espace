// FI space — Edge Function « summarize-document » : synthèse d'un compte rendu en fiches par Claude (Anthropic).
// Facultatif : ne fonctionne que si une clé API Anthropic est rangée dans le coffre Supabase (« anthropic_api_key »)
// ou dans la variable d'environnement ANTHROPIC_API_KEY. Sans clé, l'appli garde ses fiches automatiques.
// Appel : POST { organization_id, document_id } avec la session de l'utilisateur (droit « Gérer les documents »).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import Anthropic from "npm:@anthropic-ai/sdk";
import { zodOutputFormat } from "npm:@anthropic-ai/sdk/helpers/zod";
import { z } from "npm:zod";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ALLOWED = (Deno.env.get("ALLOWED_ORIGINS") || "https://inlights28.github.io,https://localhost,capacitor://localhost,http://localhost:5317")
  .split(",").map((s) => s.trim().replace(/\/$/, "")).filter(Boolean);
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });

const CardsSchema = z.object({
  cards: z.array(z.object({
    t: z.enum(["bref", "section", "actions", "dates", "verset", "question"]),
    q: z.string(),
    a: z.string(),
  })),
});

const SYSTEM = `Tu aides une famille d'impact (petit groupe d'église) à retenir l'essentiel de ses comptes rendus.
À partir du compte rendu fourni, rédige des fiches de révision (flash cards) en français :
- 1 fiche « bref » : l'essentiel en 3 à 5 points ;
- des fiches « section » : une par thème important (titre court au recto, 2 à 5 points concis au verso) ;
- 1 fiche « actions » : qui fait quoi et pour quand, si le texte le précise ;
- 1 fiche « dates » si des dates ou horaires sont mentionnés ; 1 fiche « verset » si des versets sont cités ;
- 2 à 4 fiches « question » pour vérifier qu'on a retenu l'essentiel (question au recto, réponse au verso).
Au verso, utilise des lignes commençant par « - ». Reste fidèle au texte, n'invente rien, n'ajoute aucun détail personnel
ou spirituel qui n'y figure pas. 25 fiches au maximum.`;

function cors(origin: string | null): Record<string, string> {
  return {
    "Access-Control-Allow-Origin": origin && ALLOWED.includes(origin) ? origin : ALLOWED[0] ?? "",
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}

Deno.serve(async (req) => {
  const headers = cors(req.headers.get("Origin"));
  const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { ...headers, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers });
  if (req.method !== "POST") return reply(405, { error: "Méthode non autorisée" });

  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return reply(401, { error: "Connexion requise" });
  const asCaller = createClient(SUPABASE_URL, ANON_KEY, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const { data: who } = await asCaller.auth.getUser();
  if (!who?.user) return reply(401, { error: "Session invalide ou expirée" });

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return reply(400, { error: "Requête invalide" }); }
  const orgId = String(body.organization_id ?? "");
  const docId = String(body.document_id ?? "");
  if (!UUID_RE.test(orgId) || !UUID_RE.test(docId)) return reply(400, { error: "Requête invalide" });
  const { data: allowed } = await asCaller.rpc("has_perm", { target_org: orgId, perm: "manage_documents" });
  if (allowed !== true) return reply(403, { error: "Votre rôle ne permet pas de modifier les documents" });

  // Lecture avec les droits de l'appelant : uniquement un document de sa FI.
  const { data: doc } = await asCaller.from("fi_documents").select("id,title,body").eq("id", docId).eq("organization_id", orgId).single();
  if (!doc) return reply(404, { error: "Document introuvable" });
  if (!doc.body) return reply(422, { error: "Ce document n'a pas de texte lisible (importez-le en Word ou PDF)." });

  const { data: secret } = await admin.rpc("server_secret", { secret_name: "anthropic_api_key" });
  const apiKey = Deno.env.get("ANTHROPIC_API_KEY") || (typeof secret === "string" ? secret : "");
  if (!apiKey) return reply(412, { error: "Synthèse IA non configurée : ajoutez une clé API Anthropic dans le coffre Supabase (anthropic_api_key)." });

  const client = new Anthropic({ apiKey });
  try {
    const response = await client.messages.parse({
      model: "claude-opus-5-5",
      max_tokens: 16000,
      output_config: { effort: "medium", format: zodOutputFormat(CardsSchema) },
      system: SYSTEM,
      messages: [{ role: "user", content: `Titre : ${doc.title}\n\n<compte_rendu>\n${doc.body}\n</compte_rendu>` }],
    });
    if (response.stop_reason === "refusal") return reply(422, { error: "La synthèse a été refusée pour ce document : les fiches automatiques restent en place." });
    const cards = (response.parsed_output?.cards ?? [])
      .filter((c) => c.q.trim() && c.a.trim()).slice(0, 40)
      .map((c) => ({ t: c.t, q: c.q.slice(0, 200), a: c.a.slice(0, 1500) }));
    if (!cards.length) return reply(502, { error: "La synthèse n'a produit aucune fiche." });
    const { error } = await asCaller.from("fi_documents").update({ cards }).eq("id", docId).eq("organization_id", orgId);
    if (error) return reply(500, { error: "Enregistrement des fiches impossible" });
    return reply(200, { ok: true, cards: cards.length });
  } catch (e) {
    if (e instanceof Anthropic.AuthenticationError) return reply(502, { error: "Clé API Anthropic invalide." });
    if (e instanceof Anthropic.RateLimitError) return reply(429, { error: "Trop de demandes : réessayez dans une minute." });
    if (e instanceof Anthropic.APIError) return reply(502, { error: `Service IA indisponible (${e.status ?? "?"}).` });
    return reply(500, { error: "Erreur inattendue pendant la synthèse." });
  }
});

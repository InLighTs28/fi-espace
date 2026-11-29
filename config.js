// Configuration publique de FI space (projet Supabase « fi-espace », région Paris).
// Ces deux valeurs sont publiques par nature : la sécurité repose sur les règles d'accès (RLS) de la base.
// NE JAMAIS placer ici la clé « service_role » ni une clé « sb_secret_… » :
// l'application refuse de démarrer si une clé secrète est détectée.
window.FI_CONFIG = {
  supabaseUrl: 'https://smirrqljrcbxfwdeanov.supabase.co',
  supabaseAnonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InNtaXJycWxqcmNieGZ3ZGVhbm92Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTU5MDMwNTEsImV4cCI6MjExMTQ3OTA1MX0.T_-c0X2wc6LXcFKgAQRTrch112mcMPfYAmwc-nWSpa4',
  siteUrl: 'https://inlights28.github.io/fi-espace/',
  // Clé PUBLIQUE des notifications (Web Push). La clé privée correspondante reste dans le coffre Supabase.
  vapidPublicKey: 'BHgwteISGZU2703y0a_R_6RLHqehtIucK_wRilGWC3kvDZZpBj3dWPo69Qfrq-Q5fswIjgmcED9dBMlu8vv1voU'
};

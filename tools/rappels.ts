// Bilan trading : envoi des rappels quotidiens (notifications des plans de trading).
// À créer dans Supabase : Edge Functions > Deploy a new function > Via Editor, nom « rappels »,
// coller ce texte, puis Deploy. Ensuite, dans les réglages de la fonction, désactiver « Verify JWT ».
import { createClient } from 'npm:@supabase/supabase-js@2';
import { generateVAPIDKeys, generateRequestDetails } from 'npm:web-push-neo@0.1.2';

const APP = 'https://uriellelkmm.github.io/bilan/';

function cleServeur(): string {
  try {
    const k = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
    if (k && typeof k.default === 'string') return k.default;
  } catch (_) { /* clé au format classique */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
}
const db = createClient(Deno.env.get('SUPABASE_URL')!, cleServeur(), { auth: { persistSession: false, autoRefreshToken: false } });

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-cron, x-client-info',
  'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
};
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

type Config = { cron: string; vapid_public: string | null; vapid_private: string | null };
type Abo = { endpoint: string; p256dh: string; auth: string };

async function lireConfig(): Promise<Config> {
  const { data, error } = await db.from('push_config').select('cron, vapid_public, vapid_private').eq('id', 1).single();
  if (error) throw error;
  return data as Config;
}

// Crée les clés des notifications au premier passage (elles restent dans la base, jamais ailleurs).
async function config(): Promise<Config> {
  let c = await lireConfig();
  if (!c.vapid_public || !c.vapid_private) {
    const v = await generateVAPIDKeys();
    await db.from('push_config').update({ vapid_public: v.publicKey, vapid_private: v.privateKey }).eq('id', 1).is('vapid_public', null);
    c = await lireConfig();
  }
  return c;
}

async function envoyer(c: Config, a: Abo, titre: string, texte: string): Promise<number> {
  const d = await generateRequestDetails(
    { endpoint: a.endpoint, keys: { p256dh: a.p256dh, auth: a.auth } },
    JSON.stringify({ title: titre, body: texte, url: './#defis' }),
    { vapidDetails: { subject: APP, publicKey: c.vapid_public!, privateKey: c.vapid_private! }, TTL: 6 * 3600, urgency: 'normal' },
  );
  const r = await fetch(d.endpoint, { method: d.method, headers: d.headers, body: d.body });
  if (r.status === 404 || r.status === 410) await db.from('push_abos').delete().eq('endpoint', a.endpoint);
  return r.status;
}

async function envoyerTous(c: Config, abos: (Abo & { titre?: string; texte?: string })[], titre: string, texte: string) {
  let ok = 0;
  for (const a of abos) {
    try {
      const s = await envoyer(c, a, a.titre || titre, a.texte || texte);
      if (s >= 200 && s < 300) ok++;
      else console.log('envoi refusé', s, a.endpoint.slice(0, 40));
    } catch (e) { console.log('envoi impossible', String(e)); }
  }
  return ok;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    const c = await config();

    // Appel de la base, chaque heure
    if (req.headers.get('x-cron') === c.cron) {
      const { data, error } = await db.rpc('rappels_a_envoyer');
      if (error) throw error;
      const rows = (data || []) as (Abo & { titre: string; texte: string })[];
      const ok = await envoyerTous(c, rows, 'Votre plan du jour', '');
      await db.from('push_config').update({ dernier_passage: new Date().toISOString(), derniers_envois: ok }).eq('id', 1);
      return json({ envoyes: ok, total: rows.length });
    }

    // Test depuis l'appli : la personne connectée reçoit une notification sur ses appareils
    let corps: { test?: boolean } = {};
    try { corps = await req.json(); } catch (_) { /* pas de corps */ }
    const tok = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
    if (corps.test && tok) {
      const { data: u, error } = await db.auth.getUser(tok);
      if (error || !u || !u.user) return json({ error: 'Session expirée, reconnectez-vous.' }, 401);
      const { data: abos } = await db.from('push_abos').select('endpoint, p256dh, auth').eq('owner', u.user.id);
      const ok = await envoyerTous(c, (abos || []) as Abo[], 'Bilan trading', 'Test réussi : vos rappels fonctionnent.');
      return json({ envoyes: ok, total: (abos || []).length });
    }

    return json({ pret: !!c.vapid_public });
  } catch (e) {
    console.log('erreur', String(e && (e as Error).message || e));
    return json({ error: String(e && (e as Error).message || e) }, 500);
  }
});

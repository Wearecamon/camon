// ============================================================
//  SHOT IQ — Backend generazione domande (Claude Haiku 5.5)
// ============================================================
//
// Funzione serverless stile Vercel (cartella /api).
// Riceve { topic: "Basket NBA", codice: "1234" } e restituisce
//   { questions: [ { q: "...", a: "..." }, ... ] }
//
// Prima di chiamare l'AI chiede a Supabase (ai_sblocco, file
// supabase/33_sblocco_ai.sql) se chi gioca e' un cliente:
// tessera usata stasera oppure codice della serata. Se no
// risponde 403 { error: 'bloccato' } e l'app chiede il codice.
//
// ---- SETUP (nel weekend) -----------------------------------
// 1. Deploya questa cartella su Vercel (o Netlify/Cloudflare).
// 2. Imposta la variabile d'ambiente:  ANTHROPIC_API_KEY = sk-ant-...
// 3. Copia l'URL pubblico (es. https://camon.vercel.app/api/shotiq)
//    e incollalo in camon.html nella costante  SIQ_API_URL.
// ------------------------------------------------------------

const ANTHROPIC_URL = 'https://api.anthropic.com/v1/messages';
const MODEL = 'claude-haiku-5-5'; // veloce ed economico, perfetto per il trivia

// Supabase: stessi valori pubblici che stanno gia' in camon.html
const SUPABASE_URL = 'https://vbwttxfkyvbrmykwodqi.supabase.co';
const SUPABASE_KEY = 'sb_publishable_7iZyVXYEmYL6Ne1nf5R9Cg_gTgrMKWv';

// piccola cache in memoria: stesso argomento → niente nuova chiamata
// (su serverless dura finché l'istanza resta "calda"; per cache vera usa un DB/KV)
const cache = {};

// true se chi chiama e' un cliente di stasera (vedi ai_sblocco)
async function sbloccato(req, codice) {
  const headers = { 'Content-Type': 'application/json', apikey: SUPABASE_KEY };
  const auth = req.headers.authorization || '';
  if (auth.startsWith('Bearer ')) headers.Authorization = auth; // utente loggato
  const r = await fetch(SUPABASE_URL + '/rest/v1/rpc/ai_sblocco', {
    method: 'POST',
    headers: headers,
    body: JSON.stringify({ p_codice: codice || null })
  });
  if (!r.ok) return false;
  return (await r.json()) === true;
}

export default async function handler(req, res) {
  // CORS — permette alla web app di chiamare il backend
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
  if (req.method === 'OPTIONS') return res.status(200).end();
  if (req.method !== 'POST') return res.status(405).json({ error: 'Method not allowed' });

  try {
    const body = typeof req.body === 'string' ? JSON.parse(req.body) : (req.body || {});
    const topic = (body.topic || '').toString().trim().slice(0, 60);
    if (!topic) return res.status(400).json({ error: 'Topic mancante' });

    const codice = (body.codice || '').toString().trim().slice(0, 4);
    if (!(await sbloccato(req, codice))) return res.status(403).json({ error: 'bloccato' });

    // cache hit
    const cacheKey = topic.toLowerCase();
    if (cache[cacheKey]) return res.status(200).json({ questions: cache[cacheKey], cached: true });

    const apiKey = process.env.ANTHROPIC_API_KEY;
    if (!apiKey) return res.status(500).json({ error: 'API key non configurata sul server' });

    const prompt = `Genera esattamente 10 domande di trivia in ITALIANO sull'argomento: "${topic}".
Regole:
- Domande di difficoltà media, adatte a un gioco da bar tra amici.
- Ogni domanda deve avere UNA risposta breve e inequivocabile.
- Niente domande offensive o pericolose.
- Rispondi SOLO con un array JSON valido, senza testo aggiuntivo, in questo formato:
[{"q":"testo domanda","a":"risposta breve"}, ...]`;

    const aiRes = await fetch(ANTHROPIC_URL, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01'
      },
      body: JSON.stringify({
        model: MODEL,
        max_tokens: 2000,
        // domande semplici: senza ragionamento costa meno ed e' piu' veloce
        thinking: { type: 'disabled' },
        messages: [{ role: 'user', content: prompt }]
      })
    });

    if (!aiRes.ok) {
      const errTxt = await aiRes.text();
      return res.status(502).json({ error: 'Errore AI', detail: errTxt });
    }

    const data = await aiRes.json();
    const blocco = (data.content || []).find(function (b) { return b.type === 'text'; });
    const text = (blocco && blocco.text) || '';

    // estrai l'array JSON dalla risposta del modello
    let questions = [];
    try {
      const match = text.match(/\[[\s\S]*\]/);
      questions = JSON.parse(match ? match[0] : text);
    } catch (e) {
      return res.status(502).json({ error: 'Risposta AI non valida', raw: text });
    }

    // pulizia minima
    questions = questions
      .filter(function (it) { return it && it.q && it.a; })
      .map(function (it) { return { q: String(it.q), a: String(it.a) }; })
      .slice(0, 10);

    if (!questions.length) return res.status(502).json({ error: 'Nessuna domanda generata' });

    cache[cacheKey] = questions; // salva in cache
    return res.status(200).json({ questions: questions });
  } catch (e) {
    return res.status(500).json({ error: 'Errore interno', detail: String(e) });
  }
}

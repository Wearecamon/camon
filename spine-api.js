/* ============================================================
   CamOn · collegamento al server per gli spillatori
   Usato da spina.html, spine-simulatore.html, spine-staff.html.

   - Modalità vera: parla con Supabase (stesso progetto e stesso
     login dell'app camon.html).
   - Modalità prova (?demo nell'indirizzo, dentro spine-prova.html):
     le chiamate vanno alla pagina madre, che fa girare lo stesso
     SQL in un database finto dentro il browser.
   ============================================================ */
(function () {
  var SUPABASE_URL = 'https://vbwttxfkyvbrmykwodqi.supabase.co';
  var SUPABASE_KEY = 'sb_publishable_7iZyVXYEmYL6Ne1nf5R9Cg_gTgrMKWv';

  var qs = new URLSearchParams(location.search);
  var demo = qs.has('demo') && window.parent !== window;
  var come = qs.get('come') || '';            // in prova: chi sta usando la pagina

  var sbPromessa = null;
  function sb() {
    if (!sbPromessa) {
      sbPromessa = import('https://esm.sh/@supabase/supabase-js@2').then(function (m) {
        return m.createClient(SUPABASE_URL, SUPABASE_KEY, {
          auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: false }
        });
      });
    }
    return sbPromessa;
  }

  /* --- prova: messaggi alla pagina madre --- */
  var attese = {}, conta = 0;
  window.addEventListener('message', function (ev) {
    var m = ev.data || {};
    if (m.tipo !== 'spine-risposta' || !attese[m.id]) return;
    var a = attese[m.id]; delete attese[m.id];
    if (m.errore) a.ko(new Error(m.errore)); else a.ok(m.dati);
  });
  function chiediAllaMadre(fn, args, ruolo) {
    return new Promise(function (ok, ko) {
      var id = ++conta;
      attese[id] = { ok: ok, ko: ko };
      window.parent.postMessage({ tipo: 'spine-rpc', id: id, fn: fn, args: args || {}, ruolo: ruolo, come: come }, '*');
    });
  }

  /* ruolo: 'utente' = con il login di chi usa la pagina
            'dispositivo' = spillatore / totem (solo chiave pubblica) */
  async function rpc(fn, args, ruolo) {
    if (demo) return chiediAllaMadre(fn, args, ruolo || 'utente');
    if (ruolo === 'dispositivo') {
      var r = await fetch(SUPABASE_URL + '/rest/v1/rpc/' + fn, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', apikey: SUPABASE_KEY, Authorization: 'Bearer ' + SUPABASE_KEY },
        body: JSON.stringify(args || {})
      });
      var testo = await r.text();
      var d = testo ? JSON.parse(testo) : null;
      if (!r.ok) throw new Error((d && (d.message || d.hint)) || ('Errore ' + r.status));
      return d;
    }
    var c = await sb();
    var res = await c.rpc(fn, args || {});
    if (res.error) throw new Error(res.error.message);
    return res.data;
  }

  async function connesso() {
    if (demo) return come && come !== 'nessuno';
    var c = await sb();
    var s = await c.auth.getSession();
    return !!(s.data && s.data.session);
  }

  var MESSAGGI = {
    SPINA_SCONOSCIUTA:    'Questo spillatore non esiste. Riprova ad avvicinare il telefono.',
    SPINA_OFFLINE:        'Lo spillatore non è collegato in questo momento. Chiedi al banco.',
    SPINA_FUORI_SERVIZIO: 'Spillatore fermo. Chiedi al banco.',
    SPINA_FUSTO_VUOTO:    'Fusto finito: lo stiamo cambiando. Riprova tra qualche minuto o prova un\'altra spina.',
    SPINA_OCCUPATA:       'Qualcuno sta già usando questo spillatore. Aspetta qualche secondo.',
    ETA_DA_VERIFICARE:    'Prima volta? Passa dalla cassa con un documento: verifichiamo l\'età una volta sola.',
    BLOCCATO:             'Per stasera lo spillatore è in pausa per te. Passa dal banco.',
    LIMITE_ORA:           'Hai raggiunto il limite di drink per quest\'ora. Prenditi una pausa, ci vediamo tra poco.',
    SALDO_INSUFFICIENTE:  'Saldo insufficiente. Ricarica in cassa o al totem.',
    HAI_GIA_UNA_RICHIESTA:'Hai già una spillata in attesa su un altro spillatore.',
    NON_AUTENTICATO:      'Accedi a CamOn per spillare.',
    TESSERA_SCONOSCIUTA:  'Tessera non riconosciuta. Passa dalla cassa.',
    TESSERA_DISATTIVATA:  'Tessera disattivata. Passa dalla cassa.',
    TESSERA_GIA_COLLEGATA:'Questa tessera è già collegata a un altro account.',
    TESSERA_CON_CREDITO:  'Questa tessera ha del credito: per collegarla al tuo account passa dalla cassa.',
    TESSERA_DI_UN_ACCOUNT:'Questa tessera è collegata a un account: ricarica la persona, non la tessera.',
    DISPOSITIVO_NON_VALIDO:'Codice o chiave del dispositivo sbagliati.',
    SOLO_STAFF:           'Serve un account dello staff.',
    RICARICA_IN_CASSA:    'Per ora le ricariche si fanno in cassa o al totem.',
    NON_IN_ATTESA:        'Tempo scaduto: riavvicina il telefono o la tessera.',
    GIA_RIMBORSATA:       'Questa spillata è già stata rimborsata.',
    NIENTE_DA_RIMBORSARE: 'Niente da rimborsare (pagata al banco o non partita).',
    NON_TROVATA:          'Spillata non trovata.'
  };
  function messaggio(err) {
    var t = (err && err.message) || String(err || '');
    for (var k in MESSAGGI) if (t.indexOf(k) >= 0) return MESSAGGI[k];
    if (/Failed to fetch|NetworkError|Load failed/i.test(t)) return 'Connessione assente. Riprova tra un attimo.';
    return t;
  }
  function codice(err) {
    var t = (err && err.message) || String(err || '');
    for (var k in MESSAGGI) if (t.indexOf(k) >= 0) return k;
    return '';
  }
  function euro(c) {
    if (c == null) return '—';
    return '€ ' + (c / 100).toFixed(2).replace('.', ',');
  }

  window.SpineAPI = { rpc: rpc, connesso: connesso, messaggio: messaggio, codice: codice, euro: euro, demo: demo, come: come };
})();

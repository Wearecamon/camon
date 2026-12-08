// Prova di supabase/34_spillatori.sql su un Postgres locale (PGlite).
// Uso: cd supabase/demo && npm i @electric-sql/pglite@0.3 && node test-spillatori.mjs
import { db } from './carica.mjs';
const pg = await db(['demo/00_supabase_finto.sql','01_schema.sql','02_security_rls.sql','03_wallet_functions.sql','05_add_age.sql','07_staff_area.sql','17b_nfc_cards_table.sql','19_nfc_reset_completo.sql','20_nfc_totem_anon_grants.sql','34_spillatori.sql','34_spillatori.sql']);
const U='11111111-1111-1111-1111-111111111111', M='22222222-2222-2222-2222-222222222222', ST='33333333-3333-3333-3333-333333333333';
await pg.exec(`insert into auth.users(id,email) values ('${U}','cliente@x'),('${M}','minore@x'),('${ST}','staff@x');
 update public.profiles set first_name='Giulia', last_name='Rossi' where id='${U}';
 update public.profiles set first_name='Luca', last_name='Bianchi' where id='${M}';
 update public.profiles set first_name='Marco', is_staff=true where id='${ST}';
 update public.wallets set balance_cents=1200 where user_id='${U}';
 update public.wallets set balance_cents=2000 where user_id='${M}';`);
let ok=0, ko=0;
async function call(role, sub, fn, args=[]) {
  return pg.transaction(async tx => {
    await tx.exec(`set local role ${role}`);
    await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [sub||'']);
    const ph = args.map((_,i)=>'$'+(i+1)).join(',');
    const r = await tx.query(`select public.${fn}(${ph}) as r`, args);
    return r.rows[0].r;
  });
}
async function ok_(nome, p) { try { const r = await p; ok++; console.log('  ✓', nome, JSON.stringify(r)?.slice(0,140)); return r; } catch(e){ ko++; console.log('  ✗', nome, '→', e.message); } }
async function err_(nome, p, atteso) { try { const r = await p; ko++; console.log('  ✗', nome, 'doveva fallire, invece', JSON.stringify(r)?.slice(0,100)); } catch(e){ if (e.message.includes(atteso)) { ok++; console.log('  ✓', nome, '→', e.message); } else { ko++; console.log('  ✗', nome, 'errore sbagliato:', e.message); } } }
const K='prova-S1';

console.log('— buchi chiusi');
await err_('anon nfc_recharge', call('anon','', 'nfc_recharge',['AAA',5000,'x']), 'permission denied');
await err_('anon nfc_spend', call('anon','', 'nfc_spend',['AAA',5000,'x']), 'permission denied');
await err_('utente wallet_recharge', call('authenticated',U,'wallet_recharge',[5000,'x']), 'RICARICA_IN_CASSA');
await err_('cliente staff_ricarica', call('authenticated',U,'staff_ricarica',['persona',U,5000,'pos',null,null]), 'SOLO_STAFF');
await err_('cliente si verifica età da solo', pg.transaction(async tx=>{await tx.exec('set local role authenticated'); await tx.query(`select set_config('request.jwt.claim.sub',$1,true)`,[U]); await tx.exec(`update public.profiles set eta_verificata=true where id='${U}'`);}), 'Solo lo staff');
await err_('anon chiama interna', call('anon','', '_spine_pulizia'), 'permission denied');
await err_('chiave sbagliata', call('anon','', 'disp_poll',['S1','sbagliata']), 'DISPOSITIVO_NON_VALIDO');

console.log('— telefono');
await err_('spina offline', call('authenticated',U,'spina_richiedi',['S1']), 'SPINA_OFFLINE');
await ok_('poll spillatore', call('anon','', 'disp_poll',['S1',K]));
await err_('età non verificata', call('authenticated',U,'spina_richiedi',['S1']), 'ETA_DA_VERIFICARE');
await ok_('staff verifica età Giulia', call('authenticated',ST,'staff_cliente_imposta',['persona',U,true,null,null,false]));
const e1 = await ok_('Giulia richiede', call('authenticated',U,'spina_richiedi',['S1']));
await ok_('ritocca il tag = stessa richiesta', call('authenticated',U,'spina_richiedi',['S1']));
await ok_('staff verifica Luca', call('authenticated',ST,'staff_cliente_imposta',['persona',M,true,null,null,false]));
await err_('Luca: spina occupata', call('authenticated',M,'spina_richiedi',['S1']), 'SPINA_OCCUPATA');
await err_('Luca legge stato di Giulia', call('authenticated',M,'spina_stato',[e1.id]), 'NON_TROVATA');
await ok_('poll vede la richiesta', call('anon','', 'disp_poll',['S1',K]));
await ok_('pulsante → addebito', call('anon','', 'disp_avvia',['S1',K,e1.id]));
await err_('pulsante due volte', call('anon','', 'disp_avvia',['S1',K,e1.id]), 'NON_IN_ATTESA');
await ok_('fine 398 ml', call('anon','', 'disp_fine',['S1',K,e1.id,398,'dose']));
const s = await ok_('stato Giulia', call('authenticated',U,'spina_stato',[e1.id]));
if (s?.saldo_cents!==700) { ko++; console.log('  ✗ saldo atteso 700, è', s?.saldo_cents); } else { ok++; console.log('  ✓ saldo 12,00 → 7,00'); }

console.log('— scadenza senza pulsante (nessun addebito)');
const e2 = await ok_('Giulia richiede di nuovo (non appoggia il bicchiere)', call('authenticated',U,'spina_richiedi',['S1']));
await pg.exec(`update public.erogazioni set scade_il = now() - interval '1 second' where id='${e2.id}'`);
await err_('pulsante dopo scadenza', call('anon','', 'disp_avvia',['S1',K,e2.id]), 'NON_IN_ATTESA');
const s2 = await call('authenticated',U,'spina_stato',[e2.id]);
console.log(s2.stato==='scaduta' && s2.saldo_cents===700 ? (ok++,'  ✓ scaduta, saldo invariato 7,00') : (ko++,'  ✗ '+JSON.stringify(s2)));

console.log('— saldo insufficiente');
const e3 = await ok_('Giulia (7,00) richiede', call('authenticated',U,'spina_richiedi',['S1']));
await pg.exec(`update public.wallets set balance_cents=300 where user_id='${U}'`); // ha speso altrove nel frattempo
{ const r = await call('anon','', 'disp_avvia',['S1',K,e3.id]); console.log(r.errore==='SALDO_INSUFFICIENTE'&&r.stato==='annullata' ? (ok++,'  ✓ pulsante senza soldi → annullata, valvola chiusa') : (ko++,'  ✗ '+JSON.stringify(r))); }
await err_('nuova richiesta con 3,00', call('authenticated',U,'spina_richiedi',['S1']), 'SALDO_INSUFFICIENTE');
await pg.exec(`update public.wallets set balance_cents=5000 where user_id='${U}'`);

console.log('— limite all\'ora (predefinito 3)');
for (let i=0;i<2;i++){ const e=await call('authenticated',U,'spina_richiedi',['S1']); await call('anon','', 'disp_avvia',['S1',K,e.id]); await call('anon','', 'disp_fine',['S1',K,e.id,400]); }
await err_('quarta birra nell\'ora', call('authenticated',U,'spina_richiedi',['S1']), 'LIMITE_ORA');
await ok_('staff alza limite a 5', call('authenticated',ST,'staff_cliente_imposta',['persona',U,null,null,5,false]));
const e4 = await ok_('ora può', call('authenticated',U,'spina_richiedi',['S1']));
await ok_('staff blocca Giulia 60 min (annulla la richiesta)', call('authenticated',ST,'staff_cliente_imposta',['persona',U,null,60,null,false]));
await err_('bloccata', call('authenticated',U,'spina_richiedi',['S1']), 'BLOCCATO');

console.log('— tessera senza account');
await err_('tessera sconosciuta', call('anon','', 'disp_tessera',['S1',K,'04AABB']), 'TESSERA_SCONOSCIUTA');
await ok_('cassa: ricarica 10€ braccialetto, età ok', call('authenticated',ST,'staff_ricarica',['tessera','04aabb',1000,'contanti','Braccialetto 12',true]));
const e5 = await ok_('appoggia braccialetto', call('anon','', 'disp_tessera',['S1',K,'04AABB']));
await ok_('pulsante', call('anon','', 'disp_avvia',['S1',K,e5.id]));
await ok_('fine', call('anon','', 'disp_fine',['S1',K,e5.id,380]));
const t = (await pg.query(`select saldo_cents from public.nfc_cards where uid='04AABB'`)).rows[0];
console.log(t.saldo_cents===500 ? (ok++,'  ✓ braccialetto 10,00 → 5,00') : (ko++,'  ✗ braccialetto '+t.saldo_cents));
await err_('Luca prova a prendersi il braccialetto con credito', call('authenticated',M,'nfc_register',['04AABB',M]), 'TESSERA_CON_CREDITO');
await ok_('Luca collega la sua tessera nuova', call('authenticated',M,'nfc_register',['04CCDD',M]));
await err_('Giulia prova a rubare la tessera di Luca', call('authenticated',U,'nfc_register',['04CCDD',U]), 'TESSERA_GIA_COLLEGATA');
const e6 = await ok_('Luca usa la sua tessera allo spillatore (saldo app)', call('anon','', 'disp_tessera',['S1',K,'04CCDD']));
await ok_('pulsante', call('anon','', 'disp_avvia',['S1',K,e6.id]));
await ok_('fine', call('anon','', 'disp_fine',['S1',K,e6.id,400]));

console.log('— piano B staff + gestione');
await err_('cliente non può erogare gratis', call('authenticated',U,'staff_eroga',['S1','contanti',null]), 'SOLO_STAFF');
const e7 = await ok_('barista: incassa contanti e sblocca', call('authenticated',ST,'staff_eroga',['S1','contanti','tavolo 4']));
await ok_('pulsante', call('anon','', 'disp_avvia',['S1',K,e7.id]));
await ok_('fine', call('anon','', 'disp_fine',['S1',K,e7.id,400]));
const nd = await ok_('nuovo spillatore S2', call('authenticated',ST,'staff_dispositivo_salva',['s2','spina','Spina 2','Spritz',600,true,300,false]));
await ok_('S2 con la sua chiave', call('anon','', 'disp_poll',['S2',nd.chiave]));
await err_('S2 con chiave di S1', call('anon','', 'disp_poll',['S2',K]), 'DISPOSITIVO_NON_VALIDO');
await ok_('elenco spine', call('authenticated',ST,'staff_spine'));
await ok_('storico', call('authenticated',ST,'staff_erogazioni',[10]));
await ok_('cerca "giu"', call('authenticated',ST,'staff_clienti_cerca',['giu']));
await ok_('cerca "bracc"', call('authenticated',ST,'staff_clienti_cerca',['bracc']));
await ok_('ferma S1', call('authenticated',ST,'staff_spina_attiva',['S1',false]));
await err_('S1 fermata', call('authenticated',M,'spina_richiedi',['S1']), 'SPINA_FUORI_SERVIZIO');

console.log('— fusto vuoto e rimborso');
await ok_('riattiva S1', call('authenticated',ST,'staff_spina_attiva',['S1',true]));
await ok_('sblocca Giulia', call('authenticated',ST,'staff_cliente_imposta',['persona',U,null,0,20,false]));
const f1 = await ok_('Giulia richiede', call('authenticated',U,'spina_richiedi',['S1']));
await ok_('bicchiere appoggiato → avvia', call('anon','', 'disp_avvia',['S1',K,f1.id]));
const saldoPrima = (await pg.query(`select balance_cents from public.wallets where user_id='${U}'`)).rows[0].balance_cents;
const fin = await ok_('fusto finito a 120 ml', call('anon','', 'disp_fine',['S1',K,f1.id,120,'fusto_vuoto']));
console.log(fin?.da_rimborsare ? (ok++,'  ✓ segnata da rimborsare') : (ko++,'  ✗ non segnata'));
await ok_('spillatore segnala fusto vuoto', call('anon','', 'disp_poll',['S1',K,true,false]));
await err_('staff non può abilitare col fusto vuoto', call('authenticated',ST,'staff_eroga',['S1','contanti',null]), 'SPINA_FUSTO_VUOTO');
await err_('nuova richiesta con fusto vuoto', call('authenticated',U,'spina_richiedi',['S1']), 'SPINA_FUSTO_VUOTO');
await err_('cliente non può rimborsarsi', call('authenticated',U,'staff_rimborsa',[f1.id]), 'SOLO_STAFF');
await ok_('staff rimborsa', call('authenticated',ST,'staff_rimborsa',[f1.id]));
await err_('rimborso doppio', call('authenticated',ST,'staff_rimborsa',[f1.id]), 'GIA_RIMBORSATA');
const saldoDopo = (await pg.query(`select balance_cents from public.wallets where user_id='${U}'`)).rows[0].balance_cents;
console.log(saldoDopo === saldoPrima + 500 ? (ok++,'  ✓ saldo rimborsato +5,00') : (ko++,'  ✗ saldo '+saldoPrima+' → '+saldoDopo));
await ok_('fusto cambiato', call('anon','', 'disp_poll',['S1',K,false,false]));
await ok_('selettore a chiave: erogazione libera', call('anon','', 'disp_poll',['S1',K,null,true]));
await err_('richiesta durante erogazione libera', call('authenticated',U,'spina_richiedi',['S1']), 'SPINA_FUORI_SERVIZIO');
await ok_('selettore rimesso', call('anon','', 'disp_poll',['S1',K,null,false]));
await ok_('di nuovo disponibile', call('authenticated',U,'spina_richiedi',['S1']));

console.log('— totem con chiave');
const tt = await ok_('crea totem T1', call('authenticated',ST,'staff_dispositivo_salva',['T1','totem','Totem ingresso',null,null,false,400,false]));
await ok_('totem lookup', call('anon','', 'disp_nfc_lookup',['T1',tt.chiave,'04ccdd']));
await ok_('totem spende 3€', call('anon','', 'disp_nfc_spend',['T1',tt.chiave,'04CCDD',300,'Ordine totem']));
await err_('spillatore non può fare da totem', call('anon','', 'disp_nfc_spend',['S2',nd.chiave,'04CCDD',300,'x']), 'DISPOSITIVO_NON_VALIDO');
await err_('totem senza chiave giusta', call('anon','', 'disp_nfc_recharge',['T1','x','04CCDD',9900,'x']), 'DISPOSITIVO_NON_VALIDO');

const tx = (await pg.query(`select type, amount_cents, description from public.transactions order by created_at`)).rows;
console.log('\nmovimenti:', tx.length, '| ultimi:', JSON.stringify(tx.slice(-3)));
console.log(`\nRISULTATO: ${ok} ok, ${ko} falliti`);

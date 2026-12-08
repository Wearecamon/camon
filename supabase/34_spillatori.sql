-- ============================================================
--  34 · SPILLATORI SELF-SERVICE + SICUREZZA DEL SALDO
--
--  Cosa fa questo file (si può rieseguire più volte):
--
--  A) SICUREZZA
--     - nfc_lookup / nfc_spend / nfc_recharge non sono più usabili
--       con la chiave pubblica dell'app: restano solo al ruolo
--       service_role (il bridge NFC). Il totem passa alle funzioni
--       disp_nfc_* che richiedono il codice e la chiave segreta del
--       dispositivo.
--     - wallet_recharge (ricarica da app) non regala più soldi:
--       finché non c'è un pagamento vero (Stripe) risponde
--       RICARICA_IN_CASSA. Le ricariche le fa lo staff (staff_ricarica)
--       o il totem.
--     - nfc_register non può più "rubare" una tessera già collegata
--       a un altro account.
--
--  B) SPILLATORI
--     - dispositivi   : spillatori e totem, ognuno con chiave segreta
--     - erogazioni    : ogni spillata (telefono, tessera, staff)
--     - tessere senza account: saldo sulla tessera stessa, per chi
--       non usa il telefono (ricarica in cassa)
--     - limiti: età verificata in cassa, blocco, max drink all'ora
--
--  Flusso di una spillata (spina REVERSE TAP: si riempie dal basso
--  appoggiando il bicchiere, niente leve né pulsanti):
--     1. il cliente tocca il tag col telefono -> spina.html?s=S1
--        -> spina_richiedi('S1')         (stato: attesa, 60 s)
--        oppure appoggia la tessera -> disp_tessera(...)
--     2. lo spillatore (che chiede al server ogni secondo con
--        disp_poll) vede la richiesta e chiude il relè: spina abilitata
--     3. il cliente appoggia il bicchiere, la bobina si accende e
--        lo spillatore chiama disp_avvia(...)
--        -> qui si addebita, stato: in_corso
--        (se nel frattempo il saldo non basta risponde con
--         "errore": "SALDO_INSUFFICIENTE" e lo spillatore riapre il relè)
--     4. dose raggiunta, oppure bicchiere tolto da 3 secondi:
--        disp_fine(..., ml) -> stato: fatta
--     Se nessuno appoggia il bicchiere entro il tempo: scaduta, nessun addebito.
--     Fusto vuoto a metà: la spillata resta "da rimborsare" per lo staff.
--
--  Il prezzo lo decide SEMPRE il server (tabella dispositivi).
-- ============================================================

-- ------------------------------------------------------------
-- 1. TABELLE
-- ------------------------------------------------------------
create table if not exists public.spine_impostazioni (
  id                 smallint primary key default 1 check (id = 1),
  limite_ora_default smallint not null default 3 check (limite_ora_default between 0 and 50),
  secondi_conferma   smallint not null default 60 check (secondi_conferma between 10 and 180),
  secondi_erogazione smallint not null default 90 check (secondi_erogazione between 10 and 600)
);
insert into public.spine_impostazioni (id) values (1) on conflict do nothing;

create table if not exists public.dispositivi (
  codice       text primary key check (codice ~ '^[A-Z0-9-]{1,16}$'),
  tipo         text not null check (tipo in ('spina', 'totem')),
  nome         text not null,                    -- "Spina 1"
  bevanda      text,                              -- "IPA alla spina"
  prezzo_cents integer check (prezzo_cents is null or prezzo_cents > 0),
  alcolica     boolean not null default true,
  ml_porzione  integer not null default 400 check (ml_porzione between 20 and 2000),
  attivo       boolean not null default true,
  chiave_hash  text not null,                     -- sha256 della chiave segreta
  visto_il     timestamptz,                       -- ultimo contatto del dispositivo
  fusto_vuoto  boolean not null default false,    -- dal sensore di fine fusto
  libera       boolean not null default false,    -- selettore a chiave: erogazione libera
  created_at   timestamptz not null default now()
);
alter table public.dispositivi
  add column if not exists fusto_vuoto boolean not null default false,
  add column if not exists libera      boolean not null default false;

alter table public.profiles
  add column if not exists eta_verificata   boolean not null default false,
  add column if not exists bloccato_fino    timestamptz,
  add column if not exists limite_ora       smallint check (limite_ora is null or limite_ora between 0 and 50);

alter table public.nfc_cards
  add column if not exists saldo_cents      integer not null default 0 check (saldo_cents >= 0),
  add column if not exists eta_verificata   boolean not null default false,
  add column if not exists bloccata_fino    timestamptz,
  add column if not exists etichetta        text;   -- es. "Braccialetto giallo 12"

create table if not exists public.erogazioni (
  id            uuid primary key default gen_random_uuid(),
  dispositivo   text not null references public.dispositivi(codice) on update cascade,
  canale        text not null check (canale in ('telefono', 'tessera', 'staff')),
  pagamento     text not null check (pagamento in ('saldo', 'tessera', 'contanti', 'pos')),
  user_id       uuid references auth.users(id) on delete set null,
  tessera_uid   text,
  staff_id      uuid references auth.users(id) on delete set null,
  bevanda       text,
  alcolica      boolean not null default true,
  prezzo_cents  integer not null check (prezzo_cents >= 0),
  stato         text not null default 'attesa'
                check (stato in ('attesa', 'in_corso', 'fatta', 'scaduta', 'annullata')),
  scade_il      timestamptz not null,
  iniziata_il   timestamptz,
  finita_il     timestamptz,
  ml            integer,
  nota          text,
  da_rimborsare boolean not null default false,  -- es. fusto finito a metà
  rimborsata    boolean not null default false,
  created_at    timestamptz not null default now()
);
alter table public.erogazioni
  add column if not exists da_rimborsare boolean not null default false,
  add column if not exists rimborsata    boolean not null default false;
-- una sola spillata aperta per spillatore
create unique index if not exists erogazioni_una_aperta
  on public.erogazioni (dispositivo) where stato in ('attesa', 'in_corso');
create index if not exists erogazioni_user_idx    on public.erogazioni (user_id, created_at desc);
create index if not exists erogazioni_tessera_idx on public.erogazioni (tessera_uid, created_at desc);
create index if not exists erogazioni_data_idx    on public.erogazioni (created_at desc);

create table if not exists public.tessere_movimenti (
  id           uuid primary key default gen_random_uuid(),
  tessera_uid  text not null,
  tipo         text not null check (tipo in ('ricarica', 'spesa', 'collegata')),
  importo_cents integer not null,
  metodo       text,
  descrizione  text,
  staff_id     uuid references auth.users(id) on delete set null,
  created_at   timestamptz not null default now()
);

-- Le tabelle si leggono/scrivono solo tramite le funzioni qui sotto.
alter table public.spine_impostazioni enable row level security;
alter table public.dispositivi        enable row level security;
alter table public.erogazioni         enable row level security;
alter table public.tessere_movimenti  enable row level security;

drop policy if exists "erogazioni: le mie" on public.erogazioni;
create policy "erogazioni: le mie" on public.erogazioni
  for select using (user_id = auth.uid());

-- I campi di controllo del profilo li cambia solo lo staff.
create or replace function public._profili_campi_staff()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.eta_verificata is distinct from old.eta_verificata
      or new.bloccato_fino is distinct from old.bloccato_fino
      or new.limite_ora    is distinct from old.limite_ora)
     and auth.uid() is not null and not public.is_staff() then
    raise exception 'Solo lo staff può cambiare età verificata e limiti';
  end if;
  return new;
end $$;
drop trigger if exists trg_profili_campi_staff on public.profiles;
create trigger trg_profili_campi_staff before update on public.profiles
  for each row execute function public._profili_campi_staff();

-- ------------------------------------------------------------
-- 2. FUNZIONI DI SERVIZIO (interne, non chiamabili dall'app)
-- ------------------------------------------------------------
create or replace function public._hash(p text)
returns text language sql immutable as $$
  select encode(sha256(convert_to(coalesce(p, ''), 'UTF8')), 'hex')
$$;

-- riconosce il dispositivo dalla sua chiave segreta
create or replace function public._disp_auth(p_codice text, p_chiave text, p_tipo text)
returns public.dispositivi
language plpgsql security definer set search_path = public as $$
declare d public.dispositivi;
begin
  select * into d from public.dispositivi
   where codice = upper(trim(p_codice)) and tipo = p_tipo;
  if d.codice is null or d.chiave_hash <> public._hash(p_chiave) then
    raise exception 'DISPOSITIVO_NON_VALIDO';
  end if;
  update public.dispositivi set visto_il = now() where codice = d.codice;
  return d;
end $$;

-- chiude le spillate rimaste a metà
create or replace function public._spine_pulizia()
returns void language plpgsql security definer set search_path = public as $$
declare imp public.spine_impostazioni;
begin
  select * into imp from public.spine_impostazioni where id = 1;
  update public.erogazioni set stato = 'scaduta', finita_il = now()
   where stato = 'attesa' and scade_il < now();
  update public.erogazioni
     set stato = 'fatta', finita_il = now(),
         nota  = coalesce(nota || ' · ', '') || 'fine non ricevuta dallo spillatore'
   where stato = 'in_corso'
     and iniziata_il < now() - make_interval(secs => imp.secondi_erogazione);
end $$;

-- controlli su chi vuole bere: età, blocco, limite all'ora, saldo
create or replace function public._spine_controlli(
  d public.dispositivi, p_user uuid, p_uid text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  imp     public.spine_impostazioni;
  pr      public.profiles;
  t       public.nfc_cards;
  v_lim   int;
  v_n     int;
  v_saldo int;
begin
  select * into imp from public.spine_impostazioni where id = 1;

  if not d.attivo or d.prezzo_cents is null or d.libera then raise exception 'SPINA_FUORI_SERVIZIO'; end if;
  if d.fusto_vuoto then raise exception 'SPINA_FUSTO_VUOTO'; end if;
  if d.visto_il is null or d.visto_il < now() - interval '20 seconds' then
    raise exception 'SPINA_OFFLINE';
  end if;

  if p_user is not null then
    select * into pr from public.profiles where id = p_user;
    if d.alcolica and not coalesce(pr.eta_verificata, false) then raise exception 'ETA_DA_VERIFICARE'; end if;
    if pr.bloccato_fino is not null and pr.bloccato_fino > now() then raise exception 'BLOCCATO'; end if;
    v_lim := coalesce(pr.limite_ora, imp.limite_ora_default);
    select balance_cents into v_saldo from public.wallets where user_id = p_user;
  else
    select * into t from public.nfc_cards where uid = p_uid;
    if d.alcolica and not t.eta_verificata then raise exception 'ETA_DA_VERIFICARE'; end if;
    if t.bloccata_fino is not null and t.bloccata_fino > now() then raise exception 'BLOCCATO'; end if;
    v_lim := imp.limite_ora_default;
    v_saldo := t.saldo_cents;
  end if;

  if d.alcolica then
    select count(*) into v_n from public.erogazioni e
     where e.alcolica and e.stato in ('in_corso', 'fatta')
       and e.created_at > now() - interval '1 hour'
       and ((p_user is not null and e.user_id = p_user)
            or (p_user is null and e.tessera_uid = p_uid));
    if v_n >= v_lim then raise exception 'LIMITE_ORA'; end if;
  end if;

  if coalesce(v_saldo, 0) < d.prezzo_cents then raise exception 'SALDO_INSUFFICIENTE'; end if;
end $$;

-- crea la richiesta di spillata (stato attesa)
create or replace function public._spine_apri(
  d public.dispositivi, p_canale text, p_pagamento text,
  p_user uuid, p_uid text, p_staff uuid, p_nota text
) returns public.erogazioni
language plpgsql security definer set search_path = public as $$
declare
  imp public.spine_impostazioni;
  e   public.erogazioni;
begin
  select * into imp from public.spine_impostazioni where id = 1;
  perform public._spine_pulizia();
  if exists (select 1 from public.erogazioni
              where dispositivo = d.codice and stato in ('attesa', 'in_corso')) then
    raise exception 'SPINA_OCCUPATA';
  end if;
  insert into public.erogazioni
    (dispositivo, canale, pagamento, user_id, tessera_uid, staff_id,
     bevanda, alcolica, prezzo_cents, scade_il, nota)
  values
    (d.codice, p_canale, p_pagamento, p_user, p_uid, p_staff,
     d.bevanda, d.alcolica, d.prezzo_cents,
     now() + make_interval(secs => imp.secondi_conferma), p_nota)
  returning * into e;
  return e;
exception when unique_violation then
  raise exception 'SPINA_OCCUPATA';
end $$;

create or replace function public._erogazione_json(e public.erogazioni)
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', e.id, 'stato', e.stato, 'canale', e.canale, 'pagamento', e.pagamento,
    'bevanda', e.bevanda, 'prezzo_cents', e.prezzo_cents,
    'secondi', greatest(0, ceil(extract(epoch from (e.scade_il - now()))))::int,
    'ml', e.ml, 'nota', e.nota,
    'da_rimborsare', e.da_rimborsare and not e.rimborsata, 'rimborsata', e.rimborsata)
$$;

-- ------------------------------------------------------------
-- 3. LATO CLIENTE (telefono, pagina spina.html)
-- ------------------------------------------------------------

-- informazioni pubbliche di uno spillatore (anche senza login)
create or replace function public.spina_info(p_codice text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.dispositivi;
begin
  perform public._spine_pulizia();
  select * into d from public.dispositivi where codice = upper(trim(p_codice)) and tipo = 'spina';
  if d.codice is null then raise exception 'SPINA_SCONOSCIUTA'; end if;
  return jsonb_build_object(
    'codice', d.codice, 'nome', d.nome, 'bevanda', d.bevanda,
    'prezzo_cents', d.prezzo_cents, 'alcolica', d.alcolica, 'ml', d.ml_porzione,
    'attivo', d.attivo and d.prezzo_cents is not null and not d.libera,
    'fusto_vuoto', d.fusto_vuoto,
    'online', d.visto_il is not null and d.visto_il > now() - interval '20 seconds',
    'occupata', exists (select 1 from public.erogazioni
                         where dispositivo = d.codice and stato in ('attesa', 'in_corso')),
    -- se chi chiede ha fatto l'accesso: i suoi dati (solo i suoi)
    'io', case when auth.uid() is null then null else (
      select jsonb_build_object(
        'nome', p.first_name, 'saldo_cents', w.balance_cents,
        'eta_verificata', p.eta_verificata,
        'bloccato', p.bloccato_fino is not null and p.bloccato_fino > now(),
        'aperta', (select e.id from public.erogazioni e
                    where e.user_id = auth.uid() and e.dispositivo = d.codice
                      and e.stato in ('attesa', 'in_corso')))
        from public.profiles p left join public.wallets w on w.user_id = p.id
       where p.id = auth.uid()) end);
end $$;

create or replace function public.spina_richiedi(p_codice text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid();
  d public.dispositivi;
  e public.erogazioni;
begin
  if v_user is null then raise exception 'NON_AUTENTICATO'; end if;
  select * into d from public.dispositivi where codice = upper(trim(p_codice)) and tipo = 'spina';
  if d.codice is null then raise exception 'SPINA_SCONOSCIUTA'; end if;

  perform public._spine_pulizia();
  -- stessa persona che ritocca il tag: restituisce la richiesta già aperta
  select * into e from public.erogazioni
   where dispositivo = d.codice and stato in ('attesa', 'in_corso') and user_id = v_user;
  if e.id is not null then return public._erogazione_json(e); end if;

  -- non più di una richiesta aperta per persona, su qualsiasi spina
  if exists (select 1 from public.erogazioni where user_id = v_user and stato = 'attesa') then
    raise exception 'HAI_GIA_UNA_RICHIESTA';
  end if;

  perform public._spine_controlli(d, v_user, null);
  e := public._spine_apri(d, 'telefono', 'saldo', v_user, null, null, null);
  return public._erogazione_json(e);
end $$;

create or replace function public.spina_stato(p_id uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.erogazioni; v_saldo int;
begin
  perform public._spine_pulizia();
  select * into e from public.erogazioni where id = p_id and user_id = auth.uid();
  if e.id is null then raise exception 'NON_TROVATA'; end if;
  select balance_cents into v_saldo from public.wallets where user_id = auth.uid();
  return public._erogazione_json(e) || jsonb_build_object('saldo_cents', v_saldo);
end $$;

create or replace function public.spina_annulla(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.erogazioni set stato = 'annullata', finita_il = now()
   where id = p_id and user_id = auth.uid() and stato = 'attesa';
end $$;

-- ------------------------------------------------------------
-- 4. LATO SPILLATORE (centralina ESP32 o simulatore)
--    Usano la chiave pubblica + codice e chiave segreta del
--    dispositivo. Rispondono sempre in JSON.
-- ------------------------------------------------------------

-- chiamata ogni secondo: "ci sono io" + "c'è qualcosa da fare?"
-- p_fusto_vuoto / p_libera: come stanno il sensore di fine fusto e il
-- selettore a chiave (null = non lo so, lascia com'era)
drop function if exists public.disp_poll(text, text);
create or replace function public.disp_poll(
  p_codice text, p_chiave text,
  p_fusto_vuoto boolean default null, p_libera boolean default null
)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.dispositivi; e public.erogazioni;
begin
  d := public._disp_auth(p_codice, p_chiave, 'spina');
  if p_fusto_vuoto is not null or p_libera is not null then
    update public.dispositivi set
      fusto_vuoto = coalesce(p_fusto_vuoto, fusto_vuoto),
      libera      = coalesce(p_libera, libera)
     where codice = d.codice returning * into d;
    if d.fusto_vuoto or d.libera then
      update public.erogazioni set stato = 'annullata', finita_il = now(),
             nota = case when d.fusto_vuoto then 'fusto vuoto' else 'erogazione libera' end
       where dispositivo = d.codice and stato = 'attesa';
    end if;
  end if;
  perform public._spine_pulizia();
  select * into e from public.erogazioni
   where dispositivo = d.codice and stato in ('attesa', 'in_corso');
  return jsonb_build_object(
    'attivo', d.attivo and d.prezzo_cents is not null,
    'fusto_vuoto', d.fusto_vuoto, 'libera', d.libera,
    'bevanda', d.bevanda, 'prezzo_cents', d.prezzo_cents, 'ml_porzione', d.ml_porzione,
    'erogazione', case when e.id is null then null else public._erogazione_json(e) end);
end $$;

-- tessera o braccialetto appoggiati al lettore dello spillatore
create or replace function public.disp_tessera(p_codice text, p_chiave text, p_uid text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d public.dispositivi;
  t public.nfc_cards;
  e public.erogazioni;
  v_uid text := upper(trim(p_uid));
begin
  d := public._disp_auth(p_codice, p_chiave, 'spina');
  select * into t from public.nfc_cards where uid = v_uid;
  if t.uid is null then raise exception 'TESSERA_SCONOSCIUTA'; end if;
  if not t.active then raise exception 'TESSERA_DISATTIVATA'; end if;

  perform public._spine_pulizia();
  -- stessa tessera riappoggiata: va bene, restituisce la richiesta aperta
  select * into e from public.erogazioni
   where dispositivo = d.codice and stato = 'attesa' and tessera_uid = v_uid;
  if e.id is not null then return public._erogazione_json(e); end if;

  if t.user_id is not null then
    perform public._spine_controlli(d, t.user_id, null);
    e := public._spine_apri(d, 'tessera', 'saldo', t.user_id, v_uid, null, null);
  else
    perform public._spine_controlli(d, null, v_uid);
    e := public._spine_apri(d, 'tessera', 'tessera', null, v_uid, null, null);
  end if;
  return public._erogazione_json(e);
end $$;

-- bicchiere appoggiato, la bobina si è accesa: QUI si addebita
drop function if exists public.disp_pulsante(text, text, uuid);
create or replace function public.disp_avvia(p_codice text, p_chiave text, p_id uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d public.dispositivi;
  e public.erogazioni;
  v_saldo int;
begin
  d := public._disp_auth(p_codice, p_chiave, 'spina');
  perform public._spine_pulizia();
  select * into e from public.erogazioni
   where id = p_id and dispositivo = d.codice for update;
  if e.id is null then raise exception 'NON_TROVATA'; end if;
  if e.stato <> 'attesa' then raise exception 'NON_IN_ATTESA'; end if;

  if e.pagamento = 'saldo' then
    select balance_cents into v_saldo from public.wallets where user_id = e.user_id for update;
    if coalesce(v_saldo, 0) < e.prezzo_cents then
      -- niente eccezione: annullerebbe anche questo aggiornamento
      update public.erogazioni set stato = 'annullata', finita_il = now(), nota = 'saldo insufficiente'
       where id = e.id returning * into e;
      return public._erogazione_json(e) || jsonb_build_object('errore', 'SALDO_INSUFFICIENTE');
    end if;
    update public.wallets set balance_cents = balance_cents - e.prezzo_cents, updated_at = now()
     where user_id = e.user_id;
    insert into public.transactions (user_id, type, amount_cents, description)
    values (e.user_id, 'spend', e.prezzo_cents, 'Spillata: ' || coalesce(e.bevanda, d.nome));
  elsif e.pagamento = 'tessera' then
    select saldo_cents into v_saldo from public.nfc_cards where uid = e.tessera_uid for update;
    if coalesce(v_saldo, 0) < e.prezzo_cents then
      -- niente eccezione: annullerebbe anche questo aggiornamento
      update public.erogazioni set stato = 'annullata', finita_il = now(), nota = 'saldo insufficiente'
       where id = e.id returning * into e;
      return public._erogazione_json(e) || jsonb_build_object('errore', 'SALDO_INSUFFICIENTE');
    end if;
    update public.nfc_cards set saldo_cents = saldo_cents - e.prezzo_cents where uid = e.tessera_uid;
    insert into public.tessere_movimenti (tessera_uid, tipo, importo_cents, descrizione)
    values (e.tessera_uid, 'spesa', e.prezzo_cents, 'Spillata: ' || coalesce(e.bevanda, d.nome));
  end if;
  -- contanti / pos: già incassati dal barista

  update public.erogazioni set stato = 'in_corso', iniziata_il = now()
   where id = e.id returning * into e;
  return public._erogazione_json(e) || jsonb_build_object('ml_porzione', d.ml_porzione);
end $$;

-- spillata finita: quanto è uscito davvero (dal flussometro) e perché.
-- p_motivo: 'dose' | 'bicchiere_tolto' | 'fusto_vuoto' | 'tempo' | altro
drop function if exists public.disp_fine(text, text, uuid, integer);
create or replace function public.disp_fine(
  p_codice text, p_chiave text, p_id uuid, p_ml integer, p_motivo text default null
)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.dispositivi; e public.erogazioni;
begin
  d := public._disp_auth(p_codice, p_chiave, 'spina');
  update public.erogazioni
     set stato = 'fatta', finita_il = now(), ml = greatest(0, least(coalesce(p_ml, 0), 5000)),
         nota = case p_motivo
                  when 'fusto_vuoto' then 'fusto finito durante la spillata'
                  when 'tempo'       then 'tempo massimo raggiunto'
                  else nota end,
         da_rimborsare = coalesce(p_motivo = 'fusto_vuoto' and pagamento in ('saldo', 'tessera'), false)
   where id = p_id and dispositivo = d.codice and stato = 'in_corso'
  returning * into e;
  if e.id is null then raise exception 'NON_IN_CORSO'; end if;
  return public._erogazione_json(e);
end $$;

-- ------------------------------------------------------------
-- 5. TOTEM (al posto di nfc_lookup / nfc_spend / nfc_recharge)
-- ------------------------------------------------------------
create or replace function public.disp_nfc_lookup(p_codice text, p_chiave text, p_uid text)
returns table (user_id uuid, first_name text, last_name text, balance_cents integer)
language plpgsql security definer set search_path = public as $$
declare t public.nfc_cards;
begin
  perform public._disp_auth(p_codice, p_chiave, 'totem');
  select * into t from public.nfc_cards where uid = upper(trim(p_uid));
  if t.uid is null then raise exception 'CARD_NOT_FOUND'; end if;
  if not t.active then raise exception 'CARD_INACTIVE'; end if;
  if t.user_id is null then
    return query select null::uuid, coalesce(t.etichetta, 'Tessera')::text, ''::text, t.saldo_cents;
  else
    return query
      select p.id, p.first_name, p.last_name, w.balance_cents
        from public.profiles p join public.wallets w on w.user_id = p.id
       where p.id = t.user_id;
  end if;
end $$;

create or replace function public.disp_nfc_spend(
  p_codice text, p_chiave text, p_uid text, p_amount_cents integer, p_description text default 'Consumazione'
) returns integer
language plpgsql security definer set search_path = public as $$
declare t public.nfc_cards; v_bal int; v_new int;
begin
  perform public._disp_auth(p_codice, p_chiave, 'totem');
  if p_amount_cents is null or p_amount_cents <= 0 or p_amount_cents > 100000 then
    raise exception 'Importo non valido';
  end if;
  select * into t from public.nfc_cards where uid = upper(trim(p_uid));
  if t.uid is null then raise exception 'CARD_NOT_FOUND'; end if;
  if not t.active then raise exception 'CARD_INACTIVE'; end if;

  if t.user_id is null then
    select saldo_cents into v_bal from public.nfc_cards where uid = t.uid for update;
    if v_bal < p_amount_cents then raise exception 'SALDO_INSUFFICIENTE'; end if;
    update public.nfc_cards set saldo_cents = saldo_cents - p_amount_cents
     where uid = t.uid returning saldo_cents into v_new;
    insert into public.tessere_movimenti (tessera_uid, tipo, importo_cents, descrizione)
    values (t.uid, 'spesa', p_amount_cents, p_description);
  else
    select balance_cents into v_bal from public.wallets where user_id = t.user_id for update;
    if v_bal is null then raise exception 'Portafoglio inesistente'; end if;
    if v_bal < p_amount_cents then raise exception 'SALDO_INSUFFICIENTE'; end if;
    update public.wallets set balance_cents = balance_cents - p_amount_cents, updated_at = now()
     where user_id = t.user_id returning balance_cents into v_new;
    insert into public.transactions (user_id, type, amount_cents, description)
    values (t.user_id, 'spend', p_amount_cents, p_description);
  end if;
  return v_new;
end $$;

-- ATTENZIONE: il totem non ha ancora un POS collegato. Questa funzione
-- va usata solo dopo che il pagamento è stato davvero incassato.
create or replace function public.disp_nfc_recharge(
  p_codice text, p_chiave text, p_uid text, p_amount_cents integer, p_description text default 'Ricarica al totem'
) returns integer
language plpgsql security definer set search_path = public as $$
declare t public.nfc_cards; v_new int;
begin
  perform public._disp_auth(p_codice, p_chiave, 'totem');
  if p_amount_cents is null or p_amount_cents <= 0 or p_amount_cents > 50000 then
    raise exception 'Importo non valido';
  end if;
  select * into t from public.nfc_cards where uid = upper(trim(p_uid));
  if t.uid is null then raise exception 'CARD_NOT_FOUND'; end if;
  if not t.active then raise exception 'CARD_INACTIVE'; end if;
  if t.user_id is null then
    update public.nfc_cards set saldo_cents = saldo_cents + p_amount_cents
     where uid = t.uid returning saldo_cents into v_new;
    insert into public.tessere_movimenti (tessera_uid, tipo, importo_cents, descrizione)
    values (t.uid, 'ricarica', p_amount_cents, p_description);
  else
    update public.wallets set balance_cents = balance_cents + p_amount_cents, updated_at = now()
     where user_id = t.user_id returning balance_cents into v_new;
    insert into public.transactions (user_id, type, amount_cents, description)
    values (t.user_id, 'recharge', p_amount_cents, p_description);
  end if;
  return v_new;
end $$;

-- ------------------------------------------------------------
-- 6. LATO STAFF (pagina spine-staff.html)
-- ------------------------------------------------------------
create or replace function public._solo_staff()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_staff() then raise exception 'SOLO_STAFF'; end if;
end $$;

-- elenco spillatori con stato
create or replace function public.staff_spine()
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._solo_staff();
  perform public._spine_pulizia();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'codice', d.codice, 'tipo', d.tipo, 'nome', d.nome, 'bevanda', d.bevanda,
      'prezzo_cents', d.prezzo_cents, 'alcolica', d.alcolica, 'ml_porzione', d.ml_porzione,
      'attivo', d.attivo, 'fusto_vuoto', d.fusto_vuoto, 'libera', d.libera,
      'online', d.visto_il is not null and d.visto_il > now() - interval '20 seconds',
      'visto_il', d.visto_il,
      'aperta', (select public._erogazione_json(e) from public.erogazioni e
                  where e.dispositivo = d.codice and e.stato in ('attesa', 'in_corso')),
      'oggi', (select count(*) from public.erogazioni e
                where e.dispositivo = d.codice and e.stato = 'fatta'
                  and e.created_at > now() - interval '12 hours'))
      order by d.tipo, d.codice)
    from public.dispositivi d), '[]'::jsonb);
end $$;

-- nuovo spillatore o totem (oppure nuova chiave): la chiave si vede SOLO qui
create or replace function public.staff_dispositivo_salva(
  p_codice text, p_tipo text, p_nome text,
  p_bevanda text default null, p_prezzo_cents integer default null,
  p_alcolica boolean default true, p_ml_porzione integer default 400,
  p_nuova_chiave boolean default false
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cod    text := upper(trim(p_codice));
  v_chiave text := null;
  v_esiste boolean;
begin
  perform public._solo_staff();
  select exists (select 1 from public.dispositivi where codice = v_cod) into v_esiste;
  if not v_esiste or p_nuova_chiave then
    v_chiave := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  end if;
  insert into public.dispositivi
    (codice, tipo, nome, bevanda, prezzo_cents, alcolica, ml_porzione, chiave_hash)
  values
    (v_cod, p_tipo, p_nome, p_bevanda, p_prezzo_cents, coalesce(p_alcolica, true),
     coalesce(p_ml_porzione, 400), public._hash(v_chiave))
  on conflict (codice) do update set
    nome = excluded.nome, bevanda = excluded.bevanda, prezzo_cents = excluded.prezzo_cents,
    alcolica = excluded.alcolica, ml_porzione = excluded.ml_porzione,
    chiave_hash = case when v_chiave is null then public.dispositivi.chiave_hash
                       else excluded.chiave_hash end;
  return jsonb_build_object('codice', v_cod, 'chiave', v_chiave);
end $$;

create or replace function public.staff_spina_attiva(p_codice text, p_attivo boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public._solo_staff();
  update public.dispositivi set attivo = p_attivo where codice = upper(trim(p_codice));
  if not p_attivo then
    update public.erogazioni set stato = 'annullata', finita_il = now(), nota = 'spina fermata dallo staff'
     where dispositivo = upper(trim(p_codice)) and stato = 'attesa';
  end if;
end $$;

-- piano B: il barista incassa (contanti/POS) e sblocca lo spillatore
create or replace function public.staff_eroga(p_codice text, p_metodo text, p_nota text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.dispositivi; e public.erogazioni;
begin
  perform public._solo_staff();
  if p_metodo not in ('contanti', 'pos') then raise exception 'Metodo non valido'; end if;
  select * into d from public.dispositivi where codice = upper(trim(p_codice)) and tipo = 'spina';
  if d.codice is null then raise exception 'SPINA_SCONOSCIUTA'; end if;
  if not d.attivo or d.prezzo_cents is null or d.libera then raise exception 'SPINA_FUORI_SERVIZIO'; end if;
  if d.fusto_vuoto then raise exception 'SPINA_FUSTO_VUOTO'; end if;
  e := public._spine_apri(d, 'staff', p_metodo, null, null, auth.uid(), p_nota);
  return public._erogazione_json(e);
end $$;

-- annulla una richiesta in attesa (es. cliente andato via)
create or replace function public.staff_annulla(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public._solo_staff();
  update public.erogazioni set stato = 'annullata', finita_il = now(),
         nota = coalesce(nota || ' · ', '') || 'annullata dallo staff'
   where id = p_id and stato = 'attesa';
end $$;

-- storico erogazioni
create or replace function public.staff_erogazioni(p_limite integer default 60)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._solo_staff();
  perform public._spine_pulizia();
  return coalesce((
    select jsonb_agg(x order by (x->>'created_at') desc) from (
      select jsonb_build_object(
        'id', e.id, 'dispositivo', e.dispositivo, 'canale', e.canale, 'pagamento', e.pagamento,
        'bevanda', e.bevanda, 'prezzo_cents', e.prezzo_cents, 'stato', e.stato, 'ml', e.ml,
        'nota', e.nota, 'created_at', e.created_at,
        'da_rimborsare', e.da_rimborsare and not e.rimborsata, 'rimborsata', e.rimborsata,
        'chi', coalesce(nullif(trim(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')), ''),
                        t.etichetta, e.tessera_uid, 'Banco')) as x
        from public.erogazioni e
        left join public.profiles p on p.id = e.user_id
        left join public.nfc_cards t on t.uid = e.tessera_uid
       order by e.created_at desc
       limit least(greatest(coalesce(p_limite, 60), 1), 500)) s), '[]'::jsonb);
end $$;

-- cerca cliente (per nome) o tessera (per seriale / etichetta)
create or replace function public.staff_clienti_cerca(p_testo text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare q text := '%' || lower(trim(coalesce(p_testo, ''))) || '%';
begin
  perform public._solo_staff();
  if length(trim(coalesce(p_testo, ''))) < 2 then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(x) from (
      (select jsonb_build_object(
        'tipo', 'persona', 'id', p.id,
        'nome', trim(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')),
        'saldo_cents', w.balance_cents, 'eta_verificata', p.eta_verificata,
        'bloccato_fino', p.bloccato_fino, 'limite_ora', p.limite_ora,
        'ultima_ora', (select count(*) from public.erogazioni e where e.user_id = p.id and e.alcolica
                          and e.stato in ('in_corso', 'fatta') and e.created_at > now() - interval '1 hour')) as x
        from public.profiles p left join public.wallets w on w.user_id = p.id
       where lower(coalesce(p.first_name, '') || ' ' || coalesce(p.last_name, '')) like q
       limit 15)
      union all
      (select jsonb_build_object(
        'tipo', 'tessera', 'id', t.uid,
        'nome', coalesce(t.etichetta, 'Tessera ' || t.uid),
        'saldo_cents', t.saldo_cents, 'eta_verificata', t.eta_verificata,
        'bloccato_fino', t.bloccata_fino, 'limite_ora', null,
        'ultima_ora', (select count(*) from public.erogazioni e where e.tessera_uid = t.uid and e.alcolica
                          and e.stato in ('in_corso', 'fatta') and e.created_at > now() - interval '1 hour'))
        from public.nfc_cards t
       where t.user_id is null and (lower(t.uid) like q or lower(coalesce(t.etichetta, '')) like q)
       limit 15)) s), '[]'::jsonb);
end $$;

-- età verificata, blocco (minuti, 0 = sblocca), limite all'ora (null = predefinito)
create or replace function public.staff_cliente_imposta(
  p_tipo text, p_id text,
  p_eta_verificata boolean default null,
  p_blocco_minuti integer default null,
  p_limite_ora integer default null,
  p_limite_predefinito boolean default false
) returns void
language plpgsql security definer set search_path = public as $$
declare v_blocco timestamptz;
begin
  perform public._solo_staff();
  if p_blocco_minuti is not null then
    v_blocco := case when p_blocco_minuti <= 0 then null
                     else now() + make_interval(mins => p_blocco_minuti) end;
  end if;
  if p_tipo = 'persona' then
    update public.profiles set
      eta_verificata = coalesce(p_eta_verificata, eta_verificata),
      bloccato_fino  = case when p_blocco_minuti is null then bloccato_fino else v_blocco end,
      limite_ora     = case when p_limite_predefinito then null
                            else coalesce(p_limite_ora, limite_ora) end
     where id = p_id::uuid;
  elsif p_tipo = 'tessera' then
    update public.nfc_cards set
      eta_verificata = coalesce(p_eta_verificata, eta_verificata),
      bloccata_fino  = case when p_blocco_minuti is null then bloccata_fino else v_blocco end
     where uid = upper(trim(p_id));
  else
    raise exception 'Tipo non valido';
  end if;
  -- se bloccato: annulla eventuali richieste in attesa
  if p_blocco_minuti is not null and p_blocco_minuti > 0 then
    update public.erogazioni set stato = 'annullata', finita_il = now(), nota = 'cliente bloccato'
     where stato = 'attesa'
       and ((p_tipo = 'persona' and user_id = p_id::uuid)
            or (p_tipo = 'tessera' and tessera_uid = upper(trim(p_id))));
  end if;
end $$;

-- ricarica in cassa: persona (saldo app) o tessera (nuova o esistente)
create or replace function public.staff_ricarica(
  p_tipo text, p_id text, p_importo_cents integer, p_metodo text,
  p_etichetta text default null, p_eta_verificata boolean default null
) returns integer
language plpgsql security definer set search_path = public as $$
declare v_new int; v_uid text;
begin
  perform public._solo_staff();
  if p_metodo not in ('contanti', 'pos') then raise exception 'Metodo non valido'; end if;
  if p_importo_cents is null or p_importo_cents <= 0 or p_importo_cents > 50000 then
    raise exception 'Importo non valido';
  end if;
  if p_tipo = 'persona' then
    update public.wallets set balance_cents = balance_cents + p_importo_cents, updated_at = now()
     where user_id = p_id::uuid returning balance_cents into v_new;
    if v_new is null then raise exception 'Portafoglio inesistente'; end if;
    insert into public.transactions (user_id, type, amount_cents, description)
    values (p_id::uuid, 'recharge', p_importo_cents, 'Ricarica in cassa (' || p_metodo || ')');
    if p_eta_verificata is not null then
      update public.profiles set eta_verificata = p_eta_verificata where id = p_id::uuid;
    end if;
  elsif p_tipo = 'tessera' then
    v_uid := upper(trim(p_id));
    if v_uid = '' then raise exception 'UID non valido'; end if;
    insert into public.nfc_cards (uid, user_id, active, etichetta, eta_verificata)
    values (v_uid, null, true, p_etichetta, coalesce(p_eta_verificata, false))
    on conflict (uid) do nothing;
    if exists (select 1 from public.nfc_cards where uid = v_uid and user_id is not null) then
      raise exception 'TESSERA_DI_UN_ACCOUNT';  -- quella si ricarica come persona
    end if;
    update public.nfc_cards set
      saldo_cents = saldo_cents + p_importo_cents,
      etichetta = coalesce(p_etichetta, etichetta),
      eta_verificata = coalesce(p_eta_verificata, eta_verificata)
     where uid = v_uid returning saldo_cents into v_new;
    insert into public.tessere_movimenti (tessera_uid, tipo, importo_cents, metodo, descrizione, staff_id)
    values (v_uid, 'ricarica', p_importo_cents, p_metodo, 'Ricarica in cassa', auth.uid());
  else
    raise exception 'Tipo non valido';
  end if;
  return v_new;
end $$;

create or replace function public.staff_impostazioni(
  p_limite_ora_default integer default null, p_secondi_conferma integer default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare imp public.spine_impostazioni;
begin
  perform public._solo_staff();
  update public.spine_impostazioni set
    limite_ora_default = coalesce(p_limite_ora_default, limite_ora_default),
    secondi_conferma   = coalesce(p_secondi_conferma, secondi_conferma)
   where id = 1 returning * into imp;
  return to_jsonb(imp);
end $$;

-- rimborso di una spillata (fusto finito a metà, problema allo spillatore…)
create or replace function public.staff_rimborsa(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare e public.erogazioni;
begin
  perform public._solo_staff();
  select * into e from public.erogazioni where id = p_id for update;
  if e.id is null then raise exception 'NON_TROVATA'; end if;
  if e.rimborsata then raise exception 'GIA_RIMBORSATA'; end if;
  if e.stato not in ('fatta', 'in_corso') or e.pagamento not in ('saldo', 'tessera') then
    raise exception 'NIENTE_DA_RIMBORSARE';
  end if;
  if e.pagamento = 'saldo' then
    update public.wallets set balance_cents = balance_cents + e.prezzo_cents, updated_at = now()
     where user_id = e.user_id;
    insert into public.transactions (user_id, type, amount_cents, description)
    values (e.user_id, 'refund', e.prezzo_cents, 'Rimborso spillata: ' || coalesce(e.bevanda, e.dispositivo));
  else
    update public.nfc_cards set saldo_cents = saldo_cents + e.prezzo_cents where uid = e.tessera_uid;
    insert into public.tessere_movimenti (tessera_uid, tipo, importo_cents, descrizione, staff_id)
    values (e.tessera_uid, 'ricarica', e.prezzo_cents, 'Rimborso spillata', auth.uid());
  end if;
  update public.erogazioni set rimborsata = true, da_rimborsare = false,
         nota = coalesce(nota || ' · ', '') || 'rimborsata'
   where id = e.id;
end $$;

-- ------------------------------------------------------------
-- 7. CHIUSURA DEI BUCHI ESISTENTI
-- ------------------------------------------------------------

-- 7a. tessere: niente più spesa/ricarica con la chiave pubblica
revoke execute on function public.nfc_lookup(text)                  from public, anon, authenticated;
revoke execute on function public.nfc_spend(text, integer, text)    from public, anon, authenticated;
revoke execute on function public.nfc_recharge(text, integer, text) from public, anon, authenticated;
grant  execute on function public.nfc_lookup(text)                  to service_role;
grant  execute on function public.nfc_spend(text, integer, text)    to service_role;
grant  execute on function public.nfc_recharge(text, integer, text) to service_role;

-- 7b. la ricarica da app non crea più soldi dal nulla
create or replace function public.wallet_recharge(
  p_amount_cents integer,
  p_description  text default 'Ricarica'
)
returns integer
language plpgsql security definer set search_path = public as $$
begin
  -- Riattivare quando c'è un pagamento vero (Stripe): l'accredito
  -- dovrà arrivare dalla conferma del pagamento, non dall'app.
  raise exception 'RICARICA_IN_CASSA';
end $$;

-- 7c. collegare una tessera: solo se libera (o già mia)
create or replace function public.nfc_register(
  p_uid     text,
  p_user_id uuid
)
returns void
language plpgsql security definer set search_path = public as $$
declare t public.nfc_cards; v_uid text := upper(trim(p_uid));
begin
  if p_uid is null or v_uid = '' then raise exception 'UID non valido'; end if;
  if p_user_id is null or p_user_id <> auth.uid() then raise exception 'Non autorizzato'; end if;

  select * into t from public.nfc_cards where uid = v_uid for update;
  if t.uid is null then
    insert into public.nfc_cards (uid, user_id, active) values (v_uid, p_user_id, true);
    return;
  end if;
  if t.user_id is not null and t.user_id <> p_user_id then
    raise exception 'TESSERA_GIA_COLLEGATA';
  end if;
  if t.user_id is null and t.saldo_cents > 0 then
    -- tessera con credito: il saldo passa all'account, ma lo fa lo staff in cassa
    raise exception 'TESSERA_CON_CREDITO';
  end if;
  update public.nfc_cards set user_id = p_user_id, active = true where uid = v_uid;
end $$;

-- ------------------------------------------------------------
-- 8. PERMESSI
-- ------------------------------------------------------------
do $$
declare f text;
begin
  -- interne: nessuno da fuori
  foreach f in array array[
    'public._hash(text)',
    'public._disp_auth(text, text, text)',
    'public._spine_pulizia()',
    'public._spine_controlli(public.dispositivi, uuid, text)',
    'public._spine_apri(public.dispositivi, text, text, uuid, text, uuid, text)',
    'public._erogazione_json(public.erogazioni)',
    'public._solo_staff()',
    'public._profili_campi_staff()'
  ] loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
  end loop;

  -- dispositivi (spillatori, totem): chiave pubblica + chiave del dispositivo
  foreach f in array array[
    'public.disp_poll(text, text, boolean, boolean)',
    'public.disp_tessera(text, text, text)',
    'public.disp_avvia(text, text, uuid)',
    'public.disp_fine(text, text, uuid, integer, text)',
    'public.disp_nfc_lookup(text, text, text)',
    'public.disp_nfc_spend(text, text, text, integer, text)',
    'public.disp_nfc_recharge(text, text, text, integer, text)',
    'public.spina_info(text)'
  ] loop
    execute 'revoke all on function ' || f || ' from public';
    execute 'grant execute on function ' || f || ' to anon, authenticated';
  end loop;

  -- clienti e staff: serve il login
  foreach f in array array[
    'public.spina_richiedi(text)',
    'public.spina_stato(uuid)',
    'public.spina_annulla(uuid)',
    'public.staff_spine()',
    'public.staff_dispositivo_salva(text, text, text, text, integer, boolean, integer, boolean)',
    'public.staff_spina_attiva(text, boolean)',
    'public.staff_eroga(text, text, text)',
    'public.staff_annulla(uuid)',
    'public.staff_rimborsa(uuid)',
    'public.staff_erogazioni(integer)',
    'public.staff_clienti_cerca(text)',
    'public.staff_cliente_imposta(text, text, boolean, integer, integer, boolean)',
    'public.staff_ricarica(text, text, integer, text, text, boolean)',
    'public.staff_impostazioni(integer, integer)'
  ] loop
    execute 'revoke all on function ' || f || ' from public, anon';
    execute 'grant execute on function ' || f || ' to authenticated';
  end loop;
end $$;

-- ------------------------------------------------------------
-- 9. PRIMO SPILLATORE DI PROVA (si cambia dal pannello staff)
--    Chiave del simulatore: "prova-S1". Per uno spillatore vero
--    generare una chiave nuova dal pannello staff.
-- ------------------------------------------------------------
insert into public.dispositivi (codice, tipo, nome, bevanda, prezzo_cents, alcolica, ml_porzione, chiave_hash)
values ('S1', 'spina', 'Spina 1', 'Bionda alla spina', 500, true, 400, public._hash('prova-S1'))
on conflict (codice) do nothing;

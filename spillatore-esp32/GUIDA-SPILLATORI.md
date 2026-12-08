# CamOn · Spillatori self-service

## Cosa c'è

| File | A cosa serve |
|---|---|
| `supabase/34_spillatori.sql` | Il "cervello": spillatori, erogazioni, limiti, tessere senza account. **Chiude anche i buchi del saldo.** |
| `spina.html?s=S1` | La pagina che si apre sul telefono toccando il tag NFC dello spillatore S1. |
| `spine-staff.html` | Pannello del barista: stato spine, Contanti/POS, storico, clienti (18+, pausa, limiti, ricariche), nuovi spillatori. Nell'app: Impostazioni → **Spillatori** (solo staff). |
| `spine-simulatore.html` | Uno spillatore reverse tap finto sul computer: relè, bobina, flussometro, fine fusto, selettore a chiave. |
| `spine-prova.html` | Telefono + spillatore + staff insieme, con un database finto nel browser. Per vedere e far vedere come funziona. |
| `spillatore-esp32/spillatore-esp32.ino` | Programma per la centralina ESP32, costruito sul banco di prova `reverse_tap_test` (da collaudare). |

## Come funziona una spillata (spina reverse tap)

1. Il cliente tocca il tag col telefono e preme **Conferma**. In alternativa appoggia la tessera o il braccialetto al lettore.
2. Il relè si chiude e la base della spina si accende in verde. Il cliente ha 60 secondi per appoggiare il bicchiere.
3. Il cliente appoggia il bicchiere: la bobina del reverse tap si accende e si riempie dal basso. **Solo ora** il server scala il saldo.
   Vale anche con tessera, braccialetto e contanti/POS. Se il bicchiere era già sulla base quando è arrivato il pagamento, non parte: va sollevato e riappoggiato. Lo vede il sensore di presenza sulla base (D14), perché la bobina si legge solo a relè chiuso.
4. La spina si ferma da sola in uno di questi casi:
   - dose raggiunta (dal flussometro);
   - bicchiere sollevato e non riappoggiato entro 3 secondi;
   - fusto finito;
   - tempo massimo di sicurezza.

   Lo storico registra i ml usciti davvero.
5. Se il bicchiere non viene appoggiato entro il tempo, la richiesta scade: **nessun addebito** e relè aperto.
6. Fusto finito a metà: la spillata resta **"da rimborsare"** e lo staff la rimborsa con un tocco nello Storico. Finché il sensore segna fusto vuoto la spina non accetta richieste.
7. Selettore a chiave su "libera": la spina eroga senza pagamento (uso del banco) e non accetta richieste dai clienti.

Il prezzo lo decide sempre il server, mai il telefono o lo spillatore. Senza rete il relè resta aperto: la spina è bloccata.
La dose si ferma anche dentro il conteggio degli impulsi del flussometro, quindi funziona pure mentre la scheda aspetta la risposta del server.

## Per attivarlo davvero (in quest'ordine)

1. **Quando farlo**: a locale chiuso. Tra il punto 2 e il punto 4 il totem non accetta tessere, perché non ha ancora la sua chiave.
2. **Supabase → SQL Editor**: incolla ed esegui `supabase/34_spillatori.sql`. Si può rieseguire senza danni. Effetti:
   - la ricarica da app risponde "le ricariche si fanno in cassa o al totem", finché non c'è Stripe;
   - spesa e ricarica da tessera non funzionano più con la chiave pubblica.
3. **Pubblica i file** sul sito (GitHub Pages), come per camon.html.
4. **Pannello staff → + Nuovo spillatore o totem**:
   - **totem** (es. `T1`): apri una volta sul totem l'indirizzo che compare, `totem.html?dispositivo=T1&chiave=…`;
   - **spillatore** (es. `S1`): copia la chiave nella centralina. La chiave si vede una volta sola; se la perdi, "Modifica → Genera nuova".
   - Lo spillatore di prova `S1` creato dall'SQL ha la chiave `prova-S1`: **generane una nuova** prima di usarlo sul serio.
5. **Tag NFC**: con un'app gratuita (es. NFC Tools) scrivi sul tag un record URL con l'indirizzo che il pannello mostra (`…/spina.html?s=S1`).
6. **Età**: la prima volta ogni cliente passa in cassa con un documento. Il barista lo cerca in "Clienti" e preme "Documento visto: 18+". Senza questo passaggio le spine alcoliche non si aprono.

## Hardware per una spina

È lo stesso del banco di prova `reverse_tap_test/`, con gli stessi pin:
- relè su D26;
- bobina del reverse tap letta dall'optoisolatore su D27;
- flussometro su D25;
- fine fusto su D32;
- selettore a chiave su D33;
- **nuovo:** sensore di presenza bicchiere sulla base su D14 (a GND = bicchiere presente). Va bene un reed magnetico sotto la base (il bicchiere reverse tap ha già il disco magnetico) oppure un sensore IR con uscita a collettore aperto. Senza sensore basta mettere `USA_SENSORE_BASE = false`, ma allora un bicchiere lasciato sopra parte subito;
- PN532 in I2C su D21/D22.

Si aggiungono il Wi-Fi (rete separata da quella dei clienti), un display (OLED o LCD) e il tag NFC NTAG213/215 per il telefono.

Prima di metterla in servizio:
- tarare il flussometro (comando `z` del banco di prova, poi un bicchiere graduato) e scrivere il valore in `IMPULSI_PER_LITRO`;
- controllare la logica della bobina (`BOBINA_ATTIVA_BASSA`, come il comando `i`).

## Ancora da fare / da decidere

- **Legale**: chiedere a un consulente o al commercialista:
  - vendita self-service di alcolici;
  - verifica età;
  - limiti per chi ha bevuto troppo;
  - scontrino e IVA del credito prepagato (alla ricarica o al consumo).
- **Stripe**: ricarica con carta dall'app. Finché non c'è, la ricarica da app resta spenta.
- **POS del totem**: oggi il totem accredita senza una conferma vera del pagamento. Va collegato al POS prima di usarlo in self-service.
- **Sicurezza centralina**: mettere il certificato di supabase.co al posto di `setInsecure()`. Wi-Fi degli spillatori separato da quello dei clienti.
- **NTAG 424 DNA** (fase dopo): tag con codice diverso a ogni lettura. Il server dovrà verificarlo in `spina_richiedi`, contro link condivisi e tag truffa.
- **Display** sulla centralina (OLED o LCD) al posto dei messaggi sulla seriale.

## Test

`supabase/34_spillatori.sql` è stato provato con 81 casi su un Postgres locale con lo schema vero (file 01–20): `cd supabase/demo && npm i @electric-sql/pglite@0.3 && node test-spillatori.mjs`. I casi coprono:
- buchi chiusi;
- telefono;
- scadenza senza addebito;
- fusto vuoto e rimborso;
- selettore a chiave;
- saldo insufficiente;
- limite orario;
- blocco;
- tessere con e senza account;
- furto di tessere;
- contanti/POS;
- nuovi dispositivi;
- totem.

Non è ancora stato eseguito sul Supabase vero.

# CamOn · Spillatori self-service

## Cosa c'è

| File | A cosa serve |
|---|---|
| `supabase/34_spillatori.sql` | Il "cervello": spillatori, erogazioni, limiti, tessere senza account. **Chiude anche i buchi del saldo.** |
| `spina.html?s=S1` | La pagina che si apre sul telefono toccando il tag NFC dello spillatore S1. |
| `spine-staff.html` | Pannello del barista: stato spine, Contanti/POS, storico, clienti (18+, pausa, limiti, ricariche), nuovi spillatori. Nell'app: Impostazioni → **Spillatori** (solo staff). |
| `spine-simulatore.html` | Uno spillatore finto sul computer: si comporta come la centralina vera. |
| `spine-prova.html` | Telefono + spillatore + staff insieme, con un database finto nel browser. Per vedere e far vedere come funziona. |
| `spillatore-esp32/spillatore-esp32.ino` | Bozza del programma per la centralina ESP32 (da collaudare). |

## Come funziona una spillata

1. Il cliente tocca il tag col telefono e preme **Conferma**. In alternativa appoggia la tessera o il braccialetto al lettore.
2. Lo spillatore accende il pulsante. Ci sono 20 secondi per mettere il bicchiere e premere.
3. Il cliente preme il pulsante. **Solo ora** il server scala il saldo e la valvola si apre.
4. La valvola si chiude in uno di questi casi:
   - la porzione è finita;
   - il bicchiere viene tolto;
   - il pulsante viene premuto di nuovo.

   Lo storico registra i ml usciti davvero.
5. Se nessuno preme il pulsante, la richiesta scade e **non si addebita niente**.

Il prezzo lo decide sempre il server, mai il telefono o lo spillatore. Senza rete la valvola resta chiusa.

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

## Hardware per una spina (prototipo)

- ESP32 DevKit
- lettore PN532 (I2C)
- elettrovalvola per uso alimentare (adatta a birra/CO₂) con relè o MOSFET e alimentatore dedicato
- misuratore di flusso (tipo YF-S201, da tarare)
- pulsante con LED
- sensore IR per il bicchiere
- tag NFC NTAG213/215 per il telefono

Prima di metterla sotto pressione:
- collaudo al banco con acqua;
- parere di chi installa impianti di spillatura. In alternativa si può comprare un impianto self-service già certificato e collegarlo a questo backend.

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

`supabase/34_spillatori.sql` è stato provato con 63 casi su un Postgres locale con lo schema vero (file 01–20). I casi coprono:
- buchi chiusi;
- telefono;
- scadenza senza addebito;
- saldo insufficiente;
- limite orario;
- blocco;
- tessere con e senza account;
- furto di tessere;
- contanti/POS;
- nuovi dispositivi;
- totem.

Non è ancora stato eseguito sul Supabase vero.

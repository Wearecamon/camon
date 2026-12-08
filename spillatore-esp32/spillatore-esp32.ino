/* ============================================================
   CamOn · centralina spillatore REVERSE TAP (ESP32) — BOZZA
   Parte dal banco di prova reverse_tap_test.ino (stessi pin, stessa
   logica di relè/bobina/flussometro/fine fusto/selettore) e aggiunge
   il collegamento al server. NON ancora compilata né provata: prima
   di metterla sotto pressione va collaudata al banco.

   Come funziona (uguale a spine-simulatore.html):
     - ogni secondo chiede al server se qualcuno ha pagato (disp_poll),
       e intanto gli dice se il fusto è vuoto o il selettore è su "libera"
     - tessera al lettore -> disp_tessera
     - pagato -> relè CHIUSO: la spina è abilitata
     - il cliente appoggia il bicchiere -> la bobina del reverse tap si
       accende -> disp_avvia: QUI si addebita (se fallisce: relè aperto)
     - fine sessione (relè aperto + disp_fine con i ml del flussometro):
         dose raggiunta / bicchiere tolto da 3 s / fusto vuoto /
         tempo massimo
     - pagato ma nessun bicchiere entro il tempo: il server scade la
       richiesta, nessun addebito, relè aperto
     - senza rete: relè APERTO (spina bloccata), tranne erogazione libera
     - bicchiere lasciato sulla base quando arriva il pagamento: il relè
       resta aperto finché il sensore di presenza (D14) non vede il
       bicchiere sollevato; poi si chiude e parte solo riappoggiandolo.
       Vale per telefono, tessera, braccialetto e contanti/POS.

   Librerie: ArduinoJson 7.x, Adafruit PN532.  Scheda: ESP32 Dev Module.
   ============================================================ */

#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>
#include <Wire.h>
#include <Adafruit_PN532.h>

// ---------- DA COMPILARE ----------
const char* WIFI_NOME     = "CamOn-Spine";          // rete SEPARATA da quella dei clienti
const char* WIFI_PASSWORD = "cambiami";
const char* SUPABASE_URL  = "https://vbwttxfkyvbrmykwodqi.supabase.co";
const char* SUPABASE_KEY  = "sb_publishable_7iZyVXYEmYL6Ne1nf5R9Cg_gTgrMKWv";  // chiave pubblica
const char* CODICE        = "S1";                    // dal pannello staff
const char* CHIAVE        = "INCOLLA-QUI-LA-CHIAVE"; // dal pannello staff (segreta!)

// ---------- PIN (come il banco di prova) ----------
const int PIN_RELE   = 26;   // IN del relè (ponticello su H: HIGH = relè chiuso = spina abilitata)
const int PIN_BOBINA = 27;   // V1 dell'optoisolatore sulla bobina del reverse tap
const int PIN_FLUSSO = 25;   // flussometro -> 47k -> D25
const int PIN_FUSTO  = 32;   // a GND = fusto vuoto
const int PIN_LIBERA = 33;   // a GND = erogazione libera (selettore a chiave)
const int PIN_BASE   = 14;   // sensore presenza bicchiere sulla base: a GND = bicchiere presente
                             // (reed magnetico sotto la base, o IR con uscita a collettore aperto)
// PN532 in I2C su D21 (SDA) e D22 (SCL), senza IRQ e RESET

// ---------- TARATURA ----------
const float    IMPULSI_PER_LITRO = 450.0;  // da tarare con il comando "z" del banco di prova
const bool     BOBINA_ATTIVA_BASSA = true; // come "i" nel banco di prova
const uint32_t PAUSA_MAX_MS = 3000;        // bicchiere sollevato: tempo per riappoggiarlo
const uint32_t TEMPO_MAX_MS = 30000;       // sicurezza: bobina accesa in tutto
const uint32_t STABILE_MS   = 40;          // anti-rimbalzo
const uint32_t POLL_MS      = 1000;
const bool     USA_SENSORE_BASE = true;    // false = senza sensore (il bicchiere già sopra partirebbe subito)

Adafruit_PN532 nfc(-1, -1);
bool nfcPresente = false;

// ---------- flussometro ----------
volatile uint32_t impulsi = 0;
volatile uint32_t ultimoImpulsoUs = 0;
// Sicurezza: la dose si ferma QUI, dentro il conteggio degli impulsi, così
// funziona anche mentre la scheda è bloccata ad aspettare il server.
volatile bool     doseAttiva = false;
volatile uint32_t doseFinoA = 0;
void IRAM_ATTR suImpulso() {
  uint32_t ora = micros();
  if (ora - ultimoImpulsoUs >= 1000) {
    impulsi = impulsi + 1; ultimoImpulsoUs = ora;
    if (doseAttiva && impulsi >= doseFinoA) { digitalWrite(26 /* PIN_RELE */, LOW); doseAttiva = false; }
  }
}

// ---------- ingressi con anti-rimbalzo ----------
struct Ingresso { int pin; bool basso; bool grezzo; uint32_t cambio; };
Ingresso inBobina = {PIN_BOBINA, false, false, 0};
Ingresso inFusto  = {PIN_FUSTO,  false, false, 0};
Ingresso inLibera = {PIN_LIBERA, false, false, 0};
Ingresso inBase   = {PIN_BASE,   false, false, 0};
bool aggiorna(Ingresso &in) {
  bool g = digitalRead(in.pin) == LOW;
  uint32_t ora = millis();
  if (g != in.grezzo) { in.grezzo = g; in.cambio = ora; }
  if (g != in.basso && ora - in.cambio >= STABILE_MS) { in.basso = g; return true; }
  return false;
}
bool bobinaAccesa()    { return BOBINA_ATTIVA_BASSA ? inBobina.basso : !inBobina.basso; }
bool fustoVuoto()      { return inFusto.basso; }
bool selettoreLibero() { return inLibera.basso; }
bool bicchiereSullaBase() { return USA_SENSORE_BASE && inBase.basso; }

// ---------- stato ----------
String idRichiesta = "";     // pagato, in attesa del bicchiere
String idSessione  = "";     // spillata partita (addebitata)
bool   attendiSollevamento = false;  // pagato con il bicchiere già sopra: va sollevato e riappoggiato
int    doseMl = 400;
uint32_t impulsiInizio = 0, tempoBobinaMs = 0, bobinaAccesaDa = 0, bobinaSpentaDa = 0, ultimoPoll = 0;
bool online = false;

void rele(bool chiudi) { digitalWrite(PIN_RELE, chiudi ? HIGH : LOW); }
int mlSessione() { return (int)((impulsi - impulsiInizio) * 1000.0 / IMPULSI_PER_LITRO); }
void mostra(const String& t) { Serial.println("[display] " + t); }   // TODO: display OLED/LCD

// ---------- server ----------
bool rpc(const char* fn, JsonDocument& args, JsonDocument& risposta, String& errore) {
  if (WiFi.status() != WL_CONNECTED) { errore = "rete"; return false; }
  WiFiClientSecure client;
  client.setInsecure();   // TODO produzione: client.setCACert(<certificato radice di supabase.co>)
  HTTPClient http;
  http.setTimeout(4000);
  http.begin(client, String(SUPABASE_URL) + "/rest/v1/rpc/" + fn);
  http.addHeader("Content-Type", "application/json");
  http.addHeader("apikey", SUPABASE_KEY);
  http.addHeader("Authorization", String("Bearer ") + SUPABASE_KEY);
  args["p_codice"] = CODICE;
  args["p_chiave"] = CHIAVE;
  String corpo; serializeJson(args, corpo);
  int codice = http.POST(corpo);
  String testo = http.getString();
  http.end();
  if (codice <= 0) { errore = "rete"; return false; }
  if (codice >= 300) { JsonDocument e; deserializeJson(e, testo); errore = e["message"] | testo; return false; }
  if (deserializeJson(risposta, testo)) { errore = "json"; return false; }
  return true;
}

void poll() {
  JsonDocument a, r; String err;
  a["p_fusto_vuoto"] = fustoVuoto();
  a["p_libera"] = selettoreLibero();
  online = rpc("disp_poll", a, r, err);
  if (selettoreLibero()) return;                      // erogazione libera: decide la chiave
  if (idSessione != "") return;                       // sta spillando: non toccare il relè
  if (!online) { idRichiesta = ""; rele(false); mostra("NESSUNA RETE - spina bloccata"); return; }
  doseMl = r["ml_porzione"] | 400;
  JsonVariant e = r["erogazione"];
  if (!e.isNull() && String((const char*)e["stato"]) == "attesa" && !fustoVuoto()) {
    String id = (const char*)e["id"];
    if (id != idRichiesta) { idRichiesta = id; abilitata(); }
    rele(!attendiSollevamento);
    if (attendiSollevamento) mostra("SOLLEVA IL BICCHIERE E RIAPPOGGIALO");
    else mostra("APPOGGIA IL BICCHIERE " + String((int)(e["secondi"] | 0)) + "s");
  } else {
    if (idRichiesta != "") Serial.println("Richiesta scaduta o annullata: rele' aperto");
    idRichiesta = "";
    attendiSollevamento = false;
    rele(false);
    if (fustoVuoto()) mostra("FUSTO VUOTO");
    else if (!(r["attivo"] | false)) mostra("FUORI SERVIZIO");
    else mostra(String((const char*)(r["bevanda"] | "CAMON")) + " - avvicina telefono o tessera");
  }
}

// appena pagato: se il bicchiere è già sulla base non deve partire da solo
void abilitata() {
  attendiSollevamento = bicchiereSullaBase();
  if (attendiSollevamento) Serial.println("Pagamento OK, bicchiere gia' sulla base: rele' aperto finche' non lo sollevano");
  else Serial.println("Pagamento OK: rele' CHIUSO, si puo' spillare");
}

void gestisciBase(bool cambiato) {
  if (!cambiato) return;
  if (!bicchiereSullaBase() && attendiSollevamento) {
    attendiSollevamento = false;
    if (idRichiesta != "" && idSessione == "") {
      rele(true);                                     // ora sì: si parte riappoggiandolo
      mostra("APPOGGIA IL BICCHIERE");
    }
  }
}

void tessera(const String& uid) {
  if (idSessione != "" || selettoreLibero()) return;
  if (fustoVuoto()) { mostra("FUSTO VUOTO"); return; }
  JsonDocument a, r; String err;
  a["p_uid"] = uid;
  if (!rpc("disp_tessera", a, r, err)) { mostra("RIFIUTATA: " + err); return; }
  idRichiesta = (const char*)r["id"];
  abilitata();
  rele(!attendiSollevamento);
  mostra(attendiSollevamento ? "OK - SOLLEVA IL BICCHIERE E RIAPPOGGIALO" : "OK - APPOGGIA IL BICCHIERE");
}

// la bobina si è accesa con una richiesta pagata: parte la spillata e si addebita
void avvia() {
  idSessione = idRichiesta; idRichiesta = "";
  noInterrupts();
  impulsiInizio = impulsi;
  doseFinoA = impulsiInizio + (uint32_t)(doseMl * IMPULSI_PER_LITRO / 1000.0);
  doseAttiva = true;
  interrupts();
  tempoBobinaMs = 0; bobinaAccesaDa = millis(); bobinaSpentaDa = 0;
  JsonDocument a, r; String err;
  a["p_id"] = idSessione;
  if (!rpc("disp_avvia", a, r, err) || !r["errore"].isNull()) {
    doseAttiva = false;
    rele(false);                                       // addebito non riuscito: si ferma subito
    mostra("RIFIUTATA: " + (err.length() ? err : String((const char*)r["errore"])));
    idSessione = "";
    return;
  }
  doseMl = r["ml_porzione"] | doseMl;
  noInterrupts(); doseFinoA = impulsiInizio + (uint32_t)(doseMl * IMPULSI_PER_LITRO / 1000.0); interrupts();
  mostra("SPILLO...");
}

void fine(const char* motivo) {
  doseAttiva = false;
  rele(false);                                         // prima si blocca la spina, poi il server
  if (bobinaAccesaDa) { tempoBobinaMs += millis() - bobinaAccesaDa; bobinaAccesaDa = 0; }
  int ml = mlSessione();
  Serial.printf("Rele' APERTO (%s), %d ml, bobina %lu ms\n", motivo, ml, (unsigned long)tempoBobinaMs);
  for (int i = 0; i < 5; i++) {                        // la fine va comunicata: riprova
    JsonDocument a, r; String err;
    a["p_id"] = idSessione; a["p_ml"] = ml; a["p_motivo"] = motivo;
    if (rpc("disp_fine", a, r, err)) break;
    delay(1000);
  }
  idSessione = "";
  if (String(motivo) == "dose") mostra("PIENO! solleva il bicchiere");
  else if (String(motivo) == "fusto_vuoto") mostra("FUSTO FINITO - rimborso al banco");
  else mostra("FATTO");
}

void gestisciBobina(bool cambiata) {
  if (!cambiata || selettoreLibero()) return;
  if (bobinaAccesa()) {
    if (idSessione != "") { bobinaAccesaDa = millis(); bobinaSpentaDa = 0; }      // riappoggiato
    else if (idRichiesta != "") avvia();                                       // primo appoggio
  } else if (idSessione != "" && bobinaAccesaDa) {
    tempoBobinaMs += millis() - bobinaAccesaDa; bobinaAccesaDa = 0; bobinaSpentaDa = millis();
    mostra("RIAPPOGGIA ENTRO 3s");
  }
}

void gestisciSessione() {
  if (idSessione == "") return;
  uint32_t tempo = tempoBobinaMs + (bobinaAccesaDa ? millis() - bobinaAccesaDa : 0);
  if (fustoVuoto())                                        fine("fusto_vuoto");
  else if (mlSessione() >= doseMl)                         fine("dose");
  else if (tempo >= TEMPO_MAX_MS)                          fine("tempo");
  else if (!bobinaAccesaDa && bobinaSpentaDa && millis() - bobinaSpentaDa >= PAUSA_MAX_MS) fine("bicchiere_tolto");
}

void gestisciSelettore(bool cambiato) {
  if (!cambiato) return;
  if (selettoreLibero()) {
    if (idSessione != "") fine("selettore");
    idRichiesta = "";
    rele(true);
    mostra("EROGAZIONE LIBERA (chiave)");
  } else {
    rele(false);
    mostra("Selettore normale");
  }
  ultimoPoll = 0;   // avvisa subito il server
}

// ---------- tessera ----------
uint8_t ultimoUid[7]; uint8_t ultimoUidLen = 0; uint32_t ultimaTessera = 0, ultimaLetturaNfc = 0;
void controllaTessera() {
  if (!nfcPresente || millis() - ultimaLetturaNfc < 250) return;
  ultimaLetturaNfc = millis();
  uint8_t uid[7]; uint8_t len = 0;
  if (!nfc.readPassiveTargetID(PN532_MIFARE_ISO14443A, uid, &len, 50)) return;
  bool stessa = len == ultimoUidLen && memcmp(uid, ultimoUid, len) == 0;
  if (stessa && millis() - ultimaTessera < 3000) return;   // tessera lasciata appoggiata
  memcpy(ultimoUid, uid, len); ultimoUidLen = len; ultimaTessera = millis();
  String s = ""; for (uint8_t i = 0; i < len; i++) { if (uid[i] < 16) s += "0"; s += String(uid[i], HEX); }
  s.toUpperCase();
  tessera(s);
}

// ---------- avvio ----------
void setup() {
  pinMode(PIN_RELE, OUTPUT); rele(false);
  pinMode(PIN_BOBINA, INPUT_PULLUP);
  pinMode(PIN_FUSTO, INPUT_PULLUP);
  pinMode(PIN_LIBERA, INPUT_PULLUP);
  pinMode(PIN_BASE, INPUT_PULLUP);
  pinMode(PIN_FLUSSO, INPUT);
  attachInterrupt(digitalPinToInterrupt(PIN_FLUSSO), suImpulso, RISING);
  Serial.begin(115200);
  delay(500);
  Serial.println("=== CamOn - spillatore reverse tap ===");

  Wire.begin(21, 22);
  nfc.begin();
  if (nfc.getFirmwareVersion()) { nfcPresente = true; nfc.SAMConfig(); }
  else Serial.println("Lettore NFC non trovato");

  for (Ingresso *in : {&inBobina, &inFusto, &inLibera, &inBase}) { in->grezzo = in->basso = digitalRead(in->pin) == LOW; in->cambio = millis(); }
  if (selettoreLibero()) gestisciSelettore(true);

  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_NOME, WIFI_PASSWORD);
}

void loop() {
  gestisciBase(aggiorna(inBase));
  gestisciBobina(aggiorna(inBobina));
  aggiorna(inFusto);
  gestisciSelettore(aggiorna(inLibera));
  gestisciSessione();
  if (idSessione != "") return;          // mentre spilla: solo sensori, niente rete né lettore
  controllaTessera();
  if (millis() - ultimoPoll > POLL_MS) { ultimoPoll = millis(); poll(); }
}

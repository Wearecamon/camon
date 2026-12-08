/* ============================================================
   CamOn · centralina spillatore (ESP32) — BOZZA DI PARTENZA
   NON ancora provata su una scheda vera: va compilata e collaudata
   al banco prima di collegare una valvola sotto pressione.

   Fa la stessa cosa di spine-simulatore.html:
     - ogni secondo chiede al server se c'è una spillata da fare (disp_poll)
     - legge tessere/braccialetti con il PN532 (disp_tessera)
     - pulsante premuto + bicchiere sotto -> disp_pulsante -> apre la valvola
     - conta i ml con il misuratore di flusso, chiude a porzione finita
       o se il bicchiere viene tolto o se si ripreme il pulsante -> disp_fine
     - senza rete o senza risposta: la valvola resta CHIUSA

   Librerie (Gestione librerie di Arduino IDE):
     - ArduinoJson (Benoit Blanchon) 7.x
     - Adafruit PN532
   Scheda: "ESP32 Dev Module".

   Collegamenti (cambiabili qui sotto):
     PN532 (modalità I2C) SDA 21, SCL 22, IRQ 4, RST 5
     Relè/MOSFET elettrovalvola  -> PIN_VALVOLA (HIGH = aperta)
     Pulsante (a massa)          -> PIN_PULSANTE (pull-up interno)
     LED del pulsante            -> PIN_LED
     Misuratore di flusso (impulsi) -> PIN_FLUSSO
     Sensore bicchiere IR (LOW = bicchiere presente) -> PIN_BICCHIERE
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

// ---------- PIN ----------
const int PIN_VALVOLA   = 26;
const int PIN_PULSANTE  = 27;
const int PIN_LED       = 25;
const int PIN_FLUSSO    = 34;
const int PIN_BICCHIERE = 33;
const int PN532_IRQ = 4, PN532_RST = 5;

// ---------- TARATURA ----------
const float IMPULSI_PER_LITRO = 450.0;   // YF-S201 circa 450; tarare con un bicchiere graduato
const unsigned long POLL_MS   = 1000;
const unsigned long MAX_EROGAZIONE_MS = 60000;  // sicurezza: oltre questo chiude comunque
const bool USA_SENSORE_BICCHIERE = true;

Adafruit_PN532 nfc(PN532_IRQ, PN532_RST);
volatile unsigned long impulsi = 0;
void IRAM_ATTR suImpulso() { impulsi++; }

String idErogazione = "";     // richiesta in attesa del pulsante
bool valvolaAperta = false;
int porzioneMl = 400;
unsigned long aperturaMs = 0, ultimoPoll = 0;
String ultimoUid = ""; unsigned long ultimoUidMs = 0;

// ------------------------------------------------------------
void valvola(bool apri) {
  digitalWrite(PIN_VALVOLA, apri ? HIGH : LOW);
  valvolaAperta = apri;
}
bool bicchiereSotto() { return !USA_SENSORE_BICCHIERE || digitalRead(PIN_BICCHIERE) == LOW; }
int mlErogati() { return (int)(impulsi * 1000.0 / IMPULSI_PER_LITRO); }

// chiamata al server: POST /rest/v1/rpc/<fn> con JSON, risposta JSON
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
  if (codice >= 300) {
    JsonDocument e; deserializeJson(e, testo);
    errore = e["message"] | testo;
    return false;
  }
  if (deserializeJson(risposta, testo)) { errore = "json"; return false; }
  return true;
}

void mostra(const String& riga) { Serial.println("[display] " + riga); }  // TODO: display LCD/OLED

// ------------------------------------------------------------
void poll() {
  JsonDocument a, r; String err;
  if (!rpc("disp_poll", a, r, err)) { mostra("NESSUNA RETE"); idErogazione = ""; return; }
  if (!(r["attivo"] | false)) { mostra("FUORI SERVIZIO"); idErogazione = ""; return; }
  porzioneMl = r["ml_porzione"] | 400;
  JsonVariant e = r["erogazione"];
  if (!e.isNull() && String((const char*)e["stato"]) == "attesa") {
    idErogazione = (const char*)e["id"];
    mostra("BICCHIERE SOTTO E PREMI " + String((int)(e["secondi"] | 0)) + "s");
  } else {
    idErogazione = "";
    mostra(String((const char*)(r["bevanda"] | "CAMON")) + " - avvicina tel. o tessera");
  }
}

void tessera(const String& uid) {
  JsonDocument a, r; String err;
  a["p_uid"] = uid;
  if (!rpc("disp_tessera", a, r, err)) { mostra("RIFIUTATA: " + err); return; }
  idErogazione = (const char*)r["id"];
  mostra("OK - bicchiere e pulsante");
}

void pulsante() {
  if (valvolaAperta) { chiudi("pulsante"); return; }          // secondo tocco = stop
  if (idErogazione == "") { mostra("AVVICINA PRIMA TEL. O TESSERA"); return; }
  if (!bicchiereSotto()) { mostra("METTI IL BICCHIERE"); return; }
  JsonDocument a, r; String err;
  a["p_id"] = idErogazione;
  if (!rpc("disp_pulsante", a, r, err)) { mostra("RIFIUTATA: " + err); idErogazione = ""; return; }
  if (!r["errore"].isNull()) { mostra("SALDO INSUFFICIENTE"); idErogazione = ""; return; }
  porzioneMl = r["ml_porzione"] | porzioneMl;
  noInterrupts(); impulsi = 0; interrupts();
  aperturaMs = millis();
  valvola(true);                       // l'addebito è già avvenuto sul server
  mostra("SPILLO...");
}

void chiudi(const char* perche) {
  valvola(false);                      // prima si chiude, poi si parla col server
  int ml = mlErogati();
  mostra(String("CHIUSA (") + perche + ") " + ml + " ml");
  for (int i = 0; i < 5; i++) {        // la fine va comunicata: riprova
    JsonDocument a, r; String err;
    a["p_id"] = idErogazione; a["p_ml"] = ml;
    if (rpc("disp_fine", a, r, err)) break;
    delay(1000);
  }
  idErogazione = "";
}

// ------------------------------------------------------------
void setup() {
  Serial.begin(115200);
  pinMode(PIN_VALVOLA, OUTPUT); valvola(false);
  pinMode(PIN_PULSANTE, INPUT_PULLUP);
  pinMode(PIN_LED, OUTPUT);
  pinMode(PIN_BICCHIERE, INPUT_PULLUP);
  pinMode(PIN_FLUSSO, INPUT);
  attachInterrupt(digitalPinToInterrupt(PIN_FLUSSO), suImpulso, FALLING);

  nfc.begin();
  if (!nfc.getFirmwareVersion()) mostra("LETTORE NFC NON TROVATO");
  nfc.SAMConfig();

  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_NOME, WIFI_PASSWORD);
  mostra("CONNESSIONE...");
}

bool pulsantePrima = HIGH; unsigned long pulsanteMs = 0;

void loop() {
  // 1) valvola aperta: controlli di sicurezza continui
  if (valvolaAperta) {
    if (mlErogati() >= porzioneMl)                    chiudi("porzione");
    else if (!bicchiereSotto())                       chiudi("bicchiere tolto");
    else if (millis() - aperturaMs > MAX_EROGAZIONE_MS) chiudi("tempo massimo");
  }

  // 2) pulsante (con antirimbalzo)
  bool p = digitalRead(PIN_PULSANTE);
  if (p == LOW && pulsantePrima == HIGH && millis() - pulsanteMs > 250) { pulsanteMs = millis(); pulsante(); }
  pulsantePrima = p;

  // 3) LED: lampeggia quando aspetta il pulsante, fisso mentre spilla
  digitalWrite(PIN_LED, valvolaAperta ? HIGH : (idErogazione != "" ? ((millis() / 400) % 2) : LOW));

  if (valvolaAperta) return;   // mentre spilla niente rete né lettore: solo sicurezza

  // 4) tessera al lettore (attesa breve per non bloccare il resto)
  uint8_t uid[7]; uint8_t len = 0;
  if (nfc.readPassiveTargetID(PN532_MIFARE_ISO14443A, uid, &len, 50)) {
    String s = ""; for (int i = 0; i < len; i++) { if (uid[i] < 16) s += "0"; s += String(uid[i], HEX); }
    s.toUpperCase();
    if (s != ultimoUid || millis() - ultimoUidMs > 3000) { ultimoUid = s; ultimoUidMs = millis(); tessera(s); }
  }

  // 5) ogni secondo: chiedi al server
  if (millis() - ultimoPoll > POLL_MS) { ultimoPoll = millis(); poll(); }
}

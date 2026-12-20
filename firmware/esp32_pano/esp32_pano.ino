// ======================================================
// OpenPano Rig v2 — ESP32 BLE GATT server
//
// Protocol (request id):
//   App -> ESP32 (write):  #<seq> <CMD> [args]
//   ESP32 -> App (notify): #<seq> OK [data]
//                          #<seq> ERR <reason>
//
// Commands:
//   PING                       -> OK
//   STATUS                     -> OK T=<0..180> B=<0|1>
//   HOME_T                     -> OK   (moves T to 90°, answers when done)
//   MOVE_T <deg>               -> OK   (moves T to deg, answers when done)
//   B_START <dir> [mag]        -> OK   (dir=+1/-1, mag=3..20, starts rotating)
//   B_STOP                     -> OK   (stops B)
//   STOP                       -> OK   (alias B_STOP)
//   BEEP                       -> OK
// ======================================================

#include <BLE.h>
#include "config.h"

static const BLEUUID SERVICE_UUID(BLE_SERVICE_UUID);
static const BLEUUID CHAR_UUID(BLE_CHAR_UUID);

BLEServer bleServer;
BLECharacteristic controlChr;

bool bleConnected = false;
String pendingTSeq = "";
unsigned long tDoneAfter = 0;
String pendingBSeq = "";
unsigned long bPulseEndMs = 0;
unsigned long lastDisplayMs = 0;

// Incoming write buffer (filled by BLE callback, consumed in loop).
portMUX_TYPE lineMux = portMUX_INITIALIZER_UNLOCKED;
char incomingLine[LINE_MAX_LEN + 8];
bool incomingReady = false;

void setupDisplay();
void updateDisplay(int tAngle, bool bMoving, bool clientConnected);
void motorsInit();
void startMoveT(int target);
void stepT();
void startB(int dir, int mag);
void stopB();
void tickB();
bool isTMoving();
bool isBMoving();
int getAngleT();

// ── Reply helpers ──────────────────────────────────────
void sendRawLine(const String &s) {
  if (!controlChr) return;
  controlChr.setValue(s);
  controlChr.notify();
}

void sendOK(const String &seq, const String &data = "") {
  if (data.length() > 0) sendRawLine("#" + seq + " OK " + data);
  else sendRawLine("#" + seq + " OK");
}

void sendERR(const String &seq, const String &reason) {
  sendRawLine("#" + seq + " ERR " + reason);
}

// ── Command handling ───────────────────────────────────
void handleMoveT(const String &seq, int deg) {
  deg = constrain(deg, SERVO_T_MIN, SERVO_T_MAX);
  if (isTMoving()) {
    sendERR(seq, "busy");
    return;
  }
  if (deg == getAngleT()) {
    sendOK(seq);
    return;
  }
  pendingTSeq = seq;
  tDoneAfter = 0;
  startMoveT(deg);
}

void handleCommand(const String &seq, String cmd, String args) {
  cmd.toUpperCase();
  args.trim();

  if (cmd == "PING") {
    sendOK(seq);
  } else if (cmd == "STATUS") {
    sendOK(seq, "T=" + String(getAngleT()) + " B=" + String(isBMoving() ? 1 : 0));
  } else if (cmd == "HOME_T") {
    handleMoveT(seq, SERVO_T_HOME);
  } else if (cmd == "MOVE_T") {
    handleMoveT(seq, args.toInt());
  } else if (cmd == "B_START") {
    int sp = args.indexOf(' ');
    int dir = (sp < 0 ? args : args.substring(0, sp)).toInt();
    int mag = SERVO_B_DEFAULT_MAG;
    if (sp >= 0) mag = args.substring(sp + 1).toInt();
    if (dir != 1 && dir != -1) { sendERR(seq, "bad_dir"); return; }
    pendingBSeq = "";
    startB(dir, mag);
    sendOK(seq);
  } else if (cmd == "B_PULSE") {
    // B_PULSE <signed_ms> [mag] : rotate for an exact duration, reply OK when stopped.
    int sp = args.indexOf(' ');
    int durMs = (sp < 0 ? args : args.substring(0, sp)).toInt();
    int mag = SERVO_B_DEFAULT_MAG;
    if (sp >= 0) mag = args.substring(sp + 1).toInt();
    if (pendingBSeq.length() > 0 && millis() < bPulseEndMs) { sendERR(seq, "busy"); return; }
    int ms = abs(durMs);
    if (ms < 30) ms = 30;
    if (ms > 3000) ms = 3000;
    int dir = durMs >= 0 ? 1 : -1;
    mag = constrain(mag, SERVO_B_MIN_MAG, SERVO_B_MAX_MAG);
    startB(dir, mag);
    pendingBSeq = seq;
    bPulseEndMs = millis() + (unsigned long)ms;
  } else if (cmd == "B_STOP" || cmd == "STOP") {
    stopB();
    pendingBSeq = "";
    sendOK(seq);
  } else if (cmd == "BEEP") {
    tone(buzzerPin, 880, 80);
    delay(80);
    noTone(buzzerPin);
    sendOK(seq);
  } else {
    sendERR(seq, "unknown");
  }
}

void handleLine(String line) {
  line.trim();
  if (line.length() == 0) return;

  if (line.length() > LINE_MAX_LEN) {
    sendERR("0", "too_long");
    return;
  }
  if (!line.startsWith("#")) {
    sendERR("0", "bad_frame");
    return;
  }

  int sp = line.indexOf(' ');
  String seq;
  String rest;
  if (sp < 0) {
    seq = line.substring(1);
    rest = "";
  } else {
    seq = line.substring(1, sp);
    rest = line.substring(sp + 1);
    rest.trim();
  }
  if (seq.length() == 0 || rest.length() == 0) {
    sendERR(seq, "bad_frame");
    return;
  }

  int sp2 = rest.indexOf(' ');
  String cmd = sp2 < 0 ? rest : rest.substring(0, sp2);
  String args = sp2 < 0 ? "" : rest.substring(sp2 + 1);
  handleCommand(seq, cmd, args);
}

void setup() {
  Serial.begin(115200);
  setupDisplay();
  motorsInit();
  pinMode(panoButtonPin, INPUT_PULLUP);
  pinMode(buzzerPin, OUTPUT);
  digitalWrite(buzzerPin, LOW);

  if (!BLE.begin(BLE_DEVICE_NAME)) {
    Serial.println("BLE init failed");
    return;
  }
  bleServer = BLE.createServer();
  if (!bleServer) {
    Serial.println("BLE server failed");
    return;
  }

  bleServer.onConnect([](BLEServer s, const BLEConnInfo &conn) {
    bleConnected = true;
    stopB();
    pendingTSeq = "";
    pendingBSeq = "";
    Serial.println("BLE client connected");
  });
  bleServer.onDisconnect([](BLEServer s, const BLEConnInfo &conn, uint8_t reason) {
    bleConnected = false;
    stopB();
    pendingTSeq = "";
    pendingBSeq = "";
    Serial.println("BLE client disconnected");
    BLE.startAdvertising();
  });

  BLEService svc = bleServer.createService(SERVICE_UUID);
  if (!svc) {
    Serial.println("BLE service failed");
    return;
  }
  controlChr = svc.createCharacteristic(
    CHAR_UUID,
    BLEProperty::Write | BLEProperty::Notify,
    BLEPermission::WriteOpen
  );
  if (!controlChr) {
    Serial.println("BLE characteristic failed");
    return;
  }
  controlChr.setValue("");
  controlChr.onWrite([](BLECharacteristic c, const BLEConnInfo &conn) {
    String s = c.getStringValue();
    s.trim();
    if (s.length() == 0 || s.length() > LINE_MAX_LEN) return;
    portENTER_CRITICAL(&lineMux);
    if (!incomingReady) {
      strncpy(incomingLine, s.c_str(), LINE_MAX_LEN + 2);
      incomingLine[LINE_MAX_LEN + 2] = '\0';
      incomingReady = true;
    }
    portEXIT_CRITICAL(&lineMux);
  });

  if (!bleServer.start()) {
    Serial.println("BLE server start failed");
    return;
  }
  BLEAdvertising adv = BLE.getAdvertising();
  adv.addServiceUUID(SERVICE_UUID);
  if (!adv.start()) {
    Serial.println("BLE advertising failed");
    return;
  }
  Serial.print("BLE ready: ");
  Serial.println(BLE_DEVICE_NAME);
}

void loop() {
  // ── Process incoming command ────────────────────────
  String line;
  bool hasLine = false;
  portENTER_CRITICAL(&lineMux);
  if (incomingReady) {
    line = String(incomingLine);
    incomingReady = false;
    hasLine = true;
  }
  portEXIT_CRITICAL(&lineMux);
  if (hasLine) {
    handleLine(line);
  }

  // ── Motor state machines ────────────────────────────
  bool wasMoving = isTMoving();
  stepT();
  if (wasMoving && !isTMoving()) {
    tDoneAfter = millis();
  }
  if (pendingTSeq.length() > 0 && !isTMoving() && millis() >= tDoneAfter) {
    sendOK(pendingTSeq);
    pendingTSeq = "";
  }
  if (pendingBSeq.length() > 0 && millis() >= bPulseEndMs) {
    stopB();
    sendOK(pendingBSeq);
    pendingBSeq = "";
  }
  tickB();

  // ── HOME button ─────────────────────────────────────
  static bool btnPrev = false;
  static unsigned long btnMs = 0;
  bool pressed = digitalRead(panoButtonPin) == LOW;
  if (pressed && !btnPrev) {
    btnPrev = true;
    btnMs = millis();
  } else if (!pressed && btnPrev && millis() - btnMs > 50) {
    btnPrev = false;
    stopB();
    pendingTSeq = "";
    startMoveT(SERVO_T_HOME);
  }

  // ── OLED (only when idle: I2C display update blocks the loop) ──
  if (!isTMoving() && !isBMoving() && millis() - lastDisplayMs > 1000) {
    lastDisplayMs = millis();
    updateDisplay(getAngleT(), isBMoving(), bleConnected);
  }
}

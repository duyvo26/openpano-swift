// ======================================================
// OpenPano Rig v2 — ESP32 WiFi AP + TCP server
//
// Protocol (line based, request id):
//   App -> ESP32:  #<seq> <CMD> [args]\n
//   ESP32 -> App:  #<seq> OK [data]\n
//                  #<seq> ERR <reason>\n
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

#include <WiFi.h>
#include "config.h"

extern WiFiServer server;

WiFiServer server(WIFI_TCP_PORT);
WiFiClient client;

String lineBuf = "";
String pendingTSeq = "";
unsigned long tDoneAfter = 0;
unsigned long lastDisplayMs = 0;
unsigned long lastClientMs = 0;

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
  if (client && client.connected()) {
    client.println(s);
  }
}

void sendOK(const String &seq, const String &data = "") {
  if (data.length() > 0) sendRawLine("#" + seq + " OK " + data);
  else sendRawLine("#" + seq + " OK");
}

void sendERR(const String &seq, const String &reason) {
  sendRawLine("#" + seq + " ERR " + reason);
}

// ── Command handling ───────────────────────────────────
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
    int deg = args.toInt();
    handleMoveT(seq, deg);
  } else if (cmd == "B_START") {
    int sp = args.indexOf(' ');
    int dir = (sp < 0 ? args : args.substring(0, sp)).toInt();
    int mag = SERVO_B_DEFAULT_MAG;
    if (sp >= 0) mag = args.substring(sp + 1).toInt();
    if (dir != 1 && dir != -1) { sendERR(seq, "bad_dir"); return; }
    startB(dir, mag);
    sendOK(seq);
  } else if (cmd == "B_STOP" || cmd == "STOP") {
    stopB();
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

  WiFi.mode(WIFI_AP);
  WiFi.softAP(WIFI_SSID, WIFI_PASSWORD);
  server.begin();
  Serial.print("AP: ");
  Serial.println(WIFI_SSID);
  Serial.print("IP: ");
  Serial.println(WiFi.softAPIP());
}

void loop() {
  // ── Accept / replace client ─────────────────────────
  WiFiClient incoming = server.accept();
  if (incoming) {
    if (client) {
      stopB();
      client.stop();
    }
    client = incoming;
    lineBuf = "";
    pendingTSeq = "";
    lastClientMs = millis();
    Serial.println("CLIENT_CONNECTED");
  }

  if (client && !client.connected()) {
    stopB();
    client.stop();
    pendingTSeq = "";
    Serial.println("CLIENT_DISCONNECTED");
  }

  // ── Read commands ───────────────────────────────────
  if (client && client.connected()) {
    while (client.available()) {
      char c = client.read();
      if (c == '\n') {
        lastClientMs = millis();
        handleLine(lineBuf);
        lineBuf = "";
      } else if (c != '\r') {
        if (lineBuf.length() < LINE_MAX_LEN + 4) lineBuf += c;
      }
    }
  }

  // ── Motor state machines ────────────────────────────
  bool wasMoving = isTMoving();
  stepT();
  if (wasMoving && !isTMoving()) {
    tDoneAfter = millis() + T_SETTLE_MS;
  }
  if (pendingTSeq.length() > 0 && !isTMoving() && millis() >= tDoneAfter) {
    sendOK(pendingTSeq);
    pendingTSeq = "";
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

  // ── OLED ────────────────────────────────────────────
  if (millis() - lastDisplayMs > 250) {
    lastDisplayMs = millis();
    updateDisplay(getAngleT(), isBMoving(), client && client.connected());
  }
}

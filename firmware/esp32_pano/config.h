#ifndef CONFIG_H
#define CONFIG_H

// ── WiFi AP ───────────────────────────────────────────────────────────────
#define WIFI_SSID "ESP32_PANO"
#define WIFI_PASSWORD "12345678"
#define WIFI_TCP_PORT 80

// ── Pins ──────────────────────────────────────────────────────────────────
const int servoPinT = 13;    // 180° positional servo (tilt)
const int servoPinB = 12;    // 360° continuous servo (pan)
const int panoButtonPin = 32; // HOME button (to GND)
const int buzzerPin = 4;
const int oledSda = 21;
const int oledScl = 22;

// ── Servo T (180°, positional) ────────────────────────────────────────────
const int SERVO_T_MIN = 0;
const int SERVO_T_MAX = 180;
const int SERVO_T_HOME = 90;       // level
const unsigned long T_STEP_INTERVAL_MS = 10;
const unsigned long T_SETTLE_MS = 50;

// ── Servo B (360°, continuous) ────────────────────────────────────────────
const int SERVO_B_STOP = 90;
const int SERVO_B_DEFAULT_MAG = 10;  // ±10° from stop
const int SERVO_B_MIN_MAG = 3;
const int SERVO_B_MAX_MAG = 20;
const unsigned long SERVO_B_MAX_RUN_MS = 30000; // safety auto-stop

// ── Protocol ──────────────────────────────────────────────────────────────
const size_t LINE_MAX_LEN = 64;

#endif

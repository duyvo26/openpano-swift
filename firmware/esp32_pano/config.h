#ifndef CONFIG_H
#define CONFIG_H

// ── BLE ───────────────────────────────────────────────────────────────────
#define BLE_DEVICE_NAME "ESP32_PANO"
#define BLE_SERVICE_UUID "2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f01"
#define BLE_CHAR_UUID    "2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f02"

// ── Pins ──────────────────────────────────────────────────────────────────
const int servoPinT = 13;    // 180° positional servo (tilt)
const int servoPinB = 12;    // 360° continuous servo (pan)
const int panoButtonPin = 32; // HOME button (to GND)
const int buzzerPin = 4;
const int oledSda = 21;
const int oledScl = 22;

// ── Servo T (180°, positional) ────────────────────────────────────────────
// Driven directly to the target angle; the firmware waits a short settle time
// proportional to the travel distance before replying OK.
const int SERVO_T_MIN = 0;
const int SERVO_T_MAX = 180;
const int SERVO_T_HOME = 90;       // level
const unsigned long T_SETTLE_BASE_MS = 120;
const unsigned long T_SETTLE_MS_PER_DEG = 2;

// ── Servo B (360°, continuous) ────────────────────────────────────────────
// Driven in microseconds directly (writeMicroseconds), independent of angle mapping.
// Servo neutral is ~1472us (same as old Arduino angle mapping write(90)).
// 1472us = stop; ±100us at mag 10.
const int SERVO_B_US_STOP = 1472;
const int SERVO_B_US_PER_MAG = 10;   // ±100us for mag 10
const int SERVO_B_DEFAULT_MAG = 10;
const int SERVO_B_MIN_MAG = 3;
const int SERVO_B_MAX_MAG = 20;
const unsigned long SERVO_B_MAX_RUN_MS = 30000; // safety auto-stop

// ── Protocol ──────────────────────────────────────────────────────────────
const size_t LINE_MAX_LEN = 64;

#endif

# Wiring — ESP32 OpenPano Rig v2

| ESP32 GPIO | Connection              | Note                                  |
|------------|-------------------------|---------------------------------------|
| 12         | Servo B signal (360°)   | Continuous rotation, pan/turntable    |
| 13         | Servo T signal (180°)   | Positional servo, tilt (0–180°)       |
| 4          | Buzzer (+)              | Buzzer (-) → GND                      |
| 32         | HOME button → GND       | Internal INPUT_PULLUP                 |
| 21         | OLED SDA                | I²C (SSD1306 0x3C)                    |
| 22         | OLED SCL                | I²C                                   |
| 5V         | Servo VCC (B & T)       | Provide adequate current supply       |
| GND         | Servo GND, OLED GND, Buzzer GND | Common ground                |

## Servo behaviour
- **T (GPIO 13)**: 0–180° positional. `90` = level. App verifies tilt with ARKit pitch.
- **B (GPIO 12)**: 360° continuous. Firmware only starts/stops via `B_START <dir> [mag]`
  and `B_STOP`; angle is measured by the app using ARKit yaw.

## BLE
Firmware advertises BLE device name `ESP32_PANO`; no Wi-Fi AP is used.

## Protocol
See `docs/RIG_PROTOCOL.md`.

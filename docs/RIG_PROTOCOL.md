# ESP32 Rig Protocol (v2 — BLE)

Transport: **BLE GATT**. ESP32 advertises as `ESP32_PANO`.

- Service UUID: `2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f01`
- Characteristic UUID: `2f5a8c10-7c1e-4a2b-9d3f-5b6c7d8e9f02`
  - Properties: Write + Notify (no pairing, open access).
  - App writes command frames; ESP32 notifies response frames.

Frames (no newline needed; request id pairs each reply):

```
App  -> ESP32:  #<seq> <CMD> [args]
ESP32 -> App:   #<seq> OK [data]
                #<seq> ERR <reason>
```

Only one request should be in flight at a time. On disconnect the firmware stops
servo B and restarts advertising.

## Commands

| Command | Reply | Description |
| --- | --- | --- |
| `PING` | `OK` | Liveness check |
| `STATUS` | `OK T=<deg> B=<0\|1>` | Current T angle and whether B is moving |
| `HOME_T` | `OK` when reached | Move T (180° servo) to 90° (level) |
| `MOVE_T <deg>` | `OK` when reached | Move T to 0–180°; `ERR busy` if T is already moving |
| `B_START <dir> [mag]` | `OK` immediately | Start B (360° servo): `dir` = `+1` or `-1`; optional `mag` 3–20 (default 10) |
| `B_PULSE <signed_ms> [mag]` | `OK` when stopped | Rotate B for an exact signed duration (30–3000ms), auto-stops and replies OK |
| `B_STOP` | `OK` | Stop B |
| `STOP` | `OK` | Alias of `B_STOP` |
| `BEEP` | `OK` | Short buzzer beep |

## Notes
- Servo T angle is known by firmware (positional servo).
- Servo B has no angle feedback; the app uses ARKit yaw and sends
  `B_START`/`B_STOP` in a closed loop.
- Safety: firmware auto-stops B after `SERVO_B_MAX_RUN_MS` (30s) and on disconnect.
- On boot, firmware sets T = 90° and B = stopped.

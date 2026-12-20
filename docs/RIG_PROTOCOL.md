# ESP32 Rig Protocol (v2)

Transport: TCP, ESP32 Wi-Fi AP `ESP32_PANO` / `12345678`, host `192.168.4.1`, port `80`.

Line-based, using request id to pair every reply:

```
App  -> ESP32:  #<seq> <CMD> [args]\n
ESP32 -> App:   #<seq> OK [data]\n
                #<seq> ERR <reason>\n
```

Only one request should be in flight at a time. A new TCP connection replaces the
previous client; the firmware also stops servo B when the client disconnects.

## Commands

| Command | Reply | Description |
| --- | --- | --- |
| `PING` | `OK` | Liveness check |
| `STATUS` | `OK T=<deg> B=<0\|1>` | Current T angle and whether B is moving |
| `HOME_T` | `OK` when reached | Move T (180° servo) to 90° (level) |
| `MOVE_T <deg>` | `OK` when reached | Move T to 0–180°; `ERR busy` if T is already moving |
| `B_START <dir> [mag]` | `OK` immediately | Start B (360° servo): `dir` = `+1` or `-1`; optional `mag` 3–20 (default 10) |
| `B_STOP` | `OK` | Stop B |
| `STOP` | `OK` | Alias of `B_STOP` |
| `BEEP` | `OK` | Short buzzer beep |

## Notes
- Servo T angle is known by firmware (positional servo).
- Servo B has no angle feedback; the app uses ARKit yaw and sends
  `B_START`/`B_STOP` pulses in a closed loop.
- Safety: firmware auto-stops B after `SERVO_B_MAX_RUN_MS` (30s) and on client disconnect.
- On boot, firmware sets T = 90° and B = stopped.

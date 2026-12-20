# OpenPano — Project Instructions

## Stack
- Swift 6, SwiftUI, iOS 26.2+, Xcode project (no SPM packages).
- Frameworks: ARKit, SceneKit, CoreLocation, Photos, MapKit, Accelerate.

## Build / run
- Open `openpano.xcodeproj` in Xcode, select a real device, run.
- CLI (no signing): `xcodebuild -project openpano.xcodeproj -scheme openpano -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`
- Capture requires a physical device with rear camera + gyroscope; Simulator cannot run ARKit.

## Architecture
- Entry: `openpano/openpanoApp.swift` → `ContentView` → `PanoramaGalleryView`.
- Capture: `Panorama360CaptureView` (ARKit guided 3-row capture) → `EquirectangularProjector` (actor, sensor-based inverse mapping) → `PanoramaStore.add`.
- Viewer: `PanoramaDetailView` → `PanoramaSphereView` (SceneKit sphere, gyro/drag).
- Persistence: `Documents/Panoramas/*.jpg` + `metadata.json` (lat/lon). JPEG with EXIF/GPS via `jpegDataWithMetadata`.
- Settings: `@AppStorage` keys in `PanoSettings` (`pano.outputResolution`, `pano.jpegQuality`, `pano.scanMode`).
- Capture modes: `Chụp tay` (manual aiming) and `Auto move` (`AutoRigView.swift` → `AutoCaptureRunner.swift`).
- Rig control: `ESP32RigController.swift` (BLE GATT protocol v2, seq-id, service name `ESP32_PANO`) + firmware in `firmware/esp32_pano/`; spec in `docs/RIG_PROTOCOL.md`.
  - Servo T (180°) positional verified via ARKit pitch; Servo B (360°) via `B_START`/`B_STOP` closed-loop with ARKit yaw.

## Conventions
- Keep capture in landscape; camera sensor is landscape and intrinsics assume it.
- Raw `capturedImage` (no orientation) is used for projection; `.oriented(.right)` only for UI thumbnails.
- `_tmp/` for scratch files; never commit. `.ssh-vault/` local-only.
- No tests in repo; do not run suites unless requested.

## Forbidden
- Do not commit secrets or `.ssh-vault/`.
- Do not push without explicit user request.
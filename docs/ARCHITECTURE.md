# Architecture

See README "Architecture" table for file roles.

## Data flow
1. `PanoramaGalleryView` → navigate `.capture` → `Panorama360CaptureView`.
2. ARKit frames captured (3 rows: middle 12, top 8, bottom 8) with camera transform/intrinsics.
3. `EquirectangularProjector.project` inverse-maps output pixels to source frames, bilinear sample + blend.
4. `PanoramaStore.add` writes JPEG (EXIF/GPS) to `Documents/Panoramas`, updates `metadata.json`.
5. Gallery reloads; viewer opens panorama via `PanoramaDetailView` + `PanoramaSphereView`.

## Key decisions
- No feature matching/OpenCV; relies on ARKit pose as ground truth.
- Actor projector with `DispatchQueue.concurrentPerform` per output row.
- Output resolution/quality configurable via Settings (`PanoSettings`).
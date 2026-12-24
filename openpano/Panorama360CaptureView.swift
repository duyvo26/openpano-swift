//
//  Panorama360CaptureView.swift
//  openpano
//
//  Multi-row equirectangular 360° panorama capture with 3-axis guided aiming.
//  Captures 3 rows (middle, top, bottom) and projects them onto an
//  equirectangular canvas using ARKit sensor data (no feature matching).
//

import SwiftUI
import RealityKit
import ARKit
import CoreImage
import CoreLocation
import AudioToolbox

// MARK: - Capture Row

enum CaptureRow: Int, CaseIterable {
    case middle = 0
    case top = 1
    case upper = 2
    case zenith = 3
    case bottom = 4
    case lower = 5
    case nadir = 6

    var targetPitch: Float {
        switch self {
        case .middle: return 0
        case .top: return .pi / 4       // +45°
        case .upper: return .pi * 5 / 12 // +75°
        case .zenith: return .pi / 2    // +90°
        case .bottom: return -.pi / 4   // -45°
        case .lower: return -.pi * 5 / 12 // -75°
        case .nadir: return -.pi / 2    // -90°
        }
    }

    var photoCount: Int {
        switch self {
        case .middle: return 12
        case .top, .upper, .bottom, .lower: return 8
        case .zenith, .nadir: return 1
        }
    }

    var yawInterval: Float {
        switch self {
        case .middle: return .pi / 6    // 30°
        case .top, .upper, .bottom, .lower: return .pi / 4  // 45°
        case .zenith, .nadir: return .pi * 2
        }
    }

    var pitchTolerance: Float {
        switch self {
        case .zenith, .nadir: return 0.26 // ~15°
        default: return 0.17 // ~10°
        }
    }

    var displayName: String {
        switch self {
        case .middle: return "Level"
        case .top: return "Up"
        case .upper: return "Upper"
        case .zenith: return "Zenith"
        case .bottom: return "Down"
        case .lower: return "Lower"
        case .nadir: return "Nadir"
        }
    }

    /// Capture order: middle, top, upper, zenith, bottom, lower, nadir
    static var captureOrder: [CaptureRow] { [.middle, .top, .upper, .zenith, .bottom, .lower, .nadir] }

    var nextRow: CaptureRow? {
        switch self {
        case .middle: return .top
        case .top: return .upper
        case .upper: return .zenith
        case .zenith: return .bottom
        case .bottom: return .lower
        case .lower: return .nadir
        case .nadir: return nil
        }
    }

    var rowIndex: Int {
        Self.captureOrder.firstIndex(of: self)! + 1
    }
}

// MARK: - Main View

struct Panorama360CaptureView: View {
    /// Called with the finished equirectangular panorama image and the
    /// coordinate where it was captured (if location was available).
    var onComplete: (UIImage, CLLocationCoordinate2D?) -> Void

    @Environment(\.dismiss) private var dismiss

    private let projector = EquirectangularProjector()
    private static let ciContext = CIContext()
    @State private var location = LocationProvider()

    // Multi-row capture state (snake scan: vertical sweep per yaw column)
    @State private var photosByRow: [CaptureRow: [CapturedPhoto]] = [:]
    @State private var manualStepIndex: Int = 0
    @State private var manualReferenceYaw: Float?
    @State private var deviceLandscape = false

    // Orientation state
    @State private var currentYaw: Float = 0
    @State private var currentPitch: Float = 0
    @State private var currentRoll: Float = 0

    // Drift detection state
    @State private var referencePosition: simd_float3?
    @State private var isDrifting = false

    // Turn animation state
    @State private var turnAnimating = false

    // Aiming state
    @State private var isInCaptureZone = false
    @State private var captureProgress: Double = 0
    @State private var captureStartTime: Date?

    // Processing state
    private enum CaptureAlert: Identifiable {
        case error(String)
        var id: Int { 1 }
    }
    @State private var isProcessing = false
    @State private var processingPhase: String = ""
    @State private var projectionProgress: Double = 0
    @State private var activeAlert: CaptureAlert?
    @State private var coverageWarning: String?

    // AR
    @State private var arSession: ARSession?
    @State private var currentFrame: ARFrame?

    // Mode: 0 = manual capture, 1 = auto move (ESP32 rig)
    @State private var captureMode: Int = 0
    // Screen flip (180°) for the opposite landscape holding orientation
    @AppStorage("pano.uiFlipped") private var uiFlipped = false
    @State private var pose = CapturePoseTracker()

    private let captureFeedback = UIImpactFeedbackGenerator(style: .rigid)
    private let successFeedback = UINotificationFeedbackGenerator()

    // Configuration
    private let captureThreshold: Float = 0.17  // ~10° tolerance for capture zone
    private let rollTolerance: Float = 0.26     // ~15° max roll deviation
    private let captureDelay: Double = 0.5      // Hold time before capture

    // MARK: - Manual snake scan plan

    struct ManualStep: Equatable {
        let row: CaptureRow
        let column: Int
        let yawOffset: Float // radians relative to reference yaw
    }

    private static let manualColumnCount = 12 // 30° per column

    private var enabledCaptureRows: [CaptureRow] {
        switch PanoSettings.captureRowMode {
        case 0:
            return [.middle, .top, .bottom]
        case 2:
            return CaptureRow.captureOrder.filter { $0 != .zenith && $0 != .nadir }
        default:
            return CaptureRow.captureOrder
        }
    }

    /// Per-row scan: sweep 360° horizontally at each pitch row.
    private var manualPlan: [ManualStep] {
        var plan: [ManualStep] = []
        for row in enabledCaptureRows {
            for i in 0..<row.photoCount {
                plan.append(ManualStep(row: row, column: i, yawOffset: Float(i) * row.yawInterval))
            }
        }
        return plan
    }

    private var currentStep: ManualStep? {
        let plan = manualPlan
        return manualStepIndex < plan.count ? plan[manualStepIndex] : nil
    }

    private var activeRow: CaptureRow { currentStep?.row ?? .middle }
    private var activeColumn: Int { currentStep?.column ?? 0 }

    // Computed helpers
    private var activePhotos: [CapturedPhoto] {
        photosByRow[activeRow] ?? []
    }

    private var totalPhotoCount: Int {
        photosByRow.values.reduce(0) { $0 + $1.count }
    }

    var body: some View {
        ZStack {
            if isProcessing {
                // Camera feed is no longer needed — tear it down so projection
                // gets the CPU/GPU, and just show a blank loading background.
                Color(.systemBackground).ignoresSafeArea()
                processingOverlay
            } else {
                ZStack {
                    CameraPreviewView(
                        onSessionReady: { session in arSession = session },
                        onFrameUpdate: { frame in
                            currentFrame = frame
                            updateOrientation(frame: frame)
                        }
                    )
                    .ignoresSafeArea()

                    // Overlays are laid out in portrait coordinates and rotated -90°
                    // for landscape; the flip button rotates them an extra 180°.
                    // The camera preview itself is never rotated.
                    ZStack {
                        if captureMode == 0 {
                            captureOverlay
                        } else {
                            AutoRigOverlay(targets: autoTargets, pose: pose, onCapture: { performCapture() })

                            GeometryReader { geometry in
                                scanVisuals(geometry)
                            }
                        }

                        captureTopBar
                        sensorHUD
                    }
                    .ignoresSafeArea()
                    .rotationEffect(.degrees(uiFlipped ? 180 : 0))
                }
            }

            if let warning = coverageWarning, !isProcessing {
                coverageWarningOverlay(warning)
            }
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .error(let message):
                return Alert(
                    title: Text("Ghép ảnh thất bại"),
                    message: Text(message),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
        .onAppear { location.start() }
        .onDisappear { location.stop() }
        .onChange(of: captureMode) { _, _ in
            if !isProcessing { resetCaptureState() }
        }
    }

    private var captureTopBar: some View {
        GeometryReader { geo in
            HStack(spacing: 10) {
                Button(action: { dismiss() }) {
                    Image(systemName: "arrow.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Circle())
                }

                Button(action: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        uiFlipped.toggle()
                    }
                }) {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Circle())
                }
                .accessibilityLabel("Xoay màn hình")

                Picker("Chế độ", selection: $captureMode) {
                    Text("Chụp tay").tag(0)
                    Text("Auto move").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)

                if captureMode == 0 && totalPhotoCount >= 2 {
                    Button(action: performEarlyFinish) {
                        Text("Xong")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color.white)
                            .clipShape(Capsule())
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.35))
            .clipShape(Capsule())
            .rotationEffect(.degrees(-90))
            .position(x: geo.size.width - 70, y: geo.size.height / 2)
        }
    }

    private func degText(_ radians: Float) -> String {
        String(format: "%.1f°", radians * 180.0 / .pi)
    }

    private var sensorHUD: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 2) {
                Text("YAW   \(degText(currentYaw))")
                Text("PITCH \(degText(currentPitch))")
                Text("ROLL  \(degText(currentRoll))")
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .rotationEffect(.degrees(-90))
            .position(x: 105, y: 85)
        }
    }

    private var autoTargets: [AutoCaptureTarget] {
        manualPlan.map { step -> AutoCaptureTarget in
            let pitchDeg = Int((90.0 - step.row.targetPitch * 180.0 / .pi).rounded())
            let isPole = abs(step.row.targetPitch) >= Float.pi / 2 - 0.01
            let rows = enabledCaptureRows
            let rowNo = (rows.firstIndex(of: step.row) ?? 0) + 1
            let label = "Hàng \(rowNo)/\(max(rows.count, 1)) · \(step.row.displayName)"
            return AutoCaptureTarget(
                label: label,
                pitchDegrees: pitchDeg,
                targetPitch: step.row.targetPitch,
                yawOffset: step.yawOffset,
                isPole: isPole
            )
        }
    }

    private func resetCaptureState() {
        photosByRow = [:]
        manualStepIndex = 0
        manualReferenceYaw = nil
        referencePosition = nil
        isInCaptureZone = false
        captureProgress = 0
        captureStartTime = nil
    }

    // MARK: - Captured Photo

    struct CapturedPhoto: Identifiable {
        let id = UUID()
        let rawCGImage: CGImage         // full-res raw (no orientation rotation)
        let cameraTransform: simd_float4x4  // ARFrame.camera.transform
        let intrinsics: simd_float3x3       // ARFrame.camera.intrinsics
        let imageResolution: CGSize         // ARFrame.camera.imageResolution
        let exposureDuration: Double
        let ambientIntensity: Float?
        let yaw: Float
        let pitch: Float
        let row: CaptureRow
        let captureOrder: Int
    }

    // MARK: - Computed Properties

    private var referenceYaw: Float? {
        manualReferenceYaw
    }

    private var rotationFromStart: Float {
        guard let refYaw = referenceYaw else { return 0 }
        var delta = currentYaw - refYaw
        while delta < 0 { delta += .pi * 2 }
        while delta >= .pi * 2 { delta -= .pi * 2 }
        return delta
    }

    private var progress: Double {
        Double(manualStepIndex) / Double(max(manualPlan.count, 1))
    }

    private var nextCaptureAngle: Float? {
        guard let refYaw = manualReferenceYaw, let step = currentStep else { return nil }
        var targetYaw = refYaw + step.yawOffset
        while targetYaw >= .pi { targetYaw -= .pi * 2 }
        while targetYaw < -.pi { targetYaw += .pi * 2 }
        return targetYaw
    }

    private var distanceToNextCapture: Float {
        guard let target = nextCaptureAngle else { return .pi }
        var delta = target - currentYaw
        while delta > .pi { delta -= .pi * 2 }
        while delta < -.pi { delta += .pi * 2 }
        return delta
    }

    // MARK: - Orientation Tracking

    private func updateOrientation(frame: ARFrame) {
        let landscape = UIDevice.current.orientation.isLandscape
        if landscape != deviceLandscape { deviceLandscape = landscape }

        let transform = frame.camera.transform
        let forward = -simd_float3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)

        let yaw = atan2(forward.x, -forward.z)
        let pitch = asin(forward.y)

        // Roll calculation
        let cameraUp = simd_float3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z)
        let worldUp = simd_float3(0, 1, 0)
        let right = simd_normalize(simd_cross(forward, worldUp))
        let expectedUp = simd_cross(right, forward)
        let roll = atan2(simd_dot(cameraUp, right), simd_dot(cameraUp, expectedUp))

        self.currentYaw = yaw
        self.currentPitch = pitch
        self.currentRoll = roll

        // Track translation drift from starting position
        let position = simd_float3(
            transform.columns.3.x,
            transform.columns.3.y,
            transform.columns.3.z
        )

        // Sharpness proxy (only needed for auto stability gating).
        let sharpness = captureMode == 1 ? Self.focusScore(frame.capturedImage) : 0
        pose.update(
            yaw: yaw,
            pitch: pitch,
            position: position,
            exposure: frame.camera.exposureDuration,
            sharpness: sharpness
        )

        if let ref = referencePosition {
            isDrifting = simd_distance(position, ref) > 0.08  // 8cm threshold
        }

        checkCaptureZone()
    }

    /// Cheap focus proxy: variance of a Laplacian over a downsampled center
    /// crop of the luma plane. Rises when focus locks, settles when AF stops.
    private static func focusScore(_ pixelBuffer: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0 }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 16, height > 16 else { return 0 }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        // Use a contiguous centre crop at native pixel resolution so the
        // Laplacian measures lens focus (high-frequency detail), not scene layout.
        let cw = min(160, width - 4)
        let ch = min(120, height - 4)
        guard cw > 8, ch > 8 else { return 0 }
        let x0 = (width - cw) / 2
        let y0 = (height - ch) / 2
        var sum: Float = 0
        var sumSq: Float = 0
        var count: Float = 0
        for y in y0..<(y0 + ch) {
            let row = y * rowBytes
            let rowUp = (y - 1) * rowBytes
            let rowDown = (y + 1) * rowBytes
            for x in x0..<(x0 + cw) {
                let i = row + x
                let lap = 4.0 * Float(ptr[i])
                    - Float(ptr[rowUp + x])
                    - Float(ptr[rowDown + x])
                    - Float(ptr[row + x - 1])
                    - Float(ptr[row + x + 1])
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / count
        return max(0, sumSq / count - mean * mean)
    }

    private func checkCaptureZone() {
        let pitchDelta = abs(currentPitch - activeRow.targetPitch)
        let pitchOK = pitchDelta < activeRow.pitchTolerance
        let rollOK = abs(currentRoll) < rollTolerance

        // First photo of the session: only pitch + roll matter (yaw is the reference)
        if manualReferenceYaw == nil {
            updateCaptureState(inZone: pitchOK && rollOK)
            return
        }

        // Subsequent photos: also check yaw column
        let angleOK = abs(distanceToNextCapture) < captureThreshold
        updateCaptureState(inZone: angleOK && pitchOK && rollOK)
    }

    private func updateCaptureState(inZone: Bool) {
        if inZone {
            if !isInCaptureZone {
                isInCaptureZone = true
                captureStartTime = Date()
            }

            if let startTime = captureStartTime {
                let elapsed = Date().timeIntervalSince(startTime)
                captureProgress = min(elapsed / captureDelay, 1.0)

                if captureProgress >= 1.0 {
                    performCapture()
                }
            }
        } else {
            isInCaptureZone = false
            captureProgress = 0
            captureStartTime = nil
        }
    }

    // MARK: - Capture

    @discardableResult
    private func performCapture() -> Bool {
        guard let frame = currentFrame else { return false }

        // Shutter sound + haptic feedback on every capture (manual and auto).
        AudioServicesPlaySystemSound(1108)
        captureFeedback.impactOccurred(intensity: 1.0)

        let pixelBuffer = frame.capturedImage

        // Raw CGImage (no orientation rotation) for projection
        let ciImageRaw = CIImage(cvPixelBuffer: pixelBuffer)
        guard let rawCGImage = Self.ciContext.createCGImage(ciImageRaw, from: ciImageRaw.extent) else { return false }

        // 3. ARKit camera metadata
        let cameraTransform = frame.camera.transform
        let intrinsics = frame.camera.intrinsics
        let imageResolution = frame.camera.imageResolution
        let exposureDuration = frame.camera.exposureDuration
        let ambientIntensity = frame.lightEstimate.map { Float($0.ambientIntensity) }

        // Record reference position on first capture of the session
        if referencePosition == nil {
            let t = frame.camera.transform
            referencePosition = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        }

        // Set reference yaw on first capture of the session
        if manualReferenceYaw == nil {
            manualReferenceYaw = currentYaw
        }

        let photo = CapturedPhoto(
            rawCGImage: rawCGImage,
            cameraTransform: cameraTransform,
            intrinsics: intrinsics,
            imageResolution: imageResolution,
            exposureDuration: exposureDuration,
            ambientIntensity: ambientIntensity,
            yaw: currentYaw,
            pitch: currentPitch,
            row: activeRow,
            captureOrder: totalPhotoCount
        )
        photosByRow[activeRow, default: []].append(photo)

        // Reset capture state
        isInCaptureZone = false
        captureProgress = 0
        captureStartTime = nil

        successFeedback.notificationOccurred(.success)

        // Advance to the next step in the snake plan
        manualStepIndex += 1
        if manualStepIndex >= manualPlan.count {
            performMultiRowStitching()
        }
        return true
    }

    // MARK: - UI Components

    private var isPanning: Bool { totalPhotoCount > 0 }

    @ViewBuilder
    private func scanVisuals(_ geometry: GeometryProxy) -> some View {
        // Row counter — center top (in landscape: right edge center = top center)
        let rows = enabledCaptureRows
        let rowNo = (rows.firstIndex(of: activeRow) ?? 0) + 1
        Text("Hàng \(rowNo)/\(max(rows.count, 1)) · \(activeRow.displayName)")
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.4))
            .clipShape(Capsule())
            .rotationEffect(.degrees(-90))
            .position(x: geometry.size.width - 36, y: geometry.size.height / 2)

        // Yellow target capsule — moves with pitch toward center
        if isPitchAimingMode {
            let pitchDelta = currentPitch - activeRow.targetPitch
            let t = CGFloat(min(abs(pitchDelta) / (Float.pi / 4), 1.0))
            let edgeX = pitchDelta < 0 ? geometry.size.width - 60 : CGFloat(60)
            let centerX = geometry.size.width / 2
            let capsuleX = centerX + (edgeX - centerX) * t
            Capsule()
                .fill(Color.yellow.opacity(0.8))
                .frame(width: 80, height: 18)
                .rotationEffect(.degrees(-90))
                .position(x: capsuleX, y: geometry.size.height / 2)
        }

        // Center: arc with capture zone inside + direction arrow + guidance text
        captureArcCenter
            .rotationEffect(.degrees(-90))
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
    }

    private var captureOverlay: some View {
        GeometryReader { geometry in
            ZStack {
                scanVisuals(geometry)
            }
        }
    }

    /// Whether we're in pitch-aiming mode (pitch is outside tolerance for the active row)
    private var isPitchAimingMode: Bool {
        let pitchDelta = abs(currentPitch - activeRow.targetPitch)
        return pitchDelta >= activeRow.pitchTolerance
    }

    /// Combined center element with two modes:
    /// - Capture mode: ring with dots, capture zone, direction arrows
    /// - Pitch-aiming mode: ring without dots, dashed target rect, moving yellow rect
    @ViewBuilder
    private var captureArcCenter: some View {
        let ringRadius: CGFloat = 90
        let rowPhotos = photosByRow[activeRow] ?? []
        let ringCount: Int = activeRow.photoCount
        let pitchDelta = currentPitch - activeRow.targetPitch

        ZStack {
            ZStack {
                // Single background ring (always visible)
                Circle()
                    .stroke(
                        isPitchAimingMode ? Color.yellow.opacity(0.2) : Color.white.opacity(0.3),
                        lineWidth: 4
                    )
                    .frame(width: ringRadius * 2, height: ringRadius * 2)

                if isPitchAimingMode {
                    // === Pitch-aiming mode ===

                    // Dashed white target capsule inside the ring
                    Capsule()
                        .stroke(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                        .foregroundColor(.white.opacity(0.8))
                        .frame(width: 80, height: 18)

                    // Vertical animated chevrons above/below ring
                    verticalTurnIndicator(pointUp: pitchDelta < 0)
                        .offset(y: pitchDelta < 0 ? -(ringRadius + 30) : (ringRadius + 30))
                } else {
                    // === Capture mode ===

                    // Completed arc between captured dots
                    if rowPhotos.count >= 2 {
                        Circle()
                            .trim(
                                from: 0,
                                to: Double(rowPhotos.count - 1) / Double(ringCount)
                            )
                            .stroke(Color.white, lineWidth: 4)
                            .frame(width: ringRadius * 2, height: ringRadius * 2)
                            .rotationEffect(.degrees(180))
                    }

                    // Capture position dots on ring
                    ForEach(0..<ringCount, id: \.self) { index in
                        let angle = Double(index) / Double(ringCount) * 360 - 90
                        let isCaptured = index < rowPhotos.count

                        Circle()
                            .fill(isCaptured ? Color.yellow : Color.white.opacity(0.4))
                            .frame(width: 8, height: 8)
                            .offset(y: -ringRadius)
                            .rotationEffect(.degrees(angle))
                    }

                    // Current position indicator on ring
                    if !activePhotos.isEmpty {
                        let currentAngle = Double(rotationFromStart / (.pi * 2)) * 360 - 90

                        Circle()
                            .fill(Color.white)
                            .frame(width: 12, height: 12)
                            .overlay(
                                Circle()
                                    .stroke(Color.black.opacity(0.3), lineWidth: 1)
                            )
                            .offset(y: -ringRadius)
                            .rotationEffect(.degrees(currentAngle))
                    }

                    // Capture zone indicator inside the ring
                    Circle()
                        .stroke(
                            isInCaptureZone ? Color.yellow : Color.white.opacity(0.6),
                            lineWidth: 2
                        )
                        .frame(width: 60, height: 60)

                    // Capture progress ring
                    if captureProgress > 0 {
                        Circle()
                            .trim(from: 0, to: captureProgress)
                            .stroke(Color.yellow, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .frame(width: 60, height: 60)
                            .rotationEffect(.degrees(90))
                    }

                    // Center crosshair dot
                    Circle()
                        .fill(isInCaptureZone ? Color.yellow : Color.white.opacity(0.8))
                        .frame(width: 8, height: 8)

                    // Direction arrow — positioned to the right of the ring
                    if !isInCaptureZone {
                        directionArrow
                            .offset(x: ringRadius + 50)
                    }
                }
            }

            // Guidance text below the ring — offset down from center
            Group {
                if isPitchAimingMode {
                    if activeRow == .middle {
                        Text("Cầm máy ngang")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(.white.opacity(0.8))
                    } else {
                        let deg = Int((abs(activeRow.targetPitch) * 180.0 / .pi).rounded())
                        Text("Nghiêng máy \(activeRow.targetPitch > 0 ? "lên" : "xuống") ~\(deg)°")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(.white.opacity(0.8))
                    }
                } else {
                    bottomGuidance
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.black.opacity(0.7))
            )
            .offset(y: isPitchAimingMode ? ringRadius + 80 : ringRadius + 40)
        }
    }

    @ViewBuilder
    private var rotatePhonePrompt: some View {
        VStack(spacing: 80) {
            // Large rotate icon — mirrored right-to-left
            Image(systemName: "arrow.turn.up.forward.iphone.fill")
                .font(.system(size: 46, weight: .semibold))
                .foregroundColor(.yellow)
                .scaleEffect(x: -1, y: 1)

            // Instruction text with inline phone icons
            HStack(spacing: 5) {
                Text("Rotate your phone left 90\u{00B0}, from")
                    .font(.system(size: 16, weight: .semibold))
                Image(systemName: "iphone")
                    .font(.system(size: 16))
                Text("to")
                    .font(.system(size: 16, weight: .semibold))
                Image(systemName: "iphone.landscape")
                    .font(.system(size: 16))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.black.opacity(0.7))
            )
        }
    }

    @ViewBuilder
    private var directionArrow: some View {
        let distance = distanceToNextCapture
        let rollOK = abs(currentRoll) < rollTolerance
        let pitchDelta = currentPitch - activeRow.targetPitch
        let pitchOK = abs(pitchDelta) < activeRow.pitchTolerance

        Group {
            // Priority 1: Roll
            if !rollOK {
                VStack(spacing: 4) {
                    Image(systemName: "rotate.left")
                        .font(.system(size: 24, weight: .bold))
                    Text("Straighten phone")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(.yellow)
            }
            // Priority 2: Pitch
            else if !pitchOK {
                VStack(spacing: 4) {
                    Image(systemName: pitchDelta > 0 ? "arrow.down" : "arrow.up")
                        .font(.system(size: 24, weight: .bold))
                    Text(pitchDelta > 0 ? "Tilt down" : "Tilt up")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(.yellow)
            }
            // Priority 3: Yaw — animated chevrons
            else if manualReferenceYaw != nil, abs(distance) > captureThreshold {
                turnIndicator(goRight: distance > 0)
            }
        }
    }

    @ViewBuilder
    private func turnIndicator(goRight: Bool) -> some View {
        HStack(spacing: 4) {
            if !goRight {
                animatedChevrons(pointRight: false)
            }
            if goRight {
                animatedChevrons(pointRight: true)
            }
        }
        .foregroundColor(.yellow)
        .onAppear {
            turnAnimating = false
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                turnAnimating = true
            }
        }
        .onDisappear {
            turnAnimating = false
        }
    }

    @ViewBuilder
    private func animatedChevrons(pointRight: Bool) -> some View {
        let symbol = pointRight ? "chevron.right" : "chevron.left"
        HStack(spacing: -2) {
            Image(systemName: symbol)
                .opacity(pointRight ? 1.0 : 0.3)
            Image(systemName: symbol)
                .opacity(0.6)
            Image(systemName: symbol)
                .opacity(pointRight ? 0.3 : 1.0)
        }
        .font(.system(size: 16, weight: .bold))
        .offset(x: turnAnimating ? (pointRight ? 5 : -5) : 0)
    }

    @ViewBuilder
    private func verticalTurnIndicator(pointUp: Bool) -> some View {
        let symbol = pointUp ? "chevron.up" : "chevron.down"
        VStack(spacing: -2) {
            Image(systemName: symbol)
                .opacity(pointUp ? 1.0 : 0.3)
            Image(systemName: symbol)
                .opacity(0.6)
            Image(systemName: symbol)
                .opacity(pointUp ? 0.3 : 1.0)
        }
        .font(.system(size: 16, weight: .bold))
        .foregroundColor(.yellow)
        .offset(y: turnAnimating ? (pointUp ? -5 : 5) : 0)
        .onAppear {
            turnAnimating = false
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                turnAnimating = true
            }
        }
        .onDisappear {
            turnAnimating = false
        }
    }

    @ViewBuilder
    private var bottomGuidance: some View {
        VStack(spacing: 8) {
            if manualReferenceYaw == nil {
                Text("Giữ yên để bắt đầu")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white)
            } else if isInCaptureZone {
                Text("Giữ yên...")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.yellow)
            } else {
                Text("Làm theo mũi tên")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white.opacity(0.8))
            }
        }
    }

    // MARK: - Processing Overlay

    @ViewBuilder
    private var processingOverlay: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            VStack(spacing: 28) {
                ZStack {
                    // Background ring
                    Circle()
                        .stroke(Color.black.opacity(0.1), lineWidth: 5)
                        .frame(width: 88, height: 88)

                    // Progress ring
                    Circle()
                        .trim(from: 0, to: projectionProgress)
                        .stroke(
                            Color.black,
                            style: StrokeStyle(lineWidth: 5, lineCap: .round)
                        )
                        .frame(width: 88, height: 88)
                        .rotationEffect(.degrees(90))
                        .animation(.linear(duration: 0.1), value: projectionProgress)

                    // Percentage
                    Text("\(Int(projectionProgress * 100))%")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                }

                VStack(spacing: 8) {
                    Text(processingPhase)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(.primary)

                    Text("\(totalPhotoCount) photos")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: - Actions

    private func performEarlyFinish() {
        performMultiRowStitching()
    }


    private func performMultiRowStitching(force: Bool = false) {
        let rowsToProject = CaptureRow.captureOrder.filter {
            (photosByRow[$0]?.count ?? 0) >= 1
        }
        guard !rowsToProject.isEmpty else { return }

        // Collect all captured photos from all rows into OrientedCapture array
        var captures: [OrientedCapture] = []
        var debugRecords: [CaptureDebugRecord] = []
        for row in rowsToProject {
            let photos = (photosByRow[row] ?? [])
                .sorted { $0.captureOrder < $1.captureOrder }
            for photo in photos {
                captures.append(OrientedCapture(
                    cgImage: photo.rawCGImage,
                    cameraTransform: photo.cameraTransform,
                    intrinsics: photo.intrinsics,
                    imageResolution: photo.imageResolution,
                    exposureDuration: photo.exposureDuration,
                    ambientIntensity: photo.ambientIntensity
                ))
                debugRecords.append(CaptureDebugRecord(
                    row: row.displayName,
                    captureOrder: photo.captureOrder,
                    yaw: photo.yaw,
                    pitch: photo.pitch,
                    exposureDuration: photo.exposureDuration,
                    ambientIntensity: photo.ambientIntensity
                ))
            }
        }

        if !force, let issue = coverageIssue(captures: captures) {
            RigLog.write("STITCH coverage warning")
            coverageWarning = issue
            return
        }
        RigLog.write("STITCH start count=\(captures.count) force=\(force)")

        performStandaloneStitching(captures: captures, debugRecords: debugRecords)
    }

    /// In-app confirmation dialog (replaces SwiftUI Alert so the action is reliable
    /// and stays readable in landscape).
    @ViewBuilder
    private func coverageWarningOverlay(_ message: String) -> some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 16) {
                Text("Thiếu góc chụp")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
                ScrollView {
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
                HStack(spacing: 14) {
                    Button("Huỷ") {
                        coverageWarning = nil
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color.white.opacity(0.22)))

                    Button("Vẫn ghép") {
                        coverageWarning = nil
                        performMultiRowStitching(force: true)
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color.white))
                }
            }
            .padding(24)
            .frame(maxWidth: 520)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color.black.opacity(0.85)))
            .padding(24)
            .rotationEffect(.degrees(uiFlipped ? 90 : -90))
        }
    }

    /// Checks for missing planned photos and uncovered spherical regions before
    /// stitching. Returns a human-readable warning, or nil when coverage is fine.
    private func coverageIssue(captures: [OrientedCapture]) -> String? {
        var lines: [String] = []
        var missingPhotos = false
        for row in enabledCaptureRows {
            let expected = row.photoCount
            let got = photosByRow[row]?.count ?? 0
            if got < expected {
                missingPhotos = true
                lines.append("· \(row.displayName): thiếu \(expected - got)/\(expected) ảnh")
            }
        }

        let report = SphericalCoverage.evaluate(captures: captures)
        let pct = report.missingFraction * 100.0
        if pct > 0.5 {
            if report.missingPolarCells > report.missingMidCells {
                lines.append(String(format: "· Vùng chưa phủ: %.1f%% (chủ yếu gần cực trên/dưới)", pct))
            } else {
                lines.append(String(format: "· Vùng chưa phủ: %.1f%% (thiếu góc ở vùng giữa)", pct))
            }
        }
        guard missingPhotos || pct > 1.0 else { return nil }

        if PanoSettings.captureRowMode == 0 && pct > 3.0 {
            lines.append("Chế độ 3 hàng gốc chỉ phủ tới ~±70°. Chọn 'Mở rộng 7 hàng (46 ảnh)' để chụp đủ 2 cực trên/dưới.")
        } else if !missingPhotos && pct > 1.0 {
            lines.append("Không thiếu ảnh theo kế hoạch nhưng còn vùng chưa phủ — có thể góc quay bị lệch; nên kiểm tra/chụp bù.")
        }
        return "Phát hiện thiếu góc/ảnh:\n" + lines.joined(separator: "\n")
    }

    /// Show processing overlay, then hand the finished image back to the caller.
    private func performStandaloneStitching(captures: [OrientedCapture], debugRecords: [CaptureDebugRecord]) {
        // Stop AR updates while we crunch pixels.
        arSession?.pause()

        isProcessing = true
        projectionProgress = 0
        processingPhase = "Preparing images..."
        RigLog.write("STITCH processing started count=\(captures.count)")

        Task {
            processingPhase = "Projecting panorama..."

            // Animate progress alongside the real projection work
            let animationTask = Task { @MainActor in
                while !Task.isCancelled {
                    let remaining = 0.92 - projectionProgress
                    if remaining > 0.001 {
                        projectionProgress += remaining * 0.025
                    }
                    if projectionProgress > 0.85 {
                        processingPhase = "Almost there..."
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }

            // Run the heavy projection off the main actor. With approachable
            // concurrency, a bare `await projector.project(...)` would otherwise
            // execute on the caller's (Main) executor and freeze the UI.
            let projector = self.projector
            let outputSize = PanoSettings.outputSize
            let saveDebug = PanoSettings.captureDebug
            let finalImage = await Task.detached(priority: .userInitiated) {
                if saveDebug {
                    CaptureDebugExport.export(captures: captures, records: debugRecords)
                }
                return await projector.project(
                    captures: captures,
                    outputWidth: outputSize.width,
                    outputHeight: outputSize.height
                )
            }.value

            animationTask.cancel()

            // Show completion briefly before transitioning
            projectionProgress = 1.0
            processingPhase = "Done!"

            try? await Task.sleep(nanoseconds: 400_000_000)

            isProcessing = false

            if let image = finalImage {
                RigLog.write("STITCH done")
                successFeedback.notificationOccurred(.success)
                onComplete(image, location.coordinate)
            } else {
                RigLog.write("STITCH failed: nil image")
                activeAlert = .error("Failed to project panorama.")
            }
        }
    }
}

// MARK: - Camera Preview View

struct CameraPreviewView: UIViewRepresentable {
    let onSessionReady: (ARSession) -> Void
    let onFrameUpdate: (ARFrame) -> Void

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero)

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = []
        // Autofocus on (default, set explicitly): refocuses for each new view
        // direction while rotating; the pre-capture settle delay lets it lock.
        config.isAutoFocusEnabled = true

        arView.session.run(config)
        arView.session.delegate = context.coordinator

        onSessionReady(arView.session)

        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onFrameUpdate: onFrameUpdate)
    }

    class Coordinator: NSObject, ARSessionDelegate {
        let onFrameUpdate: (ARFrame) -> Void

        init(onFrameUpdate: @escaping (ARFrame) -> Void) {
            self.onFrameUpdate = onFrameUpdate
        }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            onFrameUpdate(frame)
        }
    }
}

import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

/// Streams video from Meta Ray-Ban glasses using the Wearables Device Access Toolkit 1.x.
///
/// Lifecycle (toolkit 1.x): register with Meta AI -> wait for an active device ->
/// create and start a `DeviceSession` -> once `.started`, check/request camera
/// permission -> `addCamera(config:)` -> `camera.stream.start()`.
@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "No Device"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    private var deviceSelector: AutoDeviceSelector?
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    /// Bumped on every start/stop so callbacks from an old session are ignored.
    private var generation: Int = 0

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    /// How long to wait for the glasses to show up before giving up.
    private let deviceWaitTimeout: TimeInterval = 20

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared

        registrationTask?.cancel()
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                self.applyRegistrationState(state)
            }
        }
        applyRegistrationState(wearables.registrationState)

        startDeviceMonitoring()
    }

    private func applyRegistrationState(_ state: RegistrationState) {
        switch state {
        case .registered:
            registrationState = "registered"
            isRegistered = true
            print("[RayBan] Registered with Meta AI")
        case .registering:
            registrationState = "registering"
            print("[RayBan] Registration in progress...")
        case .available, .unavailable:
            registrationState = "unregistered"
            if isRegistered {
                // Unregistering stops every DeviceSession; clean up our side too.
                stop()
            }
            isRegistered = false
            print("[RayBan] Not registered (\(state.description))")
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error)")
        }
    }

    // MARK: - Device monitoring

    /// Watches which glasses (if any) are available. Runs independently of streaming,
    /// so Settings shows whether the toolkit can see the glasses at all.
    private func startDeviceMonitoring() {
        guard deviceMonitorTask == nil else { return }
        let selector = AutoDeviceSelector(wearables: Wearables.shared)
        deviceSelector = selector
        deviceMonitorTask = Task { @MainActor [weak self] in
            for await deviceId in selector.activeDeviceStream() {
                guard let self else { return }
                self.hasActiveDevice = deviceId != nil
                self.glassesName = deviceId != nil ? "Ray-Ban Meta" : "No Device"
                print("[RayBan] Active device: \(deviceId.map { "\($0)" } ?? "none")")
            }
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning, startTask == nil, deviceSession == nil else { return }

        if Wearables.shared.registrationState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        startDeviceMonitoring()
        guard let selector = deviceSelector else { return }

        generation += 1
        let gen = generation
        connectionStatus = .connecting

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.generation == gen { self.startTask = nil } }

            // 1. Wait for the glasses to become the active device.
            print("[RayBan] Waiting for glasses...")
            let deadline = Date().addingTimeInterval(self.deviceWaitTimeout)
            while selector.activeDevice == nil {
                if Task.isCancelled || self.generation != gen { return }
                if Date() > deadline {
                    self.connectionStatus = .error(
                        "Glasses not found. Make sure they're on, connected in the Meta AI app, unfolded, and Developer Mode is on."
                    )
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }

            // 2. Create and start the device session.
            do {
                let session = try Wearables.shared.createSession(deviceSelector: selector)
                self.deviceSession = session
                self.observeSession(session, generation: gen)
                print("[RayBan] Starting device session...")
                try session.start()
            } catch {
                print("[RayBan] Session error: \(error)")
                self.connectionStatus = .error(self.describe(error))
                self.teardown()
            }
        }
    }

    // MARK: - Session

    private func observeSession(_ session: DeviceSession, generation gen: Int) {
        session.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Session state: \(state.description)")
                switch state {
                case .started:
                    if self.camera == nil {
                        await self.startCamera(on: session, generation: gen)
                    }
                case .stopped:
                    self.teardown()
                    if case .error = self.connectionStatus {} else {
                        self.connectionStatus = .disconnected
                    }
                case .idle, .starting, .paused, .stopping:
                    if !self.isRunning { self.connectionStatus = .connecting }
                @unknown default:
                    break
                }
            }
        }.store(in: sessionTokens)

        session.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Session error: \(error)")
                self.connectionStatus = .error(self.describe(error))
            }
        }.store(in: sessionTokens)
    }

    // MARK: - Camera

    private func startCamera(on session: DeviceSession, generation gen: Int) async {
        // 3. Camera permission (opens Meta AI if it hasn't been granted yet).
        do {
            let status = try await Wearables.shared.checkPermissionStatus(.camera)
            print("[RayBan] Camera permission: \(status)")
            if status != .granted {
                print("[RayBan] Requesting camera permission (opens Meta AI)...")
                let result = try await Wearables.shared.requestPermission(.camera)
                guard result == .granted else {
                    connectionStatus = .error("Camera permission denied. Allow it for VisionClaude in the Meta AI app.")
                    return
                }
            }
        } catch {
            print("[RayBan] Permission error: \(error)")
            connectionStatus = .error("Camera permission check failed: \(error)")
            return
        }

        guard generation == gen, session.state == .started, camera == nil else { return }

        // 4. Add the camera and start streaming.
        // Bluetooth Classic has far less bandwidth than Wi-Fi, so ask for medium/24fps.
        // Claude only gets about one JPEG per second anyway.
        // hvc1, not raw: the toolkit pauses a raw stream when the app is backgrounded
        // (phone locked) and ends it with an error; an hvc1 stream keeps flowing.
        let config = StreamConfiguration(
            videoCodec: .hvc1,
            resolution: .medium,
            frameRate: 24
        )
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Couldn't open the glasses camera. Try again.")
                return
            }
            camera = newCamera
            observeStream(newCamera.stream, generation: gen)
            print("[RayBan] Starting camera stream...")
            newCamera.stream.start()
        } catch {
            print("[RayBan] addCamera error: \(error)")
            camera = nil
            connectionStatus = .error(describe(error))
        }
    }

    private func observeStream(_ stream: MWDATCamera.Stream, generation gen: Int) {
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Stream state: \(state)")
                switch state {
                case .streaming:
                    self.isRunning = true
                    self.connectionStatus = .connected
                case .stopped:
                    self.isRunning = false
                    self.streamTokens.clear()
                    self.camera?.stop()
                    self.camera = nil
                    if case .error = self.connectionStatus {} else {
                        self.connectionStatus = .disconnected
                    }
                case .waitingForDevice, .starting, .stopping, .paused:
                    self.connectionStatus = .connecting
                @unknown default:
                    break
                }
            }
        }.store(in: streamTokens)

        let decoder = HEVCFrameDecoder()
        stream.videoFramePublisher.listen { [weak self] videoFrame in
            guard let uiImage = decoder.decode(videoFrame.sampleBuffer) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }

                // Always update preview
                self.latestImage = uiImage
                self.frameCount += 1

                // Throttle JPEG for Claude
                let now = Date()
                if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                    self.lastCaptureTime = now
                    if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                        self.latestFrame = jpegData
                        print("[RayBan] Captured JPEG frame (\(jpegData.count) bytes)")
                    }
                }
            }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Stream error: \(error)")
                self.connectionStatus = .error(self.describe(error))
            }
        }.store(in: streamTokens)
    }

    // MARK: - Stop

    func stop() {
        generation += 1
        startTask?.cancel()
        startTask = nil
        camera?.stop()
        deviceSession?.stop()
        teardown()
        connectionStatus = .disconnected
    }

    /// Drops session/stream references and listeners. Device monitoring keeps running.
    private func teardown() {
        streamTokens.clear()
        sessionTokens.clear()
        camera = nil
        deviceSession = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
    }

    // MARK: - Error Formatting

    private func describe(_ error: Error) -> String {
        if let e = error as? StreamError {
            switch e {
            case .deviceNotFound: return "Glasses not found. Power them on and unfold them."
            case .deviceNotConnected:
                return "Couldn't reach the glasses camera (no Bluetooth Classic or Wi-Fi camera link). Check the glasses are connected in iPhone Bluetooth settings."
            case .permissionDenied: return "Camera permission denied. Allow it in the Meta AI app."
            case .hingesClosed: return "Unfold the glasses (or put them on) to stream."
            case .thermalHot: return "Glasses are too hot. Streaming paused."
            case .batteryLow: return "Glasses battery is too low to stream."
            case .peakPowerLimit: return "Glasses hit their power limit. Try again shortly."
            case .timeout: return "Connection timed out. Try again."
            default: return "Glasses stream error: \(e.description)"
            }
        }
        if let e = error as? DeviceSessionError {
            switch e {
            case .noEligibleDevice:
                return "No glasses available. Make sure they're connected in the Meta AI app and Developer Mode is on."
            case .notRegistered:
                return "VisionClaude isn't registered with Meta AI. Tap 'Connect Glasses' in Settings."
            case .datAppOnTheGlassesUpdateRequired:
                return "The toolkit app on your glasses needs an update. Update it from the Meta AI app."
            case .insufficientSDKVersion:
                return "This VisionClaude build uses a toolkit version your glasses no longer support."
            default:
                return "Glasses session error: \(e.description)"
            }
        }
        return "\(error)"
    }
}

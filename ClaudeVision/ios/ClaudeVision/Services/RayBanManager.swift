import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera
import MWDATInputs
import MWDATSpeech

/// Log lines in this file also go to the current host's phone.log (see PhoneLog).
fileprivate func print(_ line: String) {
    Swift.print(line)
    PhoneLog.forward(line)
}

/// Owns the device session with the Meta Ray-Ban glasses and everything attached to it
/// (Wearables Device Access Toolkit 1.1).
///
/// Battery: nothing streams while idle. The session stays started without the camera; the
/// camera is added for the few frames a snapshot needs and released right after, which also
/// keeps the glasses' capture button free for normal photos.
/// Beta capabilities (may be refused by the glasses; callers fall back):
/// - Inputs: a touchpad double-tap arrives as `.select` → `onDoubleTap`.
/// - Speech: speech recognition runs on the glasses → `onTranscription`, so the phone
///   needs neither its mic (Bluetooth HFP) nor its own speech recognizer.
/// - Voice invocations: "Hey Meta, start <app name>" → `onVoiceInvocation`.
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
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var isWorn: Bool = true
    @Published private(set) var inputsActive: Bool = false
    @Published private(set) var isTranscribing: Bool = false
    /// Glasses speech recognition was refused or keeps failing; use the phone's instead.
    @Published private(set) var speechUnavailable: Bool = false

    var onDoubleTap: (() -> Void)?
    var onCapturePress: (() -> Void)?
    var onVoiceInvocation: (() -> Void)?
    var onTranscription: ((_ text: String, _ isFinal: Bool) -> Void)?
    /// Whether to ask for the glasses' microphone and set up speech recognition there.
    var wantsGlassesSpeech = true

    // DAT SDK
    private var deviceSelector: AutoDeviceSelector?
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private var inputs: Inputs?
    private var speech: Speech?
    private var invocations: VoiceInvocationsStream?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private let inputTokens = ListenerTokenBag()
    private let speechTokens = ListenerTokenBag()
    private let deviceTokens = ListenerTokenBag()
    private let invocationTokens = ListenerTokenBag()
    private var inputsTask: Task<Void, Never>?
    private var inputRearmTask: Task<Void, Never>?
    /// Re-arms since touchpad input was last active (see rearmInputs).
    private var inputRestarts = 0
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var coolDownTask: Task<Void, Never>?
    /// Bumped on every start/stop so callbacks from an old session are ignored.
    private var generation: Int = 0
    private var capabilitiesStarted = false
    private var wasPaused = false

    private var jpegQuality: CGFloat = 0.5

    /// How long to wait for the glasses to show up before giving up.
    private let deviceWaitTimeout: TimeInterval = 20
    /// The app wants a glasses session (between start() and stop()). When the session ends
    /// because the glasses went away, it's started again when they're back.
    private var wantsSession = false
    private var restartTask: Task<Void, Never>?

    // Snapshot state
    private var warmStartedAt: Date?
    private var firstFrameAt: Date?
    private var latestImageAt: Date = .distantPast
    /// Auto-exposure needs a moment after the camera starts before frames look right.
    private let exposureSettleTime: TimeInterval = 0.5
    /// A few frames at the highest resolution: sharper per frame than a fast stream over Bluetooth.
    private let snapshotConfig = StreamConfiguration(videoCodec: .hvc1, resolution: .high, frameRate: 7)

    // Speech health
    private var transcribeRequestedAt: Date?
    private(set) var transcribingSince: Date?
    private var speechStartFailures = 0
    private var speechStartTask: Task<Void, Never>?

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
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

    /// Watches which glasses (if any) are available. Runs independently of the session,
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
                if let deviceId { self.startVoiceInvocations(on: deviceId) }
                if deviceId != nil { self.restartSessionIfWanted(after: 1) }
            }
        }
    }

    // MARK: - Voice invocations ("Hey Meta, start <app name>")

    /// Needs Voice Invocation enabled for this app in the Wearables Developer Center;
    /// without it the stream just reports an error and nothing else changes.
    private func startVoiceInvocations(on deviceId: DeviceIdentifier) {
        do {
            if invocations == nil {
                let stream = try VoiceInvocationsStream(wearables: Wearables.shared)
                stream.invocationsPublisher.listen { [weak self] invocation in
                    guard let launch = invocation as? LaunchApp else { return }
                    // Every invocation must be answered, or Meta AI keeps waiting.
                    Task { _ = await launch.responseHandle.sendSuccess(actionOutput: nil) }
                    Task { @MainActor in
                        print("[RayBan] Voice invocation: Hey Meta, start app")
                        self?.onVoiceInvocation?()
                    }
                }.store(in: invocationTokens)
                stream.errorPublisher.listen { error in
                    print("[RayBan] Voice invocations: \(error)")
                }.store(in: invocationTokens)
                invocations = stream
            }
            try invocations?.start(deviceIdentifier: deviceId)
        } catch {
            print("[RayBan] Voice invocations unavailable: \(error)")
        }
    }

    // MARK: - FrameSource Implementation

    /// Starts the device session and readies the camera, touchpad and speech recognition.
    /// Nothing streams until a snapshot or transcription is requested.
    func start() throws {
        wantsSession = true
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
                    if !self.capabilitiesStarted {
                        self.capabilitiesStarted = true
                        await self.startCapabilities(on: session, generation: gen)
                    } else if self.wasPaused {
                        // Known issue: beta capabilities don't come back after a resume.
                        self.wasPaused = false
                        self.restoreBetaCapabilities(on: session)
                    }
                case .paused:
                    // A single tap on the touchpad pauses the session (device-reserved).
                    self.wasPaused = true
                    self.isTranscribing = false
                case .stopped:
                    self.teardown()
                    if case .error = self.connectionStatus {} else {
                        self.connectionStatus = .disconnected
                    }
                    // Folded, in the case, out of range: try again in a bit (and when the
                    // device comes back, see startDeviceMonitoring).
                    self.restartSessionIfWanted(after: 5)
                case .idle, .starting, .stopping:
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

    private func startCapabilities(on session: DeviceSession, generation gen: Int) async {
        // Permissions open the Meta AI app the first time.
        guard await ensurePermission(.camera) else {
            connectionStatus = .error("Camera permission denied. Allow it for VisionClaude in the Meta AI app.")
            return
        }
        let micGranted = wantsGlassesSpeech ? await ensurePermission(.microphone) : false
        guard generation == gen, session.state == .started else { return }

        // The camera is added only for a snapshot and released after it: while an app holds
        // the camera, the glasses' own capture button can't take photos.
        addInputs(on: session)
        if micGranted {
            addSpeech(on: session)
        } else {
            speechUnavailable = true
        }
        observeDeviceState(session)

        isRunning = true
        connectionStatus = .connected
        print("[RayBan] Ready (camera idle, inputs \(inputs != nil ? "on" : "off"), speech \(speech != nil ? "on" : "off"))")
    }

    private func restoreBetaCapabilities(on session: DeviceSession) {
        addInputs(on: session)
        if speech != nil {
            speechTokens.clear()
            try? session.removeSpeech()
            speech = nil
            addSpeech(on: session)
        }
    }

    private func ensurePermission(_ permission: Permission) async -> Bool {
        do {
            var status = try await Wearables.shared.checkPermissionStatus(permission)
            if status != .granted {
                print("[RayBan] Requesting \(permission) permission (opens Meta AI)...")
                status = try await Wearables.shared.requestPermission(permission)
            }
            print("[RayBan] \(permission) permission: \(status)")
            return status == .granted
        } catch {
            print("[RayBan] \(permission) permission check failed: \(error)")
            return false
        }
    }

    // MARK: - Device state (battery, worn)

    private func observeDeviceState(_ session: DeviceSession) {
        deviceTokens.clear()
        guard let device = session.device else { return }
        device.addDeviceStateListener { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.batteryLevel = state.batteryLevel
                let worn = state.donState != .doffed
                if worn, !self.isWorn, let session = self.deviceSession, session.state == .started {
                    // Known issue: inputs stop after the glasses are taken off and put back on.
                    self.addInputs(on: session)
                }
                if worn != self.isWorn { print("[RayBan] Glasses \(worn ? "worn" : "taken off")") }
                self.isWorn = worn
            }
        }.store(in: deviceTokens)
    }

    // MARK: - Inputs (touchpad double-tap)

    private func addInputs(on session: DeviceSession) {
        removeInputs()
        do {
            // While our session runs, the glasses don't take their own photos, so the capture
            // button comes to us too and we take the photo (saved to the iPhone's Photos).
            let config = InputsConfiguration(sources: [.captouch, .captureButton])
            guard let newInputs = try session.addInputs(configuration: config) else {
                print("[RayBan] Inputs not added (session not started)")
                return
            }
            inputs = newInputs
            newInputs.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] Inputs state: \(state.description)")
                    let wasActive = self.inputsActive
                    self.inputsActive = state == .active
                    if state == .active { self.inputRestarts = 0 }
                    // Dropped on its own (our removeInputs clears these listeners first): re-arm.
                    if wasActive && state == .inactive { self.rearmInputs() }
                }
            }.store(in: inputTokens)
            newInputs.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    print("[RayBan] Inputs error: \(error.description)")
                    self?.inputsActive = false
                    self?.rearmInputs()
                }
            }.store(in: inputTokens)

            let events = newInputs.events
            inputsTask = Task { @MainActor [weak self] in
                for await event in events {
                    // A double tap on the touchpad arrives as .select (single tap and
                    // tap-and-hold are reserved by the glasses for pause/stop).
                    if case .select(let source, _) = event, source == .captouch {
                        print("[RayBan] Touchpad double-tap")
                        self?.onDoubleTap?()
                    } else if case .capture(let pressType, _, _) = event {
                        print("[RayBan] Capture button: \(pressType)")
                        if pressType == .shortPress { self?.onCapturePress?() }
                    }
                }
            }
        } catch {
            print("[RayBan] Inputs unavailable: \(error)")
        }
    }

    /// Touchpad input stopped by itself (the cause of "double-tap sometimes does nothing"):
    /// add it again after a moment. Gives up after a few tries until it comes back active.
    private func rearmInputs() {
        guard inputRearmTask == nil, inputRestarts < 3 else { return }
        inputRestarts += 1
        let gen = generation
        inputRearmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(self?.inputRestarts ?? 1) * 1_500_000_000)
            guard let self else { return }
            self.inputRearmTask = nil
            guard !Task.isCancelled, self.generation == gen, !self.inputsActive,
                  let session = self.deviceSession, session.state == .started else { return }
            print("[RayBan] Re-arming touchpad input (try \(self.inputRestarts))")
            self.addInputs(on: session)
        }
    }

    private func removeInputs() {
        inputRearmTask?.cancel()
        inputRearmTask = nil
        inputsTask?.cancel()
        inputsTask = nil
        inputTokens.clear()
        if inputs != nil { try? deviceSession?.removeInputs() }
        inputs = nil
        inputsActive = false
    }

    // MARK: - Speech recognition on the glasses

    private func addSpeech(on session: DeviceSession) {
        guard speech == nil else { return }
        do {
            guard let newSpeech = try session.addSpeech() else {
                speechUnavailable = true
                return
            }
            speech = newSpeech
            speechUnavailable = false
            newSpeech.statePublisher.listen { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isTranscribing = state == .started
                    if state == .started {
                        self.speechStartFailures = 0
                        if self.transcribingSince == nil { self.transcribingSince = Date() }
                    } else if state == .stopped {
                        self.transcribingSince = nil
                    }
                }
            }.store(in: speechTokens)
            newSpeech.transcriptionPublisher.listen { [weak self] result in
                Task { @MainActor [weak self] in
                    self?.onTranscription?(result.text, result.isFinal)
                }
            }.store(in: speechTokens)
            newSpeech.errorPublisher.listen { [weak self] error in
                Task { @MainActor [weak self] in
                    print("[RayBan] Speech error: \(error.description)")
                    if error == .unavailable { self?.speechUnavailable = true }
                }
            }.store(in: speechTokens)
        } catch {
            print("[RayBan] Speech unavailable: \(error)")
            speechUnavailable = true
        }
    }

    var canTranscribe: Bool {
        speech != nil && !speechUnavailable && deviceSession?.state == .started
    }

    func startTranscribing() {
        guard let speech, canTranscribe else { return }
        speechStartTask?.cancel()
        transcribeRequestedAt = Date()
        transcribingSince = nil
        // Restart (recognition silently stops after ~1 minute, or a double-tap while listening):
        // a start sent while the previous stop is still settling gets dropped, so wait it out.
        let wasRunning = speech.state == .started || speech.state == .starting
        if wasRunning { speech.stop() }
        speechStartTask = Task { @MainActor [weak self] in
            if wasRunning {
                var waits = 0
                while waits < 15, speech.state == .started || speech.state == .starting {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waits += 1
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, self?.transcribeRequestedAt != nil else { return }
            print("[RayBan] Glasses speech start")
            speech.start()
        }
    }

    func stopTranscribing() {
        speechStartTask?.cancel()
        speechStartTask = nil
        transcribeRequestedAt = nil
        transcribingSince = nil
        guard let speech, isTranscribing || speech.state == .starting else { return }
        speech.stop()
    }

    /// Called periodically: if recognition was requested but never started, count a failure
    /// and return true so the caller retries; after two, give up on glasses speech so the
    /// phone takes over.
    func checkTranscriptionHealth() -> Bool {
        guard let requested = transcribeRequestedAt, !isTranscribing,
              Date().timeIntervalSince(requested) > 4 else { return false }
        transcribeRequestedAt = nil
        speechStartFailures += 1
        print("[RayBan] Glasses speech didn't start (\(speechStartFailures)x)")
        if speechStartFailures >= 2 {
            print("[RayBan] Falling back to phone speech recognition")
            speechUnavailable = true
        }
        return true
    }

    // MARK: - Snapshots

    private func addCameraIfNeeded(on session: DeviceSession, generation gen: Int) {
        if let camera, camera.state == .started || camera.state == .starting { return }
        camera = nil
        streamTokens.clear()
        do {
            guard let newCamera = try session.addCamera(config: snapshotConfig) else {
                print("[RayBan] Camera not added (session not started)")
                return
            }
            camera = newCamera
            observeStream(newCamera.stream, generation: gen)
        } catch {
            print("[RayBan] addCamera error: \(error)")
            connectionStatus = .error(describe(error))
        }
    }

    /// Starts the camera stream ahead of a snapshot (when a question begins), so the
    /// picture is ready by the time the question ends.
    func warmUpCamera() {
        guard !photoInProgress, let session = deviceSession, session.state == .started else { return }
        addCameraIfNeeded(on: session, generation: generation)
        guard let camera, warmStartedAt == nil else { return }
        warmStartedAt = Date()
        firstFrameAt = nil
        if camera.stream.state != .streaming && camera.stream.state != .starting {
            print("[RayBan] Camera warming up")
            camera.stream.start()
        }
        // Safety net: a warm-up nobody follows with a snapshot shouldn't keep the camera on.
        coolDownTask?.cancel()
        coolDownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.coolDownCamera()
        }
    }

    /// Turns the camera off and releases it, so the glasses' capture button works again.
    /// The next snapshot adds it back.
    func coolDownCamera() {
        coolDownTask?.cancel()
        coolDownTask = nil
        warmStartedAt = nil
        firstFrameAt = nil
        guard let camera else { return }
        streamTokens.clear()
        self.camera = nil
        camera.stop()
        print("[RayBan] Camera released")
    }

    /// One JPEG from the glasses camera, or nil if none arrived in time.
    func takeSnapshot() async -> Data? {
        warmUpCamera()
        guard warmStartedAt != nil else {
            print("[RayBan] Snapshot unavailable (no session)")
            return nil
        }
        let deadline = Date().addingTimeInterval(6)
        // Head movement blurs frames: look at the frames of a short window and keep the sharpest,
        // stopping early when one is clearly sharp.
        var best: (image: UIImage, score: Double)?
        var lastSampled: Date?
        var pickUntil: Date?
        var sampled = 0
        while Date() < deadline {
            if let first = firstFrameAt, Date().timeIntervalSince(first) >= exposureSettleTime,
               latestImageAt > first, latestImageAt != lastSampled, let image = latestImage {
                lastSampled = latestImageAt
                sampled += 1
                let score = Sharpness.score(image) ?? 0
                if best == nil || score > best!.score { best = (image, score) }
                if pickUntil == nil { pickUntil = Date().addingTimeInterval(Sharpness.pickWindow) }
                if score >= Sharpness.sharpEnough { break }
            }
            if let pickUntil, Date() >= pickUntil { break }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        coolDownCamera()
        guard let best else {
            print("[RayBan] Snapshot timed out")
            return nil
        }
        // Longest side 1280: plenty for Claude to read text, fewer bytes and tokens.
        let jpeg = ImageScaling.jpeg(best.image, maxDimension: 1280, quality: jpegQuality)
        latestFrame = jpeg
        print("[RayBan] Snapshot: \(jpeg?.count ?? 0) bytes, sharpness \(Int(best.score)) (best of \(sampled))")
        return jpeg
    }

    // MARK: - Photos (capture button)

    private var photoInProgress = false
    private var photoRequested = false
    private var photoFailed = false
    private var photoData: Data?

    /// A full-quality photo from the glasses (for the capture button), or nil if it failed.
    func takePhoto() async -> Data? {
        guard !photoInProgress, let session = deviceSession, session.state == .started else { return nil }
        photoInProgress = true
        defer { photoInProgress = false }
        coolDownCamera() // a snapshot stream and a photo compete for the camera
        // Photo setup fails intermittently; Meta's advice is one retry on a fresh camera.
        for attempt in 1...2 {
            if let data = await capturePhotoOnce(on: session) { return data }
            print("[RayBan] Photo attempt \(attempt) failed")
        }
        return nil
    }

    private func capturePhotoOnce(on session: DeviceSession) async -> Data? {
        let photoCamera: MWDATCamera.Camera
        do {
            guard let added = try session.addCamera(config: snapshotConfig) else { return nil }
            photoCamera = added
        } catch {
            print("[RayBan] Photo addCamera error: \(error)")
            return nil
        }
        defer { photoCamera.stop() }
        photoRequested = false
        photoFailed = false
        photoData = nil
        let photo = photoCamera.photo
        let tokens = ListenerTokenBag()
        photo.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Photo state: \(state)")
                if state == .started, !self.photoRequested {
                    self.photoRequested = true
                    photo.capturePhoto(resolution: .full, quality: .high)
                } else if state == .stopped, self.photoData == nil {
                    self.photoFailed = true
                }
            }
        }.store(in: tokens)
        photo.photoDataPublisher.listen { [weak self] capture in
            Task { @MainActor [weak self] in self?.photoData = capture.imageData }
        }.store(in: tokens)
        photo.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                print("[RayBan] Photo error: \(error)")
                self?.photoFailed = true
            }
        }.store(in: tokens)
        photo.start()

        // The first attempt has hung for the full wait every time, then the retry worked. If the
        // photo camera never reaches .started, retry after 8 s instead of waiting 30 s; the
        // "Photo state" log lines show which step hangs.
        // Once the photo is requested, a full-size transfer over Bluetooth can take a while.
        let startDeadline = Date().addingTimeInterval(8)
        var transferDeadline: Date?
        while photoData == nil, !photoFailed {
            if photoRequested, transferDeadline == nil { transferDeadline = Date().addingTimeInterval(30) }
            if let transferDeadline, Date() >= transferDeadline {
                print("[RayBan] Photo requested but no data in 30 s")
                break
            }
            if !photoRequested, Date() >= startDeadline {
                print("[RayBan] Photo camera didn't start in 8 s")
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        tokens.clear()
        if let photoData { print("[RayBan] Photo: \(photoData.count) bytes") }
        return photoData
    }

    private func observeStream(_ stream: MWDATCamera.Stream, generation gen: Int) {
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Stream state: \(state)")
            }
        }.store(in: streamTokens)

        let decoder = HEVCFrameDecoder()
        stream.videoFramePublisher.listen { [weak self] videoFrame in
            guard let uiImage = decoder.decode(videoFrame.sampleBuffer) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                let now = Date()
                if self.firstFrameAt == nil { self.firstFrameAt = now }
                self.latestImage = uiImage
                self.latestImageAt = now
                self.frameCount += 1
            }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                print("[RayBan] Stream error: \(error)")
                // A failed stream can leave the camera stopped; the next warm-up re-adds it.
                if let camera = self.camera, camera.state == .stopped || camera.state == .stopping {
                    self.streamTokens.clear()
                    self.camera = nil
                }
            }
        }.store(in: streamTokens)
    }

    // MARK: - Stop

    /// Starts the session again if the app wants one and none is running or starting.
    private func restartSessionIfWanted(after seconds: Double) {
        guard wantsSession, restartTask == nil else { return }
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self else { return }
            self.restartTask = nil
            guard !Task.isCancelled, self.wantsSession, self.hasActiveDevice,
                  !self.isRunning, self.startTask == nil, self.deviceSession == nil else { return }
            print("[RayBan] Glasses are back, restarting the session")
            try? self.start()
        }
    }

    func stop() {
        wantsSession = false
        restartTask?.cancel()
        restartTask = nil
        generation += 1
        startTask?.cancel()
        startTask = nil
        camera?.stop()
        deviceSession?.stop()
        teardown()
        connectionStatus = .disconnected
    }

    /// Drops session references and listeners. Device monitoring and voice invocations keep running.
    private func teardown() {
        coolDownTask?.cancel()
        coolDownTask = nil
        removeInputs()
        speechTokens.clear()
        streamTokens.clear()
        sessionTokens.clear()
        deviceTokens.clear()
        speech = nil
        camera = nil
        deviceSession = nil
        capabilitiesStarted = false
        wasPaused = false
        warmStartedAt = nil
        firstFrameAt = nil
        isTranscribing = false
        transcribeRequestedAt = nil
        transcribingSince = nil
        isRunning = false
        latestFrame = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        invocations?.stop()
        invocations = nil
        invocationTokens.clear()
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

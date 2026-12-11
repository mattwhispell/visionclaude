import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

struct SettingsView: View {
    @Binding var config: ClaudeConfig
    @Binding var activeFrameSource: FrameSourceType
    let isConnected: Bool
    var connectedHostIds: Set<UUID> = []
    let frameSourceStatus: FrameSourceStatus
    let rayBanManager: RayBanManager
    @ObservedObject var modeManager: ModeManager
    let onConnect: () -> Void
    let onConnectGlasses: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editingHost: HostConfig?
    @State private var showRayBanInstructions = false
    @State private var showAddCustomMode = false
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var exportData: Data?
    @State private var backupMessage: String?
    @State private var voicePreview = AVSpeechSynthesizer()

    // Anthropic brand accent
    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    var body: some View {
        NavigationStack {
            List {
                // Grouped by setup order: computers, glasses, camera, voice, then the extras.

                // -- Connection: status and the computers (hosts) --
                connectionStatusSection
                serverSection

                // -- Glasses and camera --
                rayBanSection
                cameraSection

                // -- Voice: listening, sound cues, approvals; ElevenLabs voice --
                voiceSection
                elevenLabsSection

                // -- Modes and backup --
                modesSection
                backupSection
            }
            .fileExporter(isPresented: $showExporter, item: exportData,
                          contentTypes: [.propertyList], defaultFilename: "VisionClaude Settings") { result in
                if case .failure(let error) = result { backupMessage = "Save failed: \(error.localizedDescription)" }
                else { backupMessage = "Saved." }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.propertyList]) { result in
                importSettings(result)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .tint(accentColor)
            .sheet(isPresented: $showRayBanInstructions) {
                RayBanInstructionsView()
            }
            .sheet(isPresented: $showAddCustomMode) {
                AddCustomModeView(modeManager: modeManager)
            }
            .sheet(item: $editingHost) { host in
                hostEditor(host)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        onConnect()
                        dismiss()
                    } label: {
                        Text("Connect")
                            .fontWeight(.semibold)
                    }
                }
            }
        }
    }

    // MARK: - Connection Status

    private var connectionStatusSection: some View {
        Section {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isConnected ? .green.opacity(0.15) : .red.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: isConnected ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(isConnected ? .green : .red)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(isConnected ? "Connected" : "Disconnected")
                        .font(.headline)
                    Text(isConnected ? "Gateway is reachable" : "Tap Connect to establish a session")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Circle()
                    .fill(isConnected ? .green : .red)
                    .frame(width: 10, height: 10)
                    .shadow(color: isConnected ? .green.opacity(0.5) : .clear, radius: 4)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Hosts

    private var serverSection: some View {
        Section {
            ForEach(config.hosts) { host in
                Button {
                    editingHost = host
                } label: {
                    HostRow(host: host, isDefault: host.id == config.defaultHostId, isConnected: connectedHostIds.contains(host.id))
                }
                .swipeActions(edge: .leading) {
                    if host.id != config.defaultHostId {
                        Button {
                            config.defaultHostId = host.id
                        } label: {
                            Label("Default", systemImage: "star.fill")
                        }
                        .tint(.yellow)
                    }
                }
            }
            .onDelete { indexSet in
                var hosts = config.hosts
                hosts.remove(atOffsets: indexSet)
                config.hosts = hosts
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                editingHost = HostConfig(name: config.hosts.isEmpty ? "PC" : "Laptop", host: "")
            } label: {
                HStack(spacing: 14) {
                    settingIcon("plus.circle.fill", color: accentColor)
                    Text("Add Computer")
                        .foregroundStyle(.primary)
                }
            }
        } header: {
            Label("Hosts", systemImage: "desktopcomputer")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Every computer running the VisionClaude channel. The app connects to all of them; the starred one is used first. Say \"switch to the laptop\" or \"on the PC, …\" to pick one. Swipe right to star, left to delete.")
        }
    }

    private func hostEditor(_ host: HostConfig) -> some View {
        HostEditView(
            host: host,
            isNew: !config.hosts.contains(where: { $0.id == host.id }),
            isDefault: host.id == config.defaultHostId || config.hosts.isEmpty
        ) { saved, makeDefault in
            var hosts = config.hosts
            if let index = hosts.firstIndex(where: { $0.id == saved.id }) {
                hosts[index] = saved
            } else {
                hosts.append(saved)
            }
            config.hosts = hosts
            if makeDefault { config.defaultHostId = saved.id }
        }
    }

    // MARK: - Modes Section

    private var modesSection: some View {
        Section {
            // Active mode display
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(modeManager.activeMode.swiftColor.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: modeManager.activeMode.icon)
                        .font(.system(size: 18))
                        .foregroundStyle(modeManager.activeMode.swiftColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Active: \(modeManager.activeMode.name)")
                        .font(.headline)
                    Text(modeManager.activeMode.systemPrompt.prefix(60) + "...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.vertical, 2)

            // Built-in modes with visibility toggles
            ForEach(VisionMode.builtInModes) { mode in
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(mode.swiftColor.opacity(0.15))
                            .frame(width: 30, height: 30)
                        Image(systemName: mode.icon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(mode.swiftColor)
                    }
                    Text(mode.name)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { modeManager.isBuiltInModeVisible(mode.id) },
                        set: { _ in modeManager.toggleBuiltInModeVisibility(id: mode.id) }
                    ))
                    .labelsHidden()
                }
            }

            // Custom modes (swipe to delete)
            let customModes = modeManager.allModes.filter { !$0.isBuiltIn }
            if !customModes.isEmpty {
                ForEach(customModes) { mode in
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(mode.swiftColor.opacity(0.15))
                                .frame(width: 30, height: 30)
                            Image(systemName: mode.icon)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(mode.swiftColor)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mode.name)
                                .font(.body)
                            Text("Custom")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(mode.swiftColor.opacity(0.6))
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        let mode = customModes[index]
                        modeManager.deleteCustomMode(id: mode.id)
                    }
                }
            }

            // Add Custom Mode button
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showAddCustomMode = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("plus.circle.fill", color: accentColor)
                    Text("Add Custom Mode")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Label("Vision Modes", systemImage: "eye.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Modes inject specialized context so Claude responds as a domain expert. Toggle built-in modes to show or hide them from the quick selector.")
        }
    }

    // MARK: - Camera Source

    private var cameraSection: some View {
        Section {
            Picker("Source", selection: $activeFrameSource) {
                ForEach(FrameSourceType.allCases) { source in
                    Label(source.rawValue, systemImage: source.icon)
                        .tag(source)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

            HStack(spacing: 14) {
                settingIcon("camera.badge.ellipsis", color: .purple)
                Text("Status")
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(frameStatusDotColor)
                        .frame(width: 8, height: 8)
                    Text(frameSourceStatus.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("photo.on.rectangle", color: .purple)
                    Text("Snapshots")
                    Spacer()
                }
                Picker("Snapshots", selection: $config.snapshotMode) {
                    ForEach(SnapshotMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text(snapshotModeHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if activeFrameSource == .iPhone {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 14) {
                        settingIcon("timer", color: .purple)
                        Text("Frame Interval")
                        Spacer()
                        Text("\(config.videoFrameInterval, specifier: "%.1f")s")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $config.videoFrameInterval, in: 0.5...5.0, step: 0.5)
                        .tint(accentColor)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("photo.badge.checkmark", color: .purple)
                    Text("JPEG Quality")
                    Spacer()
                    Text("\(Int(config.videoJPEGQuality * 100))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.videoJPEGQuality, in: 0.1...1.0, step: 0.1)
                    .tint(accentColor)
            }
        } header: {
            Label("Camera Source", systemImage: "camera")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Choose the iPhone camera or the Meta Ray-Ban glasses. The glasses camera only turns on for a moment to take each snapshot.")
        }
    }

    private var snapshotModeHint: String {
        switch config.snapshotMode {
        case .always: return "A picture goes with every question."
        case .auto: return "A picture only when the question sounds visual (\"what's this\", \"read the label\") or a camera mode like Mechanic is on. Saves glasses battery."
        case .never: return "Voice only; the camera stays off."
        }
    }

    // MARK: - Ray-Ban Section

    private var rayBanSection: some View {
        Section {
            // Device row
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(accentColor.opacity(0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: "eyeglasses")
                        .font(.system(size: 18))
                        .foregroundStyle(accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(rayBanManager.glassesName)
                        .font(.body)
                    if activeFrameSource == .rayBan {
                        Text("Status: \(frameSourceStatus.label)")
                            .font(.caption)
                            .foregroundStyle(frameSourceStatus.isConnected ? .green : accentColor)
                        if rayBanManager.isRunning {
                            Text([
                                rayBanManager.batteryLevel.map { "Battery \($0)%" },
                                "Double-tap \(rayBanManager.inputsActive ? "on" : "off")",
                                "Glasses speech \(rayBanManager.speechUnavailable ? "off" : "on")",
                            ].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                if rayBanManager.hasActiveDevice {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Paired")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .padding(.vertical, 2)

            // Registration status
            HStack(spacing: 14) {
                settingIcon("person.badge.key", color: .mint)
                Text("Registration")
                Spacer()
                Text(rayBanManager.isRegistered ? "Registered" : "Not Registered")
                    .font(.subheadline)
                    .foregroundStyle(rayBanManager.isRegistered ? .green : accentColor)
            }

            // Connect button
            if !rayBanManager.isRegistered {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onConnectGlasses()
                } label: {
                    HStack(spacing: 14) {
                        settingIcon("link.circle.fill", color: accentColor)
                        Text("Connect Glasses via Meta AI")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            // Setup instructions
            Button {
                showRayBanInstructions = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("book.closed.fill", color: .indigo)
                    Text("Setup Instructions")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Label("Meta Ray-Ban Glasses", systemImage: "eyeglasses")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            if activeFrameSource == .rayBan && !frameSourceStatus.isConnected {
                if !rayBanManager.isRegistered {
                    Text("Tap 'Connect Glasses via Meta AI' to register. This will open the Meta AI app for approval.")
                } else {
                    Text("Registered but not connected. Make sure the glasses are on, unfolded, connected in the Meta AI app, and Developer Mode is enabled.")
                }
            } else {
                Text("Pair your Meta Ray-Ban glasses to ask hands-free: double-tap the touchpad, then talk. The camera takes a snapshot only when a question needs one.")
            }
        }
    }

    // MARK: - Voice Section

    private var voiceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("waveform", color: .green)
                    Text("Pause Threshold")
                    Spacer()
                    Text("\(config.speechPauseThreshold, specifier: "%.1f")s")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.speechPauseThreshold, in: 0.5...3.0, step: 0.5)
                    .tint(accentColor)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    settingIcon("bubble.left.and.bubble.right", color: .green)
                    Text("Follow-up Window")
                    Spacer()
                    Text("\(Int(config.followUpWindow))s")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $config.followUpWindow, in: 5...30, step: 1)
                    .tint(accentColor)
                Text("After a reply or a double-tap, how long you can just talk without \"Hey Claude\".")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(isOn: $config.keepScreenOnWithGlasses) {
                HStack(spacing: 14) {
                    settingIcon("sun.max", color: .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep Screen On (Glasses)")
                        Text("Stops the phone from locking while you use the glasses. Turn off to save phone battery; check that double-tap still works with the phone locked.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .tint(accentColor)

            Toggle(isOn: $config.soundCuesEnabled) {
                HStack(spacing: 14) {
                    settingIcon("speaker.wave.1", color: .green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sound Cues")
                        Text("\"Yeah?\" when it starts listening, a double beep when your question is sent, and quiet sounds for replies, errors and while Claude thinks.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .tint(accentColor)

            Toggle(isOn: $config.wakeWordEnabled) {
                HStack(spacing: 14) {
                    settingIcon("ear", color: .green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\"Hey Claude\" Hands-Free")
                        Text("Mic button keeps listening for \"Hey Claude\". Off: double-tap the glasses touchpad (or tap the mic) to ask. Uses more battery.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .tint(accentColor)

            Toggle(isOn: $config.glassesSpeechEnabled) {
                HStack(spacing: 14) {
                    settingIcon("waveform", color: .purple)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speech Recognition on Glasses")
                        Text("Beta. Saves battery and keeps reply audio high quality. Falls back to the phone if the glasses refuse it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .tint(accentColor)

            HStack(spacing: 14) {
                settingIcon("speaker.wave.3.fill", color: .green)
                Text("TTS Provider")
                Spacer()
                Text(config.elevenLabsAPIKey.isEmpty ? "Apple" : "ElevenLabs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.fill.tertiary, in: Capsule())
            }

            if config.elevenLabsAPIKey.isEmpty {
                appleVoicePicker
            }
        } header: {
            Label("Voice & Speech", systemImage: "mic.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Controls how long VisionClaude waits after you stop speaking before sending your message. Lower values feel snappier.")
        }
    }

    // MARK: - Backup Section

    private var backupSection: some View {
        Section {
            Button {
                config.save() // make sure the file has the latest values
                exportData = SettingsBackup.export()
                showExporter = exportData != nil
            } label: {
                HStack(spacing: 14) {
                    settingIcon("square.and.arrow.up", color: .blue)
                    Text("Save Settings to Files").foregroundStyle(.primary)
                }
            }
            Button {
                showImporter = true
            } label: {
                HStack(spacing: 14) {
                    settingIcon("square.and.arrow.down", color: .blue)
                    Text("Load Settings from Files").foregroundStyle(.primary)
                }
            }
            if let backupMessage {
                Text(backupMessage).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Backup")
        } footer: {
            Text("Settings are also backed up automatically and come back after a reinstall signed with the same Apple ID. The file contains your channel token, so keep it private.")
        }
    }

    private func importSettings(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard SettingsBackup.restore(try Data(contentsOf: url)) else {
                backupMessage = "That file isn't a VisionClaude settings backup."
                return
            }
            config = ClaudeConfig.load()
            modeManager.loadModes()
            SettingsBackup.saveToKeychain()
            backupMessage = "Settings loaded. Tap Connect to use them."
        } catch {
            backupMessage = "Load failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Apple voice

    /// Installed English voices, best quality first. More (Premium/Enhanced) can be downloaded
    /// in iOS Settings → Accessibility → Spoken Content → Voices → English.
    private var appleVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    private func voiceLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality = voice.quality == .premium ? "Premium" : voice.quality == .enhanced ? "Enhanced" : "Default"
        return "\(voice.name) (\(voice.language), \(quality))"
    }

    private var appleVoicePicker: some View {
        Picker(selection: $config.appleVoiceId) {
            Text("Automatic (best installed)").tag(String?.none)
            ForEach(appleVoices, id: \.identifier) { voice in
                Text(voiceLabel(voice)).tag(String?.some(voice.identifier))
            }
        } label: {
            HStack(spacing: 14) {
                settingIcon("person.wave.2.fill", color: .green)
                Text("Voice")
            }
        }
        .onChange(of: config.appleVoiceId) { _, newValue in
            // Let them hear it right away.
            let sample = AVSpeechUtterance(string: "Hi, this is how I'll sound.")
            sample.voice = newValue.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? SpeechManager.bestAppleVoice()
            voicePreview.stopSpeaking(at: .immediate)
            voicePreview.speak(sample)
        }
    }

    // MARK: - ElevenLabs Section

    private var elevenLabsSection: some View {
        Section {
            HStack(spacing: 14) {
                settingIcon("key.fill", color: .cyan)
                Text("API Key")
                Spacer()
                SecureField("ElevenLabs API key", text: $config.elevenLabsAPIKey)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            if !config.elevenLabsAPIKey.isEmpty {
                let selectedVoice = ElevenLabsVoice.voice(for: config.elevenLabsVoiceId)

                // Voice picker (Navigation-style for better UX)
                Picker(selection: $config.elevenLabsVoiceId) {
                    ForEach(ElevenLabsVoice.allVoices) { voice in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(voice.name)
                                    .font(.body)
                                Text(voice.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(voice.id)
                    }
                } label: {
                    HStack(spacing: 14) {
                        settingIcon("person.wave.2.fill", color: .cyan)
                        Text("Voice")
                        Spacer()
                        Text(selectedVoice.name)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: config.elevenLabsVoiceId) { _, newValue in
                    let voice = ElevenLabsVoice.voice(for: newValue)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    print("[Settings] Voice changed to: \(voice.name)")
                }
            }
        } header: {
            Label("ElevenLabs TTS", systemImage: "waveform.circle")
                .textCase(nil)
                .font(.subheadline.weight(.semibold))
        } footer: {
            Text("Add an ElevenLabs API key to unlock premium text-to-speech voices with natural intonation.")
        }
    }

    // MARK: - Helpers

    private func settingIcon(_ name: String, color: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.opacity(0.15))
                .frame(width: 30, height: 30)
            Image(systemName: name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private var frameStatusDotColor: Color {
        switch frameSourceStatus {
        case .connected: return .green
        case .connecting: return .yellow
        case .error: return .red
        default: return .gray
        }
    }

}

// MARK: - Hosts

/// A green/red dot: green while the app's socket to the host is open, otherwise from the
/// host's /health, checked every few seconds while visible.
struct HostStatusDot: View {
    let host: HostConfig
    var isConnected = false
    @State private var healthy: Bool?

    private var online: Bool? { isConnected ? true : healthy }

    var body: some View {
        Circle()
            .fill(online == true ? Color.green : (online == false ? Color.red : Color.gray))
            .frame(width: 9, height: 9)
            .shadow(color: online == true ? .green.opacity(0.5) : .clear, radius: 3)
            .task(id: host) {
                while !Task.isCancelled {
                    let ok = (try? await ClaudeBridge.checkHealth(of: host, timeout: 3))?.status == "ok"
                    // A cancelled check isn't an answer from the host: don't paint it red.
                    if Task.isCancelled { break }
                    healthy = ok
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
    }
}

struct HostRow: View {
    let host: HostConfig
    let isDefault: Bool
    var isConnected = false

    var body: some View {
        HStack(spacing: 14) {
            HostStatusDot(host: host, isConnected: isConnected)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.name.isEmpty ? "Unnamed" : host.name)
                        .foregroundStyle(.primary)
                    if isDefault {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                }
                Text(host.host.isEmpty ? "No address" : "\(host.host):\(String(host.port))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if host.token.isEmpty {
                Text("No token")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }
}

struct HostEditView: View {
    @State var host: HostConfig
    let isNew: Bool
    @State var isDefault: Bool
    let onSave: (HostConfig, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var testResult: String?
    @State private var isTesting = false

    init(host: HostConfig, isNew: Bool, isDefault: Bool, onSave: @escaping (HostConfig, Bool) -> Void) {
        _host = State(initialValue: host)
        self.isNew = isNew
        _isDefault = State(initialValue: isDefault)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. PC, Laptop)", text: $host.name)
                    TextField("Address (Tailscale IP or name)", text: $host.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: Binding(
                        get: { String(host.port) },
                        set: { host.port = Int($0) ?? HostConfig.defaultPort }
                    ))
                    .keyboardType(.numberPad)
                    SecureField("Channel token", text: $host.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("The name is what you say: \"switch to the \(host.name.isEmpty ? "laptop" : host.name.lowercased())\". The token is in .claude\\channels\\visionclaude\\.channel-token on that computer.")
                }

                Section {
                    Toggle("Default computer", isOn: $isDefault)
                    Button {
                        test()
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            } else if let testResult {
                                Text(testResult)
                                    .font(.caption)
                                    .foregroundStyle(testResult.hasPrefix("OK") ? .green : .red)
                            }
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "Add Computer" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        host.name = host.name.trimmingCharacters(in: .whitespaces)
                        host.host = host.host.trimmingCharacters(in: .whitespaces)
                        host.token = host.token.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(host, isDefault)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(host.host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    /// /health needs no token, so also try the token on /context (401 means it's wrong).
    private func test() {
        isTesting = true
        testResult = nil
        let host = self.host
        Task {
            defer { isTesting = false }
            guard (try? await ClaudeBridge.checkHealth(of: host, timeout: 5))?.status == "ok" else {
                testResult = "Can't reach it"
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }
            let request = host.authorizedRequest(host.contextURL, timeout: 5)
            let status = (try? await URLSession.shared.data(for: request)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
            switch status {
            case 401: testResult = "Reachable, wrong token"
            case 404: testResult = "OK (older channel version)"
            default: testResult = "OK"
            }
            UINotificationFeedbackGenerator().notificationOccurred(status == 401 ? .warning : .success)
        }
    }
}

// MARK: - Add Custom Mode Sheet

struct AddCustomModeView: View {
    @ObservedObject var modeManager: ModeManager
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedIcon = "star.fill"
    @State private var selectedColor = "#E87B35"
    @State private var systemPrompt = ""
    @State private var quickActionsText = ""

    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    // Grid of common SF Symbols for the icon picker
    private let iconOptions: [String] = [
        "star.fill", "heart.fill", "flame.fill", "leaf.fill",
        "hammer.fill", "paintbrush.fill", "wrench.fill", "scissors",
        "cart.fill", "bag.fill", "creditcard.fill", "house.fill",
        "building.2.fill", "car.fill", "airplane", "bus.fill",
        "cross.case.fill", "stethoscope", "pill.fill", "syringe.fill",
        "book.fill", "graduationcap.fill", "pencil", "ruler.fill",
        "music.note", "film.fill", "camera.fill", "photo.fill",
        "gamecontroller.fill", "sportscourt.fill", "figure.walk", "dumbbell.fill",
        "cup.and.saucer.fill", "fork.knife", "wineglass.fill", "birthday.cake.fill",
        "pawprint.fill", "globe", "map.fill", "location.fill",
        "magnifyingglass", "lightbulb.fill", "antenna.radiowaves.left.and.right", "wifi",
        "lock.fill", "key.fill", "shield.fill", "checkmark.seal.fill",
        "chart.bar.fill", "chart.pie.fill", "function", "number"
    ]

    // Preset colors for the color picker
    private let colorOptions: [String] = [
        "#E87B35", "#EF4444", "#F59E0B", "#EAB308",
        "#22C55E", "#06B6D4", "#3B82F6", "#6366F1",
        "#A855F7", "#EC4899", "#F43F5E", "#84CC16"
    ]

    var body: some View {
        NavigationStack {
            Form {
                // Name
                Section("Mode Name") {
                    TextField("e.g. Chef, Gardener, Tutor", text: $name)
                }

                // Icon
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 8), spacing: 8) {
                        ForEach(iconOptions, id: \.self) { icon in
                            Button {
                                selectedIcon = icon
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                Image(systemName: icon)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(selectedIcon == icon ? .white : .primary)
                                    .frame(width: 36, height: 36)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(selectedIcon == icon ? previewColor : Color(.systemGray5))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Color
                Section("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                        ForEach(colorOptions, id: \.self) { hex in
                            let color = hexToColor(hex)
                            Button {
                                selectedColor = hex
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(color)
                                        .frame(width: 36, height: 36)
                                    if selectedColor == hex {
                                        Circle()
                                            .strokeBorder(.white, lineWidth: 2.5)
                                            .frame(width: 36, height: 36)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // System Prompt
                Section {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 100)
                        .font(.body)
                } header: {
                    Text("System Prompt")
                } footer: {
                    Text("Instructions for Claude when this mode is active. Be specific about the expertise and response style you want.")
                }

                // Quick Actions
                Section {
                    TextField("What is this?, Check condition, Read label", text: $quickActionsText)
                } header: {
                    Text("Quick Actions (comma-separated)")
                } footer: {
                    Text("Suggested voice commands shown when this mode is selected.")
                }

                // Preview
                Section("Preview") {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(previewColor.opacity(0.15))
                                .frame(width: 40, height: 40)
                            Image(systemName: selectedIcon)
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(previewColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name.isEmpty ? "Untitled Mode" : name)
                                .font(.headline)
                            Text(systemPrompt.isEmpty ? "No system prompt" : String(systemPrompt.prefix(50)) + "...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("New Custom Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        saveMode()
                    }
                    .fontWeight(.semibold)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || systemPrompt.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private var previewColor: Color {
        hexToColor(selectedColor)
    }

    private func hexToColor(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return .orange }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private func saveMode() {
        let actions = quickActionsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        modeManager.addCustomMode(
            name: name.trimmingCharacters(in: .whitespaces),
            icon: selectedIcon,
            color: selectedColor,
            prompt: systemPrompt.trimmingCharacters(in: .whitespaces),
            quickActions: actions
        )

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
    }
}

// MARK: - Ray-Ban Setup Instructions Sheet

struct RayBanInstructionsView: View {
    @Environment(\.dismiss) private var dismiss
    private let accentColor = Color(red: 232/255, green: 123/255, blue: 53/255)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Header
                    HStack(spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(accentColor.opacity(0.15))
                                .frame(width: 56, height: 56)
                            Image(systemName: "eyeglasses")
                                .font(.system(size: 28))
                                .foregroundStyle(accentColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Meta Ray-Ban Setup")
                                .font(.title2.bold())
                            Text("Developer Mode Configuration")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.bottom, 4)

                    Divider()

                    // Prerequisites
                    sectionHeader("Prerequisites", icon: "checkmark.circle")
                    bulletPoint("Meta Ray-Ban Smart Glasses or Ray-Ban Display glasses")
                    bulletPoint("Meta AI app installed on this iPhone")
                    bulletPoint("Glasses paired and connected via Meta AI app")
                    linkButton("Download Meta AI App", url: "https://apps.apple.com/app/meta-ai/id1662457680")

                    Divider()

                    // Step-by-step
                    sectionHeader("Step 1: Pair Your Glasses", icon: "wave.3.right")
                    stepView(1, "Open the Meta AI app on your iPhone")
                    stepView(2, "Sign in with your Meta account")
                    stepView(3, "Follow the in-app pairing flow to connect your glasses via Bluetooth")
                    stepView(4, "Make sure glasses are fully updated (Meta AI app will prompt if needed)")

                    Divider()

                    sectionHeader("Step 2: Enable Developer Mode", icon: "wrench.and.screwdriver")
                    stepView(5, "In the Meta AI app, go to:\nSettings → Your glasses → Developer Mode")
                    stepView(6, "Toggle Developer Mode ON")
                    stepView(7, "Restart your glasses:\n• Hold the button for 15 seconds to power off\n• Press the button to power back on")

                    Divider()

                    sectionHeader("Step 3: Connect in VisionClaude", icon: "eyeglasses")
                    stepView(8, "Return to VisionClaude")
                    stepView(9, "Go to Settings → Camera Source → select Meta Ray-Ban")
                    stepView(10, "Tap \"Connect\" — VisionClaude will register with Meta AI")
                    stepView(11, "You may be redirected to the Meta AI app to approve the connection — tap Allow")
                    stepView(12, "Once connected, the camera feed from your glasses will appear in VisionClaude")

                    Divider()

                    sectionHeader("Troubleshooting", icon: "questionmark.circle")
                    bulletPoint("No device found: Make sure glasses are powered on with hinges open")
                    bulletPoint("Stream won't start: Check Developer Mode is ON in Meta AI app")
                    bulletPoint("Glasses need update: Open Meta AI app and follow update prompts")
                    bulletPoint("Connection lost: Close and reopen VisionClaude, or restart glasses")
                    linkButton("DAT Developer Docs", url: "https://wearables.developer.meta.com/docs/develop/")
                    linkButton("Community Forum", url: "https://github.com/facebook/meta-wearables-dat-ios/discussions")

                    Spacer(minLength: 40)
                }
                .padding(20)
            }
            .navigationTitle("Ray-Ban Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .foregroundStyle(accentColor)
    }

    private func bulletPoint(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "circle.fill")
                .font(.system(size: 5))
                .foregroundStyle(accentColor)
                .padding(.top, 7)
            Text(text)
                .font(.body)
        }
        .padding(.leading, 4)
    }

    private func stepView(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .fill(accentColor)
                    .frame(width: 28, height: 28)
                Text("\(number)")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
            }
            Text(text)
                .font(.body)
        }
        .padding(.leading, 4)
    }

    private func linkButton(_ title: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.right.square")
                Text(title)
            }
            .font(.subheadline)
            .foregroundStyle(accentColor)
        }
        .padding(.leading, 18)
    }
}

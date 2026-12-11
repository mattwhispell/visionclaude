import Foundation
import Combine
import Network

/// Keeps one `ClaudeBridge` (WebSocket) per host open at once, so a reply from any computer
/// is heard even while you're talking to another, and tracks which host is "current".
@MainActor
final class HostManager: ObservableObject {
    @Published private(set) var hosts: [HostConfig] = []
    /// Hosts whose socket is open right now.
    @Published private(set) var connectedIds: Set<UUID> = []
    /// Where unlabelled questions go unless routing picks another host.
    @Published var currentHostId: UUID?
    /// Each host's recent-activity note (GET /context), for routing.
    @Published private(set) var contexts: [UUID: HostContext] = [:]

    /// A reply arrived from a host.
    var onReply: ((HostConfig, ChannelReply) -> Void)?
    /// A host's channel server is older than this app expects (needs a restart after git pull).
    var onOutdatedServer: ((HostConfig, Int) -> Void)?
    private var versionChecked: Set<UUID> = []
    /// A host relayed a tool approval (voice approvals).
    var onPermission: ((HostConfig, PermissionRequest) -> Void)?
    /// A question to a host couldn't be delivered.
    var onSendFailed: ((HostConfig) -> Void)?
    /// A host corrected an earlier reply.
    var onEdit: ((HostConfig, String) -> Void)?
    /// The first host connected (nothing was connected before).
    var onFirstConnection: (() -> Void)?
    /// The last connected host dropped.
    var onAllDisconnected: (() -> Void)?

    private var bridges: [UUID: ClaudeBridge] = [:]
    private var bridgeSubscriptions: [UUID: AnyCancellable] = [:]
    private var isActive = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var lastInterfaces: [NWInterface.InterfaceType] = []
    private var retryTimer: Timer?

    var anyConnected: Bool { !connectedIds.isEmpty }
    var currentHost: HostConfig? { host(id: currentHostId) }

    func host(id: UUID?) -> HostConfig? {
        guard let id else { return nil }
        return hosts.first { $0.id == id }
    }

    func isConnected(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return connectedIds.contains(id)
    }

    func bridge(for id: UUID) -> ClaudeBridge? { bridges[id] }

    // MARK: - Hosts list

    /// Applies the hosts from Settings: adds, removes and updates bridges.
    func setHosts(_ newHosts: [HostConfig], defaultId: UUID?) {
        let newIds = Set(newHosts.map(\.id))
        for (id, bridge) in bridges where !newIds.contains(id) {
            bridgeSubscriptions[id] = nil
            bridge.onReply = nil
            bridge.onPermission = nil
            bridge.onSendFailed = nil
            bridge.onEdit = nil
            bridge.disconnect()
            bridges[id] = nil
            connectedIds.remove(id)
            contexts[id] = nil
        }
        for host in newHosts {
            if let bridge = bridges[host.id] {
                if bridge.updateHost(host), isActive {
                    print("[Hosts] \(host.name) settings changed, reconnecting")
                    bridge.connectWebSocket()
                }
            } else {
                addBridge(for: host)
            }
        }
        hosts = newHosts
        if host(id: currentHostId) == nil { currentHostId = defaultId ?? newHosts.first?.id }
    }

    private func addBridge(for host: HostConfig) {
        let bridge = ClaudeBridge(host: host)
        let id = host.id
        bridge.onReply = { [weak self] reply in
            guard let self, let host = self.host(id: id) else { return }
            self.onReply?(host, reply)
        }
        bridge.onPermission = { [weak self] request in
            guard let self, let host = self.host(id: id) else { return }
            self.onPermission?(host, request)
        }
        bridge.onEdit = { [weak self] text in
            guard let self, let host = self.host(id: id) else { return }
            self.onEdit?(host, text)
        }
        bridge.onSendFailed = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let host = self.host(id: id) else { return }
                self.onSendFailed?(host)
            }
        }
        bridgeSubscriptions[id] = bridge.$isConnected
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                self?.setConnected(id, connected)
            }
        bridges[id] = bridge
        if isActive { bridge.connectWebSocket() }
    }

    private func setConnected(_ id: UUID, _ connected: Bool) {
        let wasAny = anyConnected
        if connected { connectedIds.insert(id) } else { connectedIds.remove(id) }
        if connected {
            Task { await self.refreshContext(id) }
            if !versionChecked.contains(id), let host = host(id: id) {
                versionChecked.insert(id)
                Task {
                    guard let health = try? await ClaudeBridge.checkHealth(of: host) else { return }
                    let version = health.version ?? 1
                    if version < HealthResponse.expectedVersion { self.onOutdatedServer?(host, version) }
                }
            }
        }
        if !wasAny && anyConnected { onFirstConnection?() }
        if wasAny && !anyConnected { onAllDisconnected?() }
    }

    // MARK: - Connecting

    func connectAll() {
        isActive = true
        for bridge in bridges.values { bridge.connectWebSocket() }
        startNetworkMonitoring()
        startRetryTimer()
    }

    func disconnectAll() {
        isActive = false
        retryTimer?.invalidate()
        retryTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        for bridge in bridges.values { bridge.disconnect() }
        connectedIds.removeAll()
    }

    /// Checks /health on every host at once. Returns the ids that answered.
    func probeHosts(timeout: TimeInterval = 3) async -> Set<UUID> {
        let list = hosts
        return await withTaskGroup(of: UUID?.self) { group in
            for host in list {
                group.addTask {
                    let ok = (try? await ClaudeBridge.checkHealth(of: host, timeout: timeout))?.status == "ok"
                    return ok ? host.id : nil
                }
            }
            var online = Set<UUID>()
            for await id in group { if let id { online.insert(id) } }
            return online
        }
    }

    /// Picks the current host at connect time: the default if it's online, otherwise the
    /// first host that is. Returns a sentence to say when it had to fall back.
    func chooseCurrentHost(defaultId: UUID?) async -> String? {
        let online = await probeHosts()
        let defaultHost = host(id: defaultId) ?? hosts.first
        guard let defaultHost else { return nil }
        if online.contains(defaultHost.id) || online.isEmpty {
            currentHostId = defaultHost.id
            return nil
        }
        guard let fallback = hosts.first(where: { online.contains($0.id) }) else { return nil }
        currentHostId = fallback.id
        return "\(defaultHost.spokenName) is offline, using \(fallback.spokenName)."
    }

    /// The app is back in the foreground: sockets may have died while iOS suspended it.
    func appBecameActive() {
        guard isActive else { return }
        for bridge in bridges.values { bridge.checkAlive() }
    }

    // MARK: - Activity notes

    func refreshContext(_ id: UUID) async {
        guard let bridge = bridges[id] else { return }
        if let note = await bridge.fetchContext() { contexts[id] = note }
    }

    /// Refreshes every connected host's note (cheap: a small JSON file each).
    func refreshContexts() async {
        for id in connectedIds { await refreshContext(id) }
    }

    // MARK: - Robustness

    /// Reconnects quickly when the network changes (Wi-Fi ↔ cellular, Tailscale coming up),
    /// instead of waiting for the old socket to time out.
    private func startNetworkMonitoring() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let interfaces = path.availableInterfaces.map(\.type)
            Task { @MainActor [weak self] in
                self?.networkChanged(status: status, interfaces: interfaces)
            }
        }
        monitor.start(queue: DispatchQueue(label: "VisionClaude.network"))
        pathMonitor = monitor
    }

    private func networkChanged(status: NWPath.Status, interfaces: [NWInterface.InterfaceType]) {
        defer { lastPathStatus = status; lastInterfaces = interfaces }
        guard let previous = lastPathStatus else { return } // first report: nothing changed yet
        guard isActive, status == .satisfied else { return }
        if previous != .satisfied || interfaces != lastInterfaces {
            print("[Hosts] Network changed, reconnecting")
            // Sockets on the old interface may look open but be dead: reopen all of them.
            for bridge in bridges.values { bridge.reconnectIfNeeded(force: true) }
        }
    }

    /// Bridges give up after a few failed reconnects (a laptop that's asleep). Every 30 s,
    /// look for hosts that are back and reconnect them.
    private func startRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.retryOfflineHosts() }
        }
    }

    private func retryOfflineHosts() async {
        guard isActive else { return }
        let offline = hosts.filter { !connectedIds.contains($0.id) }
        guard !offline.isEmpty else { return }
        for host in offline {
            if (try? await ClaudeBridge.checkHealth(of: host, timeout: 3))?.status == "ok" {
                print("[Hosts] \(host.name) is reachable again, reconnecting")
                bridges[host.id]?.reconnectIfNeeded()
            }
        }
    }
}

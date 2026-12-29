import Foundation
import AppKit
import Combine
import Darwin
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications

@MainActor
final class TunnelController: ObservableObject {
    @Published var isActive = false
    @Published var isBusy = false
    @Published var statusText = "Tap Connect All — connects directly to Kerio Control, then applies split"
    @Published var log = ""
    @Published var config = AppConfig.default
    @Published var jsonText = ""
    @Published var jsonError: String?
    /// Optimistic from the files on disk so launch does not flash "Setup needed" and the
    /// auto-apply checks below see the real state; the async probe corrects it.
    @Published var helperReady = HelperService.filesPresent
    /// Real traffic check on the Kerio tunnel.
    @Published var tunnelHealth: TunnelHealth = .unknown
    @Published var helperDetail = "Install the route helper once so Connect All does not ask for a password."
    @Published var processSteps: [FlowStep] = TunnelController.connectTimeline(helperReady: HelperService.filesPresent)
    @Published var sessionPhase: SessionPhase = .idle
    @Published var newVpnRoute = ""
    @Published var newBypassRoute = ""
    @Published var newDns = ""
    @Published var inputError: String?
    @Published var showDisconnectConfirm = false
    @Published var kerioTunnelSeen = false
    @Published var tunnelInterfaces: [String] = []
    @Published var fullTunnelHijackSeen = false
    @Published var isWaitingForKerio = false
    @Published var isTearingDown = false
    @Published var standardVPN = StandardVPNStatus.empty
    @Published var kerioProfileStore = BuiltInKerioManager.loadStore()
    @Published var builtInState = BuiltInKerioState.idle
    @Published var builtInBinaryPath: String? = BuiltInKerioManager.locateBinary()
    @Published var probedCert: ProbedCertInfo?
    @Published var certProbeError: String?
    @Published var isProbingCert = false
    @Published var networkSnapshot = NetworkSnapshot()
    @Published var scenario = ScenarioPresentation(
        scenario: .idleReady,
        title: "Ready",
        detail: "Install the helper, configure your Kerio server, then Connect All.",
        tone: .neutral,
        actions: []
    )
    @Published var connectivity = ConnectivityReport()
    @Published var networkEvents: [NetworkEvent] = []
    @Published var outboundStore = OutboundStore.default
    @Published var outboundConnected = false
    @Published var outboundConnecting = false
    @Published var outboundError: String?
    @Published var outboundBinaryPath: String?
    @Published var outboundStatusDetail = "Not connected"
    @Published var outboundEngineBusy = false
    @Published var outboundEngineProgress = ""
    @Published var outboundConnectedAt: Date?
    @Published var outboundActiveName = ""
    @Published var outboundLatencies: [String: Int] = [:]
    @Published var outboundPinging = false
    @Published var outboundAutoSelecting = false
    @Published var diagnosticReport = DiagnosticReport()
    @Published var kerioSessionConnected = false
    @Published var kerioSessionLabel = ""

    private lazy var outboundManager: OutboundManager = {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KerioSplit", isDirectory: true)
        return OutboundManager(supportRoot: root)
    }()
    private let eventLog = NetworkEventLog()
    private var lastConflictDetail = ""
    private var guardInFlight = false

    var builtInEngineReady: Bool { builtInBinaryPath != nil }

    var activeKerioProfile: KerioProfile? { kerioProfileStore.activeProfile }

    var builtInProfileReady: Bool {
        guard let p = activeKerioProfile else { return false }
        return p.isConfigured && p.hasPinnedCert && KeychainHelper.hasPassword(account: p.id)
    }

    static func connectTimeline(helperReady: Bool) -> [FlowStep] {
        [
            FlowStep(
                id: "allow",
                title: "Helper",
                detail: helperReady ? "Passwordless helper is ready." : "Install once — one Mac password.",
                state: helperReady ? .done : .pending
            ),
            FlowStep(id: "kerio", title: "Kerio VPN", detail: "Direct TLS/UDP 4090 handshake (AES-128-GCM).", state: .pending),
            FlowStep(id: "tunnel", title: "Tunnel", detail: "Bring up native utun interface + IPv4.", state: .pending),
            FlowStep(id: "split", title: "Split routes", detail: "Only configured IPs use the VPN.", state: .pending)
        ]
    }

    static func disconnectTimeline() -> [FlowStep] {
        [
            FlowStep(id: "split", title: "Restore split", detail: "Put LAN routes back.", state: .pending),
            FlowStep(id: "kerio", title: "Stop Kerio VPN", detail: "Close the built-in VPN tunnel.", state: .pending),
            FlowStep(id: "tunnel", title: "Tunnel down", detail: "Confirm the VPN interface has closed.", state: .pending)
        ]
    }

    /// Only the script's own success marker counts: failure output also mentions "hijack".
    private nonisolated static func applySucceeded(ok: Bool, text: String) -> Bool {
        ok || text.contains("split tunnel applied")
    }

    var canConnectAll: Bool {
        helperReady && !isActive && !isBusy && sessionPhase != .disconnecting
    }

    var canDisconnectAll: Bool {
        (isActive || kerioTunnelSeen || kerioSessionConnected || outboundConnected || sessionPhase == .connected)
            && !isBusy
            && sessionPhase != .connecting
    }

    /// Seconds to wait for the VPN tunnel during Connect All.
    private let kerioConnectWaitSeconds: TimeInterval = 35

    var configPathDisplay: String { configURL.path }

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.1"
    }

    var menuBarSubtitle: String {
        var parts: [String] = []
        parts.append(helperReady ? "Helper ready" : "Install helper")
        if tunnelHealth == .stale {
            parts.append("Kerio not responding")
        } else if tunnelHealth == .networkDown {
            parts.append("No internet")
        } else if kerioTunnelSeen {
            let label = kerioSessionLabel.isEmpty ? "VPN up" : kerioSessionLabel
            parts.append(label)
        } else {
            parts.append("No VPN tunnel")
        }
        return parts.joined(separator: " · ")
    }

    var menuBarSymbol: String {
        if tunnelHealth == .stale || tunnelHealth == .networkDown { return "exclamationmark.triangle.fill" }
        if isActive { return "bolt.horizontal.circle.fill" }
        if kerioTunnelSeen { return "bolt.horizontal.circle" }
        return "circle.dashed"
    }

    private let fileManager = FileManager.default
    private var pollTimer: Timer?
    private var monitorTick = 0
    private var busyWatchdog: Timer?
    private var didBootstrap = false
    private var notificationsAuthorized = false
    private var statusPinnedUntil: Date?
    private var kerioWasSeen = false
    private var autoApplyTriggered = false
    private var connectAllTask: DispatchWorkItem?
    private var lastLoggedDiagnosis: String?
    private var helperProbeInFlight = false
    private var livenessInFlight = false
    private var livenessFails = 0
    private var livenessEverOK = false
    private var pendingReconnect = false
    private var connectWhenOnline = false
    private var defaultLostAt: Date?
    private var flapSuspectSince: Date?
    private var flapBaselineIn: UInt64 = 0
    private var grewSinceFlap = false
    private var staleSince: Date?
    private var autoReconnects: [Date] = []
    private var lastCounters: (inPackets: UInt64, outPackets: UInt64)?
    private var inboundFrozenSince: Date?
    private var everInbound = false
    private var helperFailStreak = 0
    private var lastNetFingerprint = ""
    /// After Disconnect All, block auto Connect All / auto-apply so we don't bounce back online.
    private var suppressAutoApplyUntil: Date?
    private var kerioDownStreak = 0
    /// Auto conflict-resolution bookkeeping (see `autoResolveConflicts`).
    private var conflictSince: Date?
    private var lastHealAt = Date.distantPast
    private var healFailures = 0

    private var supportRoot: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KerioSplit", isDirectory: true)
    }

    private var configURL: URL {
        supportRoot.appendingPathComponent("Config/config.json")
    }

    /// Scripts shipped inside the app bundle (or dev checkout). Never Application Support.
    private var bundledRoot: URL? {
        if let env = ProcessInfo.processInfo.environment["KERIOSPLIT_ROOT"], !env.isEmpty {
            let root = URL(fileURLWithPath: env)
            if fileManager.fileExists(atPath: root.appendingPathComponent("Scripts/split-tunnel.sh").path) {
                return root
            }
        }
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("KerioSplitBundle", isDirectory: true)
            if fileManager.fileExists(atPath: bundled.appendingPathComponent("Scripts/split-tunnel.sh").path) {
                return bundled
            }
        }
        let downloads = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/KerioSplit", isDirectory: true)
        if fileManager.fileExists(atPath: downloads.appendingPathComponent("Scripts/split-tunnel.sh").path) {
            return downloads
        }
        return nil
    }

    private var bundleRoot: URL {
        bundledRoot ?? supportRoot
    }

    private var scriptsDir: URL { supportRoot.appendingPathComponent("Scripts", isDirectory: true) }
    private var scriptURL: URL { scriptsDir.appendingPathComponent("split-tunnel.sh") }

    func onAppear() {
        guard !didBootstrap else {
            detectApplied()
            // Defer background work so first paint stays responsive.
            DispatchQueue.main.async { [weak self] in
                self?.probeNetwork()
                self?.refreshHelperStatus()
            }
            return
        }
        didBootstrap = true
        isBusy = false
        FlightRecorder.bootstrap(version: appVersion)
        ensureWritableSupport()
        loadConfig()
        kerioProfileStore = BuiltInKerioManager.loadStore()
        detectApplied()
        requestNotificationsIfNeeded()
        startMonitoring()
        observeAppActivation()

        // Everything that might talk to the system goes after the first frame.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScriptsToSupport()
            self.builtInBinaryPath = BuiltInKerioManager.locateBinary()
            self.builtInState = BuiltInKerioManager.readLiveState()
            FlightRecorder.log("boot", "post_frame", [
                "helperReady": self.helperReady ? "1" : "0",
                "isActive": self.isActive ? "1" : "0",
                "builtInBin": self.builtInBinaryPath ?? "(missing)"
            ])
            FlightRecorder.log("boot", "env_dump", [
                "dump": BuiltInKerioManager.environmentDump().replacingOccurrences(of: "\n", with: " || ")
            ])
            self.syncLaunchAtLoginFromSystem()
            self.refreshHelperStatus()
            self.probeNetwork()
            self.refreshVPNHelpers()
            self.syncTimelineFromReality()
            self.reloadOutboundStore()
            self.refreshScenario()
            if self.config.options.autoApplyOnLaunch, self.helperReady, !self.isActive {
                FlightRecorder.log("boot", "auto_apply_on_launch", ["kerioSeen": self.kerioTunnelSeen ? "1" : "0"])
                if self.kerioTunnelSeen {
                    self.apply()
                } else if self.config.options.connectBackend != .builtInKerio || self.builtInProfileReady {
                    self.connectAll()
                }
            }
        }
    }

    private func observeAppActivation() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.probeNetwork()
            }
        }
    }

    func startMonitoring() {
        guard pollTimer == nil else { return }
        // 2s cadence; heavy work is staggered so the UI stays responsive.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.monitorTick &+= 1
                let tick = self.monitorTick
                self.detectApplied()
                self.probeNetwork()
                // Connectivity ~every 4s
                if tick % 4 == 0 {
                    self.refreshConnectivity()
                }
                if tick % 5 == 0 {
                    self.checkTunnelLiveness()
                    self.autoReconnectIfStale()
                }
                // Conflict auto-resolve is cheap (state checks only) and rate-limited inside.
                self.runRouteGuardIfNeeded()
                // Helper sudo check is expensive — ~every 30s
                if tick == 1 || tick % 30 == 0 {
                    self.refreshHelperStatus()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func syncLaunchAtLoginFromSystem() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let enabled = SMAppService.mainApp.status == .enabled
            DispatchQueue.main.async {
                guard let self else { return }
                if self.config.options.launchAtLogin != enabled {
                    self.config.options.launchAtLogin = enabled
                    try? self.config.save(to: self.configURL)
                    self.syncJsonFromConfig()
                }
            }
        }
    }

    func refreshHelperStatus(forceLog: Bool = false) {
        // One probe at a time: slow `sudo` calls must not pile up and race each other.
        guard !helperProbeInFlight else { return }
        helperProbeInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // sudo can be slow (hostname lookup, VPN churn). A timeout or odd error is "unknown",
            // not "helper gone": only missing files or an explicit password demand flip the state.
            var state = HelperService.probe()
            if state == .unknown {
                Thread.sleep(forTimeInterval: 1.0)
                state = HelperService.probe()
            }
            let ready = state == .ready
            let inconclusive = state == .unknown
            let diagnosis = ready ? "" : HelperService.diagnose()
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperProbeInFlight = false
                // A transient failure while the files are still installed must not flip a working
                // helper to "Setup needed"; require two consecutive failed probes (or forceLog).
                if ready {
                    self.helperFailStreak = 0
                } else if inconclusive, self.helperReady, HelperService.filesPresent {
                    FlightRecorder.log("helper", "probe_inconclusive", [:])
                    return
                } else if self.helperReady, HelperService.filesPresent, !forceLog {
                    self.helperFailStreak += 1
                    if self.helperFailStreak < 2 { return }
                } else {
                    self.helperFailStreak = 0
                }
                self.helperReady = ready
                if ready {
                    self.helperDetail = "Route helper is active. Connect All will not ask for a password."
                    self.updateStep("allow", .done, "Passwordless helper verified.")
                    self.lastLoggedDiagnosis = nil
                    guard self.shouldUpdateStatusText() else { return }
                    self.statusText = self.isActive
                        ? "Split ON — passwordless helper active"
                        : "Ready — tap Connect All"
                } else {
                    self.helperDetail = HelperService.filesPresent
                        ? "Helper files exist but still need a password. Install the route helper again."
                        : "Install the route helper with your Mac password. After that, Connect All stays silent."
                    self.updateStep("allow", .pending, self.helperDetail)
                    if !diagnosis.isEmpty, forceLog || diagnosis != self.lastLoggedDiagnosis {
                        self.appendLog(diagnosis)
                        self.lastLoggedDiagnosis = diagnosis
                    }
                    guard self.shouldUpdateStatusText() else { return }
                    self.statusText = "Step 1 of 2 — install route helper, then Connect All"
                }
            }
        }
    }

    private func pinStatus(_ text: String, seconds: TimeInterval = 8) {
        statusText = text
        statusPinnedUntil = Date().addingTimeInterval(seconds)
    }

    private func shouldUpdateStatusText() -> Bool {
        guard let until = statusPinnedUntil else { return true }
        return Date() >= until
    }

    private func setBusy(_ value: Bool, watchdogSeconds: TimeInterval = 20) {
        if isBusy != value {
            FlightRecorder.log("ui", "busy", [
                "from": isBusy ? "1" : "0",
                "to": value ? "1" : "0",
                "watchdog": "\(Int(watchdogSeconds))",
                "phase": sessionPhase.rawValue
            ])
        }
        isBusy = value
        busyWatchdog?.invalidate()
        busyWatchdog = nil
        guard value else { return }
        // Safety valve: never leave the Connect button spinning forever.
        busyWatchdog = Timer(timeInterval: watchdogSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isBusy else { return }
                FlightRecorder.log("ui", "busy_watchdog_fire", [
                    "phase": self.sessionPhase.rawValue,
                    "waitingKerio": self.isWaitingForKerio ? "1" : "0"
                ])
                self.isBusy = false
                self.isWaitingForKerio = false
                self.resetToIdleTimeline(status: "Timed out — see Activity")
            }
        }
        if let busyWatchdog {
            RunLoop.main.add(busyWatchdog, forMode: .common)
        }
    }

    func installHelper() {
        guard !isBusy else { return }
        setBusy(true, watchdogSeconds: 300)
        updateStep("allow", .running, "macOS will ask for your password once…")
        pinStatus("Install route helper — enter your Mac password in the system dialog")
        syncScriptsToSupport()

        let installScript = scriptsDir.appendingPathComponent("install-helper.sh")
        let userName = NSUserName()

        guard fileManager.isReadableFile(atPath: installScript.path) else {
            setBusy(false)
            let bundlePath = bundledRoot?.path ?? "unknown"
            appendLog("Installer missing at \(installScript.path)\nApp bundle scripts: \(bundlePath)")
            updateStep("allow", .failed, "Installer missing — reinstall from KerioSplit.pkg")
            pinStatus("Installer missing — reinstall the app from the DMG", seconds: 12)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Already working (the "Setup needed" state was a false reading): no password dialog.
            let alreadyOK = await Task.detached(priority: .userInitiated) {
                HelperService.probe() == .ready
            }.value
            if alreadyOK {
                self.setBusy(false)
                self.helperReady = true
                self.helperFailStreak = 0
                self.updateStep("allow", .done, "Passwordless helper verified for \(userName).")
                self.helperDetail = "Route helper is active. Connect All will not ask for a password."
                self.pinStatus("Route helper already active")
                return
            }
            let result = HelperService.installOnMainThread(
                scriptPath: installScript.path,
                userName: userName
            )
            let ready = result.ok && HelperService.probe() == .ready
            self.setBusy(false)
            self.appendLog(result.text.isEmpty ? (result.ok ? "Helper installed" : "Route helper install failed") : result.text)
            self.helperReady = ready
            if ready {
                self.updateStep("allow", .done, "Passwordless helper verified for \(userName).")
                self.helperDetail = "Route helper is active. Connect All will not ask for a password."
                self.lastLoggedDiagnosis = nil
                self.pinStatus("Route helper ready — Connect All will not ask for a password")
                self.notify(title: "Setup complete", body: "Connect All can now apply split routes without a password.")
            } else {
                self.updateStep("allow", .failed, "Route helper did not verify. See Activity.")
                self.helperDetail = result.text.isEmpty
                    ? "Route helper install did not finish."
                    : String(result.text.prefix(180))
                self.pinStatus("Route helper install failed — see Activity", seconds: 12)
            }
        }
    }

    func uninstallHelper() {
        guard !isBusy else { return }
        setBusy(true, watchdogSeconds: 300)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = HelperService.uninstallOnMainThread()
            self.setBusy(false)
            self.appendLog(result.text)
            self.helperReady = false
            self.lastLoggedDiagnosis = nil
            self.updateStep("allow", .pending, "Helper removed. Install the route helper again.")
            self.helperDetail = "Install the route helper with your Mac password. After that, Connect All stays silent."
            self.pinStatus("Helper removed")
        }
    }

    func toggle() {
        if isActive {
            if config.options.confirmBeforeDisconnect {
                showDisconnectConfirm = true
            } else {
                disconnectAll()
            }
        } else if helperReady {
            connectAll()
        } else {
            installHelper()
        }
    }

    /// Menu bar / quick actions — still respect disconnect confirm.
    func toggleFromMenuBar() {
        if isActive {
            requestDisconnect()
        } else if helperReady {
            connectAll()
        } else {
            installHelper()
        }
    }

    /// Disconnect with optional confirm; focuses the main window when a dialog is needed.
    func requestDisconnect() {
        if config.options.confirmBeforeDisconnect {
            showDisconnectConfirm = true
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows where window.title.contains("Kerio Split") {
                window.makeKeyAndOrderFront(nil)
            }
        } else {
            disconnectAll()
        }
    }

    func refreshVPNHelpers() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let standard = StandardVPN.probe()
            let bin = BuiltInKerioManager.locateBinary()
            let live = BuiltInKerioManager.readLiveState()
            DispatchQueue.main.async {
                guard let self else { return }
                self.standardVPN = standard
                self.builtInBinaryPath = bin
                self.builtInState = live
            }
        }
    }

    // MARK: - Built-in Kerio profiles & certificate pinning

    var hasLegacyKerioConfig: Bool { BuiltInKerioManager.hasLegacyKerioUserCfg }

    func reloadKerioProfiles() {
        kerioProfileStore = BuiltInKerioManager.loadStore()
        builtInBinaryPath = BuiltInKerioManager.locateBinary()
        builtInState = BuiltInKerioManager.readLiveState()
        refreshScenario()
    }

    @discardableResult
    func importProfilesFromLegacyKerioClient() -> Int {
        var updated = kerioProfileStore
        let count = BuiltInKerioManager.importLegacyProfiles(into: &updated)
        kerioProfileStore = updated
        if count > 0 {
            try? BuiltInKerioManager.saveStore(kerioProfileStore)
            recordEvent("Imported \(count) Kerio server profile(s) from ~/.kerio/vpnclient/user.cfg")
            pinStatus("Imported \(count) profile(s) — enter password once to save in Keychain", seconds: 8)
        } else {
            pinStatus("All profiles from ~/.kerio/vpnclient/user.cfg are already present", seconds: 5)
        }
        refreshScenario()
        return count
    }

    @discardableResult
    func addKerioProfile(name: String = "", server: String = "", port: Int = 4090, username: String = "") -> KerioProfile {
        let profile = KerioProfile(
            name: name.isEmpty ? (server.isEmpty ? "Corporate Kerio" : server) : name,
            server: server,
            port: (1...65535).contains(port) ? port : 4090,
            username: username
        )
        kerioProfileStore.profiles.append(profile)
        kerioProfileStore.activeProfileId = profile.id
        try? BuiltInKerioManager.saveStore(kerioProfileStore)
        refreshScenario()
        return profile
    }

    func selectKerioProfile(_ id: String) {
        guard kerioProfileStore.profiles.contains(where: { $0.id == id }) else { return }
        kerioProfileStore.activeProfileId = id
        try? BuiltInKerioManager.saveStore(kerioProfileStore)
        probedCert = nil
        certProbeError = nil
        refreshScenario()
    }

    func saveKerioProfile(_ profile: KerioProfile, password: String? = nil) {
        var clean = profile
        clean.name = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.server = clean.server.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.username = clean.username.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.certFingerprint = clean.certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !(1...65535).contains(clean.port) { clean.port = 4090 }
        if !(576...1500).contains(clean.mtu) { clean.mtu = 1400 }

        if let idx = kerioProfileStore.profiles.firstIndex(where: { $0.id == clean.id }) {
            kerioProfileStore.profiles[idx] = clean
        } else {
            kerioProfileStore.profiles.append(clean)
        }
        if kerioProfileStore.activeProfileId == nil {
            kerioProfileStore.activeProfileId = clean.id
        }
        try? BuiltInKerioManager.saveStore(kerioProfileStore)

        if let pw = password, !pw.isEmpty {
            _ = KeychainHelper.savePassword(pw, account: clean.id)
        }
        recordEvent("Saved Kerio profile “\(clean.displayTitle)” (\(clean.endpointDisplay))")
        pinStatus("Saved Kerio profile — \(clean.displayTitle)", seconds: 5)
        refreshScenario()
    }

    func deleteKerioProfile(_ id: String) {
        KeychainHelper.deletePassword(account: id)
        kerioProfileStore.profiles.removeAll { $0.id == id }
        if kerioProfileStore.activeProfileId == id {
            kerioProfileStore.activeProfileId = kerioProfileStore.profiles.first?.id
        }
        try? BuiltInKerioManager.saveStore(kerioProfileStore)
        probedCert = nil
        certProbeError = nil
        refreshScenario()
    }

    func passwordForKerioProfile(_ id: String) -> String {
        KeychainHelper.loadPassword(account: id) ?? ""
    }

    func probeKerioCertificate(server: String, port: Int) {
        let host = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            certProbeError = "Enter a Kerio server hostname or IP first."
            return
        }
        syncScriptsToSupport()
        builtInBinaryPath = BuiltInKerioManager.locateBinary()
        isProbingCert = true
        certProbeError = nil
        probedCert = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = BuiltInKerioManager.probeCertificate(server: host, port: port)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProbingCert = false
                if let cert = result.cert {
                    self.probedCert = cert
                    self.certProbeError = nil
                    self.recordEvent("Probed TLS cert for \(host):\(port) — SHA-256 \(cert.sha256.prefix(23))…")
                } else {
                    self.probedCert = nil
                    self.certProbeError = result.error ?? "Certificate probe failed."
                }
            }
        }
    }

    func trustProbedCertificate(for profileId: String) {
        guard let cert = probedCert,
              var profile = kerioProfileStore.profiles.first(where: { $0.id == profileId }) else {
            return
        }
        profile.certFingerprint = cert.sha256
        profile.certSubject = cert.subject
        profile.certIssuer = cert.issuer
        saveKerioProfile(profile)
        pinStatus("Trusted & pinned SHA-256 certificate for \(profile.displayTitle)", seconds: 6)
    }

    func importServerAdvertisedRoutes() {
        let advertised = builtInState.serverRoutes
        guard !advertised.isEmpty else {
            pinStatus("Server did not advertise any routes yet", seconds: 5)
            return
        }
        var added = 0
        for cidr in advertised {
            if AppConfig.isValidHostOrCIDR(cidr),
               !config.vpnRoutes.contains(where: { $0.caseInsensitiveCompare(cidr) == .orderedSame }) {
                config.vpnRoutes.append(cidr)
                added += 1
            }
        }
        if added > 0 {
            saveConfig()
            recordEvent("Imported \(added) route(s) advertised by Kerio server")
            pinStatus("Added \(added) server route(s) — tap Apply Split if already connected", seconds: 6)
        } else {
            pinStatus("All server-advertised routes are already in your VPN Routes list", seconds: 5)
        }
    }

    func pickOpenVPNProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ovpn") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Kerio Control 9.5+ user portal serves this file (port 4081)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        config.options.openvpnConfigPath = url.path
        config.options.connectBackend = .openvpnProfile
        saveConfig()
        pinStatus("OpenVPN profile: \(url.lastPathComponent)", seconds: 6)
    }

    func setConnectBackend(_ backend: ConnectBackend) {
        guard config.options.connectBackend != backend else { return }
        config.options.connectBackend = backend
        saveConfig(quiet: true)
        refreshScenario()
    }

    /// Bring up Kerio VPN (direct built-in engine, system VPN, or OpenVPN), wait for tunnel, then apply split routes.
    func connectAll() {
        if isActive {
            pinStatus("Split already ON", seconds: 4)
            return
        }
        guard !isBusy else { return }
        guard helperReady else {
            pinStatus("Install the route helper first — that is the only password prompt", seconds: 10)
            updateStep("allow", .failed, "Connect All is locked until the route helper is installed.")
            return
        }
        if networkSnapshot.routesKnown, networkSnapshot.defaultInterface.isEmpty,
           !kerioSessionConnected, !kerioTunnelSeen {
            FlightRecorder.log("connect", "no_network", [:])
            connectWhenOnline = true
            pinStatus("No network — Connect All will start by itself as soon as the Mac is online", seconds: 12)
            return
        }
        connectWhenOnline = false
        suppressAutoApplyUntil = nil

        saveConfig(quiet: true)
        syncScriptsToSupport()
        builtInBinaryPath = BuiltInKerioManager.locateBinary()

        let backend = config.options.connectBackend
        let finishingOnly = kerioSessionConnected || kerioTunnelSeen

        // Validate built-in profile, password, and pinned certificate BEFORE starting.
        var activeProfileForRun: KerioProfile?
        var passwordForRun = ""
        if backend == .builtInKerio && !finishingOnly {
            guard builtInEngineReady else {
                pinStatus("Built-in keriosplit-vpn engine binary not found — rebuild or reinstall app", seconds: 10)
                return
            }
            guard let profile = activeKerioProfile, profile.isConfigured else {
                pinStatus("Configure your Kerio server and username in Settings first", seconds: 10)
                NotificationCenter.default.post(name: .kerioSplitNavigate, object: AppSection.settings)
                return
            }
            let pw = passwordForKerioProfile(profile.id)
            guard !pw.isEmpty else {
                pinStatus("Enter your Kerio password in Settings first (saved securely in Keychain)", seconds: 10)
                NotificationCenter.default.post(name: .kerioSplitNavigate, object: AppSection.settings)
                return
            }
            guard profile.hasPinnedCert else {
                pinStatus("Verify & pin the server TLS certificate in Settings before connecting", seconds: 12)
                probeKerioCertificate(server: profile.server, port: profile.port)
                NotificationCenter.default.post(name: .kerioSplitNavigate, object: AppSection.settings)
                return
            }
            activeProfileForRun = profile
            passwordForRun = pw
        }

        connectAllTask?.cancel()
        isWaitingForKerio = true
        sessionPhase = .connecting
        setBusy(true, watchdogSeconds: kerioConnectWaitSeconds + 45)

        let systemVPNName = config.options.systemVPNName
        let openvpnPath = config.options.openvpnConfigPath
        let pinIf = config.options.kerioInterface
        let pinGw = config.options.kerioGateway
        let ignoreIfaces = config.options.ignoreInterfaces
        let vpnRoutes = config.vpnRoutes

        pinStatus(finishingOnly
            ? "Apply Split — waiting for tunnel address, then applying…"
            : Self.bringUpStatus(backend))
        loadConnectTimeline()
        updateStep("allow", .done, "Passwordless helper ready.")
        updateStep("kerio", .running, finishingOnly
            ? "VPN tunnel already up — finishing split…"
            : Self.bringUpDetail(backend))
        updateStep("tunnel", .pending, "Waiting for tunnel interface + IPv4.")
        updateStep("split", .pending, "Split applies after the tunnel address is ready.")

        FlightRecorder.log("connect", "start", [
            "finishingOnly": finishingOnly ? "1" : "0",
            "helperReady": helperReady ? "1" : "0",
            "backend": "\(backend)",
            "server": activeProfileForRun?.endpointDisplay ?? "(none)"
        ])
        FlightRecorder.log("connect", "env_dump", [
            "dump": BuiltInKerioManager.environmentDump().replacingOccurrences(of: "\n", with: " || ")
        ])

        let profileSnap = activeProfileForRun
        let pwSnap = passwordForRun

        var work: DispatchWorkItem!
        work = DispatchWorkItem { [weak self] in
            guard let self else { return }

            var snap = Self.scanNetworkFull(
                pinnedInterface: pinIf,
                pinnedGateway: pinGw,
                ignoreInterfaces: ignoreIfaces,
                vpnRoutes: vpnRoutes
            )
            DispatchQueue.main.async {
                self.probeNetwork()
            }

            if !snap.hasKerioTunnel {
                let launch = Self.bringUpVPN(
                    backend: backend,
                    profile: profileSnap,
                    password: pwSnap,
                    systemVPNName: systemVPNName,
                    openvpnPath: openvpnPath
                )
                FlightRecorder.log("connect", "bring_up", [
                    "ok": launch.ok ? "1" : "0",
                    "msg": launch.message
                ])

                if !launch.ok {
                    DispatchQueue.main.async {
                        self.isWaitingForKerio = false
                        self.setBusy(false)
                        self.sessionPhase = .idle
                        self.appendLog(launch.message)
                        self.updateStep("kerio", .failed, launch.message)
                        self.updateStep("tunnel", .skipped, "Tunnel did not start.")
                        self.updateStep("split", .skipped, "Split waits for a live tunnel.")
                        self.pinStatus(launch.message, seconds: 16)
                        self.recordEvent("Connect failed — \(launch.message)")
                        self.notify(title: "Kerio VPN failed", body: launch.message)
                        self.probeNetwork()
                    }
                    return
                }

                DispatchQueue.main.async {
                    self.appendLog(launch.message)
                    self.updateStep("kerio", .running, launch.message)
                    self.updateStep("tunnel", .running, "Negotiating TLS + UDP 4090 tunnel…")
                    self.pinStatus(launch.message)
                }
            } else {
                DispatchQueue.main.async {
                    self.updateStep("kerio", .done, "VPN tunnel already up.")
                    self.updateStep("tunnel", .running, snap.readyForSplitApply
                        ? "Tunnel address ready."
                        : "Session up — waiting for tunnel IPv4…")
                }
            }

            let deadline = Date().addingTimeInterval(self.kerioConnectWaitSeconds)
            var lastUIUpdate = Date.distantPast
            var lastWaitLog = Date.distantPast
            var engineError = ""
            var totpHint = ""

            while Date() < deadline {
                if work.isCancelled {
                    if backend == .builtInKerio && !finishingOnly {
                        _ = BuiltInKerioManager.stop()
                    }
                    DispatchQueue.main.async {
                        self.isWaitingForKerio = false
                        self.setBusy(false)
                        FlightRecorder.log("connect", "cancelled", [:])
                    }
                    return
                }

                if backend == .builtInKerio {
                    let st = BuiltInKerioManager.readLiveState()
                    DispatchQueue.main.async {
                        self.builtInState = st
                    }
                    if st.isError {
                        engineError = st.error.isEmpty ? "Built-in Kerio engine reported an error." : st.error
                        break
                    }
                    if !st.totpUrl.isEmpty {
                        totpHint = st.totpUrl
                    }
                    // If the spawned process exited early without writing an error state, read log tail.
                    if !finishingOnly, !BuiltInKerioManager.isEngineAlive(), !st.isConnected {
                        let tail = BuiltInKerioManager.readLogTail(lines: 8)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        engineError = st.error.isEmpty
                            ? (tail.isEmpty ? "Built-in Kerio engine exited before tunnel came up." : tail)
                            : st.error
                        break
                    }
                }

                snap = Self.scanNetworkFull(
                    pinnedInterface: pinIf,
                    pinnedGateway: pinGw,
                    ignoreInterfaces: ignoreIfaces,
                    vpnRoutes: vpnRoutes
                )
                if snap.readyForSplitApply { break }

                let remaining = max(0, Int(deadline.timeIntervalSinceNow))
                guard Date().timeIntervalSince(lastUIUpdate) >= 0.8 else {
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                lastUIUpdate = Date()
                let totpCopy = totpHint
                DispatchQueue.main.async {
                    if !totpCopy.isEmpty {
                        self.updateStep("kerio", .running, "2FA verification required — open link in Settings.")
                        self.pinStatus("2FA verification needed — open verification link in Settings (\(remaining)s)")
                    } else if snap.hasKerioTunnel {
                        self.updateStep("kerio", .done, "Kerio session authenticated.")
                        self.updateStep("tunnel", .running, "Waiting for tunnel IPv4 (\(remaining)s)…")
                        self.pinStatus("Kerio connected — waiting for tunnel address…")
                    } else {
                        self.updateStep("tunnel", .running, "Connecting to Kerio Control (\(remaining)s)…")
                        self.pinStatus(Self.waitStatus(backend, remaining: remaining))
                    }
                }
                if Date().timeIntervalSince(lastWaitLog) >= 10 {
                    lastWaitLog = Date()
                    FlightRecorder.log("connect", "wait_tick", [
                        "remaining": "\(remaining)",
                        "hasKerio": snap.hasKerioTunnel ? "1" : "0",
                        "session": snap.kerioSessionConnected ? "1" : "0",
                        "iface": snap.kerioInterface,
                        "addr": snap.kerioTunnelAddress,
                        "evidence": snap.tunnelEvidence.joined(separator: ";")
                    ])
                }
                Thread.sleep(forTimeInterval: 0.2)
            }

            if work.isCancelled { return }

            guard snap.readyForSplitApply else {
                let errCopy = engineError
                let logTail = backend == .builtInKerio ? BuiltInKerioManager.readLogTail(lines: 15) : ""
                DispatchQueue.main.async {
                    self.isWaitingForKerio = false
                    self.setBusy(false)
                    self.sessionPhase = .idle
                    let reason = errCopy.isEmpty ? Self.timeoutStatus(backend) : errCopy
                    self.updateStep("kerio", .failed, reason)
                    self.updateStep("tunnel", .failed, "Tunnel did not reach ready state.")
                    self.updateStep("split", .skipped, "Split waits until a VPN tunnel is connected.")
                    self.pinStatus(reason, seconds: 20)
                    self.appendLog(logTail.isEmpty ? reason : "\(reason)\n\(logTail)")
                    self.recordEvent("Connect stopped — \(reason)")
                    self.notify(title: "VPN not connected", body: reason)
                    self.probeNetwork()
                }
                return
            }

            DispatchQueue.main.async {
                let live = BuiltInKerioManager.readLiveState()
                self.builtInState = live
                let protoNote = live.protoVersion > 0 ? " (v\(live.protoVersion) · \(live.cipher))" : ""
                self.updateStep("kerio", .done, "Connected\(protoNote).")
                self.updateStep(
                    "tunnel",
                    .done,
                    "\(snap.kerioInterface) · \(snap.kerioTunnelAddress)"
                )
                self.updateStep("split", .running, "Applying split routes without a password…")
                self.pinStatus("Tunnel ready — applying split…")
            }

            // Retry apply briefly in case interface/subnet settle takes a tick.
            let maxAttempts = 5
            var lastOutput = ""
            var applied = false
            for attempt in 1...maxAttempts {
                if work.isCancelled { return }
                if attempt > 1 {
                    DispatchQueue.main.async {
                        self.updateStep("split", .running, "Retrying split apply (\(attempt)/\(maxAttempts))…")
                        self.pinStatus("Retrying split apply (\(attempt)/\(maxAttempts))…")
                    }
                    Thread.sleep(forTimeInterval: 0.3)
                }
                let result = HelperService.runCtl(["apply"])
                lastOutput = result.text
                if Self.applySucceeded(ok: result.ok, text: result.text) {
                    applied = true
                    break
                }
                if result.text.contains("helper is not active") || result.text.contains("Passwordless helper") {
                    break
                }
            }

            DispatchQueue.main.async {
                if work.isCancelled { return }
                self.isWaitingForKerio = false
                self.appendLog(lastOutput.isEmpty ? (applied ? "OK" : "Failed") : lastOutput)
                self.setBusy(false)
                self.detectApplied()
                if applied || self.isActive {
                    self.isActive = true
                    self.sessionPhase = .connected
                    self.updateStep("split", .done, "Split ON — only VPN routes use the tunnel.")
                    self.pinStatus("Connect All complete — split ON")
                    FlightRecorder.log("connect", "complete_ok", [
                        "iface": snap.kerioInterface,
                        "addr": snap.kerioTunnelAddress
                    ])
                    self.notify(
                        title: "Connect All",
                        body: "Kerio VPN tunnel ready and split routes applied."
                    )
                    self.learnPinFromSnapshot()
                    self.loadConnectedTimeline()
                } else {
                    self.sessionPhase = .idle
                    self.autoApplyTriggered = false
                    self.updateStep("split", .failed, "Split apply failed. See Activity, then tap Apply Split.")
                    self.pinStatus("Split not applied — tap Apply Split once more", seconds: 12)
                    FlightRecorder.log("connect", "complete_fail_apply", ["out": lastOutput])
                    self.syncTimelineFromReality()
                }
                self.probeNetwork()
            }
        }

        connectAllTask = work
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    func cancelConnectAll() {
        connectAllTask?.cancel()
        connectAllTask = nil
        isWaitingForKerio = false
        if config.options.connectBackend == .builtInKerio && BuiltInKerioManager.isEngineAlive() {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = BuiltInKerioManager.stop()
            }
        }
        setBusy(false)
        resetToIdleTimeline(status: "Connect cancelled")
    }

    func confirmDisconnect() {
        showDisconnectConfirm = false
        disconnectAll()
    }

    func apply() {
        guard helperReady else {
            pinStatus("Install the route helper first — that is the only password prompt", seconds: 10)
            return
        }
        saveConfig(quiet: true)
        syncScriptsToSupport()
        updateStep("split", .running, "Applying split routes…")
        runEngine(arguments: ["apply"]) { [weak self] ok, output in
            guard let self else { return }
            if Self.applySucceeded(ok: ok, text: output) {
                self.isActive = true
                self.sessionPhase = .connected
                self.updateStep("split", .done, "Split ON — only VPN routes use Kerio.")
                self.pinStatus("Split ON — VPN routes + bypass applied")
                self.notify(title: "Split tunneling ON", body: "VPN routes applied. General traffic uses LAN.")
                self.recordEvent("Split applied")
                self.learnPinFromSnapshot()
            } else {
                self.updateStep("split", .failed, "Split apply failed. See Activity.")
                self.recordEvent("Split apply failed")
            }
            self.probeNetwork()
        }
    }

    func repairRoutes() {
        guard helperReady else {
            pinStatus("Install the route helper first", seconds: 8)
            return
        }
        recordEvent("Repair routes requested")
        runEngine(arguments: ["guard"]) { [weak self] ok, output in
            guard let self else { return }
            if ok || output.contains("guard=") {
                self.pinStatus(output.contains("repaired") ? "Kerio routes repaired" : "Kerio routes OK", seconds: 6)
                self.recordEvent(output.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                // Fall back to full apply
                self.apply()
            }
            self.probeNetwork()
        }
    }

    /// Restore split routes, then stop the built-in Kerio engine (or system VPN / OpenVPN).
    func disconnectAll() {
        guard !isBusy else { return }
        // Built-in outbound must drop with Disconnect All
        if outboundConnected {
            disconnectOutbound()
        }
        connectAllTask?.cancel()
        connectAllTask = nil
        isWaitingForKerio = false
        isTearingDown = true
        // Prevent auto-apply from bouncing back online while tearing down.
        suppressAutoApplyUntil = Date().addingTimeInterval(30)
        autoApplyTriggered = true
        sessionPhase = .disconnecting
        setBusy(true, watchdogSeconds: 45)
        FlightRecorder.log("disconnect", "start", [
            "suppressAutoApplySec": "30",
            "sessionWas": kerioSessionConnected ? "1" : "0"
        ])

        let backend = config.options.connectBackend
        let systemVPNName = config.options.systemVPNName
        pinStatus("Disconnect All — restoring routes, then stopping VPN…")
        loadDisconnectTimeline()
        updateStep("split", .running, "Removing split routes…")
        updateStep("kerio", .pending, "Then stop the Kerio VPN tunnel.")
        updateStep("tunnel", .pending, "Confirm the tunnel interface has closed.")

        runEngine(arguments: ["restore"], keepBusy: true) { [weak self] ok, _ in
            guard let self else { return }
            if ok {
                self.isActive = false
                self.clearAppliedMarkerLocally()
                self.updateStep("split", .done, "Split OFF — LAN default restored.")
            } else {
                self.updateStep("split", .failed, "Split restore failed. See Activity.")
            }

            self.updateStep("kerio", .running, Self.bringDownDetail(backend))
            self.pinStatus("Split off — disconnecting VPN…")

            DispatchQueue.global(qos: .userInitiated).async {
                let stop = Self.bringDownVPN(backend: backend, systemVPNName: systemVPNName)
                let deadline = Date().addingTimeInterval(10)
                var stillUp = true
                while Date() < deadline {
                    let snap = Self.scanNetworkFull(
                        pinnedInterface: "",
                        pinnedGateway: "",
                        ignoreInterfaces: [],
                        vpnRoutes: []
                    )
                    if !snap.kerioSessionConnected && !BuiltInKerioManager.isEngineAlive() {
                        stillUp = false
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                FlightRecorder.log("disconnect", "wait_done", [
                    "stillUp": stillUp ? "1" : "0",
                    "stopOk": stop.ok ? "1" : "0"
                ])
                DispatchQueue.main.async {
                    self.builtInState = BuiltInKerioManager.readLiveState()
                    self.appendLog(stop.message)
                    if !stillUp {
                        self.updateStep("kerio", .done, stop.message)
                        self.updateStep("tunnel", .done, "VPN tunnel closed.")
                        self.pinStatus("Disconnect All complete")
                        self.notify(
                            title: "Disconnect All",
                            body: "Split routes restored and VPN tunnel closed."
                        )
                        self.finishDisconnect(success: true)
                    } else {
                        self.updateStep("kerio", .failed, stop.message)
                        self.updateStep("tunnel", .skipped, "VPN session still appears active.")
                        self.pinStatus("Split OFF — VPN still appears active.", seconds: 12)
                        self.notify(title: "VPN still connected?", body: stop.message)
                        self.finishDisconnect(success: false)
                    }
                }
            }
        }
    }

    func restore() {
        runEngine(arguments: ["restore"]) { [weak self] ok, _ in
            guard let self else { return }
            if ok {
                self.isActive = false
                self.clearAppliedMarkerLocally()
                self.updateStep("split", .done, "Split OFF — routes restored.")
                self.pinStatus("Split OFF — Kerio session unchanged")
                self.notify(title: "Split tunneling OFF", body: "Routes restored. Kerio session left alone.")
            }
            self.probeNetwork()
        }
    }

    func refreshStatus() {
        runEngine(arguments: ["status"], preferUser: true) { [weak self] _, output in
            self?.appendLog(output)
            self?.pinStatus("Status refreshed", seconds: 4)
            self?.probeNetwork()
        }
    }

    func probeNetwork() {
        let opts = config.options
        let routes = config.vpnRoutes
        let active = isActive
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = NetworkSense.scan(
                pinnedInterface: opts.kerioInterface,
                pinnedGateway: opts.kerioGateway,
                ignoreInterfaces: opts.ignoreInterfaces,
                vpnRoutes: routes,
                splitActive: active
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyNetworkSnapshot(snap)
                self.maybeAutoApplySplit()
                self.refreshScenario()
                if !self.isBusy, self.sessionPhase == .idle || self.sessionPhase == .connected {
                    self.syncTimelineFromReality()
                }
            }
        }
        refreshVPNHelpers()
    }

    private func applyNetworkSnapshot(_ snap: NetworkSnapshot) {
        let wasSeen = kerioWasSeen
        let wasSession = kerioSessionConnected
        networkSnapshot = snap
        trackNetworkFlap(snap)
        if connectWhenOnline, snap.routesKnown, !snap.defaultInterface.isEmpty, !isBusy {
            connectWhenOnline = false
            recordEvent("Network is back — starting the Connect All you asked for")
            DispatchQueue.main.async { [weak self] in self?.connectAll() }
        }
        kerioTunnelSeen = snap.hasKerioTunnel
        kerioSessionConnected = snap.kerioSessionConnected
        kerioSessionLabel = snap.kerioSessionLabel
        tunnelInterfaces = snap.allUtuns
        fullTunnelHijackSeen = snap.fullTunnelHijack
        builtInState = BuiltInKerioManager.readLiveState()

        if snap.hasKerioTunnel && !wasSeen {
            kerioWasSeen = true
            kerioDownStreak = 0
            let evidence = snap.tunnelEvidence.isEmpty
                ? (snap.kerioInterface.isEmpty ? "session/routes" : snap.kerioInterface)
                : snap.tunnelEvidence.joined(separator: "; ")
            recordEvent("Kerio tunnel UP — \(evidence)")
        } else if !snap.hasKerioTunnel && wasSeen {
            kerioDownStreak += 1
            // Require 2 consecutive downs before treating as real down (scutil flickers).
            if kerioDownStreak >= 2 {
                kerioWasSeen = false
                kerioDownStreak = 0
                // Do not clear autoApplyTriggered here if we are in post-disconnect suppress window.
                if suppressAutoApplyUntil == nil || Date() >= (suppressAutoApplyUntil ?? .distantPast) {
                    autoApplyTriggered = false
                }
                recordEvent("Kerio tunnel DOWN")
            } else {
                FlightRecorder.log("net", "kerio_down_debounce", ["streak": "\(kerioDownStreak)"])
            }
        } else if snap.hasKerioTunnel {
            kerioDownStreak = 0
        } else if !snap.hasKerioTunnel {
            // Keep autoApply suppressed after intentional disconnect.
            if suppressAutoApplyUntil == nil || Date() >= (suppressAutoApplyUntil ?? .distantPast) {
                // leave autoApplyTriggered as-is unless we never connected
            }
        }

        // Drop false "Outbound Connected" only when the engine is truly gone.
        // Do NOT treat a missing TUN probe alone as death — and never mistake
        // EPERM on a root-owned sing-box pid for "exited" (that auto-killed sessions).
        if outboundConnected, !outboundConnecting {
            let alive = outboundManager.isEngineAlive()
            let hasTun = !snap.outboundInterface.isEmpty
            let age = Date().timeIntervalSince(outboundConnectedAt ?? .distantPast)
            if !alive, age > 6, !hasTun {
                outboundManager.disconnect()
                outboundConnected = false
                outboundConnecting = false
                outboundConnectedAt = nil
                outboundActiveName = ""
                outboundStatusDetail = "Disconnected — engine stopped"
                outboundError = "Outbound engine exited"
                recordEvent("Outbound marked down — engine exited")
            }
        }

        if snap.kerioSessionConnected && !wasSession {
            recordEvent("Kerio session Connected — \(snap.kerioSessionLabel)")
        } else if !snap.kerioSessionConnected && wasSession {
            recordEvent("Kerio session Disconnected")
        }

        let fp = [
            "sess=\(snap.kerioSessionConnected ? 1 : 0)",
            "iface=\(snap.kerioInterface)",
            "addr=\(snap.kerioTunnelAddress)",
            "hijack=\(snap.fullTunnelHijack ? 1 : 0)",
            "split=\(isActive ? 1 : 0)",
            "out=\(outboundConnected ? 1 : 0)",
            "outIf=\(snap.outboundInterface)",
            "def=\(snap.defaultInterface)",
            "phase=\(sessionPhase.rawValue)",
            "busy=\(isBusy ? 1 : 0)"
        ].joined(separator: ",")
        if fp != lastNetFingerprint {
            FlightRecorder.log("net", "state_change", [
                "from": lastNetFingerprint.isEmpty ? "(boot)" : lastNetFingerprint,
                "to": fp,
                "evidence": snap.tunnelEvidence.joined(separator: ";")
            ])
            lastNetFingerprint = fp
        }

        // Drop stale pin when Kerio is fully down (iface gone) so we don't
        // treat a leftover gateway as an active tunnel on the next probe.
        if !snap.hasKerioTunnel,
           !config.options.kerioInterface.isEmpty || !config.options.kerioGateway.isEmpty {
            let oldIf = config.options.kerioInterface
            config.options.kerioInterface = ""
            config.options.kerioGateway = ""
            saveConfig(quiet: true)
            if !oldIf.isEmpty {
                recordEvent("Cleared stale Kerio pin (\(oldIf)) — reconnect to re-learn")
            }
        }

        if snap.conflict, snap.conflictDetail != lastConflictDetail {
            lastConflictDetail = snap.conflictDetail
            recordEvent("Conflict: \(snap.conflictDetail)")
        } else if !snap.conflict {
            lastConflictDetail = ""
            conflictSince = nil
            healFailures = 0
        }

        // Kerio re-connected on a different utun/gateway: follow it so routes land on the live tunnel.
        if snap.hasKerioTunnel,
           snap.tunnelEvidence.contains(where: { $0.hasPrefix("routes:") }),
           !snap.kerioInterface.isEmpty,
           (!config.options.kerioInterface.isEmpty && config.options.kerioInterface != snap.kerioInterface)
            || (!config.options.kerioGateway.isEmpty && !snap.kerioGateway.isEmpty
                && config.options.kerioGateway != snap.kerioGateway) {
            config.options.kerioInterface = snap.kerioInterface
            if !snap.kerioGateway.isEmpty { config.options.kerioGateway = snap.kerioGateway }
            saveConfig(quiet: true)
            recordEvent("Kerio moved — re-pinned to \(snap.kerioInterface)")
        }

        if isActive, !snap.kerioInterface.isEmpty, config.options.kerioInterface.isEmpty {
            config.options.kerioInterface = snap.kerioInterface
            if !snap.kerioGateway.isEmpty { config.options.kerioGateway = snap.kerioGateway }
            saveConfig(quiet: true)
            recordEvent("Auto-pinned Kerio \(snap.kerioInterface)")
        }

        refreshDiagnostics()
    }

    private func maybeAutoApplySplit() {
        if let until = suppressAutoApplyUntil, Date() < until {
            return
        }
        if let until = suppressAutoApplyUntil, Date() >= until {
            suppressAutoApplyUntil = nil
        }
        guard config.options.autoApplyWhenKerioConnects,
              networkSnapshot.readyForSplitApply,
              !isActive,
              !isBusy,
              !isTearingDown,
              helperReady,
              !autoApplyTriggered,
              sessionPhase != .connecting,
              sessionPhase != .disconnecting else { return }
        autoApplyTriggered = true
        pinStatus("Kerio ready — auto-applying split…")
        FlightRecorder.log("connect", "auto_apply", [
            "iface": networkSnapshot.kerioInterface,
            "addr": networkSnapshot.kerioTunnelAddress
        ])
        // Reuse Connect All path so we get retries + iface wait consistency.
        connectAll()
    }

    private func applyNetworkScan(_ result: (hasKerio: Bool, utuns: [String], hasHijack: Bool)) {
        // Kept for binary compatibility of older call sites — redirect.
        _ = result
        probeNetwork()
    }

    private nonisolated static func scanNetwork() -> (hasKerio: Bool, utuns: [String], hasHijack: Bool) {
        let snap = scanNetworkFull(
            pinnedInterface: "",
            pinnedGateway: "",
            ignoreInterfaces: [],
            vpnRoutes: []
        )
        return (snap.hasKerioTunnel, snap.allUtuns, snap.fullTunnelHijack)
    }

    private nonisolated static func scanNetworkFull(
        pinnedInterface: String,
        pinnedGateway: String,
        ignoreInterfaces: [String],
        vpnRoutes: [String]
    ) -> NetworkSnapshot {
        NetworkSense.scan(
            pinnedInterface: pinnedInterface,
            pinnedGateway: pinnedGateway,
            ignoreInterfaces: ignoreInterfaces,
            vpnRoutes: vpnRoutes,
            splitActive: false
        )
    }

    private func requestNotificationsIfNeeded() {
        guard config.options.notifyOnChange else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in
                self.notificationsAuthorized = granted
            }
        }
    }

    private func notify(title: String, body: String, force: Bool = false) {
        guard force || config.options.notifyOnChange else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "keriosplit-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Config mutations

    func addVpnRoute() {
        guard let value = validatedHostOrCIDR(newVpnRoute, into: config.vpnRoutes) else { return }
        config.vpnRoutes.append(value)
        newVpnRoute = ""
        inputError = nil
        saveConfig()
    }

    func addBypassRoute() {
        guard let value = validatedHostOrCIDR(newBypassRoute, into: config.bypassRoutes) else { return }
        config.bypassRoutes.append(value)
        newBypassRoute = ""
        inputError = nil
        saveConfig()
    }

    func addDns() {
        guard let value = validatedHostOrCIDR(newDns, into: config.options.customDns, dnsOnly: true) else { return }
        config.options.customDns.append(value)
        newDns = ""
        inputError = nil
        saveConfig()
    }

    func setAppearance(_ mode: AppearanceMode) {
        guard config.appearance != mode else { return }
        config.appearance = mode
        saveConfig(quiet: true)
    }

    func setShowMenuBar(_ enabled: Bool) {
        guard config.options.showMenuBar != enabled else { return }
        config.options.showMenuBar = enabled
        saveConfig(quiet: true)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            config.options.launchAtLogin = enabled
            saveConfig()
            appendLog(enabled ? "Launch at login enabled" : "Launch at login disabled")
        } catch {
            appendLog("Launch at login: \(error.localizedDescription)")
            statusText = "Launch at login needs a signed app in Applications"
            // Keep UI honest if registration failed.
            config.options.launchAtLogin = SMAppService.mainApp.status == .enabled
            saveConfig()
        }
    }

    func clearLog() {
        log = ""
    }

    func copyConfigPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(configURL.path, forType: .string)
        statusText = "Config path copied"
    }

    func exportConfig() {
        saveConfig()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "keriosplit-config.json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try config.prettyJSON().write(to: url, atomically: true, encoding: .utf8)
            appendLog("Exported config → \(url.path)")
            statusText = "Config exported"
        } catch {
            appendLog("Export failed: \(error.localizedDescription)")
        }
    }

    func importConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            var imported = AppConfig.load(from: url)
            imported.sanitize()
            config = imported
            try config.save(to: configURL)
            syncJsonFromConfig()
            appendLog("Imported config ← \(url.path)")
            statusText = "Config imported"
        } catch {
            appendLog("Import failed: \(error.localizedDescription)")
        }
    }

    private func validatedHostOrCIDR(_ raw: String, into existing: [String], dnsOnly: Bool = false) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else {
            inputError = dnsOnly ? "Enter a DNS IPv4 address" : "Enter an IP, CIDR, or domain"
            return nil
        }
        if dnsOnly {
            // DNS: host only, no CIDR / domain
            guard AppConfig.isValidHostOrCIDR(value), !value.contains("/") else {
                inputError = "DNS must be an IPv4 address (no CIDR)"
                return nil
            }
        } else {
            guard AppConfig.isValidRouteTarget(value) else {
                inputError = "Use IPv4, CIDR, or domain — e.g. 192.168.70.0/24 · mail.corp.com · *.corp.com"
                return nil
            }
        }
        guard !existing.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else {
            inputError = "Already in the list"
            return nil
        }
        return value
    }

    func removeVpnRoute(_ route: String) {
        config.vpnRoutes.removeAll { $0 == route }
        saveConfig()
    }

    func removeBypassRoute(_ route: String) {
        config.bypassRoutes.removeAll { $0 == route }
        saveConfig()
    }

    func removeDns(_ dns: String) {
        config.options.customDns.removeAll { $0 == dns }
        saveConfig()
    }

    func saveConfig(quiet: Bool = false) {
        ensureWritableSupport()
        config.sanitize()
        do {
            try config.save(to: configURL)
            let pretty = (try? config.prettyJSON()) ?? jsonText
            if jsonText != pretty {
                jsonText = pretty
            }
            jsonError = nil
            if !quiet {
                appendLog("Config saved → \(configURL.path)")
            }
        } catch {
            appendLog("Save failed: \(error.localizedDescription)")
        }
    }

    func reloadFromDisk() {
        ensureWritableSupport()
        loadConfig()
        appendLog("Reloaded from disk")
        statusText = "Config reloaded from JSON"
    }

    /// Apply JSON editor → model → disk (UI ↔ JSON both ways).
    func applyJsonEditor() {
        do {
            var parsed = try AppConfig.parse(json: jsonText)
            parsed.sanitize()
            config = parsed
            try config.save(to: configURL)
            syncJsonFromConfig()
            jsonError = nil
            appendLog("JSON applied and saved")
            statusText = "JSON config applied"
        } catch {
            jsonError = error.localizedDescription
            appendLog("JSON error: \(error.localizedDescription)")
        }
    }

    func revealConfigInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([configURL])
    }

    private func syncJsonFromConfig() {
        jsonText = (try? config.prettyJSON()) ?? jsonText
    }

    private func loadConfig() {
        if fileManager.fileExists(atPath: configURL.path) {
            config = AppConfig.load(from: configURL)
        } else {
            let example = bundleRoot.appendingPathComponent("Config/config.example.json")
            if fileManager.fileExists(atPath: example.path) {
                config = AppConfig.load(from: example)
            } else {
                config = .default
            }
            try? config.save(to: configURL)
        }
        syncJsonFromConfig()
    }

    private func detectApplied() {
        let state = supportRoot.appendingPathComponent("saved-routes.env")
        guard fileManager.fileExists(atPath: state.path),
              let data = try? String(contentsOf: state, encoding: .utf8) else {
            isActive = false
            return
        }
        isActive = data.contains("APPLIED_AT=")
    }

    private func clearAppliedMarkerLocally() {
        let state = supportRoot.appendingPathComponent("saved-routes.env")
        guard let data = try? String(contentsOf: state, encoding: .utf8) else { return }
        let filtered = data
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("APPLIED_AT=") }
            .joined(separator: "\n")
        // May fail if root-owned; restore script also clears this when helper works.
        try? filtered.write(to: state, atomically: true, encoding: .utf8)
        isActive = false
    }

    private func ensureWritableSupport() {
        let root = supportRoot
        let configDir = root.appendingPathComponent("Config", isDirectory: true)
        try? fileManager.createDirectory(at: configDir, withIntermediateDirectories: true)
        // Never raise an admin password dialog during launch — that freezes the mouse cursor.
    }

    private func isWritable(_ url: URL) -> Bool {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            let probe = url.appendingPathComponent(".write_test")
            try "ok".write(to: probe, atomically: true, encoding: .utf8)
            try fileManager.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    private func syncScriptsToSupport() {
        let dest = supportRoot.appendingPathComponent("Scripts", isDirectory: true)
        try? fileManager.createDirectory(at: dest, withIntermediateDirectories: true)

        guard let sourceRoot = bundledRoot else { return }
        let srcDir = sourceRoot.appendingPathComponent("Scripts", isDirectory: true)
        let files = ["split-tunnel.sh", "keriosplit-ctl", "install-helper.sh"]
        for name in files {
            let src = srcDir.appendingPathComponent(name)
            let dst = dest.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: src.path) else { continue }
            if src.path == dst.path { continue }
            try? fileManager.removeItem(at: dst)
            do {
                try fileManager.copyItem(at: src, to: dst)
                try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.path)
            } catch {
                appendLog("Script sync failed for \(name): \(error.localizedDescription)")
            }
        }

        let cfgSrc = sourceRoot.appendingPathComponent("Config/config.example.json")
        let cfgDstDir = supportRoot.appendingPathComponent("Config", isDirectory: true)
        try? fileManager.createDirectory(at: cfgDstDir, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: cfgSrc.path) {
            let exampleDst = cfgDstDir.appendingPathComponent("config.example.json")
            if cfgSrc.path != exampleDst.path {
                try? fileManager.removeItem(at: exampleDst)
                try? fileManager.copyItem(at: cfgSrc, to: exampleDst)
            }
        }

        // Sync bundled keriosplit-vpn engine into Application Support/Helpers so root helper can launch it.
        let vpnSrc = sourceRoot.appendingPathComponent("Helpers/keriosplit-vpn")
        if fileManager.fileExists(atPath: vpnSrc.path) {
            let helpersDir = supportRoot.appendingPathComponent("Helpers", isDirectory: true)
            try? fileManager.createDirectory(at: helpersDir, withIntermediateDirectories: true)
            let vpnDst = helpersDir.appendingPathComponent("keriosplit-vpn")
            if vpnSrc.path != vpnDst.path {
                let srcAttr = try? fileManager.attributesOfItem(atPath: vpnSrc.path)
                let dstAttr = try? fileManager.attributesOfItem(atPath: vpnDst.path)
                let srcSize = srcAttr?[.size] as? NSNumber
                let dstSize = dstAttr?[.size] as? NSNumber
                let srcDate = srcAttr?[.modificationDate] as? Date
                let dstDate = dstAttr?[.modificationDate] as? Date
                if !fileManager.isExecutableFile(atPath: vpnDst.path)
                    || srcSize != dstSize
                    || (srcDate != nil && dstDate != nil && srcDate! > dstDate!) {
                    let tmpDst = helpersDir.appendingPathComponent(".keriosplit-vpn.tmp")
                    try? fileManager.removeItem(at: tmpDst)
                    do {
                        try fileManager.copyItem(at: vpnSrc, to: tmpDst)
                        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpDst.path)
                        _ = try? fileManager.replaceItemAt(vpnDst, withItemAt: tmpDst)
                    } catch {
                        appendLog("Helper binary sync failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func runEngine(
        arguments: [String],
        preferUser: Bool = false,
        keepBusy: Bool = false,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        if !keepBusy {
            setBusy(true)
        }
        let script = scriptURL.path
        let useHelper = !preferUser && helperReady

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: (ok: Bool, text: String)
            if useHelper {
                result = HelperService.runCtl(arguments)
            } else if preferUser || arguments.first == "status" {
                result = HelperService.runProcess("/bin/bash", [script] + arguments, timeoutSeconds: 20)
            } else {
                let msg = """
                Passwordless helper is not active.
                Install the route helper first — that is the only password prompt.
                \(HelperService.diagnose())
                """
                result = (false, msg)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                if !keepBusy {
                    self.setBusy(false)
                }
                self.appendLog(result.text.isEmpty ? (result.ok ? "OK" : "Failed") : result.text)
                if !result.ok, !keepBusy {
                    self.pinStatus("Action failed — see Activity", seconds: 10)
                }
                completion?(result.ok, result.text)
            }
        }
    }

    private func updateStep(_ id: String, _ state: FlowStepState, _ detail: String) {
        guard let idx = processSteps.firstIndex(where: { $0.id == id }) else { return }
        processSteps[idx].state = state
        processSteps[idx].detail = detail
    }

    private func loadConnectTimeline() {
        processSteps = Self.connectTimeline(helperReady: helperReady)
    }

    private func loadDisconnectTimeline() {
        processSteps = Self.disconnectTimeline()
    }

    private func loadConnectedTimeline() {
        let detail = builtInState.isConnected
            ? "Built-in Kerio connected (\(builtInState.server), v\(builtInState.protoVersion) · \(builtInState.cipher))."
            : "VPN tunnel is connected."
        processSteps = [
            FlowStep(id: "allow", title: "Helper", detail: "Passwordless helper is active.", state: helperReady ? .done : .failed),
            FlowStep(id: "kerio", title: "Kerio VPN", detail: detail, state: .done),
            FlowStep(id: "tunnel", title: "Tunnel", detail: tunnelInterfaces.isEmpty ? "VPN tunnel detected" : "VPN tunnel up", state: kerioTunnelSeen ? .done : .running),
            FlowStep(id: "split", title: "Split routes", detail: "Only VPN routes use the tunnel.", state: .done)
        ]
    }

    private func resetToIdleTimeline(status: String? = nil) {
        isTearingDown = false
        isWaitingForKerio = false
        sessionPhase = isActive ? .connected : .idle
        if isActive {
            loadConnectedTimeline()
        } else {
            loadConnectTimeline()
        }
        if let status {
            pinStatus(status, seconds: 10)
            appendLog(status)
        }
    }

    private func finishDisconnect(success: Bool) {
        isTearingDown = false
        isActive = false
        if success {
            kerioTunnelSeen = false
            tunnelInterfaces = []
            fullTunnelHijackSeen = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            guard let self else { return }
            self.setBusy(false)
            self.resetToIdleTimeline(status: success ? "All off — LAN only" : nil)
            self.probeNetwork()
            if self.pendingReconnect {
                self.pendingReconnect = false
                guard success else { return }
                self.suppressAutoApplyUntil = nil
                self.autoApplyTriggered = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.connectAll()
                }
            }
        }
    }

    /// Disconnect, then Connect All again — the fix for a Kerio session that says Connected but is dead.
    func reconnect() {
        guard !isBusy else { return }
        FlightRecorder.log("connect", "reconnect_requested", ["health": tunnelHealth.rawValue])
        pendingReconnect = true
        disconnectAll()
    }

    /// Pings the Kerio peer through the tunnel. Only raises the alarm after the path has answered at
    /// least once this session (ICMP may be filtered) and then stays silent for ~20s.
    private func checkTunnelLiveness() {
        let up = isActive || kerioSessionConnected
        guard up, !isBusy, !livenessInFlight, !isTearingDown,
              sessionPhase == .idle || sessionPhase == .connected else {
            if !up { resetLiveness() }
            return
        }
        // Built-in keriosplit-vpn maintains its own encrypted 5s UDP keepalive + 33s watchdog.
        // If it received a real UDP packet/keepalive from the Kerio server recently, the tunnel
        // is proven alive even when the corporate subnet blocks ICMP ping.
        let builtIn = BuiltInKerioManager.readLiveState()
        if builtIn.isConnected, BuiltInKerioManager.isEngineAlive(), builtIn.lastUdpRxAt > 0 {
            let now = UInt64(Date().timeIntervalSince1970)
            if now >= builtIn.lastUdpRxAt && (now - builtIn.lastUdpRxAt) <= 35 {
                applyLiveness(ok: true)
                return
            }
        }
        let snap = networkSnapshot
        let targets = ConnectivityProbe.kerioProbeTargets(
            sampleKerioHost: config.vpnRoutes.first ?? "",
            kerioGateway: snap.kerioGateway
        )
        guard !targets.isEmpty else { return }
        let iface = snap.kerioInterface
        livenessInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = TunnelLiveness.respond(targets: targets, interface: iface)
            let counters = TunnelLiveness.counters(interface: iface)
            DispatchQueue.main.async {
                guard let self else { return }
                self.livenessInFlight = false
                self.trackInbound(counters)
                self.applyLiveness(ok: ok)
            }
        }
    }

    /// The default route vanishing and coming back (Wi-Fi blip, DHCP renew) usually kills Kerio's tunnel
    /// while Kerio keeps saying Connected, so a flap makes the tunnel suspect right away.
    private func trackNetworkFlap(_ snap: NetworkSnapshot) {
        guard snap.routesKnown else { return }
        if snap.defaultInterface.isEmpty {
            if defaultLostAt == nil { defaultLostAt = Date() }
            return
        }
        guard let lost = defaultLostAt else { return }
        defaultLostAt = nil
        guard isActive || kerioSessionConnected || kerioTunnelSeen else { return }
        flapSuspectSince = Date()
        flapBaselineIn = lastCounters?.inPackets ?? 0
        grewSinceFlap = false
        FlightRecorder.log("health", "network_flap", ["lostSeconds": "\(Int(Date().timeIntervalSince(lost)))"])
    }

    /// ICMP may be filtered, so also watch the interface: packets going out while nothing ever comes
    /// back (after the tunnel had carried inbound traffic) means the tunnel is dead.
    private func trackInbound(_ c: (inPackets: UInt64, outPackets: UInt64)?) {
        guard let c else { return }
        defer { lastCounters = c }
        guard let last = lastCounters, c.inPackets >= last.inPackets else {
            inboundFrozenSince = nil
            everInbound = c.inPackets > 0
            return
        }
        if flapSuspectSince != nil, c.inPackets > flapBaselineIn { grewSinceFlap = true }
        if c.inPackets > last.inPackets {
            everInbound = true
            inboundFrozenSince = nil
        } else if c.outPackets > last.outPackets, inboundFrozenSince == nil {
            inboundFrozenSince = Date()
        }
    }

    private var inboundDead: Bool {
        guard everInbound, let since = inboundFrozenSince else { return false }
        return Date().timeIntervalSince(since) >= 45
    }

    private func applyLiveness(ok: Bool) {
        if ok {
            livenessFails = 0
            livenessEverOK = true
            flapSuspectSince = nil
            staleSince = nil
            if tunnelHealth == .stale || tunnelHealth == .networkDown {
                recordEvent("Kerio tunnel answers again")
                FlightRecorder.log("health", "recovered", [:])
                pinStatus("Kerio tunnel is back", seconds: 8)
                notify(title: "Kerio is back", body: "The VPN tunnel answers again.", force: true)
            }
            tunnelHealth = .healthy
            refreshScenario()
            return
        }
        livenessFails += 1
        if let since = flapSuspectSince, Date().timeIntervalSince(since) > 180 { flapSuspectSince = nil }
        let flapSuspect = flapSuspectSince.map { !grewSinceFlap && Date().timeIntervalSince($0) >= 15 } ?? false
        guard livenessEverOK || inboundDead || flapSuspect else { return }
        if networkSnapshot.routesKnown, networkSnapshot.defaultInterface.isEmpty {
            if livenessFails >= 2, tunnelHealth != .networkDown {
                tunnelHealth = .networkDown
                recordEvent("No network — VPN cannot work until the Mac is online")
                FlightRecorder.log("health", "network_down", [:])
                pinStatus("No internet connection — join Wi-Fi or Ethernet", seconds: 12)
                notify(title: "No internet connection", body: "Kerio is cut off until this Mac is online again.", force: true)
                refreshScenario()
            }
            return
        }
        if livenessFails >= (flapSuspect ? 2 : 4), tunnelHealth != .stale {
            tunnelHealth = .stale
            staleSince = Date()
            recordEvent("Kerio says Connected but the tunnel does not answer")
            FlightRecorder.log("health", "stale", [
                "fails": "\(livenessFails)",
                "pingEverOK": livenessEverOK ? "1" : "0",
                "inboundDead": inboundDead ? "1" : "0",
                "afterNetworkFlap": flapSuspect ? "1" : "0"
            ])
            pinStatus("Kerio is not responding — tap Reconnect", seconds: 15)
            notify(
                title: "Kerio is not really connected",
                body: "It still says Connected, but the VPN does not answer. Open Kerio Split and tap Reconnect.",
                force: true
            )
            refreshScenario()
        }
    }

    /// A dead tunnel that stays dead for 30s is reconnected automatically (max 3 per hour); the
    /// notification already told the user, and Reconnect stays available for the rest.
    private func autoReconnectIfStale() {
        guard tunnelHealth == .stale, let since = staleSince,
              Date().timeIntervalSince(since) >= 30,
              !isBusy, !isTearingDown, helperReady else { return }
        autoReconnects.removeAll { Date().timeIntervalSince($0) > 3600 }
        guard autoReconnects.count < 3 else { return }
        autoReconnects.append(Date())
        staleSince = nil
        recordEvent("Auto-reconnect: Kerio stayed unresponsive for 30s")
        notify(title: "Reconnecting Kerio", body: "The tunnel stayed dead, so Kerio Split is reconnecting it.", force: true)
        reconnect()
    }

    private func resetLiveness() {
        flapSuspectSince = nil
        staleSince = nil
        livenessFails = 0
        livenessEverOK = false
        lastCounters = nil
        inboundFrozenSince = nil
        everInbound = false
        if tunnelHealth != .unknown {
            tunnelHealth = .unknown
            refreshScenario()
        }
    }

    func syncTimelineFromReality() {
        guard !isBusy else { return }
        // A leftover APPLIED_AT marker without a live tunnel is not "connected"; route guard restores it.
        if isActive, kerioTunnelSeen {
            sessionPhase = .connected
            loadConnectedTimeline()
        } else {
            sessionPhase = .idle
            loadConnectTimeline()
            if kerioTunnelSeen || kerioSessionConnected {
                updateStep("kerio", .done, kerioSessionConnected
                    ? "Kerio session Connected — split still OFF."
                    : "VPN tunnel is up — split still OFF.")
                if networkSnapshot.readyForSplitApply {
                    updateStep("tunnel", .done, "\(networkSnapshot.kerioInterface) · \(networkSnapshot.kerioTunnelAddress)")
                    updateStep("split", .pending, "Tap Apply Split once to finish.")
                } else {
                    updateStep("tunnel", .running, "Waiting for tunnel IPv4 before split can apply.")
                    updateStep("split", .pending, "Split waits for a tunnel address.")
                }
            }
        }
    }

    private nonisolated static func bringDownVPN(
        backend: ConnectBackend,
        systemVPNName: String
    ) -> (ok: Bool, message: String) {
        switch backend {
        case .builtInKerio:
            return BuiltInKerioManager.stop()
        case .systemVPN:
            return StandardVPN.stopSystemVPN(named: systemVPNName)
        case .openvpnProfile:
            return StandardVPN.stopOpenVPN()
        }
    }

    private nonisolated static func bringDownDetail(_ backend: ConnectBackend) -> String {
        switch backend {
        case .builtInKerio:
            return "Stopping the built-in keriosplit-vpn tunnel…"
        case .systemVPN:
            return "Stopping the macOS L2TP/IPsec profile…"
        case .openvpnProfile:
            return "Disconnecting Tunnelblick/Viscosity…"
        }
    }

    private nonisolated static func bringUpVPN(
        backend: ConnectBackend,
        profile: KerioProfile?,
        password: String,
        systemVPNName: String,
        openvpnPath: String
    ) -> (ok: Bool, message: String) {
        switch backend {
        case .builtInKerio:
            guard let profile else {
                return (false, "No Kerio server profile selected. Configure one in Settings.")
            }
            return BuiltInKerioManager.start(profile: profile, password: password)
        case .systemVPN:
            return StandardVPN.connectSystemVPN(named: systemVPNName)
        case .openvpnProfile:
            return StandardVPN.openOpenVPNProfile(openvpnPath, status: StandardVPN.probe())
        }
    }

    private nonisolated static func bringUpDetail(_ backend: ConnectBackend) -> String {
        switch backend {
        case .builtInKerio:
            return "Connecting directly to Kerio Control (TLS/UDP 4090, AES-128-GCM)…"
        case .systemVPN:
            return "Starting macOS L2TP/IPsec VPN via scutil."
        case .openvpnProfile:
            return "Opening the OpenVPN profile in Tunnelblick/Viscosity."
        }
    }

    private nonisolated static func bringUpStatus(_ backend: ConnectBackend) -> String {
        switch backend {
        case .builtInKerio:
            return "Connect All — connecting built-in Kerio VPN, then split…"
        case .systemVPN:
            return "Starting macOS VPN profile…"
        case .openvpnProfile:
            return "Opening OpenVPN profile…"
        }
    }

    private nonisolated static func waitStatus(_ backend: ConnectBackend, remaining: Int) -> String {
        switch backend {
        case .builtInKerio:
            return "Handshaking with Kerio Control (\(remaining)s)…"
        case .systemVPN:
            return "Waiting for macOS VPN tunnel (\(remaining)s)"
        case .openvpnProfile:
            return "Waiting for OpenVPN tunnel (\(remaining)s)"
        }
    }

    private nonisolated static func timeoutStatus(_ backend: ConnectBackend) -> String {
        switch backend {
        case .builtInKerio:
            return "Kerio Control VPN did not finish connecting in time — verify server address, port 4090 (TCP+UDP), credentials, and pinned certificate."
        case .systemVPN:
            return "macOS VPN did not come up — add L2TP over IPsec in System Settings (GFI 118441)"
        case .openvpnProfile:
            return "OpenVPN did not come up — connect in Tunnelblick, then tap Connect All again"
        }
    }

    private nonisolated static func tunnelDetail(_ network: (hasKerio: Bool, utuns: [String], hasHijack: Bool)) -> String {
        if network.hasHijack {
            return "VPN tunnel up · full-tunnel routes present"
        }
        return "VPN tunnel detected"
    }

    // MARK: - Smart network / outbound

    func refreshScenario() {
        let activeName = outboundStore.profiles.first(where: { $0.id == outboundStore.activeProfileId })?.name ?? ""
        scenario = ScenarioEngine.evaluate(
            helperReady: helperReady,
            builtInEngineReady: builtInEngineReady,
            builtInProfileReady: builtInProfileReady,
            connectBackend: config.options.connectBackend,
            sessionPhase: sessionPhase,
            isActive: isActive,
            snapshot: networkSnapshot,
            outboundMode: config.options.outboundMode,
            outboundConnected: outboundConnected,
            outboundProfileName: activeName,
            tunnelHealth: tunnelHealth
        )
        networkEvents = eventLog.events
        outboundConnected = outboundManager.isConnected
        outboundBinaryPath = outboundManager.binaryPath
        outboundError = outboundManager.lastError
        outboundStatusDetail = outboundManager.statusDetail
        outboundConnectedAt = outboundManager.connectedAt
        outboundActiveName = outboundManager.activeProfileName
        refreshDiagnostics()
    }

    func refreshDiagnostics() {
        diagnosticReport = NetworkSense.diagnose(
            helperReady: helperReady,
            builtInEngineReady: builtInEngineReady,
            builtInProfileReady: builtInProfileReady,
            isActive: isActive,
            snapshot: networkSnapshot,
            vpnRoutes: config.vpnRoutes,
            connectivity: connectivity
        )
    }

    func copyDiagnostics() {
        refreshDiagnostics()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnosticReport.plainText, forType: .string)
        pinStatus("Diagnostics copied", seconds: 4)
        recordEvent("Diagnostics copied to clipboard")
    }

    /// Full flight recorder + diagnostics + engine log — paste this into chat for analysis.
    func copyFlightLog() {
        refreshDiagnostics()
        probeNetwork()
        let vpnLog = BuiltInKerioManager.readLogTail(lines: 40)
        let extra = [
            diagnosticReport.plainText,
            "",
            "=== scenario ===",
            "\(scenario.title) — \(scenario.detail)",
            "",
            "=== engine log ===",
            log.isEmpty ? "(empty)" : log,
            "",
            "=== keriosplit-vpn env ===",
            BuiltInKerioManager.environmentDump(),
            "",
            "=== keriosplit-vpn log ===",
            vpnLog.isEmpty ? "(empty)" : vpnLog
        ].joined(separator: "\n")
        let text = FlightRecorder.exportText(extra: extra)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        pinStatus("Flight log copied — paste it in chat", seconds: 8)
        recordEvent("Flight log copied (\(FlightRecorder.filePath))")
        FlightRecorder.log("ui", "flight_copied", ["chars": "\(text.count)"])
    }

    func revealFlightLog() {
        let url = URL(fileURLWithPath: FlightRecorder.filePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        pinStatus("Revealed flight log in Finder", seconds: 4)
    }

    func performScenarioAction(_ action: ScenarioAction) {
        switch action.kind {
        case .installHelper: installHelper()
        case .connectAll: connectAll()
        case .disconnectAll: requestDisconnect()
        case .repairRoutes: repairRoutes()
        case .openOutbound:
            NotificationCenter.default.post(name: .kerioSplitNavigate, object: AppSection.outbound)
        case .openSettings:
            NotificationCenter.default.post(name: .kerioSplitNavigate, object: AppSection.settings)
        case .cancelConnect: cancelConnectAll()
        case .reconnect: reconnect()
        }
    }

    func pinDetectedKerioTunnel() {
        let snap = networkSnapshot
        guard !snap.kerioInterface.isEmpty else { return }
        config.options.kerioInterface = snap.kerioInterface
        if !snap.kerioGateway.isEmpty {
            config.options.kerioGateway = snap.kerioGateway
        }
        saveConfig()
        recordEvent("Pinned Kerio \(snap.kerioInterface) / \(snap.kerioGateway)")
        probeNetwork()
    }

    func setOutboundMode(_ mode: OutboundMode) {
        config.options.outboundMode = mode
        if mode != .builtIn, outboundConnected {
            disconnectOutbound()
        }
        saveConfig()
        refreshScenario()
    }

    func addIgnoreInterface(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !config.options.ignoreInterfaces.contains(s) {
            config.options.ignoreInterfaces.append(s)
            saveConfig()
            recordEvent("Ignore iface \(s)")
            probeNetwork()
        }
    }

    func removeIgnoreInterface(_ iface: String) {
        config.options.ignoreInterfaces.removeAll { $0 == iface }
        saveConfig()
        probeNetwork()
    }

    func reloadOutboundStore() {
        outboundManager.refreshBinary()
        outboundStore = outboundManager.loadStore()
        outboundBinaryPath = outboundManager.binaryPath
        outboundConnected = outboundManager.isConnected
        outboundStatusDetail = outboundManager.statusDetail
        outboundError = outboundManager.lastError
        outboundConnectedAt = outboundManager.connectedAt
        outboundActiveName = outboundManager.activeProfileName
        refreshScenario()
    }

    func installOutboundEngine() async {
        outboundEngineBusy = true
        outboundEngineProgress = "Starting…"
        outboundError = nil
        // Mirror progress while downloading
        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                outboundEngineProgress = outboundManager.engineProgress.isEmpty
                    ? outboundEngineProgress
                    : outboundManager.engineProgress
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        let ok = await outboundManager.installEngine()
        progressTask.cancel()
        outboundBinaryPath = outboundManager.binaryPath
        outboundError = outboundManager.lastError
        outboundStatusDetail = outboundManager.statusDetail
        outboundEngineBusy = false
        outboundEngineProgress = ""
        if ok {
            recordEvent("Outbound engine installed")
            pinStatus("Outbound engine ready", seconds: 5)
        } else {
            recordEvent("Outbound engine install failed — \(outboundError ?? "?")")
        }
        refreshScenario()
    }

    func importOutboundLinks(_ raw: String) {
        let profiles = SubscriptionParser.parseImport(raw)
        guard !profiles.isEmpty else {
            outboundError = "No share links found"
            refreshScenario()
            return
        }
        outboundStore.profiles.append(contentsOf: profiles)
        if outboundStore.activeProfileId == nil {
            outboundStore.activeProfileId = profiles.first?.id
        }
        try? outboundManager.saveStore(outboundStore)
        recordEvent("Imported \(profiles.count) outbound profile(s)")
        outboundError = nil
        pinStatus("Imported \(profiles.count) profile(s)", seconds: 4)
        refreshScenario()
    }

    func removeOutboundProfile(_ id: String) {
        outboundStore.profiles.removeAll { $0.id == id }
        if outboundStore.activeProfileId == id {
            outboundStore.activeProfileId = outboundStore.profiles.first?.id
        }
        try? outboundManager.saveStore(outboundStore)
        refreshScenario()
    }

    func fetchOutboundSubscription(url: String, name: String) async {
        setBusy(true, watchdogSeconds: 40)
        do {
            let profiles = try await outboundManager.fetchSubscription(urlString: url, name: name)
            let sub = OutboundSubscription(name: name, url: url, lastFetchedAt: Date(), profileIds: profiles.map(\.id))
            outboundStore.subscriptions.append(sub)
            outboundStore.profiles.append(contentsOf: profiles)
            if outboundStore.activeProfileId == nil {
                outboundStore.activeProfileId = profiles.first?.id
            }
            try outboundManager.saveStore(outboundStore)
            recordEvent("Fetched subscription “\(name)” — \(profiles.count) node(s)")
            outboundError = nil
            pinStatus("Subscription imported — \(profiles.count) nodes", seconds: 6)
        } catch {
            outboundError = error.localizedDescription
            recordEvent("Subscription fetch failed: \(error.localizedDescription)")
            pinStatus("Subscription fetch failed", seconds: 6)
        }
        setBusy(false)
        refreshScenario()
    }

    func connectOutbound(profileId: String) async {
        guard config.options.outboundMode == .builtIn else {
            outboundError = "Switch mode to Built-in first"
            refreshScenario()
            return
        }
        guard outboundBinaryPath != nil || outboundManager.hasEngine else {
            outboundError = "Install the outbound engine first"
            refreshScenario()
            return
        }
        guard let profile = outboundStore.profiles.first(where: { $0.id == profileId }) else { return }
        outboundConnecting = true
        outboundStatusDetail = "Connecting — \(profile.name)…"
        outboundError = nil
        setBusy(true, watchdogSeconds: 30)
        outboundStore.activeProfileId = profileId
        try? outboundManager.saveStore(outboundStore)
        // Ensure helper scripts (outbound-start) are current before connect
        syncScriptsToSupport()
        // Bind ONLY to physical LAN (en0/…) — never dial the share-link VPN through Kerio.
        probeNetwork()
        try? await Task.sleep(nanoseconds: 150_000_000)
        let snap = networkSnapshot
        let bindIface: String = {
            if snap.lanInterface.hasPrefix("en") { return snap.lanInterface }
            if snap.defaultInterface.hasPrefix("en") { return snap.defaultInterface }
            return ""
        }()
        var exclude: [String] = []
        // Exclude real Kerio utun only (never our 172.19 outbound TUN).
        if !snap.kerioInterface.isEmpty,
           !snap.kerioTunnelAddress.hasPrefix("172.19.0."),
           snap.kerioInterface != snap.outboundInterface {
            exclude.append(snap.kerioInterface)
        }

        // If Kerio full-tunnel is eating the default route, peel it back first so
        // outbound can dial on LAN. Outbound itself never rides inside Kerio.
        // Only when Kerio session is actually up — outbound's own 0/1 is not Kerio.
        if helperReady, !isActive, snap.fullTunnelHijack, snap.kerioSessionConnected {
            await ensureSplitAppliedForOutbound()
        }

        let ok = await outboundManager.connect(
            profile: profile,
            bindInterface: bindIface,
            excludeInterfaces: exclude,
            kerioCIDRs: AppConfig.ipOrCIDRTargets(from: config.vpnRoutes),
            kerioDomains: AppConfig.domainTargets(from: config.vpnRoutes),
            bypassDomains: AppConfig.domainTargets(from: config.bypassRoutes)
        )
        outboundConnected = outboundManager.isConnected
        outboundStatusDetail = outboundManager.statusDetail
        outboundError = outboundManager.lastError
        outboundConnecting = false
        outboundConnectedAt = outboundManager.connectedAt
        outboundActiveName = outboundManager.activeProfileName
        if ok {
            let via = bindIface.isEmpty ? "auto" : bindIface
            recordEvent("Outbound connected — \(profile.name) (dial via \(via), separate from Kerio)")
            pinStatus("Connected via \(via) — not through Kerio", seconds: 6)
            probeNetwork()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.autoIgnoreSecondaryTuns()
            }
        } else {
            recordEvent("Outbound failed — \(outboundError ?? "?")")
            pinStatus("Outbound failed", seconds: 5)
        }
        setBusy(false)
        refreshScenario()
    }

    func pingOutboundProfiles() async {
        guard !outboundStore.profiles.isEmpty else { return }
        outboundPinging = true
        outboundStatusDetail = "Pinging \(outboundStore.profiles.count) profile(s)…"
        let profiles = outboundStore.profiles
        let results = await OutboundProbe.pingAll(profiles: profiles)
        outboundLatencies = results
        outboundPinging = false
        let okCount = results.count
        let best = profiles
            .compactMap { p -> (OutboundProfile, Int)? in
                guard let ms = results[p.id] else { return nil }
                return (p, ms)
            }
            .min(by: { $0.1 < $1.1 })
        if let best {
            outboundStatusDetail = "Ping done — best \(best.0.name) · \(best.1) ms (\(okCount)/\(profiles.count) up)"
            pinStatus("Best: \(best.0.name) · \(best.1) ms", seconds: 5)
        } else {
            outboundStatusDetail = "Ping done — no reachable profiles"
            pinStatus("Ping: no reachable nodes", seconds: 5)
        }
        recordEvent("Outbound ping — \(okCount)/\(profiles.count) reachable")
    }

    func autoSelectOutbound() async {
        guard config.options.outboundMode == .builtIn else {
            outboundError = "Switch mode to Built-in first"
            refreshScenario()
            return
        }
        guard !outboundStore.profiles.isEmpty else {
            outboundError = "Import a profile first"
            refreshScenario()
            return
        }
        outboundAutoSelecting = true
        await pingOutboundProfiles()
        let best = outboundStore.profiles
            .compactMap { p -> (OutboundProfile, Int)? in
                guard let ms = outboundLatencies[p.id] else { return nil }
                return (p, ms)
            }
            .min(by: { $0.1 < $1.1 })
        guard let best else {
            outboundAutoSelecting = false
            outboundError = "Auto-select failed — no reachable profile"
            pinStatus("Auto-select failed", seconds: 5)
            refreshScenario()
            return
        }
        pinStatus("Auto-select → \(best.0.name) · \(best.1) ms", seconds: 5)
        recordEvent("Outbound auto-select — \(best.0.name) (\(best.1) ms)")
        await connectOutbound(profileId: best.0.id)
        outboundAutoSelecting = false
    }

    /// Apply split quickly before Built-in outbound so Kerio 0/1 hijack does not swallow internet.
    private func ensureSplitAppliedForOutbound() async {
        pinStatus("Applying split before outbound…", seconds: 4)
        saveConfig(quiet: true)
        syncScriptsToSupport()
        let result = await Task.detached(priority: .userInitiated) {
            HelperService.runCtl(["apply"])
        }.value
        if Self.applySucceeded(ok: result.ok, text: result.text) {
            isActive = true
            sessionPhase = .connected
            updateStep("split", .done, "Split ON — only VPN routes use Kerio.")
            recordEvent("Split auto-applied before outbound")
            learnPinFromSnapshot()
            probeNetwork()
            try? await Task.sleep(nanoseconds: 200_000_000)
        } else {
            pinStatus("Split apply failed — outbound may be slow until you Apply", seconds: 6)
            recordEvent("Split auto-apply before outbound failed")
        }
    }

    func disconnectOutbound() {
        outboundManager.disconnect()
        outboundConnected = false
        outboundConnecting = false
        outboundStatusDetail = outboundManager.statusDetail
        outboundConnectedAt = nil
        outboundActiveName = ""
        outboundError = nil
        recordEvent("Outbound disconnected")
        pinStatus("Outbound disconnected", seconds: 4)
        probeNetwork()
        refreshScenario()
    }

    private func autoIgnoreSecondaryTuns() {
        let kerio = networkSnapshot.kerioInterface
        let pinned = config.options.kerioInterface
        // Always ignore built-in outbound TUN so it never becomes "Kerio"
        if !networkSnapshot.outboundInterface.isEmpty,
           !config.options.ignoreInterfaces.contains(networkSnapshot.outboundInterface) {
            config.options.ignoreInterfaces.append(networkSnapshot.outboundInterface)
        }
        for iface in networkSnapshot.secondaryTuns {
            if iface == kerio || iface == pinned { continue }
            if !config.options.ignoreInterfaces.contains(iface) {
                config.options.ignoreInterfaces.append(iface)
            }
        }
        if !kerio.isEmpty {
            config.options.ignoreInterfaces.removeAll { $0 == kerio }
        }
        if !pinned.isEmpty {
            config.options.ignoreInterfaces.removeAll { $0 == pinned }
        }
        if !networkSnapshot.outboundInterface.isEmpty,
           !config.options.ignoreInterfaces.contains(networkSnapshot.outboundInterface) {
            config.options.ignoreInterfaces.append(networkSnapshot.outboundInterface)
        }
        saveConfig(quiet: true)
        probeNetwork()
    }

    private func runRouteGuardIfNeeded() {
        autoResolveConflicts()
    }

    /// Fixes routing conflicts without the user: Kerio vanished (force-quit, crash, network drop) →
    /// take the split down cleanly; tunnel alive but routes missing → re-add only those routes.
    private func autoResolveConflicts() {
        guard config.options.routeGuardEnabled, isActive, helperReady, !guardInFlight else { return }
        guard !isBusy, !isTearingDown,
              sessionPhase == .idle || sessionPhase == .connected else { return }
        let snap = networkSnapshot
        guard snap.conflict || !snap.managedRoutesMissing.isEmpty else {
            conflictSince = nil
            return
        }
        if conflictSince == nil { conflictSince = Date() }
        // Give flickering scutil / Kerio reconnects a moment before acting.
        let settle: TimeInterval = snap.hasKerioTunnel ? 1 : 2
        guard let since = conflictSince, Date().timeIntervalSince(since) >= settle else { return }
        guard Date().timeIntervalSince(lastHealAt) >= 2 else { return }
        // Stop retrying a conflict we cannot fix; the user sees it on the Overview.
        guard healFailures < 3 else { return }

        guardInFlight = true
        lastHealAt = Date()

        if !snap.hasKerioTunnel {
            recordEvent("Auto-resolve: Kerio tunnel is gone — restoring LAN routes and DNS")
            runEngine(arguments: ["restore"], keepBusy: true) { [weak self] ok, _ in
                guard let self else { return }
                self.guardInFlight = false
                if ok {
                    self.isActive = false
                    self.clearAppliedMarkerLocally()
                    self.healFailures = 0
                    self.conflictSince = nil
                    // Let auto-apply pick Kerio up again when it reconnects.
                    self.autoApplyTriggered = false
                    self.recordEvent("Auto-resolve: split turned OFF cleanly — it re-applies when Kerio reconnects")
                    self.pinStatus("Kerio dropped — routes restored automatically", seconds: 10)
                    self.notify(title: "Kerio disconnected", body: "Split routes were cleaned up automatically.")
                } else {
                    self.healFailures += 1
                    self.recordEvent("Auto-resolve: restore failed (\(self.healFailures)/3)")
                }
                self.probeNetwork()
            }
            return
        }

        // keepBusy: true so we don't flicker the Connect/Disconnect buttons.
        runEngine(arguments: ["guard"], keepBusy: true) { [weak self] ok, output in
            guard let self else { return }
            if ok || output.contains("guard=") {
                self.healFailures = 0
                self.recordEvent("Auto-resolve: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
                self.guardInFlight = false
                self.probeNetwork()
            } else {
                // Guard could not find the tunnel / route add failed — rebuild everything once.
                self.healFailures += 1
                self.recordEvent("Auto-resolve: guard failed, re-applying split (\(self.healFailures)/3)")
                self.guardInFlight = false
                self.apply()
            }
        }
    }

    private func refreshConnectivity() {
        let gw = networkSnapshot.lanGateway
        let sample = config.vpnRoutes.first ?? ""
        let kerioGw = networkSnapshot.kerioGateway
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = ConnectivityProbe.probe(
                lanGateway: gw,
                sampleKerioHost: sample,
                kerioGateway: kerioGw
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.connectivity = report
                self.refreshDiagnostics()
            }
        }
    }

    private func learnPinFromSnapshot() {
        let snap = networkSnapshot
        if config.options.kerioInterface.isEmpty, !snap.kerioInterface.isEmpty {
            config.options.kerioInterface = snap.kerioInterface
        }
        if config.options.kerioGateway.isEmpty, !snap.kerioGateway.isEmpty {
            config.options.kerioGateway = snap.kerioGateway
        }
        saveConfig(quiet: true)
    }

    private func recordEvent(_ message: String) {
        eventLog.record(message)
        networkEvents = eventLog.events
        appendLog(message)
    }

    private func appendLog(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        log = log.isEmpty ? trimmed : log + "\n———\n" + trimmed
    }
}

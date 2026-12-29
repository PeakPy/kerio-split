import Foundation
import Darwin

/// Manages the built-in clean-room `keriosplit-vpn` engine (binary lookup,
/// certificate probing, profile persistence, and root start/stop via `keriosplit-ctl`).
enum BuiltInKerioManager {
    private static let fm = FileManager.default

    static var supportRoot: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KerioSplit", isDirectory: true)
    }

    static var builtInDir: URL {
        supportRoot.appendingPathComponent("BuiltIn", isDirectory: true)
    }

    static var profilesURL: URL {
        supportRoot.appendingPathComponent("Config/kerio-profiles.json")
    }

    static var stateFileURL: URL {
        builtInDir.appendingPathComponent("state.json")
    }

    static var pidFileURL: URL {
        builtInDir.appendingPathComponent("keriosplit-vpn.pid")
    }

    static var logFileURL: URL {
        builtInDir.appendingPathComponent("keriosplit-vpn.log")
    }

    static var runtimeConfigURL: URL {
        builtInDir.appendingPathComponent("runtime-config.json")
    }

    // MARK: - Binary lookup

    static func locateBinary() -> String? {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["KERIOSPLIT_VPN_BIN"], !env.isEmpty {
            candidates.append(env)
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(
                res.appendingPathComponent("KerioSplitBundle/Helpers/keriosplit-vpn").path
            )
        }
        candidates.append(supportRoot.appendingPathComponent("Helpers/keriosplit-vpn").path)
        if let envRoot = ProcessInfo.processInfo.environment["KERIOSPLIT_ROOT"], !envRoot.isEmpty {
            candidates.append(
                URL(fileURLWithPath: envRoot)
                    .appendingPathComponent("vpn-core/target/release/keriosplit-vpn").path
            )
        }
        // Dev checkout fallback relative to cwd
        let cwd = fm.currentDirectoryPath
        candidates.append(cwd + "/vpn-core/target/release/keriosplit-vpn")
        candidates.append("/usr/local/bin/keriosplit-vpn")
        candidates.append("/opt/homebrew/bin/keriosplit-vpn")

        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    // MARK: - Profiles & one-time migration from legacy ~/.kerio/vpnclient/user.cfg

    static var legacyKerioUserCfgURL: URL {
        fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".kerio/vpnclient/user.cfg")
    }

    static var hasLegacyKerioUserCfg: Bool {
        fm.isReadableFile(atPath: legacyKerioUserCfgURL.path)
    }

    static func loadStore() -> KerioProfileStore {
        if fm.fileExists(atPath: profilesURL.path),
           let data = try? Data(contentsOf: profilesURL),
           let decoded = try? JSONDecoder().decode(KerioProfileStore.self, from: data) {
            // If file exists but has no profiles yet and legacy user.cfg exists, seed once.
            if decoded.profiles.isEmpty, hasLegacyKerioUserCfg {
                var seeded = decoded
                if importLegacyProfiles(into: &seeded) > 0 {
                    try? saveStore(seeded)
                    return seeded
                }
            }
            return decoded
        }

        // First launch: automatically seed non-secret connection profiles from the user's
        // local ~/.kerio/vpnclient/user.cfg (never reads or decodes <password>).
        var store = KerioProfileStore.empty
        if hasLegacyKerioUserCfg, importLegacyProfiles(into: &store) > 0 {
            try? saveStore(store)
        }
        return store
    }

    static func saveStore(_ store: KerioProfileStore) throws {
        try fm.createDirectory(at: profilesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(store)
        try data.write(to: profilesURL, options: .atomic)
    }

    /// Reads ONLY non-secret fields (`description`, `server`, `port`, `username`, `fingerprint`)
    /// from the user's local `~/.kerio/vpnclient/user.cfg`. Intentionally ignores `<password>`.
    static func readLegacyKerioProfiles() -> [KerioProfile] {
        let url = legacyKerioUserCfgURL
        guard fm.isReadableFile(atPath: url.path),
              let xml = try? XMLDocument(contentsOf: url, options: [.nodePreserveAll]),
              let root = xml.rootElement() else {
            return []
        }

        var connNodes: [XMLElement] = []
        if let connections = root.elements(forName: "connections").first {
            connNodes = connections.elements(forName: "connection")
        } else {
            connNodes = root.elements(forName: "connection")
        }

        var results: [KerioProfile] = []
        var preferredIndex: Int?

        for conn in connNodes {
            let rawServer = xmlChildText(conn, "server")
            guard !rawServer.isEmpty else { continue }

            let (host, parsedPort) = splitHostPort(rawServer)
            let explicitPort = Int(xmlChildText(conn, "port"))
            let port = explicitPort.flatMap { (1...65535).contains($0) ? $0 : nil } ?? parsedPort

            let desc = xmlChildText(conn, "description")
            let username = xmlChildText(conn, "username")
            let fingerprint = normalizeFingerprintDisplay(xmlChildText(conn, "fingerprint"))
            let isPersistent = isTruthy(xmlChildText(conn, "persistent"))
                || isTruthy(xmlChildText(conn, "active"))

            let profile = KerioProfile(
                name: desc.isEmpty ? host : desc,
                server: host,
                port: port,
                username: username,
                certFingerprint: fingerprint
            )
            if isPersistent && preferredIndex == nil {
                preferredIndex = results.count
            }
            results.append(profile)
        }

        if let idx = preferredIndex, idx > 0, idx < results.count {
            let best = results.remove(at: idx)
            results.insert(best, at: 0)
        }
        return results
    }

    /// Merges non-secret profiles from `~/.kerio/vpnclient/user.cfg` into `store`,
    /// deduplicating by `(server, port, username)`. Returns number of added profiles.
    @discardableResult
    static func importLegacyProfiles(into store: inout KerioProfileStore) -> Int {
        let candidates = readLegacyKerioProfiles()
        var added = 0
        for item in candidates {
            let exists = store.profiles.contains { existing in
                existing.server.caseInsensitiveCompare(item.server) == .orderedSame
                    && existing.port == item.port
                    && existing.username.caseInsensitiveCompare(item.username) == .orderedSame
            }
            if !exists {
                store.profiles.append(item)
                added += 1
            }
        }
        if store.activeProfileId == nil, let first = store.profiles.first {
            store.activeProfileId = first.id
        }
        return added
    }

    private static func xmlChildText(_ parent: XMLElement, _ name: String) -> String {
        parent.elements(forName: name).first?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func isTruthy(_ raw: String) -> Bool {
        raw == "1" || raw.lowercased() == "true" || raw.lowercased() == "yes"
    }

    private static func splitHostPort(_ raw: String) -> (String, Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = trimmed.lastIndex(of: ":"),
           !trimmed.contains("["),
           let p = Int(trimmed[trimmed.index(after: colon)...]),
           (1...65535).contains(p) {
            return (String(trimmed[..<colon]), p)
        }
        return (trimmed, 4090)
    }

    private static func normalizeFingerprintDisplay(_ raw: String) -> String {
        let hex = raw.uppercased().filter { $0.isHexDigit }
        guard hex.count == 32 || hex.count == 64 else { return raw }
        var pairs: [String] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            pairs.append(String(hex[idx..<next]))
            idx = next
        }
        return pairs.joined(separator: ":")
    }

    // MARK: - Certificate probe

    static func probeCertificate(server: String, port: Int) -> (cert: ProbedCertInfo?, error: String?) {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "Enter a Kerio server hostname or IP first.")
        }
        guard let bin = locateBinary() else {
            return (nil, "Built-in keriosplit-vpn engine binary was not found.")
        }
        let effectivePort = (1...65535).contains(port) ? port : 4090
        let res = HelperService.runProcess(
            bin,
            ["probe-cert", "--server", trimmed, "--port", "\(effectivePort)"],
            timeoutSeconds: 15
        )
        guard res.ok else {
            let msg = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (nil, msg.isEmpty ? "Could not reach \(trimmed):\(effectivePort)" : msg)
        }
        // Extract the JSON object from output in case stderr banners were mixed in
        let txt = res.text
        guard let start = txt.firstIndex(of: "{"), let end = txt.lastIndex(of: "}") else {
            return (nil, "Unexpected probe output: \(txt.prefix(200))")
        }
        let slice = String(txt[start...end])
        guard let data = slice.data(using: .utf8),
              let cert = try? JSONDecoder().decode(ProbedCertInfo.self, from: data) else {
            return (nil, "Could not parse certificate info.")
        }
        return (cert, nil)
    }

    // MARK: - Process lifecycle (root via keriosplit-ctl)

    /// Write an ephemeral `0600` runtime JSON config and launch `keriosplit-vpn` as root.
    /// `keriosplit-vpn --ephemeral-config` unlinks the file immediately after reading it.
    static func start(profile: KerioProfile, password: String) -> (ok: Bool, message: String) {
        guard let bin = locateBinary() else {
            return (false, "Built-in keriosplit-vpn engine binary is missing.")
        }
        let server = profile.server.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let fingerprint = profile.certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !server.isEmpty else { return (false, "Kerio server hostname is empty.") }
        guard !username.isEmpty else { return (false, "Kerio username is empty.") }
        guard !password.isEmpty else { return (false, "Kerio password is empty.") }
        guard !fingerprint.isEmpty else {
            return (false, "Pin the server TLS certificate in Settings before connecting.")
        }

        let payload: [String: Any] = [
            "server": server,
            "port": (1...65535).contains(profile.port) ? profile.port : 4090,
            "username": username,
            "password": password,
            "cert_fingerprint": fingerprint,
            "insecure_skip_verify": false,
            "mtu": (576...1500).contains(profile.mtu) ? profile.mtu : 1400,
            "state_file": stateFileURL.path,
            "routes": [],
            "apply_routes": false
        ]

        do {
            try fm.createDirectory(at: builtInDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            try data.write(to: runtimeConfigURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runtimeConfigURL.path)
        } catch {
            return (false, "Failed to prepare runtime config: \(error.localizedDescription)")
        }

        let res = HelperService.runCtl(["vpn-start", bin, runtimeConfigURL.path])
        if res.ok || res.text.contains("vpn=running") {
            return (true, "Connecting to \(profile.endpointDisplay) via built-in Kerio engine…")
        }
        try? fm.removeItem(at: runtimeConfigURL)
        let detail = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, detail.isEmpty ? "Built-in VPN engine failed to start." : detail)
    }

    static func stop() -> (ok: Bool, message: String) {
        let res = HelperService.runCtl(["vpn-stop"])
        try? fm.removeItem(at: runtimeConfigURL)
        if res.ok || res.text.contains("vpn=stopped") {
            return (true, "Built-in Kerio VPN stopped.")
        }
        let detail = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, detail.isEmpty ? "Failed to stop built-in VPN engine." : detail)
    }

    // MARK: - Live state

    /// Returns `true` if `pid` exists — note `EPERM` means a root-owned process IS alive.
    static func isPidAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func currentPid() -> Int32? {
        guard let txt = try? String(contentsOf: pidFileURL, encoding: .utf8) else { return nil }
        return Int32(txt.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isEngineAlive() -> Bool {
        if let pid = currentPid(), isPidAlive(pid) { return true }
        if let raw = readRawState(), raw.pid > 1, isPidAlive(raw.pid) { return true }
        return false
    }

    static func readRawState() -> BuiltInKerioState? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        return try? JSONDecoder().decode(BuiltInKerioState.self, from: data)
    }

    /// Reads `BuiltIn/state.json` and verifies process liveness for active states.
    /// Error states are still returned so the UI can display the exact failure reason.
    static func readLiveState() -> BuiltInKerioState {
        guard let state = readRawState() else { return .idle }
        if state.state == "error" || state.state == "disconnected" {
            return state
        }
        if state.pid > 1 && isPidAlive(state.pid) {
            return state
        }
        // Stale state from a dead process
        var stale = state
        stale.state = "disconnected"
        stale.interface = ""
        return stale
    }

    static func readLogTail(lines: Int = 25) -> String {
        guard let txt = try? String(contentsOf: logFileURL, encoding: .utf8) else { return "" }
        let all = txt.split(separator: "\n", omittingEmptySubsequences: false)
        return all.suffix(lines).joined(separator: "\n")
    }

    static func environmentDump() -> String {
        let bin = locateBinary() ?? "(missing)"
        let live = readLiveState()
        let alive = isEngineAlive()
        let store = loadStore()
        var lines = [
            "appPath=\(Bundle.main.bundlePath)",
            "engineBin=\(bin)",
            "engineAlive=\(alive ? 1 : 0)",
            "state=\(live.state)",
            "iface=\(live.interface)",
            "localIp=\(live.localIp)",
            "gateway=\(live.gateway)",
            "proto=v\(live.protoVersion)",
            "cipher=\(live.cipher)",
            "underlay=\(live.underlayInterface)",
            "profiles=\(store.profiles.count)"
        ]
        if !live.error.isEmpty {
            lines.append("lastError=\(live.error)")
        }
        return lines.joined(separator: "\n")
    }
}

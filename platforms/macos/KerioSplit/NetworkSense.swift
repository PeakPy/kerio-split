import Foundation

/// Snapshot of what the Mac's routing table and interfaces look like right now.
struct NetworkSnapshot: Equatable {
    var lanGateway: String = ""
    var lanInterface: String = ""
    var defaultGateway: String = ""
    var defaultInterface: String = ""
    var kerioInterface: String = ""
    var kerioGateway: String = ""
    var kerioTunnelAddress: String = ""
    /// Built-in sing-box TUN (always 172.19.0.1/30) — never Kerio.
    var outboundInterface: String = ""
    var fullTunnelHijack: Bool = false
    var secondaryTuns: [String] = []
    var allUtuns: [String] = []
    var dnsServers: [String] = []
    var managedRoutesMissing: [String] = []
    var managedRoutesPresent: [String] = []
    var conflict: Bool = false
    var conflictDetail: String = ""
    var scannedAt: Date = Date()
    /// False when `netstat` produced nothing (probe failed): an empty default route then means "unknown", not "offline".
    var routesKnown: Bool = false

    /// Official Kerio NE session reported Connected by scutil.
    var kerioSessionConnected: Bool = false
    var kerioSessionLabel: String = ""
    /// kvpncsvc daemon is running.
    var kerioDaemonRunning: Bool = false
    /// How we decided the tunnel is up (for diagnostics).
    var tunnelEvidence: [String] = []
    /// All system VPN / NE sessions from `scutil --nc list` (Kerio, Karing, Clash, …).
    var vpnSessions: [VPNSession] = []

    var hasKerioTunnel: Bool {
        // Live Kerio evidence only — never treat sing-box 172.19.0.1 as Kerio,
        // and never count managed routes alone (they can land on the wrong utun).
        if kerioTunnelAddress.hasPrefix("172.19.0.") { return false }
        if !outboundInterface.isEmpty, kerioInterface == outboundInterface { return false }
        if kerioSessionConnected { return true }
        // Outbound TUN also installs 0/1 hijack — do NOT treat hijack alone as Kerio.
        if !kerioInterface.isEmpty, kerioInterface != outboundInterface {
            return true
        }
        return false
    }

    /// Apply needs a real Kerio utun with IPv4 — session Connected alone is not enough.
    var readyForSplitApply: Bool {
        if kerioTunnelAddress.hasPrefix("172.19.0.") { return false }
        if !outboundInterface.isEmpty, kerioInterface == outboundInterface { return false }
        return !kerioInterface.isEmpty && !kerioTunnelAddress.isEmpty && kerioSessionConnected
    }

    var hasExternalOutbound: Bool {
        !outboundInterface.isEmpty || !secondaryTuns.isEmpty
    }

    var defaultOnLAN: Bool {
        defaultInterface.hasPrefix("en")
    }

    var connectedVPNCount: Int {
        vpnSessions.filter(\.isConnected).count
    }
}

/// One row from `scutil --nc list` — any system VPN / Network Extension.
struct VPNSession: Identifiable, Equatable, Hashable {
    enum Kind: String, Equatable {
        case kerio
        case outbound
        case system
        case unknown
    }

    var id: String
    var name: String
    var provider: String
    var isConnected: Bool
    var kind: Kind
    var detail: String

    var shortProvider: String {
        if provider.contains("kerio") { return "Kerio" }
        if provider.contains("karing") { return "Karing" }
        if provider.contains("clash") { return "Clash" }
        if provider.contains("sing") || provider.contains("sfovpn") { return "sing-box" }
        if provider.contains("wireguard") { return "WireGuard" }
        if provider.contains("openvpn") { return "OpenVPN" }
        let last = provider.split(separator: ".").last.map(String.init) ?? provider
        return last.isEmpty ? "VPN" : last
    }
}

struct DiagnosticItem: Identifiable, Equatable {
    enum Status: String, Equatable {
        case ok
        case warn
        case fail
        case info
    }

    let id: String
    let title: String
    let status: Status
    let detail: String
}

struct DiagnosticReport: Equatable {
    var items: [DiagnosticItem] = []
    var summary: String = ""
    var suggestedFix: String = ""
    var generatedAt: Date = Date()

    var plainText: String {
        var lines: [String] = ["Kerio Split diagnostics — \(generatedAt)"]
        lines.append(summary)
        if !suggestedFix.isEmpty {
            lines.append("Suggested: \(suggestedFix)")
        }
        lines.append("")
        for item in items {
            lines.append("[\(item.status.rawValue.uppercased())] \(item.title): \(item.detail)")
        }
        return lines.joined(separator: "\n")
    }
}

enum NetworkSense {
    /// Build a snapshot using pin/ignore rules from config.
    static func scan(
        pinnedInterface: String,
        pinnedGateway: String,
        ignoreInterfaces: [String],
        vpnRoutes: [String],
        splitActive: Bool
    ) -> NetworkSnapshot {
        let ignore = Set(ignoreInterfaces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })

        // Parallel probes — sequential netstat/ifconfig/scutil made every refresh feel laggy.
        // Probes that fail or finish late stay nil instead of reading as "no route / no session".
        final class ProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var routesOut: String?
            private var ifconfigOut: String?
            private var ncListOut: String?
            private var daemonUp = false

            var routes: String? {
                get { lock.lock(); defer { lock.unlock() }; return routesOut }
                set { lock.lock(); routesOut = newValue; lock.unlock() }
            }
            var ifconfig: String? {
                get { lock.lock(); defer { lock.unlock() }; return ifconfigOut }
                set { lock.lock(); ifconfigOut = newValue; lock.unlock() }
            }
            var ncList: String? {
                get { lock.lock(); defer { lock.unlock() }; return ncListOut }
                set { lock.lock(); ncListOut = newValue; lock.unlock() }
            }
            var daemon: Bool {
                get { lock.lock(); defer { lock.unlock() }; return daemonUp }
                set { lock.lock(); daemonUp = newValue; lock.unlock() }
            }
        }
        let box = ProbeBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let r = HelperService.runProcess("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeoutSeconds: 2)
            if r.ok { box.routes = r.text }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let r = HelperService.runProcess("/sbin/ifconfig", ["-a"], timeoutSeconds: 2)
            if r.ok { box.ifconfig = r.text }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let r = HelperService.runProcess("/usr/sbin/scutil", ["--nc", "list"], timeoutSeconds: 2)
            if r.ok { box.ncList = r.text }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.daemon = HelperService.runProcess("/usr/bin/pgrep", ["-x", "kvpncsvc"], timeoutSeconds: 1).ok
            group.leave()
        }
        _ = group.wait(timeout: .now() + 2.5)

        if box.routes == nil, box.ifconfig == nil, box.ncList == nil {
            logBlindScan()
        }
        let routes = probeOutput("routes", fresh: box.routes)
        let ifconfig = probeOutput("ifconfig", fresh: box.ifconfig)
        let ncList = probeOutput("ncList", fresh: box.ncList)

        var snap = NetworkSnapshot()
        snap.scannedAt = Date()
        snap.routesKnown = !routes.isEmpty
        let builtIn = BuiltInKerioManager.readLiveState()
        let builtInAlive = BuiltInKerioManager.isEngineAlive()
        snap.kerioDaemonRunning = builtInAlive || box.daemon

        let session = parseKerioSession(ncList)
        snap.vpnSessions = parseAllVPNSessions(ncList)

        if builtIn.isConnected {
            let label = builtIn.server.isEmpty ? "Built-in Kerio" : builtIn.server
            snap.kerioSessionConnected = true
            snap.kerioSessionLabel = label
            let underlayNote = builtIn.underlayInterface.isEmpty ? "" : " via \(builtIn.underlayInterface)"
            snap.tunnelEvidence.append(
                "built-in keriosplit-vpn: \(builtIn.interface) (\(builtIn.localIp) gw \(builtIn.gateway), v\(builtIn.protoVersion) \(builtIn.cipher)\(underlayNote))"
            )
            let builtInSession = VPNSession(
                id: "builtin-kerio-\(label)",
                name: label,
                provider: "keriosplit-vpn",
                isConnected: true,
                kind: .kerio,
                detail: "Built-in \(builtIn.cipher.isEmpty ? "AES-128-GCM" : builtIn.cipher) (v\(builtIn.protoVersion))"
            )
            snap.vpnSessions.insert(builtInSession, at: 0)
        } else {
            snap.kerioSessionConnected = session.connected
            snap.kerioSessionLabel = session.label
            if session.connected {
                snap.tunnelEvidence.append("scutil: VPN session Connected (\(session.label))")
            }
        }

        parseDefaults(routes: routes, into: &snap)
        let otherVPNConnected = snap.vpnSessions.contains { $0.isConnected && $0.kind != .kerio }
            || (!snap.defaultInterface.isEmpty && !snap.defaultInterface.hasPrefix("en") && snap.defaultInterface != builtIn.interface)
        let utuns = ipv4TunnelIfaces(from: ifconfig)
        snap.allUtuns = utuns.sorted()

        // Built-in outbound always uses 172.19.0.1/30 — never confuse it with Kerio.
        let outboundIfaces = Set(utuns.filter { ipv4OnIface($0, ifconfig: ifconfig).hasPrefix("172.19.0.") })
        snap.outboundInterface = outboundIfaces.sorted().first ?? ""
        let kerioIgnore = ignore.union(outboundIfaces)

        let pinIf = pinnedInterface.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinGw = pinnedGateway.trimmingCharacters(in: .whitespacesAndNewlines)

        // 0) Built-in keriosplit-vpn knows its exact utun interface and gateway
        if builtIn.isConnected,
           !builtIn.interface.isEmpty,
           !kerioIgnore.contains(builtIn.interface),
           interfaceHasIPv4(builtIn.interface, ifconfig: ifconfig) {
            snap.kerioInterface = builtIn.interface
            if !builtIn.gateway.isEmpty {
                snap.kerioGateway = builtIn.gateway
            }
        }

        // 1) Strongest fallback: routing table maps configured VPN CIDRs → iface/gw
        let cidrOnly = vpnRoutes.filter { AppConfig.isValidHostOrCIDR($0) }
        if let hit = findIfaceForVPNRoutes(cidrOnly, routes: routes, ignore: kerioIgnore) {
            if snap.kerioInterface.isEmpty {
                snap.kerioInterface = hit.iface
                snap.kerioGateway = hit.gateway
            }
            snap.managedRoutesPresent = hit.matched
            snap.tunnelEvidence.append("routes: \(hit.matched.joined(separator: ", ")) → \(hit.iface) via \(hit.gateway)")
        }

        // 2) Pin (only when a Kerio session is up or no external VPN owns the same utun)
        if snap.kerioInterface.isEmpty,
           !pinIf.isEmpty,
           !kerioIgnore.contains(pinIf),
           (snap.kerioSessionConnected || !otherVPNConnected),
           interfaceHasIPv4(pinIf, ifconfig: ifconfig) {
            snap.kerioInterface = pinIf
            snap.tunnelEvidence.append("pin: \(pinIf)")
        }

        // 3) Full-tunnel hijack iface — only when Kerio session is up or no external VPN is connected
        if snap.kerioInterface.isEmpty,
           (snap.kerioSessionConnected || !otherVPNConnected),
           let fromHijack = interfaceForPrefix("0/1", routes: routes),
           !kerioIgnore.contains(fromHijack),
           !outboundIfaces.contains(fromHijack) {
            snap.kerioInterface = fromHijack
            snap.tunnelEvidence.append("hijack 0/1 on \(fromHijack)")
        }

        // 4) Session connected + pick best utun (prefer non-ignored with IPv4)
        if snap.kerioInterface.isEmpty, snap.kerioSessionConnected {
            if let best = utuns.first(where: { !kerioIgnore.contains($0) }) {
                snap.kerioInterface = best
                snap.tunnelEvidence.append("session Connected → iface \(best)")
            }
        }

        // Absolute guard: never label sing-box as Kerio
        if outboundIfaces.contains(snap.kerioInterface) {
            snap.tunnelEvidence.append("ignored outbound TUN \(snap.kerioInterface) as Kerio")
            snap.kerioInterface = ""
            snap.kerioGateway = ""
            snap.managedRoutesPresent = []
        }

        // Only count 0/1 or 128.0/1 as Kerio full-tunnel hijack when it actually points to Kerio
        // (never treat an external VPN's 0/1 route as Kerio hijacking the default route).
        if !snap.kerioInterface.isEmpty {
            let h0 = interfaceForPrefix("0/1", routes: routes)
            let h128 = interfaceForPrefix("128.0/1", routes: routes)
            snap.fullTunnelHijack = (h0 == snap.kerioInterface) || (h128 == snap.kerioInterface)
        } else if !otherVPNConnected {
            let h0 = interfaceForPrefix("0/1", routes: routes)
            let h128 = interfaceForPrefix("128.0/1", routes: routes)
            let h0NonOut = h0.map { !outboundIfaces.contains($0) && !kerioIgnore.contains($0) } ?? false
            let h128NonOut = h128.map { !outboundIfaces.contains($0) && !kerioIgnore.contains($0) } ?? false
            snap.fullTunnelHijack = h0NonOut || h128NonOut
        }

        // Gateway: prefer live built-in/route hit, then pin only when iface is actually up
        if snap.kerioGateway.isEmpty, !pinGw.isEmpty, !snap.kerioInterface.isEmpty {
            snap.kerioGateway = pinGw
        } else if snap.kerioGateway.isEmpty, snap.fullTunnelHijack, let gw = gatewayForPrefix("0/1", routes: routes) {
            snap.kerioGateway = gw
        } else if snap.kerioGateway.isEmpty, !snap.kerioInterface.isEmpty {
            snap.kerioGateway = gatewayFromIface(snap.kerioInterface, ifconfig: ifconfig, routes: routes)
        }

        if !snap.kerioInterface.isEmpty {
            snap.kerioTunnelAddress = ipv4OnIface(snap.kerioInterface, ifconfig: ifconfig)
            if snap.kerioTunnelAddress.hasPrefix("172.19.0.") {
                snap.kerioInterface = ""
                snap.kerioGateway = ""
                snap.kerioTunnelAddress = ""
            }
        }

        if !snap.kerioInterface.isEmpty {
            snap.secondaryTuns = utuns.filter { $0 != snap.kerioInterface }
        } else {
            snap.secondaryTuns = Array(outboundIfaces) + utuns.filter { ignore.contains($0) && !outboundIfaces.contains($0) }
        }
        // Dedupe preserve order
        var seen = Set<String>()
        snap.secondaryTuns = snap.secondaryTuns.filter { seen.insert($0).inserted }

        snap.dnsServers = currentDNS()

        let classified = classifyVPNRoutes(vpnRoutes, routes: routes)
        if snap.managedRoutesPresent.isEmpty {
            snap.managedRoutesPresent = classified.present
        }
        if splitActive {
            snap.managedRoutesMissing = classified.missing
        }

        if splitActive, !snap.hasKerioTunnel {
            snap.conflict = true
            snap.conflictDetail = "Split is ON but no Kerio tunnel/session is visible."
        } else if splitActive, !snap.managedRoutesMissing.isEmpty {
            snap.conflict = true
            snap.conflictDetail = "\(snap.managedRoutesMissing.count) VPN route(s) missing from the table."
        }
        // Default on another utun (Clash/Karing/…) while Kerio CIDRs are present is
        // healthy dual-VPN coexistence — not a conflict.

        return snap
    }

    static func diagnose(
        helperReady: Bool,
        builtInEngineReady: Bool,
        builtInProfileReady: Bool,
        isActive: Bool,
        snapshot: NetworkSnapshot,
        vpnRoutes: [String],
        connectivity: ConnectivityReport
    ) -> DiagnosticReport {
        var items: [DiagnosticItem] = []

        items.append(DiagnosticItem(
            id: "helper",
            title: "Route helper",
            status: helperReady ? .ok : .fail,
            detail: helperReady ? "Passwordless helper ready" : "Not installed — Connect All cannot start tunnel or apply routes"
        ))

        items.append(DiagnosticItem(
            id: "engine",
            title: "Built-in Kerio VPN engine",
            status: builtInEngineReady ? .ok : .fail,
            detail: builtInEngineReady ? "keriosplit-vpn binary ready (direct TCP/UDP 4090, AES-128-GCM)" : "keriosplit-vpn binary not found"
        ))

        items.append(DiagnosticItem(
            id: "profile",
            title: "Kerio profile",
            status: builtInProfileReady ? .ok : .warn,
            detail: builtInProfileReady ? "Server, credentials, and pinned TLS fingerprint configured" : "Configure server, credentials, and pinned certificate in Settings"
        ))

        items.append(DiagnosticItem(
            id: "session",
            title: "Kerio session",
            status: snapshot.kerioSessionConnected ? .ok : .info,
            detail: snapshot.kerioSessionConnected
                ? "Connected — \(snapshot.kerioSessionLabel.isEmpty ? "Built-in Kerio" : snapshot.kerioSessionLabel)"
                : "Disconnected"
        ))

        items.append(DiagnosticItem(
            id: "tunnel",
            title: "Tunnel interface",
            status: snapshot.kerioInterface.isEmpty ? .info : .ok,
            detail: snapshot.kerioInterface.isEmpty
                ? "No active Kerio utun"
                : "\(snapshot.kerioInterface) addr \(snapshot.kerioTunnelAddress.isEmpty ? "?" : snapshot.kerioTunnelAddress) gw \(snapshot.kerioGateway.isEmpty ? "?" : snapshot.kerioGateway)"
        ))

        if !snapshot.outboundInterface.isEmpty {
            items.append(DiagnosticItem(
                id: "outbound-tun",
                title: "Built-in outbound TUN",
                status: .ok,
                detail: "\(snapshot.outboundInterface) addr 172.19.0.1 (sing-box — not Kerio)"
            ))
        }
        items.append(DiagnosticItem(
            id: "hijack",
            title: "Full-tunnel hijack (0/1)",
            status: snapshot.fullTunnelHijack ? .warn : .ok,
            detail: snapshot.fullTunnelHijack ? "Present — Apply split to restore LAN default" : "Not present"
        ))

        let routeStatus: DiagnosticItem.Status
        let routeDetail: String
        if vpnRoutes.isEmpty {
            routeStatus = .warn
            routeDetail = "No VPN routes configured"
        } else if snapshot.managedRoutesPresent.count >= vpnRoutes.count || snapshot.managedRoutesMissing.isEmpty && snapshot.hasKerioTunnel && isActive {
            routeStatus = snapshot.managedRoutesMissing.isEmpty ? .ok : .warn
            routeDetail = "Present \(snapshot.managedRoutesPresent.count)/\(vpnRoutes.count)"
                + (snapshot.managedRoutesMissing.isEmpty ? "" : " · missing \(snapshot.managedRoutesMissing.joined(separator: ", "))")
        } else if snapshot.hasKerioTunnel {
            routeStatus = isActive ? .warn : .info
            routeDetail = isActive
                ? "Tunnel up but managed routes incomplete"
                : "Tunnel up — split not applied yet (\(vpnRoutes.count) configured)"
        } else {
            routeStatus = .info
            routeDetail = "\(vpnRoutes.count) configured — waiting for Connect All"
        }
        items.append(DiagnosticItem(id: "routes", title: "VPN routes", status: routeStatus, detail: routeDetail))

        items.append(DiagnosticItem(
            id: "split",
            title: "Split state",
            status: isActive ? .ok : .info,
            detail: isActive ? "Split ON" : "Split OFF"
        ))

        let defaultOnSecondary = !snapshot.defaultOnLAN
            && snapshot.defaultInterface.hasPrefix("utun")
            && snapshot.secondaryTuns.contains(snapshot.defaultInterface)
        let dualVPNHealthy = isActive
            && snapshot.hasKerioTunnel
            && snapshot.managedRoutesMissing.isEmpty
            && !vpnRoutes.isEmpty
            && (defaultOnSecondary || snapshot.hasExternalOutbound)

        let defaultStatus: DiagnosticItem.Status
        let defaultDetail: String
        if snapshot.defaultOnLAN {
            defaultStatus = .ok
            defaultDetail = "\(snapshot.defaultInterface) via \(snapshot.defaultGateway) (LAN)"
        } else if dualVPNHealthy || defaultOnSecondary {
            defaultStatus = .ok
            defaultDetail = "\(snapshot.defaultInterface) via \(snapshot.defaultGateway.isEmpty ? "link" : snapshot.defaultGateway) — internet via external VPN; Kerio CIDRs stay on \(snapshot.kerioInterface.isEmpty ? "Kerio" : snapshot.kerioInterface)"
        } else {
            defaultStatus = .warn
            defaultDetail = "\(snapshot.defaultInterface.isEmpty ? "?" : snapshot.defaultInterface) via \(snapshot.defaultGateway.isEmpty ? "?" : snapshot.defaultGateway)"
        }
        items.append(DiagnosticItem(
            id: "default",
            title: "Default route",
            status: defaultStatus,
            detail: defaultDetail
        ))

        if !snapshot.secondaryTuns.isEmpty {
            items.append(DiagnosticItem(
                id: "secondary",
                title: "Other tunnels",
                status: dualVPNHealthy ? .ok : .info,
                detail: dualVPNHealthy
                    ? "\(snapshot.secondaryTuns.joined(separator: ", ")) — dual-VPN coexistence"
                    : snapshot.secondaryTuns.joined(separator: ", ")
            ))
        }

        if !connectivity.detail.isEmpty {
            items.append(DiagnosticItem(
                id: "ping",
                title: "Connectivity",
                status: connectivity.internetOK || connectivity.lanOK ? .ok : .warn,
                detail: connectivity.detail
            ))
        }

        if !snapshot.tunnelEvidence.isEmpty {
            items.append(DiagnosticItem(
                id: "evidence",
                title: "Tunnel evidence",
                status: .info,
                detail: snapshot.tunnelEvidence.joined(separator: " · ")
            ))
        }

        if snapshot.conflict {
            items.append(DiagnosticItem(
                id: "conflict",
                title: "Conflict",
                status: .fail,
                detail: snapshot.conflictDetail
            ))
        }

        var report = DiagnosticReport(items: items, generatedAt: Date())

        if !helperReady {
            report.summary = "Setup incomplete"
            report.suggestedFix = "Install the route helper (one Mac password)."
        } else if !builtInEngineReady {
            report.summary = "Built-in VPN engine missing"
            report.suggestedFix = "Rebuild or reinstall Kerio Split so keriosplit-vpn is bundled."
        } else if !builtInProfileReady && !snapshot.hasKerioTunnel {
            report.summary = "No Kerio server configured"
            report.suggestedFix = "Open Settings → Built-in Kerio VPN to add your server, credentials, and pinned certificate."
        } else if !snapshot.kerioSessionConnected && snapshot.kerioInterface.isEmpty {
            report.summary = "Kerio is not connected"
            report.suggestedFix = "Tap Connect All to open the built-in Kerio tunnel and apply split routes."
        } else if snapshot.hasKerioTunnel && !isActive {
            report.summary = "Kerio is up — split is off"
            report.suggestedFix = "Tap Connect All (or Apply Split) to route only your VPN networks through Kerio."
        } else if snapshot.conflict {
            report.summary = "Routing conflict"
            report.suggestedFix = "Tap Repair routes on Overview, or Disconnect All and Connect All again."
        } else if dualVPNHealthy {
            report.summary = "Healthy — Kerio split + external VPN coexistence"
            report.suggestedFix = "Corporate CIDRs use Kerio (\(snapshot.kerioInterface.isEmpty ? "tunnel" : snapshot.kerioInterface)); general internet uses \(snapshot.defaultInterface). No action needed."
        } else if isActive && snapshot.hasKerioTunnel {
            report.summary = "Healthy — Built-in Kerio tunnel + split look good"
            report.suggestedFix = ""
        } else {
            report.summary = "Idle — ready to connect"
            report.suggestedFix = "Tap Connect All."
        }

        return report
    }

    // MARK: - Parsers

    private static func parseKerioSession(_ ncList: String) -> (connected: Bool, label: String) {
        let sessions = parseAllVPNSessions(ncList).filter { $0.kind == .kerio }
        if let up = sessions.first(where: \.isConnected) {
            return (true, up.name)
        }
        return (false, sessions.first?.name ?? "")
    }

    private static func parseAllVPNSessions(_ ncList: String) -> [VPNSession] {
        var out: [VPNSession] = []
        for line in ncList.split(separator: "\n").map(String.init) {
            // * (Connected) UUID VPN (com.foo.bar) "Name" [VPN:com.foo.bar]
            let lowerLine = line.lowercased()
            guard lowerLine.contains("vpn") || lowerLine.contains("kerio") else { continue }

            let connected = lowerLine.contains("(connected)")
                || lowerLine.contains("(connecting)")
                || lowerLine.contains("(reasserting)")
            let disconnected = lowerLine.contains("(disconnected)")
                || lowerLine.contains("(disconnecting)")
                || lowerLine.contains("(invalid)")
            // Skip unknown states unless clearly Kerio-related with Connected-like wording
            guard connected || disconnected else { continue }

            var provider = ""
            if let open = line.range(of: "VPN ("), let close = line[open.upperBound...].firstIndex(of: ")") {
                provider = String(line[open.upperBound..<close])
            }
            if provider.isEmpty, let bracket = line.range(of: "[VPN:") {
                let rest = line[bracket.upperBound...]
                if let end = rest.firstIndex(of: "]") {
                    provider = String(rest[..<end])
                }
            }

            var name = ""
            if let q1 = line.firstIndex(of: "\""), let q2 = line[line.index(after: q1)...].firstIndex(of: "\"") {
                name = String(line[line.index(after: q1)..<q2]).trimmingCharacters(in: .whitespaces)
            }
            if name.isEmpty {
                name = provider.split(separator: ".").last.map(String.init) ?? "VPN"
            }

            let lower = (provider + " " + name + " " + line).lowercased()
            let kind: VPNSession.Kind
            if lower.contains("kerio") {
                kind = .kerio
            } else if lower.contains("clash") || lower.contains("karing") || lower.contains("sing")
                        || lower.contains("v2box") || lower.contains("shadowrocket")
                        || lower.contains("sfovpn") {
                kind = .outbound
            } else if provider.isEmpty {
                kind = .unknown
            } else {
                kind = .system
            }

            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            let uuid = tokens.first(where: { $0.count > 20 && $0.contains("-") }) ?? "\(provider)-\(name)"
            let id = "\(uuid)-\(provider)-\(name)"
            if out.contains(where: { $0.id == id }) { continue }

            // "Connecting" counts as up for Kerio detection so Connect All can proceed
            let isUp = connected && !disconnected
            out.append(VPNSession(
                id: id,
                name: name.isEmpty ? (kind == .kerio ? "Kerio VPN" : "VPN") : name,
                provider: provider,
                isConnected: isUp,
                kind: kind,
                detail: isUp ? "Connected" : "Disconnected"
            ))
        }
        return out.sorted { a, b in
            if a.isConnected != b.isConnected { return a.isConnected && !b.isConnected }
            if a.kind != b.kind {
                let order: [VPNSession.Kind: Int] = [.kerio: 0, .outbound: 1, .system: 2, .unknown: 3]
                return (order[a.kind] ?? 9) < (order[b.kind] ?? 9)
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private static func findIfaceForVPNRoutes(
        _ vpnRoutes: [String],
        routes: String,
        ignore: Set<String>
    ) -> (iface: String, gateway: String, matched: [String])? {
        var bestIface = ""
        var bestGw = ""
        var matched: [String] = []
        for cidr in vpnRoutes {
            if let hit = routeHit(for: cidr, routes: routes), !ignore.contains(hit.iface) {
                matched.append(cidr)
                if bestIface.isEmpty {
                    bestIface = hit.iface
                    bestGw = hit.gateway
                }
            }
        }
        guard !bestIface.isEmpty else { return nil }
        return (bestIface, bestGw, matched)
    }

    private static func routeHit(for cidr: String, routes: String) -> (gateway: String, iface: String)? {
        let keys = routeKeys(for: cidr)
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 4 else { continue }
            let dest = parts[0]
            guard keys.contains(dest) else { continue }
            let gw = parts[1]
            let iface = parts.last ?? ""
            if iface.hasPrefix("utun") || iface.hasPrefix("kvnet") || iface.hasPrefix("kerio") || iface.hasPrefix("ipsec") {
                return (gw == "link#" || gw.hasPrefix("link") ? "" : gw, iface)
            }
        }
        return nil
    }

    /// netstat drops trailing zero octets (10.20.0.0/30 → "10.20/30", 127.0.0.0/8 → "127").
    private static func routeKeys(for cidr: String) -> [String] {
        let ip: String
        let prefix: Int
        if let slash = cidr.firstIndex(of: "/") {
            ip = String(cidr[..<slash])
            prefix = Int(cidr[cidr.index(after: slash)...]) ?? 32
        } else {
            ip = cidr
            prefix = 32
        }
        var octets = ip.split(separator: ".").map(String.init)
        guard octets.count == 4 else { return [cidr] }
        while octets.count > 1, octets.last == "0" { octets.removeLast() }
        let short = octets.joined(separator: ".")
        var keys = [cidr, "\(short)/\(prefix)"]
        if prefix == 32 { keys.append(ip) } else { keys.append(short) }
        return keys
    }

    private static func classifyVPNRoutes(_ vpnRoutes: [String], routes: String) -> (present: [String], missing: [String]) {
        var present: [String] = []
        var missing: [String] = []
        for cidr in vpnRoutes {
            // Domains are not static routes — skip conflict checks (resolved on apply / outbound).
            if AppConfig.isDomainTarget(cidr) {
                present.append(cidr)
                continue
            }
            if routeTableContains(cidr, routes: routes) {
                present.append(cidr)
            } else {
                missing.append(cidr)
            }
        }
        return (present, missing)
    }

    private static func routeTableContains(_ cidr: String, routes: String) -> Bool {
        if routeHit(for: cidr, routes: routes) != nil { return true }
        let keys = routeKeys(for: cidr)
        return routes.split(separator: "\n").contains { line in
            guard let dest = line.split(whereSeparator: \.isWhitespace).first else { return false }
            return keys.contains(String(dest))
        }
    }

    private static func parseDefaults(routes: String, into snap: inout NetworkSnapshot) {
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 4, parts[0] == "default" else { continue }
            let gw = parts[1]
            let iface = parts.last ?? ""
            if iface.hasPrefix("en"), snap.lanGateway.isEmpty {
                snap.lanGateway = gw
                snap.lanInterface = iface
            }
            if snap.defaultGateway.isEmpty {
                snap.defaultGateway = gw
                snap.defaultInterface = iface
            }
        }
        if snap.lanGateway.isEmpty {
            snap.lanGateway = snap.defaultGateway
            snap.lanInterface = snap.defaultInterface
        }
    }

    private static func ipv4TunnelIfaces(from ifconfig: String) -> [String] {
        var out: [String] = []
        var current: String?
        for raw in ifconfig.split(separator: "\n") {
            let line = String(raw)
            if let colon = line.firstIndex(of: ":") {
                let name = String(line[..<colon])
                if name.hasPrefix("utun") || name.hasPrefix("kvnet") || name.hasPrefix("kerio") || name.hasPrefix("ipsec") {
                    current = name
                    // Same-line inet (rare)
                    if line.range(of: #"inet \d+\.\d+\.\d+\.\d+"#, options: .regularExpression) != nil {
                        out.append(name)
                        current = nil
                    }
                    continue
                }
            }
            guard let iface = current else { continue }
            if line.hasPrefix("\t") || line.hasPrefix(" ") {
                if line.range(of: #"inet \d+\.\d+\.\d+\.\d+"#, options: .regularExpression) != nil {
                    out.append(iface)
                    current = nil
                }
            } else if !line.isEmpty {
                current = nil
            }
        }
        return Array(Set(out))
    }

    private static func interfaceHasIPv4(_ iface: String, ifconfig: String) -> Bool {
        !ipv4OnIface(iface, ifconfig: ifconfig).isEmpty
    }

    private static func ipv4OnIface(_ iface: String, ifconfig: String) -> String {
        var inBlock = false
        for raw in ifconfig.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix(iface + ":") { inBlock = true; continue }
            if inBlock {
                if !line.hasPrefix("\t") && !line.hasPrefix(" ") && !line.isEmpty { break }
                if let r = line.range(of: #"inet (\d+\.\d+\.\d+\.\d+)"#, options: .regularExpression) {
                    return String(line[r]).replacingOccurrences(of: "inet ", with: "")
                }
            }
        }
        return ""
    }

    private static func gatewayForPrefix(_ prefix: String, routes: String) -> String? {
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2, parts[0] == prefix else { continue }
            let gw = parts[1]
            if gw.hasPrefix("link") { continue }
            return gw
        }
        return nil
    }

    private static func interfaceForPrefix(_ prefix: String, routes: String) -> String? {
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2, parts[0] == prefix else { continue }
            return parts.last
        }
        return nil
    }

    private static func gatewayFromIface(_ iface: String, ifconfig: String, routes: String) -> String {
        // Prefer gateway seen on routes for this iface
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 4, parts.last == iface else { continue }
            let gw = parts[1]
            if gw.contains("."), !gw.hasPrefix("link") { return gw }
        }
        let ip = ipv4OnIface(iface, ifconfig: ifconfig)
        let parts = ip.split(separator: ".")
        if parts.count == 4 {
            return "\(parts[0]).\(parts[1]).\(parts[2]).1"
        }
        return ""
    }

    private static let probeLock = NSLock()
    nonisolated(unsafe) private static var lastGoodProbe: [String: (at: Date, text: String)] = [:]

    /// A failed probe reuses its last good output for a few seconds so one slow command cannot flip the state.
    private static func probeOutput(_ key: String, fresh: String?) -> String {
        probeLock.lock()
        defer { probeLock.unlock() }
        if let fresh {
            lastGoodProbe[key] = (Date(), fresh)
            return fresh
        }
        if let cached = lastGoodProbe[key], Date().timeIntervalSince(cached.at) < 10 {
            return cached.text
        }
        return ""
    }

    nonisolated(unsafe) private static var lastBlindLog = Date.distantPast

    /// Every probe failed at once: record fds / threads so a resource leak shows up in the log.
    private static func logBlindScan() {
        probeLock.lock()
        let due = Date().timeIntervalSince(lastBlindLog) >= 60
        if due { lastBlindLog = Date() }
        probeLock.unlock()
        guard due else { return }
        let fds = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        FlightRecorder.log("net", "scan_blind", [
            "openFDs": "\(fds)"
        ])
    }

    private static let dnsLock = NSLock()
    nonisolated(unsafe) private static var dnsCache: (at: Date, servers: [String]) = (.distantPast, [])

    private static func currentDNS() -> [String] {
        dnsLock.lock()
        let cached = dnsCache
        dnsLock.unlock()
        if Date().timeIntervalSince(cached.at) < 15 { return cached.servers }
        let servers = readDNS()
        dnsLock.lock()
        dnsCache = (Date(), servers)
        dnsLock.unlock()
        return servers
    }

    private static func readDNS() -> [String] {
        let out = HelperService.runProcess("/usr/sbin/scutil", ["--dns"], timeoutSeconds: 3).text
        var servers: [String] = []
        for line in out.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("nameserver["), let ip = trimmed.split(separator: ":").last {
                let s = ip.trimmingCharacters(in: .whitespaces)
                if !s.isEmpty, !servers.contains(s) { servers.append(s) }
            }
            if servers.count >= 6 { break }
        }
        return servers
    }
}

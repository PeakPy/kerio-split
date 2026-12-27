import Foundation

enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

/// How Connect All brings a Kerio VPN tunnel up.
enum ConnectBackend: String, Codable, CaseIterable, Identifiable {
    case builtInKerio
    case systemVPN
    case openvpnProfile

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "builtInKerio", "kerioClient":
            self = .builtInKerio
        case "systemVPN":
            self = .systemVPN
        case "openvpnProfile":
            self = .openvpnProfile
        default:
            self = .builtInKerio
        }
    }

    var title: String {
        switch self {
        case .builtInKerio: return "Built-in Kerio VPN (direct)"
        case .systemVPN: return "macOS VPN (IPsec / IKEv2)"
        case .openvpnProfile: return "OpenVPN profile"
        }
    }

    var subtitle: String {
        switch self {
        case .builtInKerio:
            return "Connects directly to Kerio Control (TCP/UDP 4090, AES-128-GCM) via the built-in keriosplit-vpn engine. No official Kerio client required."
        case .systemVPN:
            return "Starts a System Settings L2TP/IPsec VPN via scutil (GFI: article 118441). Admin must enable IPsec on Kerio Control."
        case .openvpnProfile:
            return "Opens a .ovpn from Kerio Control 9.5+ user portal (:4081) in Tunnelblick/Viscosity."
        }
    }
}

struct AppConfig: Codable, Equatable {
    var vpnRoutes: [String]
    var bypassRoutes: [String]
    var options: Options
    var appearance: AppearanceMode

    struct Options: Codable, Equatable {
        var removeFullTunnel: Bool
        var restoreLanDefault: Bool
        var restoreLanDns: Bool
        var customDns: [String]
        var autoApplyOnLaunch: Bool
        var autoApplyWhenKerioConnects: Bool
        var confirmBeforeDisconnect: Bool
        var launchAtLogin: Bool
        var showMenuBar: Bool
        var notifyOnChange: Bool
        var connectBackend: ConnectBackend
        var systemVPNName: String
        var openvpnConfigPath: String
        /// Pin Kerio tunnel interface (e.g. utun3). Empty = auto-detect / auto-learn.
        var kerioInterface: String
        /// Pin Kerio gateway. Empty = auto.
        var kerioGateway: String
        /// Tunnel ifaces to never treat as Kerio (Clash, V2Box, built-in outbound, …).
        var ignoreInterfaces: [String]
        /// Re-assert vpnRoutes when they disappear while split is ON.
        var routeGuardEnabled: Bool
        var outboundMode: OutboundMode

        static let `default` = Options(
            removeFullTunnel: true,
            restoreLanDefault: true,
            restoreLanDns: true,
            customDns: [],
            autoApplyOnLaunch: false,
            autoApplyWhenKerioConnects: true,
            confirmBeforeDisconnect: true,
            launchAtLogin: false,
            showMenuBar: true,
            notifyOnChange: true,
            connectBackend: .builtInKerio,
            systemVPNName: "",
            openvpnConfigPath: "",
            kerioInterface: "",
            kerioGateway: "",
            ignoreInterfaces: [],
            routeGuardEnabled: true,
            outboundMode: .external
        )

        init(
            removeFullTunnel: Bool,
            restoreLanDefault: Bool,
            restoreLanDns: Bool,
            customDns: [String],
            autoApplyOnLaunch: Bool,
            autoApplyWhenKerioConnects: Bool,
            confirmBeforeDisconnect: Bool,
            launchAtLogin: Bool,
            showMenuBar: Bool,
            notifyOnChange: Bool,
            connectBackend: ConnectBackend,
            systemVPNName: String,
            openvpnConfigPath: String,
            kerioInterface: String,
            kerioGateway: String,
            ignoreInterfaces: [String],
            routeGuardEnabled: Bool,
            outboundMode: OutboundMode
        ) {
            self.removeFullTunnel = removeFullTunnel
            self.restoreLanDefault = restoreLanDefault
            self.restoreLanDns = restoreLanDns
            self.customDns = customDns
            self.autoApplyOnLaunch = autoApplyOnLaunch
            self.autoApplyWhenKerioConnects = autoApplyWhenKerioConnects
            self.confirmBeforeDisconnect = confirmBeforeDisconnect
            self.launchAtLogin = launchAtLogin
            self.showMenuBar = showMenuBar
            self.notifyOnChange = notifyOnChange
            self.connectBackend = connectBackend
            self.systemVPNName = systemVPNName
            self.openvpnConfigPath = openvpnConfigPath
            self.kerioInterface = kerioInterface
            self.kerioGateway = kerioGateway
            self.ignoreInterfaces = ignoreInterfaces
            self.routeGuardEnabled = routeGuardEnabled
            self.outboundMode = outboundMode
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            removeFullTunnel = try c.decodeIfPresent(Bool.self, forKey: .removeFullTunnel) ?? true
            restoreLanDefault = try c.decodeIfPresent(Bool.self, forKey: .restoreLanDefault) ?? true
            restoreLanDns = try c.decodeIfPresent(Bool.self, forKey: .restoreLanDns) ?? true
            customDns = try c.decodeIfPresent([String].self, forKey: .customDns) ?? []
            autoApplyOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoApplyOnLaunch) ?? false
            autoApplyWhenKerioConnects = try c.decodeIfPresent(Bool.self, forKey: .autoApplyWhenKerioConnects) ?? true
            confirmBeforeDisconnect = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeDisconnect) ?? true
            launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
            showMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showMenuBar) ?? true
            notifyOnChange = try c.decodeIfPresent(Bool.self, forKey: .notifyOnChange) ?? true
            connectBackend = try c.decodeIfPresent(ConnectBackend.self, forKey: .connectBackend) ?? .builtInKerio
            systemVPNName = try c.decodeIfPresent(String.self, forKey: .systemVPNName) ?? ""
            openvpnConfigPath = try c.decodeIfPresent(String.self, forKey: .openvpnConfigPath) ?? ""
            kerioInterface = try c.decodeIfPresent(String.self, forKey: .kerioInterface) ?? ""
            kerioGateway = try c.decodeIfPresent(String.self, forKey: .kerioGateway) ?? ""
            ignoreInterfaces = try c.decodeIfPresent([String].self, forKey: .ignoreInterfaces) ?? []
            routeGuardEnabled = try c.decodeIfPresent(Bool.self, forKey: .routeGuardEnabled) ?? true
            outboundMode = try c.decodeIfPresent(OutboundMode.self, forKey: .outboundMode) ?? .external
        }
    }

    static let `default` = AppConfig(
        vpnRoutes: ["192.168.70.0/24"],
        bypassRoutes: [],
        options: .default,
        appearance: .system
    )

    init(vpnRoutes: [String], bypassRoutes: [String], options: Options, appearance: AppearanceMode) {
        self.vpnRoutes = vpnRoutes
        self.bypassRoutes = bypassRoutes
        self.options = options
        self.appearance = appearance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vpnRoutes = try c.decodeIfPresent([String].self, forKey: .vpnRoutes) ?? []
        bypassRoutes = try c.decodeIfPresent([String].self, forKey: .bypassRoutes) ?? []
        options = try c.decodeIfPresent(Options.self, forKey: .options) ?? .default
        appearance = try c.decodeIfPresent(AppearanceMode.self, forKey: .appearance) ?? .system
    }

    static func load(from url: URL) -> AppConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try prettyJSON().write(to: url, atomically: true, encoding: .utf8)
    }

    func prettyJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func parse(json: String) throws -> AppConfig {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "KerioSplit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid UTF-8"])
        }
        return try JSONDecoder().decode(AppConfig.self, from: data)
    }

    mutating func sanitize() {
        vpnRoutes = Self.normalizeList(vpnRoutes)
        bypassRoutes = Self.normalizeList(bypassRoutes)
        options.customDns = Self.normalizeList(options.customDns)
        options.ignoreInterfaces = Self.normalizeList(options.ignoreInterfaces)
        options.kerioInterface = options.kerioInterface.trimmingCharacters(in: .whitespacesAndNewlines)
        options.kerioGateway = options.kerioGateway.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeList(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, !seen.contains(s) else { continue }
            seen.insert(s)
            out.append(s)
        }
        return out
    }

    static func isValidHostOrCIDR(_ value: String) -> Bool {
        let pattern = #"^(\d{1,3}\.){3}\d{1,3}(/\d{1,2})?$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { return false }
        let parts = value.split(separator: "/")
        let ip = String(parts[0])
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts.count == 2 {
            guard let prefix = Int(parts[1]), (0...32).contains(prefix) else { return false }
        }
        return true
    }

    /// Domain / FQDN / wildcard suffix (`*.corp.example`).
    static func isValidDomain(_ value: String) -> Bool {
        var s = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty, s.count <= 253 else { return false }
        if s.hasPrefix("*.") {
            s = String(s.dropFirst(2))
            guard !s.isEmpty else { return false }
        }
        // No scheme, path, port, or spaces.
        if s.contains("://") || s.contains("/") || s.contains(":") || s.contains(" ") { return false }
        if isValidHostOrCIDR(s) { return false }
        // Single label (intranet) or dotted FQDN.
        let pattern = #"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$"#
        return s.range(of: pattern, options: .regularExpression) != nil
    }

    /// IP, CIDR, or domain — for VPN / Bypass route lists.
    static func isValidRouteTarget(_ value: String) -> Bool {
        isValidHostOrCIDR(value) || isValidDomain(value)
    }

    static func isDomainTarget(_ value: String) -> Bool {
        isValidDomain(value) && !isValidHostOrCIDR(value)
    }

    static func ipOrCIDRTargets(from list: [String]) -> [String] {
        list.filter { isValidHostOrCIDR($0) }
    }

    static func domainTargets(from list: [String]) -> [String] {
        list.filter { isDomainTarget($0) }
    }

    /// Apex / suffix string for sing-box (`*.foo.com` → `foo.com`).
    static func domainSuffix(for target: String) -> String {
        let s = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("*.") { return String(s.dropFirst(2)) }
        return s
    }
}

import Foundation

/// A saved Kerio Control VPN server profile for the built-in `keriosplit-vpn` engine.
/// Passwords are stored exclusively in the macOS Keychain (keyed by `id`), never on disk.
struct KerioProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var server: String
    var port: Int = 4090
    var username: String
    /// Pinned SHA-256 (preferred) or legacy MD5 fingerprint of the server TLS certificate.
    var certFingerprint: String = ""
    var certSubject: String = ""
    var certIssuer: String = ""
    var mtu: Int = 1400

    var displayTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return server.isEmpty ? "New Kerio Server" : server
    }

    var endpointDisplay: String {
        let host = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "Not configured" }
        return port == 4090 ? host : "\(host):\(port)"
    }

    var isConfigured: Bool {
        !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasPinnedCert: Bool {
        !certFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct KerioProfileStore: Codable, Equatable {
    var profiles: [KerioProfile] = []
    var activeProfileId: String?

    static let empty = KerioProfileStore()

    var activeProfile: KerioProfile? {
        if let id = activeProfileId, let hit = profiles.first(where: { $0.id == id }) {
            return hit
        }
        return profiles.first
    }
}

/// Output from `keriosplit-vpn probe-cert`.
struct ProbedCertInfo: Codable, Equatable {
    var sha256: String
    var md5: String
    var subject: String
    var issuer: String
    var notBefore: String
    var notAfter: String

    enum CodingKeys: String, CodingKey {
        case sha256
        case md5
        case subject
        case issuer
        case notBefore = "not_before"
        case notAfter = "not_after"
    }
}

/// Live runtime state written atomically by `keriosplit-vpn` to `BuiltIn/state.json`.
struct BuiltInKerioState: Codable, Equatable {
    var pid: Int32 = 0
    var state: String = "disconnected"
    var server: String = ""
    var port: Int = 4090
    var serverIp: String = ""
    var underlayInterface: String = ""
    var interface: String = ""
    var localIp: String = ""
    var netmask: String = ""
    var gateway: String = ""
    var dns: [String] = []
    var dnsSuffix: String = ""
    var serverRoutes: [String] = []
    var serverRequestsFullTunnel: Bool = false
    var protoVersion: Int = 0
    var cipher: String = ""
    var certSha256: String = ""
    var certMd5: String = ""
    var certSubject: String = ""
    var totpUrl: String = ""
    var error: String = ""
    var txBytes: UInt64 = 0
    var rxBytes: UInt64 = 0
    var txPackets: UInt64 = 0
    var rxPackets: UInt64 = 0
    var lastUdpRxAt: UInt64 = 0
    var updatedAt: UInt64 = 0

    static let idle = BuiltInKerioState()

    var isConnected: Bool { state == "connected" && !interface.isEmpty && !localIp.isEmpty }
    var isConnecting: Bool { state == "connecting" }
    var isError: Bool { state == "error" }

    enum CodingKeys: String, CodingKey {
        case pid
        case state
        case server
        case port
        case serverIp = "server_ip"
        case underlayInterface = "underlay_interface"
        case interface
        case localIp = "local_ip"
        case netmask
        case gateway
        case dns
        case dnsSuffix = "dns_suffix"
        case serverRoutes = "server_routes"
        case serverRequestsFullTunnel = "server_requests_full_tunnel"
        case protoVersion = "proto_version"
        case cipher
        case certSha256 = "cert_sha256"
        case certMd5 = "cert_md5"
        case certSubject = "cert_subject"
        case totpUrl = "totp_url"
        case error
        case txBytes = "tx_bytes"
        case rxBytes = "rx_bytes"
        case txPackets = "tx_packets"
        case rxPackets = "rx_packets"
        case lastUdpRxAt = "last_udp_rx_at"
        case updatedAt = "updated_at"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "disconnected"
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 4090
        serverIp = try c.decodeIfPresent(String.self, forKey: .serverIp) ?? ""
        underlayInterface = try c.decodeIfPresent(String.self, forKey: .underlayInterface) ?? ""
        interface = try c.decodeIfPresent(String.self, forKey: .interface) ?? ""
        localIp = try c.decodeIfPresent(String.self, forKey: .localIp) ?? ""
        netmask = try c.decodeIfPresent(String.self, forKey: .netmask) ?? ""
        gateway = try c.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        dns = try c.decodeIfPresent([String].self, forKey: .dns) ?? []
        dnsSuffix = try c.decodeIfPresent(String.self, forKey: .dnsSuffix) ?? ""
        serverRoutes = try c.decodeIfPresent([String].self, forKey: .serverRoutes) ?? []
        serverRequestsFullTunnel = try c.decodeIfPresent(Bool.self, forKey: .serverRequestsFullTunnel) ?? false
        protoVersion = try c.decodeIfPresent(Int.self, forKey: .protoVersion) ?? 0
        cipher = try c.decodeIfPresent(String.self, forKey: .cipher) ?? ""
        certSha256 = try c.decodeIfPresent(String.self, forKey: .certSha256) ?? ""
        certMd5 = try c.decodeIfPresent(String.self, forKey: .certMd5) ?? ""
        certSubject = try c.decodeIfPresent(String.self, forKey: .certSubject) ?? ""
        totpUrl = try c.decodeIfPresent(String.self, forKey: .totpUrl) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        txBytes = try c.decodeIfPresent(UInt64.self, forKey: .txBytes) ?? 0
        rxBytes = try c.decodeIfPresent(UInt64.self, forKey: .rxBytes) ?? 0
        txPackets = try c.decodeIfPresent(UInt64.self, forKey: .txPackets) ?? 0
        rxPackets = try c.decodeIfPresent(UInt64.self, forKey: .rxPackets) ?? 0
        lastUdpRxAt = try c.decodeIfPresent(UInt64.self, forKey: .lastUdpRxAt) ?? 0
        updatedAt = try c.decodeIfPresent(UInt64.self, forKey: .updatedAt) ?? 0
    }
}

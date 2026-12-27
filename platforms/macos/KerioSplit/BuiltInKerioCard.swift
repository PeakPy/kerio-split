import SwiftUI

/// Settings card for configuring direct Kerio Control VPN profiles, macOS Keychain credentials,
/// TLS certificate SHA-256 pinning, and server-advertised route import.
struct BuiltInKerioCard: View {
    @ObservedObject var controller: TunnelController

    @State private var draftId: String = ""
    @State private var draftName: String = ""
    @State private var draftServer: String = ""
    @State private var draftPort: String = "4090"
    @State private var draftUsername: String = ""
    @State private var draftPassword: String = ""
    @State private var draftFingerprint: String = ""
    @State private var draftSubject: String = ""
    @State private var draftIssuer: String = ""
    @State private var savedHint: String = ""

    private var hasStoredPassword: Bool {
        !draftId.isEmpty && KeychainHelper.hasPassword(account: draftId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(
                title: "Built-in Kerio Control VPN",
                subtitle: "Connects directly via the native keriosplit-vpn engine (TLS/UDP 4090, AES-128-GCM). No official Kerio client required. Passwords are stored exclusively in macOS Keychain."
            )

            // Engine binary status row
            HStack(spacing: 8) {
                Image(systemName: controller.builtInEngineReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(controller.builtInEngineReady ? Brand.success : Brand.danger)
                Text(controller.builtInEngineReady
                     ? "Built-in engine ready (\(controller.builtInBinaryPath ?? ""))"
                     : "Engine binary keriosplit-vpn missing — rebuild app")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(controller.builtInEngineReady ? Brand.muted : Brand.danger)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // Profile switcher
            HStack(spacing: 8) {
                if !controller.kerioProfileStore.profiles.isEmpty {
                    Picker("Profile", selection: Binding(
                        get: { controller.kerioProfileStore.activeProfile?.id ?? "" },
                        set: { id in
                            controller.selectKerioProfile(id)
                            loadDraftFromActive()
                        }
                    )) {
                        ForEach(controller.kerioProfileStore.profiles) { p in
                            Text("\(p.displayTitle) (\(p.endpointDisplay))").tag(p.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }

                Button("New server") {
                    let created = controller.addKerioProfile()
                    loadDraft(from: created)
                    savedHint = "Created new server profile."
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if controller.hasLegacyKerioConfig {
                    Button("Import from Kerio client") {
                        let count = controller.importProfilesFromLegacyKerioClient()
                        loadDraftFromActive()
                        savedHint = count > 0
                            ? "Imported \(count) server profile(s) — enter your password once and click Save profile."
                            : "Profiles from ~/.kerio/vpnclient/user.cfg are already imported."
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if controller.kerioProfileStore.profiles.count > 0, !draftId.isEmpty {
                    Button("Delete", role: .destructive) {
                        controller.deleteKerioProfile(draftId)
                        loadDraftFromActive()
                        savedHint = "Profile deleted."
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .disabled(controller.isBusy)

            // Form fields
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("Profile name (e.g. Office VPN)", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                    TextField("Port", text: $draftPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 78)
                }
                TextField("Server hostname or IP (e.g. vpn.company.com)", text: $draftServer)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    TextField("Username", text: $draftUsername)
                        .textFieldStyle(.roundedBorder)
                    SecureField(
                        hasStoredPassword ? "Password (saved in Keychain — leave blank to keep)" : "Password (saved in Keychain)",
                        text: $draftPassword
                    )
                    .textFieldStyle(.roundedBorder)
                }
                if !draftServer.isEmpty && !draftUsername.isEmpty && !hasStoredPassword && draftPassword.isEmpty {
                    Text("Server and username are ready — enter your password once and click Save profile (stored securely in macOS Keychain).")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Brand.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Certificate pinning block
            VStack(alignment: .leading, spacing: 8) {
                let fpHexCount = draftFingerprint.filter { $0.isHexDigit }.count
                let fpLabel: String = {
                    if draftFingerprint.isEmpty { return "TLS certificate not pinned yet" }
                    if fpHexCount == 64 { return "TLS certificate pinned (SHA-256)" }
                    if fpHexCount == 32 { return "TLS certificate pinned (MD5 — click Check certificate to upgrade to SHA-256)" }
                    return "TLS certificate fingerprint set"
                }()
                HStack {
                    Label(
                        fpLabel,
                        systemImage: draftFingerprint.isEmpty ? "lock.trianglebadge.exclamationmark" : "lock.shield.fill"
                    )
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(draftFingerprint.isEmpty ? Brand.warn : Brand.success)
                    Spacer()
                    Button {
                        let portNum = Int(draftPort.trimmingCharacters(in: .whitespaces)) ?? 4090
                        controller.probeKerioCertificate(server: draftServer, port: portNum)
                    } label: {
                        if controller.isProbingCert {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Checking…")
                            }
                        } else {
                            Text("Check certificate")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.isProbingCert || draftServer.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                TextField("Pinned SHA-256 (or MD5) fingerprint", text: $draftFingerprint)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))

                if !draftSubject.isEmpty {
                    Text("Pinned subject: \(draftSubject)" + (draftIssuer.isEmpty ? "" : " · issuer: \(draftIssuer)"))
                        .font(.system(size: 11))
                        .foregroundStyle(Brand.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let err = controller.certProbeError {
                    Text(err)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Brand.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let cert = controller.probedCert {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Server certificate received — verify fingerprint before trusting:")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Brand.ink)
                        Text("Subject: \(cert.subject)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                        Text("Issuer:  \(cert.issuer)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                        if !cert.notAfter.isEmpty {
                            Text("Valid:   \(cert.notBefore) → \(cert.notAfter)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Brand.muted)
                        }
                        Text("SHA-256: \(cert.sha256)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Brand.ink)
                            .textSelection(.enabled)
                        Text("MD5:     \(cert.md5)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                            .textSelection(.enabled)

                        Button("Trust & pin SHA-256") {
                            draftFingerprint = cert.sha256
                            draftSubject = cert.subject
                            draftIssuer = cert.issuer
                            commitDraft()
                            controller.probedCert = nil
                            savedHint = "Certificate pinned and saved."
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Brand.deep)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Brand.field)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Brand.primary.opacity(0.35), lineWidth: 1)
                            )
                    )
                }
            }

            // Save button row
            ButtonRow {
                Button("Save profile") {
                    commitDraft()
                }
                .buttonStyle(.borderedProminent)
                .tint(Brand.deep)
                .disabled(draftServer.trimmingCharacters(in: .whitespaces).isEmpty)

                if !controller.builtInState.serverRoutes.isEmpty {
                    Button("Import \(controller.builtInState.serverRoutes.count) server route(s)") {
                        controller.importServerAdvertisedRoutes()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .disabled(controller.isBusy)

            if !savedHint.isEmpty {
                Text(savedHint)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Brand.success)
            }

            // Live built-in session telemetry
            if controller.builtInState.isConnected {
                let st = controller.builtInState
                VStack(alignment: .leading, spacing: 4) {
                    Text("Live session: \(st.interface) · IP \(st.localIp) · gw \(st.gateway) · Kerio v\(st.protoVersion) · \(st.cipher)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Brand.primary)
                    if !st.dns.isEmpty {
                        Text("Server DNS: \(st.dns.joined(separator: ", "))" + (st.dnsSuffix.isEmpty ? "" : " (\(st.dnsSuffix))"))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                    }
                    if !st.serverRoutes.isEmpty {
                        Text("Server-advertised routes: \(st.serverRoutes.joined(separator: ", "))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Brand.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Brand.field))
            } else if !controller.builtInState.totpUrl.isEmpty,
                      let url = URL(string: controller.builtInState.totpUrl) {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.key.fill")
                        .foregroundStyle(Brand.warn)
                    Link("Open 2FA / TOTP verification page", destination: url)
                        .font(.system(size: 12, weight: .semibold))
                }
            } else if controller.builtInState.isError, !controller.builtInState.error.isEmpty {
                Text("Last engine error: \(controller.builtInState.error)")
                    .font(.system(size: 11))
                    .foregroundStyle(Brand.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            loadDraftFromActive()
        }
        .onChange(of: controller.kerioProfileStore.activeProfileId) { _ in
            loadDraftFromActive()
        }
    }

    private func loadDraftFromActive() {
        if let active = controller.activeKerioProfile {
            loadDraft(from: active)
        } else {
            draftId = ""
            draftName = ""
            draftServer = ""
            draftPort = "4090"
            draftUsername = ""
            draftPassword = ""
            draftFingerprint = ""
            draftSubject = ""
            draftIssuer = ""
        }
    }

    private func loadDraft(from profile: KerioProfile) {
        draftId = profile.id
        draftName = profile.name
        draftServer = profile.server
        draftPort = "\(profile.port)"
        draftUsername = profile.username
        draftPassword = ""
        draftFingerprint = profile.certFingerprint
        draftSubject = profile.certSubject
        draftIssuer = profile.certIssuer
    }

    private func commitDraft() {
        let portNum = Int(draftPort.trimmingCharacters(in: .whitespaces)) ?? 4090
        let id = draftId.isEmpty ? UUID().uuidString : draftId
        let profile = KerioProfile(
            id: id,
            name: draftName.isEmpty ? draftServer : draftName,
            server: draftServer,
            port: (1...65535).contains(portNum) ? portNum : 4090,
            username: draftUsername,
            certFingerprint: draftFingerprint,
            certSubject: draftSubject,
            certIssuer: draftIssuer
        )
        draftId = profile.id
        controller.saveKerioProfile(profile, password: draftPassword.isEmpty ? nil : draftPassword)
        controller.selectKerioProfile(profile.id)
        draftPassword = ""
        savedHint = "Saved profile (password stored in Keychain)."
    }
}

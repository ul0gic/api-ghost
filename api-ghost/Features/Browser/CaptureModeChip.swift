import SwiftUI

/// Persistent capture-mode affordance in the browser chrome: shows the active `InterceptMode` and switches it
/// in place (BrowserTabBar's `.task(id:)` reconciles the proxy + webviews). Makes Network Proxy discoverable
/// after one-shot onboarding (ENH-002).
struct CaptureModeChip: View {
    @State private var appState = AppState.shared
    @State private var caStatus: CertificateAuthorityManager.TrustStatus = CertificateAuthorityManager.default.status()

    private var mode: InterceptMode { appState.interceptMode }

    private var needsCertificate: Bool {
        mode == .networkProxy && caStatus != .installedTrusted
    }

    private var modeBinding: Binding<InterceptMode> {
        Binding(
            get: { appState.interceptMode },
            set: { newValue in
                appState.interceptMode = newValue
                caStatus = CertificateAuthorityManager.default.status()
            }
        )
    }

    var body: some View {
        Menu {
            Picker("Capture Mode", selection: modeBinding) {
                Label("JavaScript Injection", systemImage: "curlybraces").tag(InterceptMode.jsInjection)
                Label("Network Proxy", systemImage: "shield.lefthalf.filled").tag(InterceptMode.networkProxy)
            }
            .pickerStyle(.inline)

            if needsCertificate {
                Divider()
                Button("Set Up Certificate…") {
                    AppState.shared.selectedTab = .settings
                    NotificationCenter.default.post(name: .openSettingsToTab, object: SettingsTab.certificates)
                }
            }

            Divider()
            Button("Re-run Setup…") {
                NotificationCenter.default.post(name: .rerunOnboarding, object: nil)
            }
        } label: {
            chipLabel
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Capture mode — how APIGhost observes API traffic")
        .accessibilityLabel("Capture mode: \(mode.displayName)")
        .onAppear { caStatus = CertificateAuthorityManager.default.status() }
    }

    private var chipLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: needsCertificate ? "exclamationmark.triangle.fill" : icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(needsCertificate ? .ghostWarning : .ghostAccent)

            Text(shortName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.ghostTextSecondary)

            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundColor(.ghostTextMuted)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.ghostSurfaceActive)
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.ghostBorder, lineWidth: 1)
        )
        .contentShape(Rectangle())
    }

    private var icon: String {
        switch mode {
        case .jsInjection: return "curlybraces"
        case .networkProxy: return "shield.lefthalf.filled"
        }
    }

    private var shortName: String {
        switch mode {
        case .jsInjection: return "JS Injection"
        case .networkProxy: return "Network Proxy"
        }
    }
}

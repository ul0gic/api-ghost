import Foundation
import SwiftMITM
import Testing

@testable import APIGhost

// MARK: - CA lifecycle (4.2.9 / BUG-012)

/// A trust installer that records calls and never touches the real System keychain or trust settings.
private final class RecordingTrustInstaller: RootTrustInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var installs = 0
    private var removes = 0

    var installCount: Int { lock.withLock { installs } }
    var removeCount: Int { lock.withLock { removes } }

    func install(certificatePEM: String, commonName: String) throws { lock.withLock { installs += 1 } }
    func remove(certificatePEM: String, commonName: String) throws { lock.withLock { removes += 1 } }
}

/// Headless-testable surface: load-or-generate, regenerate, restoration, and read-only trust status.
/// `installTrust` System-keychain mutation needs an admin auth prompt and cannot run headless — the installer is
/// faked so no real trust is touched; `.installedTrusted` (system anchor present) is likewise not exercised.
struct CertificateAuthorityManagerTests {
    private struct Harness {
        let manager: CertificateAuthorityManager
        let keychain: KeychainManager
        let installer: RecordingTrustInstaller
    }

    /// Each test owns a unique Keychain service + a fake installer, so real CA material and system trust are never touched.
    private static func makeManager() -> Harness {
        let service = "corelift.api-ghost.tests.\(UUID().uuidString)"
        let keychain = KeychainManager(service: service)
        let installer = RecordingTrustInstaller()
        let manager = CertificateAuthorityManager(keychain: keychain, trustInstaller: installer)
        return Harness(manager: manager, keychain: keychain, installer: installer)
    }

    @Test
    func statusIsNotGeneratedWhenKeychainIsEmpty() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }
        #expect(manager.status() == .notGenerated)
    }

    @Test
    func generatePersistsKeyAndCertificate() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()

        #expect(try keychain.loadCAPrivateKeyPEM() != nil)
        let certData = try #require(try keychain.loadCARootCertificate())
        let certPEM = try #require(String(bytes: certData, encoding: .utf8))
        #expect(certPEM.contains("BEGIN CERTIFICATE"))
    }

    @Test
    func statusIsGeneratedNotTrustedAfterGenerate() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()

        // A freshly generated CA is not a system anchor, so a real SecTrust evaluation must report untrusted.
        #expect(manager.status() == .generatedNotTrusted)
    }

    @Test
    func currentAuthorityGeneratesOnFirstUseThenReloadsSameKey() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        #expect(try keychain.loadCAPrivateKeyPEM() == nil)
        _ = try manager.currentAuthority()
        let firstKey = try #require(try keychain.loadCAPrivateKeyPEM())

        _ = try manager.currentAuthority()
        let reloadedKey = try #require(try keychain.loadCAPrivateKeyPEM())
        #expect(reloadedKey == firstKey, "a second load reuses the persisted key rather than regenerating")
    }

    @Test
    func generateReplacesExistingMaterial() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()
        let firstKey = try #require(try keychain.loadCAPrivateKeyPEM())
        _ = try manager.generate()
        let secondKey = try #require(try keychain.loadCAPrivateKeyPEM())
        #expect(secondKey != firstKey, "a fresh generate rotates the private key")
    }

    @Test
    func errorDescriptionsAreUserFacing() {
        // Surfaced in the certificates UI — every CAError arm must produce a non-empty message.
        #expect(CertificateAuthorityManager.CAError.rootCertificateMissing.errorDescription?.isEmpty == false)
        #expect(CertificateAuthorityManager.CAError.certificateDecodingFailed.errorDescription?.isEmpty == false)
        #expect(CertificateAuthorityManager.CAError.restorationFailed("expired").errorDescription?.isEmpty == false)
        #expect(CertificateAuthorityManager.CAError.trustInstallFailed("boom").errorDescription?.isEmpty == false)
        #expect(CertificateAuthorityManager.CAError.trustVerificationFailed.errorDescription?.isEmpty == false)
    }

    @Test
    func currentAuthorityRestoresPersistedCertificate() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()
        let storedData = try #require(try keychain.loadCARootCertificate())
        let storedPEM = try #require(String(data: storedData, encoding: .utf8))

        let authority = try manager.currentAuthority()
        // The engine must run on the exact certificate users installed, not a re-derived one.
        #expect(authority.caCertificatePEM == storedPEM)
    }

    @Test
    func generatedCertificateCarriesPinnedCommonName() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        let authority = try manager.generate()
        let certificate = try #require(Self.secCertificate(fromPEM: authority.caCertificatePEM))
        var commonName: CFString?
        #expect(SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess)
        #expect(commonName as String? == CertificateAuthorityManager.rootCommonName)
    }

    @Test
    func currentAuthorityFailsWhenCertificateIsMissing() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()
        let keyPEM = try #require(try keychain.loadCAPrivateKeyPEM())
        try keychain.deleteCAMaterial()
        try keychain.storeCAPrivateKeyPEM(keyPEM)

        // A key without its certificate must not silently re-derive a root nobody installed.
        #expect(throws: CertificateAuthorityManager.CAError.self) { try manager.currentAuthority() }
        #expect(manager.status() == .generatedNotTrusted)
    }

    @Test
    func currentAuthoritySurfacesRestorationFailure() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()
        let foreignKey = try #require(try keychain.loadCAPrivateKeyPEM())
        _ = try manager.generate()
        // Pair the new certificate with the old key: the engine rejects the mismatch as a typed restoration error.
        try keychain.storeCAPrivateKeyPEM(foreignKey)

        #expect(throws: CertificateAuthorityManager.CAError.self) { try manager.currentAuthority() }
    }

    private static func secCertificate(fromPEM pem: String) -> SecCertificate? {
        let base64 = pem
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let der = Data(base64Encoded: base64) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    @Test
    func removeTrustDoesNotDeleteKeychainMaterial() throws {
        let harness = Self.makeManager()
        let manager = harness.manager
        let keychain = harness.keychain
        let installer = harness.installer
        defer { try? keychain.deleteCAMaterial() }

        _ = try manager.generate()
        try manager.removeTrust()

        #expect(installer.removeCount == 1)
        #expect(try keychain.loadCAPrivateKeyPEM() != nil, "revoking trust must not delete CA material")
    }

    @Test
    func installerRejectsMalformedCertificateBeforeTouchingTrust() {
        // Decoding fails before any SecItemAdd / trust write — safe to exercise the real installer headlessly.
        let installer = KeychainTrustInstaller()
        #expect(throws: KeychainTrustInstaller.TrustError.self) {
            try installer.install(certificatePEM: "not a certificate", commonName: "APIGhost MITM Root")
        }
    }
}

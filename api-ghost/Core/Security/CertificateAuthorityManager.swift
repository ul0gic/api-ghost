import Foundation
import Security
import SwiftMITM

/// CA collaborator `ProxyController` needs; abstracted so a test can inject an isolated-Keychain CA.
protocol CertificateAuthorityProviding: Sendable {
    nonisolated func currentAuthority() throws -> CertificateAuthority
}

/// Single seam for network-mode CA lifecycle: Keychain-backed key/cert plus system trust-anchor management.
/// `nonisolated` so trust mutation can run off the main actor — installing the anchor blocks on a system auth prompt.
nonisolated struct CertificateAuthorityManager: CertificateAuthorityProviding, Sendable {
    enum TrustStatus: Sendable, Equatable {
        case notGenerated
        case generatedNotTrusted
        case installedTrusted
    }

    enum CAError: Error, LocalizedError {
        case rootCertificateMissing
        case certificateDecodingFailed
        case restorationFailed(String)
        case trustInstallFailed(String)
        case trustVerificationFailed

        var errorDescription: String? {
            switch self {
            case .rootCertificateMissing:
                return "No CA root certificate is present in the Keychain."
            case .certificateDecodingFailed:
                return "The stored CA root certificate could not be decoded."
            case .restorationFailed(let reason):
                return "The stored CA could not be restored (\(reason)). Regenerate the CA."
            case .trustInstallFailed(let message):
                return "Installing the CA trust anchor failed: \(message)"
            case .trustVerificationFailed:
                return "The CA was installed but is not yet system-trusted, so proxy connections would be rejected."
            }
        }
    }

    static let `default` = CertificateAuthorityManager()

    /// Subject CN of every CA already on users' machines — pinned because the engine's default CN changed in 0.2.0.
    static let rootCommonName = "APIGhost MITM Root"

    private let keychain: KeychainManager
    private let trustInstaller: any RootTrustInstalling

    init(
        keychain: KeychainManager = .default,
        trustInstaller: any RootTrustInstalling = KeychainTrustInstaller()
    ) {
        self.keychain = keychain
        self.trustInstaller = trustInstaller
    }

    // MARK: - Authority lifecycle

    /// Returns a ready engine authority — loads persisted CA material, generating and persisting it on first use.
    func currentAuthority() throws -> CertificateAuthority {
        guard let keyPEM = try keychain.loadCAPrivateKeyPEM() else { return try generate() }
        guard let certificatePEM = try loadRootCertificatePEM() else { throw CAError.rootCertificateMissing }
        do {
            return try CertificateAuthority(privateKeyPEM: keyPEM, certificatePEM: certificatePEM)
        } catch {
            throw CAError.restorationFailed(String(describing: error))
        }
    }

    /// Creates a fresh CA and persists it, replacing any existing material. Does not touch system trust.
    @discardableResult
    func generate() throws -> CertificateAuthority {
        let generated = try CertificateAuthority.generate(commonName: Self.rootCommonName)
        try keychain.storeCAPrivateKeyPEM(generated.privateKeyPEM)
        try persistRootCertificate(pem: generated.certificatePEM)
        return generated.authority
    }

    /// New key + cert, with trust handed off from the old anchor to the new one.
    @discardableResult
    func rotate() throws -> CertificateAuthority {
        try? removeTrust()
        let authority = try generate()
        try installTrust()
        return authority
    }

    /// Removes the trust anchor and deletes all CA material from the Keychain.
    func remove() throws {
        try? removeTrust()
        try keychain.deleteCAMaterial()
    }

    // MARK: - Trust anchor management

    /// Makes the CA keychain-resident and trusted, then verifies via a real SecTrust evaluation — no false positives.
    func installTrust() throws {
        guard let pem = try loadRootCertificatePEM() else { throw CAError.rootCertificateMissing }
        do {
            try trustInstaller.install(certificatePEM: pem, commonName: Self.rootCommonName)
        } catch {
            throw CAError.trustInstallFailed(error.localizedDescription)
        }
        guard isRootTrusted() else { throw CAError.trustVerificationFailed }
    }

    func removeTrust() throws {
        guard let pem = try loadRootCertificatePEM() else { return }
        do {
            try trustInstaller.remove(certificatePEM: pem, commonName: Self.rootCommonName)
        } catch {
            throw CAError.trustInstallFailed(error.localizedDescription)
        }
    }

    /// Genuine trust: whether the system trust store accepts the root, i.e. whether proxy-minted leaves will verify.
    func status() -> TrustStatus {
        guard case .some(.some) = try? keychain.loadCAPrivateKeyPEM() else { return .notGenerated }
        return isRootTrusted() ? .installedTrusted : .generatedNotTrusted
    }

    // MARK: - Private

    /// Evaluates the root against the system trust store; a free-floating or untrusted root evaluates false.
    private func isRootTrusted() -> Bool {
        guard let certificate = try? rootSecCertificate() else { return false }
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates([certificate] as CFArray, SecPolicyCreateBasicX509(), &trust)
        guard status == errSecSuccess, let trust else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    private func persistRootCertificate(pem: String) throws {
        guard let data = pem.data(using: .utf8) else { throw KeychainError.dataEncodingFailed }
        try keychain.storeCARootCertificate(data)
    }

    private func loadRootCertificatePEM() throws -> String? {
        guard let data = try keychain.loadCARootCertificate() else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func rootSecCertificate() throws -> SecCertificate {
        guard let pem = try loadRootCertificatePEM() else { throw CAError.rootCertificateMissing }
        guard let der = Self.derBytes(fromPEM: pem) else { throw CAError.certificateDecodingFailed }
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw CAError.certificateDecodingFailed
        }
        return certificate
    }

    private static func derBytes(fromPEM pem: String) -> Data? {
        let base64 = pem
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        return Data(base64Encoded: base64)
    }
}

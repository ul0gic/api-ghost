import Foundation
import Security

/// Installs/removes the CA as a keychain-resident, system-trusted root. Abstracted so tests inject a no-op and
/// never mutate the real Keychain or trust settings.
protocol RootTrustInstalling: Sendable {
    nonisolated func install(certificatePEM: String, commonName: String) throws
    nonisolated func remove(certificatePEM: String, commonName: String) throws
}

/// Makes the CA resident in the default (login) keychain via `SecItemAdd`, then sets **user-domain** trust via
/// `SecTrustSettingsSetTrustSettings`. User-domain writes need no root and no auth prompt, land in the user's trust
/// store, and are consulted by SecTrust evaluation in WKWebView's WebContent (same user) — the reliable path.
/// Admin/System domains require privilege this GUI app doesn't hold and silently fail to persist.
/// The cert must be keychain-resident for the trust setting to persist. Handles only the public cert; the CA
/// private key never leaves `KeychainManager`.
nonisolated struct KeychainTrustInstaller: RootTrustInstalling {
    enum TrustError: Error, LocalizedError {
        case certificateDecodingFailed
        case keychainAddFailed(OSStatus)
        case trustSettingsFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .certificateDecodingFailed:
                return "The CA certificate could not be decoded for installation."
            case let .keychainAddFailed(status):
                return message(for: status) ?? "Adding the CA to the Keychain failed with status \(status)."
            case let .trustSettingsFailed(status):
                return message(for: status) ?? "Setting the CA trust anchor failed with status \(status)."
            }
        }

        private func message(for status: OSStatus) -> String? {
            SecCopyErrorMessageString(status, nil) as String?
        }
    }

    private let trustDomain: SecTrustSettingsDomain

    init(trustDomain: SecTrustSettingsDomain = .user) {
        self.trustDomain = trustDomain
    }

    func install(certificatePEM: String, commonName: String) throws {
        let certificate = try Self.certificate(fromPEM: certificatePEM)

        let addStatus = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: commonName
        ] as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw TrustError.keychainAddFailed(addStatus)
        }

        let trustRootSettings = [
            [kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)]
        ] as CFArray
        let trustStatus = SecTrustSettingsSetTrustSettings(certificate, trustDomain, trustRootSettings)
        guard trustStatus == errSecSuccess else { throw TrustError.trustSettingsFailed(trustStatus) }
    }

    func remove(certificatePEM: String, commonName: String) throws {
        let certificate = try Self.certificate(fromPEM: certificatePEM)

        let trustStatus = SecTrustSettingsRemoveTrustSettings(certificate, trustDomain)
        guard trustStatus == errSecSuccess || trustStatus == errSecItemNotFound else {
            throw TrustError.trustSettingsFailed(trustStatus)
        }

        let deleteStatus = SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate
        ] as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw TrustError.keychainAddFailed(deleteStatus)
        }
    }

    private static func certificate(fromPEM pem: String) throws -> SecCertificate {
        let base64 = pem
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let der = Data(base64Encoded: base64),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw TrustError.certificateDecodingFailed
        }
        return certificate
    }
}

import Foundation
import Security
import CryptoKit
import X509
import SwiftASN1

public enum CertificatePin {
    public static func hash(_ der: Data) -> String { SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined() }
    public static func isValid(_ pin: String) -> Bool {
        pin.utf8.count == 64 && pin.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public static func validate(_ der: Data, expected: String, now: Date = .now) -> Bool {
        guard isValid(expected), der.count <= 8192, hash(der) == expected,
              let certificate = try? Certificate(derEncoded: Array(der)),
              certificate.notValidBefore <= now, certificate.notValidAfter > now,
              certificate.signatureAlgorithm == .ecdsaWithSHA256,
              certificate.subject == certificate.issuer,
              P256.Signing.PublicKey(certificate.publicKey) != nil,
              (try? certificate.extensions.basicConstraints) == .notCertificateAuthority,
              (try? certificate.extensions.keyUsage)?.digitalSignature == true,
              (try? certificate.extensions.extendedKeyUsage)?.contains(.serverAuth) == true else { return false }
        return certificate.publicKey.isValidSignature(certificate.signature, for: certificate)
    }
}

/// Security.framework objects are immutable here; persisted keys are never sent to peers.
public final class DeviceIdentity: @unchecked Sendable {
    public let deviceId: UUID
    public let identity: SecIdentity
    public let certificateDER: Data
    public var pin: String { CertificatePin.hash(certificateDER) }
    init(deviceId: UUID, identity: SecIdentity, certificateDER: Data) {
        self.deviceId = deviceId; self.identity = identity; self.certificateDER = certificateDER
    }
}

public struct IdentityStore: Sendable {
    private let service: String
    private var dataProtection: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }
    public init(service: String = (Bundle.main.bundleIdentifier ?? "local.whisperlan") + ".lan-security.v1") { self.service = service }
    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: dataProtection,
         kSecAttrSynchronizable as String: false]
    }
    private func read(_ account: String) throws -> Data? {
        var q = query(account: account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?; let result = SecItemCopyMatching(q as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = item as? Data else { throw TransportError.keychain(result) }; return data
    }
    private func save(_ data: Data, account: String) throws {
        let q = query(account: account)
        let result = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if result == errSecItemNotFound {
            var add = q; add[kSecValueData as String] = data; add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw TransportError.keychain(status) }
        } else if result != errSecSuccess { throw TransportError.keychain(result) }
    }
    public func peers() throws -> [TrustedPeer] {
        guard let data = try read("peers") else { return [] }
        let peers = try JSONDecoder().decode([TrustedPeer].self, from: data)
        guard peers.count <= 16, peers.allSatisfy({ $0.key.count == 32 && CertificatePin.isValid($0.remotePin) }) else { throw TransportError.authenticationFailed }
        return peers
    }
    public func savePeer(_ peer: TrustedPeer) throws {
        var peers = try peers(); peers.removeAll { $0.remoteId == peer.remoteId || $0.id == peer.id }
        guard peers.count < 16, peer.key.count == 32, CertificatePin.isValid(peer.remotePin) else { throw TransportError.authenticationFailed }
        peers.append(peer); try save(JSONEncoder().encode(peers), account: "peers")
    }
    public func revoke(_ id: UUID) throws { try save(JSONEncoder().encode(peers().filter { $0.id != id }), account: "peers") }

    /// Called only after TLS pin and the pair-key challenge have both succeeded.
    /// Re-read trust so an in-flight connection cannot restore a revoked/replaced pair.
    func updateEndpoint(of authenticated: TrustedPeer, to endpoint: PeerEndpoint) throws -> TrustedPeer {
        var peers = try peers()
        guard let index = peers.firstIndex(where: { $0.id == authenticated.id }) else { throw TransportError.authenticationFailed }
        let current = peers[index]
        guard current.localId == authenticated.localId, current.remoteId == authenticated.remoteId,
              current.remotePin == authenticated.remotePin, current.key == authenticated.key else { throw TransportError.authenticationFailed }
        let updated = TrustedPeer(id: current.id, localId: current.localId, remoteId: current.remoteId,
            remotePin: current.remotePin, key: current.key, name: current.name, host: endpoint.host, port: endpoint.port)
        if current.host != endpoint.host || current.port != endpoint.port {
            peers[index] = updated
            try save(JSONEncoder().encode(peers), account: "peers")
        }
        return updated
    }

    public func loadOrCreate() throws -> DeviceIdentity {
        let id: UUID
        if let data = try read("device-id"), let value = UUID(uuidString: String(decoding: data, as: UTF8.self)) { id = value }
        else { id = UUID(); try save(Data(id.uuidString.utf8), account: "device-id") }
        let tag = Data((service + ".tls-key").utf8)
        let label = service + ".tls-certificate"
        let keyQuery: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
            kSecUseDataProtectionKeychain as String: dataProtection, kSecReturnRef as String: true]
        var value: CFTypeRef?
        let found = SecItemCopyMatching(keyQuery as CFDictionary, &value)
        if found == errSecItemNotFound {
            var error: Unmanaged<CFError>?
            let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256, kSecUseDataProtectionKeychain as String: dataProtection,
                kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: true,
                    kSecAttrApplicationTag as String: tag,
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]]
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
                  let raw = SecKeyCopyExternalRepresentation(key, &error) else { throw TransportError.certificate }
            let privateKey = try P256.Signing.PrivateKey(x963Representation: raw as Data)
            let der = try Self.makeCertificate(key: privateKey, id: id)
            try save(der, account: "tls-der")
        } else if found != errSecSuccess { throw TransportError.keychain(found) }
        if try read("tls-der") == nil {
            var keyValue: CFTypeRef?
            let q: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
                kSecUseDataProtectionKeychain as String: dataProtection, kSecReturnRef as String: true]
            guard SecItemCopyMatching(q as CFDictionary, &keyValue) == errSecSuccess, let keyValue else { throw TransportError.certificate }
            let key = keyValue as! SecKey
            var error: Unmanaged<CFError>?
            guard let raw = SecKeyCopyExternalRepresentation(key, &error) else { throw TransportError.certificate }
            let privateKey = try P256.Signing.PrivateKey(x963Representation: raw as Data)
            try save(Self.makeCertificate(key: privateKey, id: id), account: "tls-der")
        }
        guard let der = try read("tls-der"), let cert = SecCertificateCreateWithData(nil, der as CFData),
              CertificatePin.validate(der, expected: CertificatePin.hash(der)) else { throw TransportError.certificate }
        let add: [String: Any] = [kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert,
            kSecAttrLabel as String: label, kSecUseDataProtectionKeychain as String: dataProtection]
        let certStatus = SecItemAdd(add as CFDictionary, nil)
        guard certStatus == errSecSuccess || certStatus == errSecDuplicateItem else { throw TransportError.keychain(certStatus) }
        #if os(macOS)
        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, cert, &identity)
        guard status == errSecSuccess, let identity else { throw TransportError.keychain(status) }
        return DeviceIdentity(deviceId: id, identity: identity, certificateDER: der)
        #else
        var identity: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label,
            kSecUseDataProtectionKeychain as String: dataProtection, kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne] as CFDictionary, &identity)
        guard status == errSecSuccess, let identity else { throw TransportError.keychain(status) }
        return DeviceIdentity(deviceId: id, identity: identity as! SecIdentity, certificateDER: der)
        #endif
    }

    func removeTestIdentity() {
        // Internal integration-test cleanup only, scoped to a unique test service.
        guard service.hasPrefix("local.whisperlan.test.") else { return }
        for account in ["device-id", "tls-der", "peers"] { SecItemDelete(query(account: account) as CFDictionary) }
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: service + ".tls-certificate",
            kSecUseDataProtectionKeychain as String: dataProtection] as CFDictionary)
        SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: Data((service + ".tls-key").utf8),
            kSecUseDataProtectionKeychain as String: dataProtection] as CFDictionary)
    }
    static func makeCertificate(key: P256.Signing.PrivateKey, id: UUID, now: Date = .now) throws -> Data {
        let name = try DistinguishedName { CommonName("WhisperLAN " + id.uuidString.lowercased()) }
        let cert = try Certificate(version: .v3, serialNumber: .init(), publicKey: .init(key.publicKey),
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(365 * 86400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth, .clientAuth])
            }, issuerPrivateKey: .init(key))
        var serializer = DER.Serializer(); try serializer.serialize(cert)
        return Data(serializer.serializedBytes)
    }
}

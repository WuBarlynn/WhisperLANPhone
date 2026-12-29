import Foundation
import CryptoKit

/// Pure cryptographic primitive, not a complete authentication or trust policy.
public enum AuthProof {
    public enum Purpose: String, Sendable { case media, invite }
    public enum Role: String, Sendable { case server, client }
    public static func transcript(purpose: Purpose, pairID: UUID, initiator: UUID, responder: UUID,
                                  challengeID: UUID, clientNonce: Data, serverNonce: Data, role: Role) throws -> Data {
        guard clientNonce.count == 32, serverNonce.count == 32 else { throw ProtocolFailure.unauthenticated }
        func bytes(_ id: UUID) -> Data { var tuple = id.uuid; return withUnsafeBytes(of: &tuple) { Data($0) } }
        let fields = [Data(purpose.rawValue.utf8), bytes(pairID), bytes(initiator), bytes(responder),
                      bytes(challengeID), clientNonce, serverNonce, Data(role.rawValue.utf8)]
        var result = Data("wlcap-auth-v1".utf8)
        for field in fields {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }; result.append(field)
        }
        return result
    }
    public static func sign(_ transcript: Data, key: Data) throws -> Data {
        guard key.count == 32 else { throw ProtocolFailure.unauthenticated }
        return Data(HMAC<SHA256>.authenticationCode(for: transcript, using: SymmetricKey(data: key)))
    }
    public static func verify(_ proof: Data, transcript: Data, key: Data) -> Bool {
        guard proof.count == 32, key.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: transcript, using: SymmetricKey(data: key))
    }
}

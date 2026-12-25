import Crypto
import Foundation

/// An Ed25519 signature that carries its public key, as `ed25519:<key hex>:<signature hex>`.
/// This is the text of a Portable Memory bundle's `manifest.sig`.
package enum DetachedSignature {
    /// A new private key, as its 32 raw bytes.
    package static func makeKey() -> Data {
        Curve25519.Signing.PrivateKey().rawRepresentation
    }

    package static func publicKey(of key: Data) throws -> String {
        try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation.hexString
    }

    package static func sign(_ data: Data, key: Data) throws -> String {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: key)
        return "ed25519:\(key.publicKey.rawRepresentation.hexString):\(try key.signature(for: data).hexString)"
    }

    /// The hex public key that signed `data`, or `nil` when `token` is not its signature. Says
    /// who holds the key only to someone who knew the key before.
    package static func signer(of data: Data, token: String) -> String? {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").map(String.init)
        guard parts.count == 3, parts[0] == "ed25519",
              let raw = Data(hexString: parts[1]), let signature = Data(hexString: parts[2]),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: data) else { return nil }
        return raw.hexString
    }
}

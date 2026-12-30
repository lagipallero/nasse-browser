import CommonCrypto
import CryptoKit
import Foundation

/// What is encrypted in a settings file: the VPN config, which can hold a private key, and the
/// usernames and passwords, if they were included.
struct SettingsSecrets: Codable, Equatable {
    struct Login: Codable, Equatable {
        var username = ""
        var password = ""
        /// Of the VPN's private key.
        var keyPassword: String?
    }

    var vpnName: String?
    var vpnConfig: String?

    /// Only for the parts that are in the file.
    var server: Login?
    var vpn: Login?
    var dsm: Login?

    var hasLogins: Bool { server != nil || vpn != nil || dsm != nil }
    var isEmpty: Bool { vpnConfig == nil && !hasLogins }

    /// Encrypted with a password: AES-256-GCM, with a key made with PBKDF2.
    struct Encrypted: Equatable {
        var salt: Data
        var rounds: Int
        var data: Data

        var json: [String: Any] {
            ["encryption": "AES-256-GCM, PBKDF2-SHA256", "rounds": rounds,
             "salt": salt.base64EncodedString(), "data": data.base64EncodedString()]
        }

        init(salt: Data, rounds: Int, data: Data) {
            self.salt = salt
            self.rounds = rounds
            self.data = data
        }

        init?(json: Any) {
            guard let o = json as? [String: Any], let rounds = o["rounds"] as? Int, (100_000...5_000_000).contains(rounds),
                  let salt = (o["salt"] as? String).flatMap({ Data(base64Encoded: $0) }), salt.count >= 16,
                  let data = (o["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
            self.init(salt: salt, rounds: rounds, data: data)
        }
    }

    /// `addresses`: where the logins are for. They only open together with the same ones, so a file
    /// that was changed to point somewhere else doesn't get them sent there.
    func encrypted(password: String, addresses: Data) throws -> Encrypted {
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let rounds = 600_000
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: Self.key(password, salt: salt, rounds: rounds), authenticating: addresses)
        return Encrypted(salt: salt, rounds: rounds, data: box.combined!)      // (nil only with an unusual nonce)
    }

    init(_ e: Encrypted, password: String, addresses: Data) throws {
        do {
            let box = try AES.GCM.SealedBox(combined: e.data)
            let data = try AES.GCM.open(box, using: Self.key(password, salt: e.salt, rounds: e.rounds), authenticating: addresses)
            self = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw SettingsFileError("The password is wrong, or the file has been changed.")
        }
    }

    init() {}

    private static func key(_ password: String, salt: Data, rounds: Int) throws -> SymmetricKey {
        // (The same letters can be typed as different characters: ä, or a and ¨.)
        let password = Array(password.precomposedStringWithCanonicalMapping.utf8CString)
        var key = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count - 1, [UInt8](salt), salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &key, key.count)
        guard status == kCCSuccess else { throw SettingsFileError("The settings couldn’t be encrypted.") }
        return SymmetricKey(data: key)
    }
}

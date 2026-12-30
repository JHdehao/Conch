import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
import CryptoKit
import Security
#endif

/// The primitives RSA-AES (RFB security types 5 and 129, as in TigerVNC / RealVNC / neatvnc)
/// needs. Behind a protocol so the protocol code runs in the Linux test harness too.
protocol RFBCryptoProvider: Sendable {
    func random(_ count: Int) throws -> [UInt8]
    func sha1(_ data: [UInt8]) -> [UInt8]
    func sha256(_ data: [UInt8]) -> [UInt8]
    /// This client's RSA key pair.
    func rsaKeyPair() throws -> RFBRSAKeyPair
    /// RSAES-PKCS1-v1_5 with a public key given as big-endian modulus and exponent.
    func rsaEncrypt(modulus: [UInt8], exponent: [UInt8], _ data: [UInt8]) throws -> [UInt8]
    /// One AES block, encrypted.
    func aesBlock(key: [UInt8], _ block: [UInt8]) -> [UInt8]
    /// The last block of AES-CBC with a zero IV over `data` (a multiple of 16 bytes).
    func aesCBCMAC(key: [UInt8], _ data: [UInt8]) -> [UInt8]
    /// AES-CTR with a 128-bit big-endian counter starting at `iv`.
    func aesCTR(key: [UInt8], iv: [UInt8], _ data: [UInt8]) -> [UInt8]
}

struct RFBRSAKeyPair: @unchecked Sendable {
    var bits: Int
    var modulus: [UInt8]
    var exponent: [UInt8]
    /// RSAES-PKCS1-v1_5 decryption with the private key.
    var decrypt: ([UInt8]) throws -> [UInt8]
}

struct RFBCryptoError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// AES-EAX (Bellare, Rogaway, Wagner) with RFB's per-message nonce: a 128-bit little-endian
/// counter from zero, one per direction.
struct RFBEAX {
    private let key: [UInt8]
    private let crypto: RFBCryptoProvider
    private let k1: [UInt8]
    private let k2: [UInt8]
    private var low: UInt64 = 0
    private var high: UInt64 = 0

    init(key: [UInt8], crypto: RFBCryptoProvider) {
        self.key = key
        self.crypto = crypto
        let l = crypto.aesBlock(key: key, [UInt8](repeating: 0, count: 16))
        k1 = Self.double(l)
        k2 = Self.double(k1)
    }

    private static func double(_ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { out[i] = block[i] << 1 | (i < 15 ? block[i + 1] >> 7 : 0) }
        if block[0] & 0x80 != 0 { out[15] ^= 0x87 }
        return out
    }

    /// OMAC^t: CMAC over the block [t] followed by `data`.
    private func omac(_ t: UInt8, _ data: [UInt8]) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 15)
        message.append(t)
        message.append(contentsOf: data)
        let tweak: [UInt8]
        if message.count % 16 == 0 {
            tweak = k1
        } else {
            message.append(0x80)
            message.append(contentsOf: [UInt8](repeating: 0, count: (16 - message.count % 16) % 16))
            tweak = k2
        }
        let last = message.count - 16
        for i in 0..<16 { message[last + i] ^= tweak[i] }
        return crypto.aesCBCMAC(key: key, message)
    }

    private mutating func nextNonce() -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            nonce[i] = UInt8(truncatingIfNeeded: low >> (8 * UInt64(i)))
            nonce[8 + i] = UInt8(truncatingIfNeeded: high >> (8 * UInt64(i)))
        }
        low &+= 1
        if low == 0 { high &+= 1 }
        return nonce
    }

    mutating func seal(_ plain: [UInt8], header: [UInt8]) -> (cipher: [UInt8], tag: [UInt8]) {
        let n = omac(0, nextNonce())
        let h = omac(1, header)
        let cipher = crypto.aesCTR(key: key, iv: n, plain)
        let c = omac(2, cipher)
        return (cipher, (0..<16).map { n[$0] ^ h[$0] ^ c[$0] })
    }

    mutating func open(_ cipher: [UInt8], header: [UInt8], tag: [UInt8]) throws -> [UInt8] {
        let n = omac(0, nextNonce())
        let h = omac(1, header)
        let c = omac(2, cipher)
        var difference: UInt8 = 0
        for i in 0..<16 { difference |= tag[i] ^ n[i] ^ h[i] ^ c[i] }
        guard difference == 0 else { throw RFBError.protocolViolation("RSA-AES message authentication") }
        return crypto.aesCTR(key: key, iv: n, cipher)
    }
}

#if canImport(CommonCrypto)
/// Security.framework RSA, CommonCrypto AES, CryptoKit hashes.
struct RFBAppleCrypto: RFBCryptoProvider {
    func random(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw RFBCryptoError(String(localized: "生成随机数失败（\(status)）。"))
        }
        return bytes
    }

    func sha1(_ data: [UInt8]) -> [UInt8] { Array(Insecure.SHA1.hash(data: data)) }
    func sha256(_ data: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: data)) }

    /// Generated once per launch: 2048-bit keys take a moment to make.
    private static let keyPair = Result { () throws -> RFBRSAKeyPair in
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let (modulus, exponent) = DER.rsaPublicKey(Array(der)) else {
            throw RFBCryptoError(String(localized: "生成 RSA 密钥失败。"))
        }
        let length = 256
        return RFBRSAKeyPair(
            bits: 2048, modulus: DER.pad(modulus, to: length), exponent: DER.pad(exponent, to: length),
            decrypt: { cipher in
                var error: Unmanaged<CFError>?
                guard let plain = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionPKCS1, Data(cipher) as CFData, &error) as Data? else {
                    throw RFBCryptoError("RSA decrypt")
                }
                return Array(plain)
            }
        )
    }

    func rsaKeyPair() throws -> RFBRSAKeyPair { try Self.keyPair.get() }

    func rsaEncrypt(modulus: [UInt8], exponent: [UInt8], _ data: [UInt8]) throws -> [UInt8] {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(Data(DER.rsaPublicKey(modulus: modulus, exponent: exponent)) as CFData,
                                             attributes as CFDictionary, &error),
              let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, Data(data) as CFData, &error) as Data? else {
            throw RFBCryptoError(String(localized: "服务器的 RSA 公钥无效。"))
        }
        return Array(cipher)
    }

    func aesBlock(key: [UInt8], _ block: [UInt8]) -> [UInt8] {
        crypt(key: key, block, mode: CCMode(kCCModeECB), iv: nil)
    }

    func aesCBCMAC(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        Array(crypt(key: key, data, mode: CCMode(kCCModeCBC), iv: [UInt8](repeating: 0, count: 16)).suffix(16))
    }

    func aesCTR(key: [UInt8], iv: [UInt8], _ data: [UInt8]) -> [UInt8] {
        crypt(key: key, data, mode: CCMode(kCCModeCTR), iv: iv)
    }

    private func crypt(key: [UInt8], _ data: [UInt8], mode: CCMode, iv: [UInt8]?) -> [UInt8] {
        var cryptor: CCCryptorRef?
        let options = mode == CCMode(kCCModeCTR) ? CCModeOptions(kCCModeOptionCTR_BE) : 0
        guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), mode, CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                      iv, key, key.count, nil, 0, 0, options, &cryptor) == kCCSuccess, let cryptor else { return [] }
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        _ = CCCryptorUpdate(cryptor, data, data.count, &out, out.count, &moved)
        return out
    }
}
#endif

/// Just enough DER for PKCS#1 RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }.
enum DER {
    static func rsaPublicKey(_ der: [UInt8]) -> (modulus: [UInt8], exponent: [UInt8])? {
        var i = 0
        func length() -> Int? {
            guard i < der.count else { return nil }
            let first = Int(der[i]); i += 1
            guard first & 0x80 != 0 else { return first }
            let count = first & 0x7F
            guard count <= 4, i + count <= der.count else { return nil }
            var value = 0
            for _ in 0..<count { value = value << 8 | Int(der[i]); i += 1 }
            return value
        }
        func integer() -> [UInt8]? {
            guard i < der.count, der[i] == 0x02 else { return nil }
            i += 1
            guard let count = length(), i + count <= der.count else { return nil }
            defer { i += count }
            return Array(der[i..<i + count].drop { $0 == 0 })
        }
        guard der.first == 0x30 else { return nil }
        i = 1
        guard length() != nil, let modulus = integer(), let exponent = integer() else { return nil }
        return (modulus, exponent)
    }

    static func rsaPublicKey(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        func encodeLength(_ count: Int) -> [UInt8] {
            if count < 0x80 { return [UInt8(count)] }
            var bytes: [UInt8] = []
            var value = count
            while value > 0 { bytes.insert(UInt8(value & 0xFF), at: 0); value >>= 8 }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func integer(_ value: [UInt8]) -> [UInt8] {
            var body = Array(value.drop { $0 == 0 })
            if body.isEmpty || body[0] & 0x80 != 0 { body.insert(0, at: 0) }
            return [0x02] + encodeLength(body.count) + body
        }
        let body = integer(modulus) + integer(exponent)
        return [0x30] + encodeLength(body.count) + body
    }

    static func pad(_ value: [UInt8], to length: Int) -> [UInt8] {
        value.count >= length ? Array(value.suffix(length)) : [UInt8](repeating: 0, count: length - value.count) + value
    }
}

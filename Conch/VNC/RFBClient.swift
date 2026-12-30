import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif
import zlib

enum RFBError: LocalizedError, Equatable {
    case closed
    case needsPassword
    case authenticationFailed(String?)
    case unsupportedServer(String)
    case noSupportedSecurity([UInt8])
    case refused(String)
    case protocolViolation(String)

    var errorDescription: String? {
        switch self {
        case .closed:
            String(localized: "连接已中断（网络断开或服务器无响应）。")
        case .needsPassword:
            String(localized: "需要密码。")
        case .authenticationFailed(let reason):
            String(localized: "VNC 密码不对。") + (reason.map { "（\($0)）" } ?? "")
        case .unsupportedServer(let version):
            String(localized: "不是 VNC 服务器，或者版本不支持：\(version)")
        case .noSupportedSecurity(let types):
            String(localized: "服务器要求的认证方式 Conch 还不支持（\(types.map(String.init).joined(separator: ", "))）。请在服务器上改用 VNC 密码认证。")
        case .refused(let reason):
            String(localized: "服务器拒绝了连接：\(reason)")
        case .protocolViolation(let detail):
            String(localized: "VNC 数据有误：\(detail)")
        }
    }
}

/// What the server told us about its screen.
struct RFBServerInfo: Sendable {
    var width: Int
    var height: Int
    var name: String
}

/// A minimal RFB 3.3–3.8 client (RFC 6143): None / VNC password auth, Raw + CopyRect + ZRLE,
/// DesktopSize, and the extended clipboard (UTF-8). `run()` blocks on the calling thread
/// until the link ends; the input methods may be called from any thread.
final class RFBClient: @unchecked Sendable {
    struct Events {
        var connected: (RFBServerInfo) -> Void = { _ in }
        /// A complete update arrived: the whole framebuffer, 32-bit little-endian XRGB.
        var frame: (_ pixels: Data, _ width: Int, _ height: Int) -> Void = { _, _, _ in }
        var cutText: (String) -> Void = { _ in }
    }

    enum Encoding: Int32 {
        case raw = 0
        case copyRect = 1
        case tight = 7
        case zrle = 16
        case desktopSize = -223
        case fence = -312
        case continuousUpdates = -313
        case extendedClipboard = -1063131698 // 0xC0A1E5CE
        /// Tight's JPEG quality 3 of 0–9: a full 1080p screen of text ≈ 235 KB vs ≈ 480 KB at 6 and
        /// ≈ 1.2 MB as ZRLE (TigerVNC, measured), and on a phone screen it looks the same.
        case jpegQuality = -29
        /// Tight's zlib level 2 of 0–9 (TigerVNC's own viewer default).
        case compressLevel = -254
    }

    /// Pointer buttons as TrollVNC maps them: left touches, right is Home, middle is Power.
    struct Buttons: OptionSet, Sendable {
        let rawValue: UInt8
        static let left = Buttons(rawValue: 1)
        static let middle = Buttons(rawValue: 2)
        static let right = Buttons(rawValue: 4)
        static let wheelUp = Buttons(rawValue: 8)
        static let wheelDown = Buttons(rawValue: 16)
        static let wheelLeft = Buttons(rawValue: 32)
        static let wheelRight = Buttons(rawValue: 64)
    }

    private let transport: RFBTransport
    private let username: String
    private let password: String?
    private let events: Events
    /// Bytes as they arrive (for spotting a silent link).
    let input = RFBInput()
    /// What the protocol reads: `input` itself, or its decrypted contents under RSA-AES.
    private var reader: RFBInput
    /// Swapped in by the Linux test harness.
    nonisolated(unsafe) static var crypto: RFBCryptoProvider? = {
        #if canImport(CommonCrypto)
        RFBAppleCrypto()
        #else
        nil
        #endif
    }()

    /// Sends are serialized: under RSA-AES each message takes the next nonce, so the
    /// order they're sealed in must be the order they go out.
    private let sendLock = NSLock()
    private var sealer: RFBEAX?

    private var width = 0
    private var height = 0
    private var pixels: [UInt32] = []
    private var zrle = ZRLEDecoder()
    private var tight = TightDecoder()
    /// The server pushes updates as they happen (TigerVNC's ContinuousUpdates), so the
    /// viewer doesn't wait a round trip for each one. Only touched on the reading thread.
    private var continuousUpdates = false
    /// The framebuffer has changed since the last snapshot handed to `events.frame`.
    private var frameDirty = false
    private var lastFrame = Date.distantPast
    /// The server speaks the extended clipboard (so it takes UTF-8).
    private let flagLock = NSLock()
    private var _extendedClipboard = false
    private var extendedClipboard: Bool {
        get { flagLock.lock(); defer { flagLock.unlock() }; return _extendedClipboard }
        set { flagLock.lock(); _extendedClipboard = newValue; flagLock.unlock() }
    }

    init(transport: RFBTransport, username: String = "", password: String?, events: Events) {
        self.transport = transport
        self.username = username
        self.password = password
        self.events = events
        reader = input
    }

    func close() {
        transport.close()
        input.finish(nil)
        reader.finish(nil)
    }

    private func send(_ data: Data) {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard var sealer else { return transport.send(data) }
        var framed = Data()
        var offset = 0
        // neatvnc reads at most 8 KiB per message (header and tag included).
        repeat {
            let chunk = Array(data[data.startIndex + offset..<data.startIndex + min(offset + 4096, data.count)])
            let header = [UInt8(chunk.count >> 8), UInt8(chunk.count & 0xFF)]
            let (cipher, tag) = sealer.seal(chunk, header: header)
            framed.append(contentsOf: header)
            framed.append(contentsOf: cipher)
            framed.append(contentsOf: tag)
            offset += chunk.count
        } while offset < data.count
        self.sealer = sealer
        transport.send(framed)
    }

    // MARK: Session

    func run() throws {
        transport.start(input: input)
        defer { transport.close() }
        try handshake()
        while true {
            let type = try reader.u8()
            switch type {
            case 0: try framebufferUpdate()
            case 1: // SetColourMapEntries: we asked for true colour, so just skip it.
                try reader.skip(1 + 2)
                try reader.skip(Int(try reader.u16()) * 6)
            case 2: break // Bell
            case 3: try serverCutText()
            case 150: endOfContinuousUpdates()
            case 248: try fence()
            default: throw RFBError.protocolViolation("message type \(type)")
            }
            // Continuous updates can come hundreds a second: while the next message is
            // already here, skip snapshotting the whole screen, but show one at least
            // every 1/30 s so a slow burst doesn't hold the picture back.
            if frameDirty, !(reader.hasUnread || input.hasUnread) || Date().timeIntervalSince(lastFrame) > 1.0 / 30 {
                frameDirty = false
                lastFrame = Date()
                let snapshot = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
                events.frame(snapshot, width, height)
            }
        }
    }

    private func handshake() throws {
        let banner = String(decoding: try reader.bytes(12), as: UTF8.self)
        guard banner.hasPrefix("RFB "), let major = Int(banner.dropFirst(4).prefix(3)),
              let minor = Int(banner.dropFirst(8).prefix(3)), major >= 3 else {
            throw RFBError.unsupportedServer(banner.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let version = major > 3 || minor >= 8 ? 8 : minor >= 7 ? 7 : 3
        send(Data("RFB 003.00\(version)\n".utf8))

        let security: UInt8
        if version == 3 {
            let type = try reader.u32()
            if type == 0 { throw RFBError.refused(try reason()) }
            guard type == 1 || type == 2 else { throw RFBError.noSupportedSecurity([UInt8(clamping: type)]) }
            security = UInt8(type)
        } else {
            let count = Int(try reader.u8())
            if count == 0 { throw RFBError.refused(try reason()) }
            let types = try reader.bytes(count)
            // No password needed, then the encrypted kinds, then the classic VNC password.
            let rsaAES = Self.crypto == nil ? [] : [Self.rsaAES256, Self.rsaAES128]
            guard let choice = ([1] + rsaAES + [2]).first(where: types.contains) else {
                throw RFBError.noSupportedSecurity(types)
            }
            security = choice
            if security != 1, password == nil { throw RFBError.needsPassword }
            send(Data([security]))
        }

        if security == Self.rsaAES256 || security == Self.rsaAES128 {
            try rsaAES(wide: security == Self.rsaAES256)
        }

        if security == 2 {
            guard let password else { throw RFBError.needsPassword }
            let challenge = try reader.bytes(16)
            send(Data(Self.vncAuthResponse(challenge: challenge, password: password)))
        }
        if security != 1 || version == 8 {
            if try reader.u32() != 0 {
                throw RFBError.authenticationFailed(version == 8 ? try? reason() : nil)
            }
        }

        send(Data([1])) // ClientInit: share the desktop with other viewers
        let w = Int(try reader.u16()), h = Int(try reader.u16())
        try reader.skip(16) // the server's pixel format; we set our own below
        let nameLength = Int(try reader.u32())
        let name = String(decoding: try reader.bytes(min(nameLength, 1 << 16)), as: UTF8.self)
        if nameLength > 1 << 16 { try reader.skip(nameLength - (1 << 16)) }
        try resize(w, h)
        events.connected(RFBServerInfo(width: w, height: h, name: name))

        // 32 bpp, depth 24, little-endian true colour, red/green/blue in bits 16/8/0.
        var message = Data([0, 0, 0, 0, 32, 24, 0, 1])
        message.append(u16: 255); message.append(u16: 255); message.append(u16: 255)
        message.append(contentsOf: [16, 8, 0, 0, 0, 0])
        send(message)

        let encodings: [Encoding] = [.tight, .zrle, .copyRect, .raw, .desktopSize, .extendedClipboard,
                                     .continuousUpdates, .fence, .jpegQuality, .compressLevel]
        var set = Data([2, 0])
        set.append(u16: UInt16(encodings.count))
        for encoding in encodings { set.append(u32: UInt32(bitPattern: encoding.rawValue)) }
        send(set)
        requestUpdate(incremental: false)
    }

    // MARK: RSA-AES

    static let rsaAES128: UInt8 = 5
    static let rsaAES256: UInt8 = 129

    /// RSA-AES (TigerVNC's RA2 / RA2_256): swap RSA keys, each side sends a random value
    /// under the other's key, both derive session keys, and from then on everything is
    /// AES-EAX framed. Ends after sending the credentials; the security result follows.
    private func rsaAES(wide: Bool) throws {
        guard let crypto = Self.crypto, let password else { throw RFBError.needsPassword }
        let hash: ([UInt8]) -> [UInt8] = wide ? crypto.sha256 : crypto.sha1
        let randomLength = wide ? 32 : 16

        let serverBits = Int(try reader.u32())
        let serverLength = (serverBits + 7) / 8
        guard (64...2048).contains(serverLength) else { throw RFBError.protocolViolation("RSA key of \(serverBits) bits") }
        let serverModulus = try reader.bytes(serverLength)
        let serverExponent = try reader.bytes(serverLength)

        let mine = try crypto.rsaKeyPair()
        var publicKey = Data()
        publicKey.append(u32: UInt32(mine.bits))
        publicKey.append(contentsOf: mine.modulus)
        publicKey.append(contentsOf: mine.exponent)
        send(publicKey)

        let challengeLength = Int(try reader.u16())
        let serverRandom = try mine.decrypt(try reader.bytes(challengeLength))
        guard serverRandom.count == randomLength else { throw RFBError.protocolViolation("RSA-AES challenge") }
        let clientRandom = try crypto.random(randomLength)
        let encrypted = DER.pad(try crypto.rsaEncrypt(modulus: serverModulus, exponent: serverExponent, clientRandom), to: serverLength)
        var response = Data()
        response.append(u16: UInt16(encrypted.count))
        response.append(contentsOf: encrypted)
        send(response)

        let keyLength = wide ? 32 : 16
        let clientKey = Array(hash(serverRandom + clientRandom).prefix(keyLength))
        let serverKey = Array(hash(clientRandom + serverRandom).prefix(keyLength))
        startEncryption(sending: clientKey, receiving: serverKey, crypto: crypto)

        func bits(_ value: Int) -> [UInt8] { [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
        let serverPart = bits(serverLength * 8) + serverModulus + serverExponent
        let clientPart = bits(mine.modulus.count * 8) + mine.modulus + mine.exponent
        let serverHash = try reader.bytes(wide ? 32 : 20)
        guard serverHash == hash(serverPart + clientPart) else {
            throw RFBError.protocolViolation(String(localized: "服务器的 RSA-AES 校验不一致（可能被中间人篡改）"))
        }
        send(Data(hash(clientPart + serverPart)))

        // 1: username and password; 2: password only. The username length goes out either
        // way (zero for 2): TigerVNC's server always reads it, as its own viewer sends it.
        let subtype = try reader.u8()
        var credentials = Data()
        let user = subtype == 1 ? Array(username.utf8.prefix(255)) : []
        let secret = Array(password.utf8.prefix(255))
        credentials.append(UInt8(user.count))
        credentials.append(contentsOf: user)
        credentials.append(UInt8(secret.count))
        credentials.append(contentsOf: secret)
        send(credentials)
    }

    /// From here on, outgoing messages are sealed and incoming ones are opened on a
    /// thread of their own, which feeds the plaintext to `reader`.
    private func startEncryption(sending: [UInt8], receiving: [UInt8], crypto: RFBCryptoProvider) {
        sendLock.lock()
        sealer = RFBEAX(key: sending, crypto: crypto)
        sendLock.unlock()
        let raw = input, plain = RFBInput()
        reader = plain
        let thread = Thread {
            var opener = RFBEAX(key: receiving, crypto: crypto)
            do {
                while true {
                    let header = try raw.bytes(2)
                    let length = Int(header[0]) << 8 | Int(header[1])
                    let cipher = try raw.bytes(length)
                    let tag = try raw.bytes(16)
                    plain.feed(Data(try opener.open(cipher, header: header, tag: tag)))
                }
            } catch {
                plain.finish(error)
            }
        }
        thread.name = "Conch VNC decrypt"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func reason() throws -> String {
        let length = Int(try reader.u32())
        return String(decoding: try reader.bytes(min(length, 4096)), as: UTF8.self)
    }

    /// The VNC password scheme: DES-encrypt the challenge with the password (first 8 bytes,
    /// zero padded) as key, each key byte bit-reversed.
    static func vncAuthResponse(challenge: [UInt8], password: String) -> [UInt8] {
        var key = Array(password.utf8.prefix(8))
        key += [UInt8](repeating: 0, count: 8 - key.count)
        key = key.map { byte in
            var reversed: UInt8 = 0
            for bit in 0..<8 where byte & (1 << bit) != 0 { reversed |= 0x80 >> bit }
            return reversed
        }
        return desECB(key: key, data: challenge)
    }

    #if canImport(CommonCrypto)
    private static func desECB(key: [UInt8], data: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                    key, key.count, nil, data, data.count, &output, output.count, &moved)
        return output
    }
    #else
    /// Off Apple platforms (the Linux test harness) the DES step is supplied from outside.
    nonisolated(unsafe) static var desECBProvider: (([UInt8], [UInt8]) -> [UInt8])?
    private static func desECB(key: [UInt8], data: [UInt8]) -> [UInt8] {
        desECBProvider?(key, data) ?? data
    }
    #endif

    // MARK: Framebuffer

    private func resize(_ w: Int, _ h: Int) throws {
        guard w > 0, h > 0, w <= 16384, h <= 16384, w * h <= 67_108_864 else {
            throw RFBError.protocolViolation("framebuffer size \(w)×\(h)")
        }
        width = w
        height = h
        pixels = [UInt32](repeating: 0xFF00_0000, count: w * h)
    }

    private func framebufferUpdate() throws {
        try reader.skip(1)
        let count = Int(try reader.u16())
        var resized = false
        for _ in 0..<count {
            let x = Int(try reader.u16()), y = Int(try reader.u16())
            let w = Int(try reader.u16()), h = Int(try reader.u16())
            let encoding = try reader.s32()
            if encoding == Encoding.desktopSize.rawValue {
                try resize(w, h)
                resized = true
                continue
            }
            guard x + w <= width, y + h <= height else {
                throw RFBError.protocolViolation("rectangle \(x),\(y) \(w)×\(h) outside \(width)×\(height)")
            }
            switch encoding {
            case Encoding.raw.rawValue: try raw(x, y, w, h)
            case Encoding.copyRect.rawValue: try copyRect(x, y, w, h)
            case Encoding.tight.rawValue:
                try pixels.withUnsafeMutableBufferPointer { buffer in
                    try tight.decode(reader, into: buffer.baseAddress!, stride: width, x: x, y: y, w: w, h: h)
                }
            case Encoding.zrle.rawValue:
                let length = Int(try reader.u32())
                guard length <= 64 * 1024 * 1024 else {
                    throw RFBError.protocolViolation("ZRLE length \(length)")
                }
                let compressed = try reader.bytes(length)
                try pixels.withUnsafeMutableBufferPointer { buffer in
                    try zrle.decode(compressed, into: buffer.baseAddress!, stride: width, x: x, y: y, w: w, h: h)
                }
            default:
                throw RFBError.protocolViolation("encoding \(encoding)")
            }
        }
        if resized {
            if continuousUpdates { enableContinuousUpdates() }
            requestUpdate(incremental: false)
        } else if !continuousUpdates {
            requestUpdate(incremental: true)
        }
        frameDirty = true
    }

    private func raw(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        for row in 0..<h {
            try reader.read(w * 4) { bytes in
                pixels.withUnsafeMutableBufferPointer { buffer in
                    let start = buffer.baseAddress! + (y + row) * width + x
                    UnsafeMutableRawPointer(start).copyMemory(from: bytes.baseAddress!, byteCount: w * 4)
                }
            }
        }
    }

    private func copyRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        let sx = Int(try reader.u16()), sy = Int(try reader.u16())
        guard sx + w <= width, sy + h <= height else { throw RFBError.protocolViolation("copy source outside the screen") }
        // Rows in an order that never overwrites a source row before it's copied.
        let rows = sy < y ? Array((0..<h).reversed()) : Array(0..<h)
        pixels.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            for row in rows {
                (base + (y + row) * width + x).update(from: base + (sy + row) * width + sx, count: w)
            }
        }
    }

    // MARK: Clipboard

    private static let clipText: UInt32 = 1
    private static let clipCaps: UInt32 = 1 << 24, clipRequest: UInt32 = 1 << 25, clipPeek: UInt32 = 1 << 26
    private static let clipNotify: UInt32 = 1 << 27, clipProvide: UInt32 = 1 << 28

    private func serverCutText() throws {
        try reader.skip(3)
        let length = try reader.s32()
        guard length < 0 else {
            let text = String(decoding: try reader.bytes(min(Int(length), 1 << 20)), as: UTF8.self)
            if length > 1 << 20 { try reader.skip(Int(length) - (1 << 20)) }
            events.cutText(text)
            return
        }
        // Extended clipboard: a flags word, then either capabilities or zlib-compressed data.
        let size = Int(-Int64(length))
        guard size >= 4, size <= 16 * 1024 * 1024 else { throw RFBError.protocolViolation("clipboard message") }
        let payload = try reader.bytes(size)
        let flags = UInt32(payload[0]) << 24 | UInt32(payload[1]) << 16 | UInt32(payload[2]) << 8 | UInt32(payload[3])
        if flags & Self.clipCaps != 0 {
            extendedClipboard = true
            // Our capabilities: text only, and we answer requests / take notifications and data.
            var caps = Data()
            caps.append(u32: Self.clipCaps | Self.clipRequest | Self.clipPeek | Self.clipNotify | Self.clipProvide | Self.clipText)
            caps.append(u32: 1 << 20)
            sendExtendedClipboard(caps)
        } else if flags & Self.clipProvide != 0, flags & Self.clipText != 0,
                  let data = Self.inflate(Array(payload[4...])), data.count >= 4 {
            let textLength = Int(UInt32(data[0]) << 24 | UInt32(data[1]) << 16 | UInt32(data[2]) << 8 | UInt32(data[3]))
            let bytes = data[4..<min(data.count, 4 + textLength)].prefix { $0 != 0 }
            events.cutText(String(decoding: bytes, as: UTF8.self))
        } else if flags & Self.clipNotify != 0, flags & Self.clipText != 0 {
            // The server's clipboard changed; ask for it.
            var request = Data()
            request.append(u32: Self.clipRequest | Self.clipText)
            sendExtendedClipboard(request)
        }
    }

    private func sendExtendedClipboard(_ payload: Data) {
        var message = Data([6, 0, 0, 0])
        message.append(u32: UInt32(bitPattern: -Int32(payload.count)))
        message.append(payload)
        send(message)
    }

    /// Puts `text` on the server's clipboard (UTF-8 when the server speaks the extended
    /// clipboard, else Latin-1). Returns whether it could be sent faithfully.
    @discardableResult
    func sendClipboard(_ text: String) -> Bool {
        if extendedClipboard, let compressed = Self.deflate(Self.clipPayload(text)) {
            var payload = Data()
            payload.append(u32: Self.clipProvide | Self.clipText)
            payload.append(compressed)
            sendExtendedClipboard(payload)
            return true
        }
        guard let latin1 = text.data(using: .isoLatin1) else { return false }
        var message = Data([6, 0, 0, 0])
        message.append(u32: UInt32(latin1.count))
        message.append(latin1)
        send(message)
        return true
    }

    private static func clipPayload(_ text: String) -> Data {
        let utf8 = Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8) + Data([0])
        var data = Data()
        data.append(u32: UInt32(utf8.count))
        data.append(utf8)
        return data
    }

    private static func deflate(_ data: Data) -> Data? {
        var length = compressBound(uLong(data.count))
        var output = [UInt8](repeating: 0, count: Int(length))
        let status = data.withUnsafeBytes { compress(&output, &length, $0.bindMemory(to: Bytef.self).baseAddress, uLong(data.count)) }
        return status == Z_OK ? Data(output[..<Int(length)]) : nil
    }

    private static func inflate(_ data: [UInt8]) -> [UInt8]? {
        var stream = ZStream()
        defer { stream.end() }
        return try? stream.inflate(data, maxOutput: 16 * 1024 * 1024)
    }

    // MARK: Continuous updates

    /// TigerVNC sends this once when it sees we can take continuous updates (and again if
    /// it ever stops them): switch them on for the whole screen, or fall back to asking.
    private func endOfContinuousUpdates() {
        if continuousUpdates {
            continuousUpdates = false
            requestUpdate(incremental: true)
        } else {
            continuousUpdates = true
            enableContinuousUpdates()
        }
    }

    private func enableContinuousUpdates() {
        var message = Data([150, 1])
        message.append(u16: 0); message.append(u16: 0)
        message.append(u16: UInt16(clamping: width)); message.append(u16: UInt16(clamping: height))
        send(message)
    }

    /// The server times round trips with fences to pace what it sends (so a slow link
    /// doesn't pile up seconds of frames). Messages are handled in order, so echoing at
    /// once satisfies every block/sync flag.
    private func fence() throws {
        try reader.skip(3)
        let flags = try reader.u32()
        let payload = try reader.bytes(Int(try reader.u8()))
        guard flags & 0x8000_0000 != 0 else { return }
        var message = Data([248, 0, 0, 0])
        message.append(u32: flags & 0b111) // BlockBefore | BlockAfter | SyncNext, request cleared
        message.append(UInt8(payload.count))
        message.append(contentsOf: payload)
        send(message)
    }

    // MARK: Input

    func requestUpdate(incremental: Bool) {
        var message = Data([3, incremental ? 1 : 0])
        message.append(u16: 0); message.append(u16: 0)
        message.append(u16: UInt16(clamping: width)); message.append(u16: UInt16(clamping: height))
        send(message)
    }

    func pointer(x: Int, y: Int, buttons: Buttons) {
        var message = Data([5, buttons.rawValue])
        message.append(u16: UInt16(clamping: max(x, 0)))
        message.append(u16: UInt16(clamping: max(y, 0)))
        send(message)
    }

    func key(_ keysym: UInt32, down: Bool) {
        var message = Data([4, down ? 1 : 0, 0, 0])
        message.append(u32: keysym)
        send(message)
    }

    /// Presses and releases a key, holding `modifiers` around it.
    func tap(_ keysym: UInt32, modifiers: [UInt32] = []) {
        modifiers.forEach { key($0, down: true) }
        key(keysym, down: true)
        key(keysym, down: false)
        modifiers.reversed().forEach { key($0, down: false) }
    }
}

// MARK: - Tight

/// Tight (as TigerVNC sends it) for our pixel format: a TPIXEL is 3 bytes R, G, B.
/// Four zlib streams last the whole connection; JPEG covers photo-like areas.
struct TightDecoder {
    private var streams = [ZStream](repeating: ZStream(), count: 4)

    /// Off Apple platforms (the Linux test harness): JPEG bytes → width, height, RGB triples.
    nonisolated(unsafe) static var jpegProvider: ((Data) -> (Int, Int, [UInt8])?)?

    mutating func decode(_ reader: RFBInput, into fb: UnsafeMutablePointer<UInt32>, stride: Int,
                         x: Int, y: Int, w: Int, h: Int) throws {
        var control = try reader.u8()
        for i in 0..<4 {
            if control & 1 != 0 { streams[i].end() }
            control >>= 1
        }
        let origin = fb + y * stride + x
        switch control {
        case 8: // fill
            let color = Self.pixel(try reader.bytes(3), 0)
            for row in 0..<h { (origin + row * stride).update(repeating: color, count: w) }
            return
        case 9:
            let data = Data(try reader.bytes(try Self.compactLength(reader)))
            try Self.jpeg(data, into: origin, stride: stride, w: w, h: h)
            return
        case 10...:
            throw RFBError.protocolViolation("Tight subencoding \(control)")
        default:
            break
        }

        var filter: UInt8 = 0 // copy
        var palette: [UInt32] = []
        if control & 4 != 0 {
            filter = try reader.u8()
            switch filter {
            case 0, 2: break
            case 1:
                let count = Int(try reader.u8()) + 1
                let bytes = try reader.bytes(count * 3)
                palette = (0..<count).map { Self.pixel(bytes, $0 * 3) }
            default:
                throw RFBError.protocolViolation("Tight filter \(filter)")
            }
        }
        let rowSize = palette.isEmpty ? w * 3 : palette.count <= 2 ? (w + 7) / 8 : w
        let size = rowSize * h
        var data: [UInt8]
        if size < 12 {
            data = try reader.bytes(size)
        } else {
            let compressed = try reader.bytes(try Self.compactLength(reader))
            data = try streams[Int(control & 3)].inflate(compressed, maxOutput: max(w * h * 4 + 4096, 65536))
            guard data.count >= size else { throw RFBError.protocolViolation("Tight data too short") }
        }

        if !palette.isEmpty {
            for row in 0..<h {
                let line = origin + row * stride, base = row * rowSize
                if palette.count <= 2 {
                    // Two colours: 1 bit per pixel, rows padded to a byte boundary.
                    for col in 0..<w {
                        let bit = Int(data[base + col >> 3] >> (7 - UInt8(col & 7)) & 1)
                        guard bit < palette.count else { throw RFBError.protocolViolation("Tight palette index") }
                        line[col] = palette[bit]
                    }
                } else {
                    // Three to 256 colours: one byte per pixel.
                    for col in 0..<w {
                        let index = Int(data[base + col])
                        guard index < palette.count else { throw RFBError.protocolViolation("Tight palette index") }
                        line[col] = palette[index]
                    }
                }
            }
        } else if filter == 2 {
            // Gradient: each byte adds to left + above − upper-left, clamped.
            var previous = [Int](repeating: 0, count: w * 3), current = previous
            for row in 0..<h {
                let line = origin + row * stride, base = row * rowSize
                for col in 0..<w {
                    for c in 0..<3 {
                        let i = col * 3 + c
                        let estimate = col == 0 ? previous[i] : min(max(previous[i] + current[i - 3] - previous[i - 3], 0), 255)
                        current[i] = (estimate + Int(data[base + i])) & 0xFF
                    }
                    line[col] = 0xFF00_0000 | UInt32(current[col * 3]) << 16 | UInt32(current[col * 3 + 1]) << 8 | UInt32(current[col * 3 + 2])
                }
                swap(&previous, &current)
            }
        } else {
            for row in 0..<h {
                let line = origin + row * stride, base = row * rowSize
                for col in 0..<w { line[col] = Self.pixel(data, base + col * 3) }
            }
        }
    }

    mutating func end() {
        for i in streams.indices { streams[i].end() }
    }

    private static func pixel(_ bytes: [UInt8], _ i: Int) -> UInt32 {
        0xFF00_0000 | UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2])
    }

    /// 1–3 bytes, 7 bits each, low bits first.
    private static func compactLength(_ reader: RFBInput) throws -> Int {
        var length = 0
        for shift in [0, 7, 14] {
            let byte = Int(try reader.u8())
            length |= (shift == 14 ? byte : byte & 0x7F) << shift
            if shift == 14 || byte & 0x80 == 0 { break }
        }
        return length
    }

    private static func jpeg(_ data: Data, into origin: UnsafeMutablePointer<UInt32>, stride: Int, w: Int, h: Int) throws {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: origin, width: w, height: h, bitsPerComponent: 8, bytesPerRow: stride * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { throw RFBError.protocolViolation("Tight JPEG") }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for row in 0..<h {
            let line = origin + row * stride
            for col in 0..<w { line[col] |= 0xFF00_0000 }
        }
        #else
        guard let (jw, jh, rgb) = jpegProvider?(data), jw == w, jh == h, rgb.count >= w * h * 3 else {
            throw RFBError.protocolViolation("Tight JPEG")
        }
        for row in 0..<h {
            let line = origin + row * stride
            for col in 0..<w { line[col] = pixel(rgb, (row * w + col) * 3) }
        }
        #endif
    }
}

// MARK: - ZRLE

/// One zlib stream for the whole connection, as ZRLE requires.
struct ZStream {
    private var stream = z_stream()
    private var started = false

    mutating func inflate(_ input: [UInt8], maxOutput: Int) throws -> [UInt8] {
        if !started {
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw RFBError.protocolViolation("zlib init")
            }
            started = true
        }
        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: min(max(1 << 16, input.count * 2), 1 << 20))
        defer { stream.next_in = nil }
        try input.withUnsafeBufferPointer { inBuffer in
            stream.next_in = UnsafeMutablePointer(mutating: inBuffer.baseAddress)
            stream.avail_in = uInt(inBuffer.count)
            repeat {
                let produced: Int = try chunk.withUnsafeMutableBufferPointer { outBuffer in
                    stream.next_out = outBuffer.baseAddress
                    stream.avail_out = uInt(outBuffer.count)
                    let status = zlib.inflate(&stream, Z_SYNC_FLUSH)
                    guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                        throw RFBError.protocolViolation("zlib \(status)")
                    }
                    return outBuffer.count - Int(stream.avail_out)
                }
                guard output.count + produced <= maxOutput else {
                    throw RFBError.protocolViolation("zlib output limit exceeded")
                }
                output.append(contentsOf: chunk[..<produced])
                if produced == 0 { break }
            } while stream.avail_in > 0 || stream.avail_out == 0
        }
        return output
    }

    mutating func end() {
        if started { inflateEnd(&stream) }
        started = false
    }
}

/// ZRLE (RFC 6143 §7.7.6) for our pixel format: 32 bpp depth 24, so a CPIXEL is 3 bytes.
struct ZRLEDecoder {
    private var stream = ZStream()

    mutating func decode(_ compressed: [UInt8], into fb: UnsafeMutablePointer<UInt32>, stride: Int,
                         x: Int, y: Int, w: Int, h: Int) throws {
        let data = try stream.inflate(compressed, maxOutput: max(w * h * 4 + 4096, 65536))
        try data.withUnsafeBufferPointer { buffer in
            var reader = Reader(base: buffer.baseAddress!, count: buffer.count)
            var palette = [UInt32](repeating: 0, count: 128)
            var ty = 0
            while ty < h {
                let th = min(64, h - ty)
                var tx = 0
                while tx < w {
                    let tw = min(64, w - tx)
                    let origin = fb + (y + ty) * stride + (x + tx)
                    try tile(&reader, &palette, origin, stride, tw, th)
                    tx += 64
                }
                ty += 64
            }
        }
    }

    private func tile(_ r: inout Reader, _ palette: inout [UInt32], _ origin: UnsafeMutablePointer<UInt32>,
                      _ stride: Int, _ w: Int, _ h: Int) throws {
        let sub = Int(try r.u8())
        switch sub {
        case 0: // raw
            for row in 0..<h { for col in 0..<w { origin[row * stride + col] = try r.cpixel() } }
        case 1: // solid
            let color = try r.cpixel()
            for row in 0..<h { (origin + row * stride).update(repeating: color, count: w) }
        case 2...16: // packed palette
            for i in 0..<sub { palette[i] = try r.cpixel() }
            let bits = sub == 2 ? 1 : sub <= 4 ? 2 : 4
            let mask = (1 << bits) - 1
            for row in 0..<h {
                var byte = 0, left = 0
                for col in 0..<w {
                    if left == 0 { byte = Int(try r.u8()); left = 8 }
                    left -= bits
                    let index = (byte >> left) & mask
                    guard index < sub else { throw RFBError.protocolViolation("ZRLE palette index") }
                    origin[row * stride + col] = palette[index]
                }
            }
        case 128: // plain RLE
            var i = 0
            while i < w * h {
                let color = try r.cpixel()
                let run = try r.runLength()
                guard i + run <= w * h else { throw RFBError.protocolViolation("ZRLE run") }
                fill(origin, stride, w, i, run, color)
                i += run
            }
        case 130...255: // palette RLE
            let size = sub - 128
            for i in 0..<size { palette[i] = try r.cpixel() }
            var i = 0
            while i < w * h {
                let value = Int(try r.u8())
                let index = value & 0x7F
                guard index < size else { throw RFBError.protocolViolation("ZRLE palette index") }
                let run = value & 0x80 != 0 ? try r.runLength() : 1
                guard i + run <= w * h else { throw RFBError.protocolViolation("ZRLE run") }
                fill(origin, stride, w, i, run, palette[index])
                i += run
            }
        default:
            throw RFBError.protocolViolation("ZRLE subencoding \(sub)")
        }
    }

    private func fill(_ origin: UnsafeMutablePointer<UInt32>, _ stride: Int, _ w: Int, _ start: Int, _ count: Int, _ color: UInt32) {
        var i = start, left = count
        while left > 0 {
            let row = i / w, col = i % w
            let span = min(left, w - col)
            (origin + row * stride + col).update(repeating: color, count: span)
            i += span
            left -= span
        }
    }

    private struct Reader {
        let base: UnsafePointer<UInt8>
        let count: Int
        var offset = 0

        mutating func u8() throws -> UInt8 {
            guard offset < count else { throw RFBError.protocolViolation("ZRLE data too short") }
            defer { offset += 1 }
            return base[offset]
        }

        mutating func cpixel() throws -> UInt32 {
            guard offset + 3 <= count else { throw RFBError.protocolViolation("ZRLE data too short") }
            defer { offset += 3 }
            return UInt32(base[offset]) | UInt32(base[offset + 1]) << 8 | UInt32(base[offset + 2]) << 16 | 0xFF00_0000
        }

        mutating func runLength() throws -> Int {
            var run = 1
            while true {
                let byte = Int(try u8())
                run += byte
                if byte != 255 { return run }
            }
        }
    }
}

extension Data {
    mutating func append(u16 value: UInt16) {
        append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    mutating func append(u32 value: UInt32) {
        append(contentsOf: [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }
}

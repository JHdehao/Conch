import CoreGraphics
import Foundation
import os
import SwiftUI

private let log = Logger(subsystem: "com.tj.conch", category: "vnc")

/// X11 keysyms the remote screen understands. TrollVNC types printable ASCII and these
/// named keys; anything else (Chinese, emoji, accented letters) goes over the clipboard.
enum VNCKeysym {
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let returnKey: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let shift: UInt32 = 0xFFE1
    static let control: UInt32 = 0xFFE3
    static let alt: UInt32 = 0xFFE9
    static let command: UInt32 = 0xFFEB // Super_L
    static let volumeUp: UInt32 = 0x1008FF13
    static let volumeDown: UInt32 = 0x1008FF11

    /// The keysym that types `scalar` directly, or nil if it has to be pasted.
    static func direct(_ scalar: Unicode.Scalar) -> UInt32? {
        switch scalar {
        case "\n", "\r": returnKey
        case "\t": tab
        case " "..."~": scalar.value
        default: nil
        }
    }
}

/// One remote screen in a tab: connects (through Conch's own Tailscale node when it
/// routes the host, else system networking), keeps the latest frame, and sends touches
/// and typing. Mirrors `TerminalSession`'s states so tabs and overlays treat both alike.
@MainActor
@Observable
final class VNCSession: Identifiable {
    typealias State = TerminalSession.State

    let id = UUID()
    let target: ConnectionTarget
    private(set) var state: State = .idle
    /// Framebuffer size in pixels (zero until connected).
    private(set) var screenSize: CGSize = .zero
    /// Transient link status, shown as a banner (reconnecting, wrong password…).
    private(set) var statusMessage: String?
    private(set) var lastError: String?
    /// The last password attempt was rejected, so the password card says so.
    private(set) var passwordRejected = false
    /// This link goes through the embedded Tailscale node rather than system networking.
    private(set) var viaTailnet = false
    /// The keyboard is up over the screen.
    var isKeyboardShown = false
    /// The picture fills the display: no navigation bar, tabs or status bar.
    var isFullScreen = false
    /// The far end is a phone (TrollVNC): the right button is its Home button and ⌘V pastes.
    /// Otherwise it's a desktop: one finger scrolls (wheel), long press right-clicks or drags, Ctrl+V pastes.
    private(set) var isPhone = false

    /// The newest frame; the screen view also gets each one through `onFrame`.
    @ObservationIgnored private(set) var image: CGImage?
    @ObservationIgnored var onFrame: ((CGImage) -> Void)?

    @ObservationIgnored private var client: RFBClient?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var sessionPassword: String?
    /// Staged password policy for this attempt; only applied to Keychain after auth succeeds.
    @ObservationIgnored private var pendingRemember: Bool?
    @ObservationIgnored private var pendingPassword: String?
    @ObservationIgnored private var userDisconnected = false
    @ObservationIgnored private var hasConnected = false
    /// Bumped per connection attempt, so events from a replaced client are ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let frames = FrameMailbox()
    /// Typing is sent in order with short pauses (paste needs the clipboard to land first).
    @ObservationIgnored private let inputQueue = DispatchQueue(label: "conch.vnc.input")

    init(target: ConnectionTarget) {
        self.target = target
    }

    var title: String { target.title }

    // MARK: Connection

    func connect(password: String? = nil) {
        guard !state.isActive else { return }
        userDisconnected = false
        start(password: password)
    }

    func submitPassword(_ password: String, remember: Bool) {
        sessionPassword = password
        pendingPassword = password
        pendingRemember = remember
        state = .idle
        connect(password: password)
    }

    func disconnect() {
        userDisconnected = true
        reconnectTask?.cancel()
        connectTask?.cancel()
        client?.close()
        client = nil
        generation += 1
        state = .closed
        statusMessage = nil
    }

    /// Called when the app returns to the foreground or the network comes back.
    func checkConnection() {
        switch state {
        case .connected:
            // After a stay in the background the socket can look open but be dead:
            // ask for a full frame and reconnect if nothing comes back.
            guard let client else { return }
            client.requestUpdate(incremental: false)
            let generation = generation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, self.generation == generation, client.input.secondsSinceActivity > 4 else { return }
                client.close()
            }
        case .reconnecting:
            start(password: nil)
        default:
            break
        }
    }

    private func start(password: String?) {
        reconnectTask?.cancel()
        connectTask?.cancel()
        client?.close()
        client = nil
        let password = password ?? sessionPassword ?? Keychain.string(for: target.passwordAccount)
        if case .reconnecting = state {} else { state = .connecting }
        generation += 1
        let generation = generation
        let target = target
        connectTask = Task { [weak self] in
            do {
                let transport: RFBTransport
                let viaTailnet = await Tailscale.shared.routes(target.hostname)
                if viaTailnet {
                    transport = RFBSocketTransport(fd: try await Tailscale.shared.dial(host: target.hostname, port: target.port))
                } else {
                    transport = try await RFBNetworkTransport.connect(host: target.hostname, port: target.port)
                }
                guard let self, self.generation == generation, !Task.isCancelled else {
                    transport.close()
                    return
                }
                self.viaTailnet = viaTailnet
                self.run(transport, password: password, generation: generation)
            } catch {
                self?.ended(generation, error)
            }
        }
    }

    private func run(_ transport: RFBTransport, password: String?, generation: Int) {
        let frames = frames
        var events = RFBClient.Events()
        events.connected = { [weak self] info in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.connected(generation, info) }
            }
        }
        events.frame = { [weak self] pixels, width, height in
            guard let image = Self.makeImage(pixels, width, height), frames.put(image) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let image = frames.take() else { return }
                    self?.show(image, generation)
                }
            }
        }
        let client = RFBClient(transport: transport, username: target.username, password: password, events: events)
        self.client = client
        let thread = Thread { [weak self] in
            var failure: Error = RFBError.closed
            do { try client.run() } catch { failure = error }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.ended(generation, failure) }
            }
        }
        thread.name = "Conch VNC"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func connected(_ generation: Int, _ info: RFBServerInfo) {
        guard generation == self.generation else { return }
        state = .connected
        hasConnected = true
        passwordRejected = false
        statusMessage = nil
        lastError = nil
        screenSize = CGSize(width: info.width, height: info.height)
        isPhone = info.name.localizedCaseInsensitiveContains("TrollVNC")
        if let remember = pendingRemember, let password = pendingPassword {
            if remember {
                try? Keychain.set(password, for: target.passwordAccount)
            } else {
                Keychain.delete(target.passwordAccount)
            }
        }
        pendingRemember = nil
        pendingPassword = nil
    }

    private func show(_ image: CGImage, _ generation: Int) {
        guard generation == self.generation else { return }
        self.image = image
        let size = CGSize(width: image.width, height: image.height)
        if size != screenSize { screenSize = size }
        onFrame?(image)
    }

    private func ended(_ generation: Int, _ error: Error) {
        guard generation == self.generation else { return }
        client = nil
        if userDisconnected || error is CancellationError {
            state = .closed
            statusMessage = nil
            return
        }
        switch error as? RFBError {
        case .needsPassword:
            sessionPassword = nil
            pendingPassword = nil
            pendingRemember = nil
            state = .needsPassword
            statusMessage = nil
            return
        case .authenticationFailed:
            // A saved or typed password that's wrong: ask again rather than retrying it.
            sessionPassword = nil
            pendingPassword = nil
            pendingRemember = nil
            Keychain.delete(target.passwordAccount)
            passwordRejected = true
            state = .needsPassword
            statusMessage = nil
            return
        default:
            break
        }
        let message = Self.describe(error)
        lastError = message
        if hasConnected {
            scheduleReconnect()
        } else {
            state = .failed(message)
            statusMessage = nil
        }
    }

    private func scheduleReconnect() {
        let attempt: Int
        if case .reconnecting(let previous) = state { attempt = previous + 1 } else { attempt = 1 }
        state = .reconnecting(attempt: attempt)
        let delay = attempt == 1 ? 0.5 : min(pow(2, Double(attempt - 2)), 30)
        statusMessage = String(localized: "连接中断，正在第 \(attempt) 次重连…")
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, case .reconnecting = self.state else { return }
            self.start(password: nil)
        }
    }

    static func describe(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("ECONNREFUSED") || text.contains("Connection refused") {
            return String(localized: "连接被拒绝，请检查端口，以及 VNC 服务是否在运行。")
        }
        return TerminalSession.describe(error)
    }

    nonisolated private static func makeImage(_ pixels: Data, _ width: Int, _ height: Int) -> CGImage? {
        guard width > 0, height > 0, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    // MARK: Input

    private var live: RFBClient? { state == .connected ? client : nil }

    /// A finger touching (or still touching) the screen at `point`, in framebuffer pixels.
    func touch(at point: CGPoint, down: Bool) {
        guard let client = live else { return }
        let x = Int(point.x.rounded()), y = Int(point.y.rounded())
        let buttons: RFBClient.Buttons = down ? .left : []
        inputQueue.async { client.pointer(x: x, y: y, buttons: buttons) }
    }

    func tap(at point: CGPoint) {
        guard let client = live else { return }
        let x = Int(point.x.rounded()), y = Int(point.y.rounded())
        inputQueue.async {
            client.pointer(x: x, y: y, buttons: .left)
            usleep(60_000)
            client.pointer(x: x, y: y, buttons: [])
        }
    }

    /// The remote phone's Home button (TrollVNC maps the right button to it).
    func pressHome() {
        click(.right, at: .zero, hold: 100_000)
    }

    /// A desktop's right click.
    func secondaryClick(at point: CGPoint) {
        click(.right, at: point, hold: 40_000)
    }

    /// Mouse wheel notches at `point`: positive scrolls the content up (wheel up), or with
    /// `horizontal` toward the left edge (wheel left).
    func scroll(at point: CGPoint, notches: Int, horizontal: Bool = false) {
        guard notches != 0 else { return }
        let button: RFBClient.Buttons = horizontal ? (notches > 0 ? .wheelLeft : .wheelRight) : (notches > 0 ? .wheelUp : .wheelDown)
        for _ in 0..<min(abs(notches), 10) { click(button, at: point, hold: 0) }
    }

    private func click(_ button: RFBClient.Buttons, at point: CGPoint, hold: useconds_t) {
        guard let client = live else { return }
        let x = Int(point.x.rounded()), y = Int(point.y.rounded())
        inputQueue.async {
            client.pointer(x: x, y: y, buttons: button)
            if hold > 0 { usleep(hold) }
            client.pointer(x: x, y: y, buttons: [])
        }
    }

    func pressKey(_ keysym: UInt32, modifiers: [UInt32] = []) {
        guard let client = live else { return }
        inputQueue.async { client.tap(keysym, modifiers: modifiers) }
    }

    /// Types `text`: ASCII as key presses, everything else by putting it on the remote
    /// clipboard and pasting it (TrollVNC and wayvnc only type what's on a keyboard).
    /// `modifiers` (latched on the key row) are held around the first character only, the
    /// way the terminal's ctrl works: ctrl, then c, is Ctrl+C.
    func type(_ text: String, modifiers: [UInt32] = []) {
        guard let client = live, !text.isEmpty else { return }
        var text = Substring(text)
        if !modifiers.isEmpty, let first = text.first, first.unicodeScalars.count == 1,
           let keysym = VNCKeysym.direct(first.unicodeScalars.first!) {
            // Ctrl+letter goes out as the plain letter's key.
            let key = modifiers.contains(VNCKeysym.control) && first.isUppercase ? keysym + 0x20 : keysym
            inputQueue.async { client.tap(key, modifiers: modifiers) }
            text = text.dropFirst()
            guard !text.isEmpty else { return }
        }
        let paste = isPhone ? VNCKeysym.command : VNCKeysym.control
        var runs: [(direct: Bool, text: String)] = []
        for character in text {
            let direct = character.unicodeScalars.allSatisfy { VNCKeysym.direct($0) != nil }
            if let last = runs.last, last.direct == direct {
                runs[runs.count - 1].text.append(character)
            } else {
                runs.append((direct, String(character)))
            }
        }
        inputQueue.async {
            for run in runs {
                if run.direct {
                    for scalar in run.text.unicodeScalars { if let keysym = VNCKeysym.direct(scalar) { client.tap(keysym) } }
                } else {
                    guard client.sendClipboard(run.text) else {
                        log.error("VNC: clipboard text cannot be sent faithfully (no extended clipboard and not Latin-1); skipped paste")
                        continue
                    }
                    usleep(150_000)
                    client.tap(0x76, modifiers: [paste])
                    // iOS pastes asynchronously: keys sent sooner land before the pasted text.
                    usleep(300_000)
                }
            }
        }
    }
}

/// Holds at most one undelivered frame, so a slow main thread skips frames instead of
/// queuing them up.
private final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CGImage?

    /// Stores `image`; returns true if the main thread needs waking to take it.
    func put(_ image: CGImage) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasEmpty = pending == nil
        pending = image
        return wasEmpty
    }

    func take() -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        let image = pending
        pending = nil
        return image
    }
}

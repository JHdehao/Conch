import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A remote screen tab: the picture (one finger touches a phone or scrolls a desktop, two
/// fingers zoom and pan), the
/// keyboard, and the same floating cards a terminal pane shows while connecting.
struct VNCView: View {
    let session: VNCSession
    let onClose: () -> Void

    var body: some View {
        ZStack {
            #if os(iOS)
            VNCScreen(session: session, keyboardShown: session.isKeyboardShown, screenSize: session.screenSize)
                .ignoresSafeArea(.container, edges: session.isFullScreen ? .all : .bottom)
            if session.isFullScreen {
                VNCFullScreenControls(session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.opacity)
            }
            #else
            Text("远程屏幕目前只支持 iPhone 和 iPad。")
                .foregroundStyle(.secondary)
            #endif
            VNCOverlay(session: session, onClose: onClose)
        }
    }
}

/// Shows or hides the keyboard that types on the remote screen.
struct VNCKeyboardButton: View {
    let session: VNCSession

    var body: some View {
        Button { session.isKeyboardShown.toggle() } label: {
            Label("键盘", systemImage: session.isKeyboardShown ? "keyboard.chevron.compact.down" : "keyboard")
        }
        .disabled(session.state != .connected && !session.isKeyboardShown)
    }
}

/// A phone's Home button, right in the toolbar: its lock screen asks for it.
struct VNCHomeButton: View {
    let session: VNCSession

    var body: some View {
        if session.isPhone {
            Button { session.pressHome() } label: { Label("主屏幕", systemImage: "circle.circle") }
                .disabled(session.state != .connected)
        }
    }
}

/// In full screen, the few controls left: a small floating bar in the corner.
private struct VNCFullScreenControls: View {
    let session: VNCSession

    var body: some View {
        HStack(spacing: 2) {
            if session.isPhone {
                button("主屏幕", "circle.circle") { session.pressHome() }
            }
            button("键盘", session.isKeyboardShown ? "keyboard.chevron.compact.down" : "keyboard") { session.isKeyboardShown.toggle() }
            button("退出全屏", "arrow.down.right.and.arrow.up.left") {
                withAnimation(.snappy(duration: 0.25)) { session.isFullScreen = false }
            }
        }
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .opacity(0.8)
        .padding(.top, 6)
        .padding(.trailing, 10)
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 38, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel(title)
    }
}

/// The remote screen's connect / disconnect action.
struct VNCMenuItems: View {
    let session: VNCSession

    var body: some View {
        #if os(iOS)
        Button {
            withAnimation(.snappy(duration: 0.25)) { session.isFullScreen = true }
        } label: {
            Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        #endif
        if session.state.isActive {
            Button { session.disconnect() } label: { Label("断开连接", systemImage: "bolt.slash") }
        } else {
            Button { session.connect() } label: { Label("重新连接", systemImage: "arrow.clockwise") }
        }
    }
}

/// Floating cards over the screen while it isn't simply "connected".
struct VNCOverlay: View {
    let session: VNCSession
    let onClose: () -> Void

    var body: some View {
        ZStack {
            if let message = session.statusMessage, session.state.showsBanner {
                StatusBanner(message: message)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            switch session.state {
            case .connecting:
                VNCConnectingCard(session: session)
                    .transition(.opacity)
            case .needsPassword:
                VNCPasswordCard(session: session, onCancel: onClose)
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
            case .failed(let message):
                FailureCard(message: message, onRetry: { session.connect() }, onClose: onClose)
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
            case .closed:
                VNCClosedCard(session: session, onClose: onClose)
                    .transition(.opacity)
            case .idle, .connected, .reconnecting:
                EmptyView()
            }
        }
        .animation(.snappy(duration: 0.22), value: session.state)
        .animation(.snappy(duration: 0.22), value: session.statusMessage)
    }
}

private struct VNCConnectingCard: View {
    let session: VNCSession

    var body: some View {
        OverlayCard {
            ProgressView()
                .controlSize(.regular)
            VStack(spacing: 4) {
                Text("正在连接 \(session.target.title)")
                    .font(.headline)
                Text(verbatim: "\(session.target.hostname):\(session.target.port)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Label("远程屏幕（VNC）", systemImage: "rectangle.on.rectangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct VNCPasswordCard: View {
    let session: VNCSession
    let onCancel: () -> Void
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focused: Bool

    var body: some View {
        OverlayCard {
            Image(systemName: "lock.fill")
                .font(.system(size: 26))
                .foregroundStyle(.tint)
            VStack(spacing: 4) {
                Text(session.passwordRejected ? String(localized: "密码不对，请重新输入") : String(localized: "输入 VNC 密码"))
                    .font(.headline)
                Text(verbatim: "\(session.target.hostname):\(session.target.port)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            SecureField("密码", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)
            Toggle("存入钥匙串", isOn: $remember)
                .font(.callout)
            HStack {
                Button("取消", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("连接", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
            }
        }
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        session.submitPassword(password, remember: remember)
    }
}

private struct VNCClosedCard: View {
    let session: VNCSession
    let onClose: () -> Void

    var body: some View {
        OverlayCard {
            Image(systemName: "rectangle.on.rectangle.slash")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text("已断开").font(.headline)
            HStack {
                Button("关闭", action: onClose)
                Spacer()
                Button("重新连接") { session.connect() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

#if os(iOS)
private struct VNCScreen: UIViewRepresentable {
    let session: VNCSession
    let keyboardShown: Bool
    let screenSize: CGSize

    func makeUIView(context: Context) -> VNCScreenView {
        VNCScreenView(session: session)
    }

    func updateUIView(_ view: VNCScreenView, context: Context) {
        view.setKeyboardShown(keyboardShown)
        view.updateScreenSize(screenSize)
    }
}

/// The picture in a zoomable scroll view. Content coordinates are framebuffer pixels,
/// so a touch's location in `content` is exactly what the server wants.
final class VNCScreenView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let session: VNCSession
    private let scrollView = UIScrollView()
    private let content = UIView()
    private let keyField = VNCKeyField()
    private var contentSize: CGSize = .zero
    private var fitScale: CGFloat = 1
    private var userZoomed = false

    init(session: VNCSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .clear

        scrollView.delegate = self
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.delaysContentTouches = false
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrollView)

        content.layer.magnificationFilter = .linear
        content.layer.minificationFilter = .trilinear
        content.layer.contentsGravity = .resize
        content.layer.shadowColor = UIColor.black.cgColor
        content.layer.shadowOpacity = 0.25
        content.layer.shadowRadius = 12
        scrollView.addSubview(content)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.35
        press.allowableMovement = 8
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.maximumNumberOfTouches = 1
        drag.delegate = self
        for recognizer in [tap, press, drag] as [UIGestureRecognizer] { content.addGestureRecognizer(recognizer) }

        keyField.session = session
        keyField.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        keyField.alpha = 0.01
        keyField.onDismiss = { [weak session] in session?.isKeyboardShown = false }
        addSubview(keyField)

        if let image = session.image { show(image) }
        session.onFrame = { [weak self] image in self?.show(image) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func show(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer.contents = image
        CATransaction.commit()
        updateScreenSize(CGSize(width: image.width, height: image.height))
    }

    func updateScreenSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != contentSize else { return }
        contentSize = size
        scrollView.zoomScale = 1
        content.frame = CGRect(origin: .zero, size: size)
        content.layer.shadowPath = UIBezierPath(rect: content.bounds).cgPath
        scrollView.contentSize = size
        userZoomed = false
        setNeedsLayout()
    }

    func setKeyboardShown(_ shown: Bool) {
        if shown, !keyField.isFirstResponder {
            keyField.becomeFirstResponder()
        } else if !shown, keyField.isFirstResponder {
            keyField.resignFirstResponder()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard contentSize.width > 0, bounds.width > 0, bounds.height > 0 else { return }
        let fit = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
        let wasFit = abs(scrollView.zoomScale - fitScale) < 0.001 || !userZoomed
        fitScale = fit
        scrollView.minimumZoomScale = fit
        scrollView.maximumZoomScale = max(fit * 6, 3)
        if wasFit {
            scrollView.zoomScale = fit
        } else if scrollView.zoomScale < fit {
            scrollView.zoomScale = fit
        }
        centerContent()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        userZoomed = true
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // Pinched back to (about) the whole screen: snap to it and follow size changes again.
        if scale < fitScale * 1.05 {
            scrollView.setZoomScale(fitScale, animated: true)
            userZoomed = false
        }
    }

    /// Keeps the picture centered when it's smaller than the view.
    private func centerContent() {
        let scaled = CGSize(width: contentSize.width * scrollView.zoomScale, height: contentSize.height * scrollView.zoomScale)
        let x = max((scrollView.bounds.width - scaled.width) / 2, 0)
        let y = max((scrollView.bounds.height - scaled.height) / 2, 0)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    // MARK: Touches

    private func point(_ recognizer: UIGestureRecognizer) -> CGPoint {
        clamp(recognizer.location(in: content))
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), contentSize.width - 1), y: min(max(point.y, 0), contentSize.height - 1))
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        // A tap on a coasting wheel just stops it, as on any phone list.
        if fling != nil { stopFling(); return }
        session.tap(at: point(recognizer))
    }

    private var pressStart: CGPoint = .zero
    private var pressStartInView: CGPoint = .zero
    private var pressDragging = false

    /// Press and hold: on a phone the finger stays down until lifted (and can move).
    /// On a desktop, lifting in place right-clicks; moving first drags with the left button
    /// (select text, move a window).
    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        guard session.isPhone else {
            desktopPress(recognizer)
            return
        }
        switch recognizer.state {
        case .began:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.touch(at: point(recognizer), down: true)
        case .changed:
            session.touch(at: point(recognizer), down: true)
        case .ended, .cancelled, .failed:
            session.touch(at: point(recognizer), down: false)
        default:
            break
        }
    }

    private func desktopPress(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            stopFling()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            pressStart = point(recognizer)
            pressStartInView = recognizer.location(in: self)
            pressDragging = false
        case .changed:
            if !pressDragging {
                let here = recognizer.location(in: self)
                guard hypot(here.x - pressStartInView.x, here.y - pressStartInView.y) > 10 else { return }
                pressDragging = true
                UISelectionFeedbackGenerator().selectionChanged()
                session.touch(at: pressStart, down: true)
            }
            session.touch(at: point(recognizer), down: true)
        case .ended:
            if pressDragging {
                session.touch(at: point(recognizer), down: false)
            } else {
                session.secondaryClick(at: pressStart)
            }
        case .cancelled, .failed:
            if pressDragging { session.touch(at: point(recognizer), down: false) }
        default:
            break
        }
    }

    /// One finger dragging: a phone gets it as a touch (down where it started, then follow);
    /// a desktop gets the mouse wheel, so pages scroll under the finger like a phone list.
    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        guard session.isPhone else {
            wheeled(recognizer)
            return
        }
        switch recognizer.state {
        case .began:
            let translation = recognizer.translation(in: content)
            let current = recognizer.location(in: content)
            session.touch(at: clamp(CGPoint(x: current.x - translation.x, y: current.y - translation.y)), down: true)
            session.touch(at: clamp(current), down: true)
        case .changed:
            session.touch(at: point(recognizer), down: true)
        case .ended, .cancelled, .failed:
            session.touch(at: point(recognizer), down: false)
        default:
            break
        }
    }

    // MARK: Wheel (desktop)

    /// Finger travel, in framebuffer pixels, per wheel notch: about what one notch scrolls
    /// in a browser, so the page roughly keeps up with the finger at any zoom.
    private static let notchPixels: CGFloat = 80
    private var wheelOrigin: CGPoint = .zero
    private var wheelHorizontal = false
    private var wheelCarry: CGFloat = 0
    private var fling: CADisplayLink?
    /// Coasting speed along the wheel's axis, framebuffer pixels per second.
    private var flingVelocity: CGFloat = 0

    private func wheeled(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            stopFling()
            // The pan's starting slop already shows the direction; lock to that axis so a
            // slightly diagonal swipe doesn't also scroll sideways.
            let start = recognizer.translation(in: content)
            wheelHorizontal = abs(start.x) > abs(start.y) * 1.5
            wheelCarry = 0
            let current = recognizer.location(in: content)
            wheelOrigin = clamp(CGPoint(x: current.x - start.x, y: current.y - start.y))
            wheel(by: along(start))
            recognizer.setTranslation(.zero, in: content)
        case .changed:
            wheel(by: along(recognizer.translation(in: content)))
            recognizer.setTranslation(.zero, in: content)
        case .ended:
            let velocity = along(recognizer.velocity(in: content))
            if abs(velocity) > Self.notchPixels * 4 { startFling(velocity) }
        default:
            break
        }
    }

    private func along(_ vector: CGPoint) -> CGFloat { wheelHorizontal ? vector.x : vector.y }

    /// Finger moving down (or right) shows what's above (or left): wheel up (or left).
    private func wheel(by distance: CGFloat) {
        wheelCarry += distance
        let notches = Int(wheelCarry / Self.notchPixels)
        guard notches != 0 else { return }
        wheelCarry -= CGFloat(notches) * Self.notchPixels
        session.scroll(at: wheelOrigin, notches: notches, horizontal: wheelHorizontal)
    }

    private func startFling(_ velocity: CGFloat) {
        flingVelocity = velocity
        let link = CADisplayLink(target: self, selector: #selector(coast(_:)))
        link.add(to: .main, forMode: .common)
        fling = link
    }

    private func stopFling() {
        fling?.invalidate()
        fling = nil
    }

    /// Decelerates like a UIScrollView at its normal rate (×0.998 per millisecond).
    @objc private func coast(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - link.timestamp
        wheel(by: flingVelocity * dt)
        flingVelocity *= pow(0.998, dt * 1000)
        if abs(flingVelocity) < Self.notchPixels { stopFling() }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopFling() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        stopFling()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // The one-finger drag runs alongside the scroll view's own two-finger pinch and pan.
        gestureRecognizer.minimumNumberOfTouches2 || other.minimumNumberOfTouches2
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // A held finger that started moving belongs to the long press, not a fresh drag.
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.maximumNumberOfTouches == 1 else { return true }
        return pan.numberOfTouches <= 1
    }
}

/// An invisible text field that carries the keyboard. Committed text (after the input
/// method finishes composing, so Chinese works) is sent and cleared; ⌫ on an empty field
/// and Return become key presses. Above it, a key row like the terminal's.
private final class VNCKeyField: UITextField, UITextFieldDelegate {
    weak var session: VNCSession?
    var onDismiss: (() -> Void)?
    /// Modifiers latched on the key row, applied to the next key and then released.
    private var modifiers: [UInt32] = [] {
        didSet { keyBar?.showModifiers(modifiers) }
    }
    private var keyBar: VNCKeyBar?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        returnKeyType = .default
        tintColor = .clear
        textColor = .clear
        addTarget(self, action: #selector(changed), for: .editingChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Takes the latched modifiers for one key.
    private func takeModifiers() -> [UInt32] {
        defer { if !modifiers.isEmpty { modifiers = [] } }
        return modifiers
    }

    @objc private func changed() {
        guard markedTextRange == nil, let text, !text.isEmpty else { return }
        session?.type(text, modifiers: takeModifiers())
        self.text = ""
    }

    override func deleteBackward() {
        if markedTextRange != nil || !(text ?? "").isEmpty {
            super.deleteBackward()
        } else {
            session?.pressKey(VNCKeysym.backspace, modifiers: takeModifiers())
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        session?.pressKey(VNCKeysym.returnKey, modifiers: takeModifiers())
        return false
    }

    override func becomeFirstResponder() -> Bool {
        // The keys depend on what's at the far end (Home and ⌘ on a phone; Esc, Alt, Super on a desktop).
        modifiers = []
        let bar = makeKeyBar()
        keyBar = bar
        inputAccessoryView = bar
        return super.becomeFirstResponder()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        modifiers = []
        onDismiss?()
    }

    private func makeKeyBar() -> VNCKeyBar {
        let phone = session?.isPhone ?? true
        var keys: [VNCKeyBar.Key] = []
        if phone {
            keys.append(.init(symbol: "circle.circle", label: String(localized: "主屏幕"), dark: true) { [weak self] in self?.session?.pressHome() })
        } else {
            keys.append(.init(title: "esc", label: "Esc", dark: true) { [weak self] in self?.press(VNCKeysym.escape) })
        }
        let latches: [(String, String, UInt32)] = phone
            ? [("ctrl", "Control", VNCKeysym.control), ("⌘", "Command", VNCKeysym.command), ("shift", "Shift", VNCKeysym.shift)]
            : [("ctrl", "Control", VNCKeysym.control), ("alt", "Alt", VNCKeysym.alt), ("super", "Super", VNCKeysym.command), ("shift", "Shift", VNCKeysym.shift)]
        for (title, label, keysym) in latches {
            keys.append(.init(title: title, label: label, dark: true, latch: keysym) { [weak self] in self?.toggle(keysym) })
        }
        keys.append(.init(title: "tab", label: "Tab", dark: true) { [weak self] in self?.press(VNCKeysym.tab) })
        keys.append(.init(symbol: "doc.on.clipboard", label: String(localized: "粘贴本机剪贴板")) { [weak self] in
            guard let self, let text = UIPasteboard.general.string else { return }
            self.session?.type(text, modifiers: self.takeModifiers())
        })
        for (symbol, label, keysym) in [("arrow.left", String(localized: "左"), VNCKeysym.left), ("arrow.down", String(localized: "下"), VNCKeysym.down),
                                        ("arrow.up", String(localized: "上"), VNCKeysym.up), ("arrow.right", String(localized: "右"), VNCKeysym.right)] {
            keys.append(.init(symbol: symbol, label: label, repeats: true) { [weak self] in self?.press(keysym) })
        }
        // 不放「收起键盘」：顶栏的键盘按钮和系统键盘自己都能收，省下的位置给 shift
        return VNCKeyBar(keys: keys)
    }

    private func press(_ keysym: UInt32) {
        session?.pressKey(keysym, modifiers: takeModifiers())
    }

    private func toggle(_ modifier: UInt32) {
        if let index = modifiers.firstIndex(of: modifier) { modifiers.remove(at: index) } else { modifiers.append(modifier) }
    }
}

/// The row above the keyboard, drawn like SwiftTerm's terminal key row (rounded keys,
/// lighter for plain keys, darker for modifiers, tinted while a modifier is latched).
private final class VNCKeyBar: UIInputView, UIInputViewAudioFeedback {
    struct Key {
        var title = ""
        var symbol = ""
        var label: String
        var dark = false
        var repeats = false
        var latch: UInt32?
        var action: () -> Void

        init(title: String = "", symbol: String = "", label: String, dark: Bool = false, repeats: Bool = false,
             latch: UInt32? = nil, action: @escaping () -> Void) {
            self.title = title
            self.symbol = symbol
            self.label = label
            self.dark = dark
            self.repeats = repeats
            self.latch = latch
            self.action = action
        }
    }

    private let keys: [Key]
    private var buttons: [UIButton] = []
    private var repeatTimer: Timer?

    var enableInputClicksWhenVisible: Bool { true }

    init(keys: [Key]) {
        self.keys = keys
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 40), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, key) in keys.enumerated() {
            let button = VNCKeyButton(type: .custom)
            button.tag = index
            button.dark = key.dark
            button.layer.cornerRadius = 5
            button.layer.shadowOffset = CGSize(width: 0, height: 1)
            button.layer.shadowRadius = 0
            button.layer.shadowOpacity = 0.35
            button.titleLabel?.font = .systemFont(ofSize: 13)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.setTitle(key.title, for: .normal)
            if !key.symbol.isEmpty {
                button.setImage(UIImage(systemName: key.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)), for: .normal)
            }
            button.accessibilityLabel = key.label
            button.addTarget(self, action: #selector(down(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(up), for: [.touchUpInside, .touchUpOutside, .touchCancel])
            buttons.append(button)
            stack.addArrangedSubview(button)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -4),
            stack.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func showModifiers(_ latched: [UInt32]) {
        for (index, key) in keys.enumerated() {
            guard let latch = key.latch else { continue }
            buttons[index].isSelected = latched.contains(latch)
        }
    }

    /// Keys act on touch down, like the keyboard; arrows repeat while held.
    @objc private func down(_ button: UIButton) {
        UIDevice.current.playInputClick()
        let key = keys[button.tag]
        key.action()
        guard key.repeats else { return }
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in key.action() }
        }
    }

    @objc private func up() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}

/// SwiftTerm's key colors: white / grey keys in light mode, greys in dark mode, the tint when latched.
private final class VNCKeyButton: UIButton {
    var dark = false { didSet { updateColors() } }

    override var isSelected: Bool { didSet { updateColors() } }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateColors()
    }

    private func updateColors() {
        let night = traitCollection.userInterfaceStyle == .dark
        func gray(_ value: CGFloat) -> UIColor { UIColor(white: value / 255, alpha: 1) }
        let plain = night ? gray(150) : .white
        let darker = night ? gray(117) : UIColor(red: 180 / 255, green: 184 / 255, blue: 193 / 255, alpha: 1)
        backgroundColor = isSelected ? tintColor : (dark ? darker : plain)
        let text: UIColor = isSelected || night ? .white : .black
        setTitleColor(text, for: .normal)
        setTitleColor(text, for: .selected)
        imageView?.tintColor = text
        tintAdjustmentMode = .normal
        layer.shadowColor = (night ? gray(26) : UIColor(red: 139 / 255, green: 141 / 255, blue: 144 / 255, alpha: 1)).cgColor
        setImage(image(for: .normal)?.withTintColor(text, renderingMode: .alwaysOriginal), for: .normal)
    }
}
private extension UIGestureRecognizer {
    /// A two-finger pan (the wheel, or the scroll view's own pan).
    var minimumNumberOfTouches2: Bool { (self as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2 }
}
#endif

import SwiftUI

#if os(iOS) && canImport(KernariumLoader)
import KernariumLoader
import MetalKit
import UIKit

/// Linux evdev keycodes for the on-screen keyboard and toolbar special keys.
enum LinuxKeyboard {
    struct Stroke {
        let code: UInt16
        let shifted: Bool
    }

    static let escape: UInt16 = 1
    static let tab: UInt16 = 15
    static let enter: UInt16 = 28
    static let leftCtrl: UInt16 = 29
    static let leftShift: UInt16 = 42
    static let leftAlt: UInt16 = 56
    static let backspace: UInt16 = 14
    static let up: UInt16 = 103
    static let left: UInt16 = 105
    static let right: UInt16 = 106
    static let down: UInt16 = 108

    static func stroke(for character: Character) -> Stroke? {
        if character == "\n" || character == "\r" { return Stroke(code: enter, shifted: false) }
        if character == "\t" { return Stroke(code: tab, shifted: false) }
        if character == " " { return Stroke(code: 57, shifted: false) }

        let rows: [(String, [UInt16])] = [
            ("1234567890-=", Array(2...13)),
            ("qwertyuiop[]", Array(16...27)),
            ("asdfghjkl;'`", Array(30...41)),
            ("\\zxcvbnm,./", Array(43...53)),
        ]
        let shiftedRows = [
            "!@#$%^&*()_+",
            "QWERTYUIOP{}",
            "ASDFGHJKL:\"~",
            "|ZXCVBNM<>?",
        ]
        for (rowIndex, row) in rows.enumerated() {
            if let index = row.0.firstIndex(of: character) {
                let offset = row.0.distance(from: row.0.startIndex, to: index)
                return Stroke(code: row.1[offset], shifted: false)
            }
            let shifted = shiftedRows[rowIndex]
            if let index = shifted.firstIndex(of: character) {
                let offset = shifted.distance(from: shifted.startIndex, to: index)
                return Stroke(code: row.1[offset], shifted: true)
            }
        }
        return nil
    }
}

/// Interactive Metal framebuffer view for the built-in Linux guest (fbcon / Wayland / X11).
/// Keeps one persistent `MTKView` owned by `LinuxVM` so the guest's GPU stays attached
/// whether the graphical screen is on screen or hidden behind the terminal tab.
final class LinuxMetalView: MTKView, UIKeyInput {
    @objc private(set) var umlGuestResizeInProgress = false
    private var guestContentSize: CGSize?
    private var activeSlots: [ObjectIdentifier: UInt32] = [:]
    var onFocusChange: ((Bool) -> Void)?

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        configure()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        contentScaleFactor = LinuxVM.isLowMemoryHost ? 2.0 : UIScreen.main.nativeScale
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 1)
        framebufferOnly = true
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = false
        isMultipleTouchEnabled = true
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    override var canBecomeFirstResponder: Bool { true }
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChange?(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let maxScale: CGFloat = LinuxVM.isLowMemoryHost ? 2.0 : 3.0
        let scale = min(max(window?.screen.nativeScale ?? traitCollection.displayScale, 1), maxScale)
        let maxDim: CGFloat = 4095
        let w = min(floor(bounds.width * scale), maxDim)
        let h = min(floor(bounds.height * scale), maxDim)
        if w > 0, h > 0, drawableSize.width != w || drawableSize.height != h {
            drawableSize = CGSize(width: w, height: h)
        }
    }

    @objc(umlSetGuestDisplayWidth:height:)
    func setGuestDisplay(width: UInt32, height: UInt32) {
        cancelAllTouches()
        guestContentSize = (width > 0 && height > 0) ? CGSize(width: CGFloat(width), height: CGFloat(height)) : nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            cancelAllTouches()
            resignFirstResponder()
        } else {
            setNeedsLayout()
            setNeedsDisplay()
        }
    }

    // MARK: UIKeyInput

    var hasText: Bool { true }
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }

    func insertText(_ text: String) {
        for character in text {
            guard let stroke = LinuxKeyboard.stroke(for: character) else { continue }
            if stroke.shifted {
                kernarium_runtime_loader_send_key(LinuxKeyboard.leftShift, 1)
            }
            kernarium_runtime_loader_send_key(stroke.code, 1)
            kernarium_runtime_loader_send_key(stroke.code, 0)
            if stroke.shifted {
                kernarium_runtime_loader_send_key(LinuxKeyboard.leftShift, 0)
            }
        }
    }

    func deleteBackward() {
        kernarium_runtime_loader_send_key(LinuxKeyboard.backspace, 1)
        kernarium_runtime_loader_send_key(LinuxKeyboard.backspace, 0)
    }

    // MARK: Multi-touch forwarding

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard activeSlots[id] == nil, let slot = nextFreeSlot(),
                  let coords = mappedCoordinates(for: touch.location(in: self)) else { continue }
            activeSlots[id] = slot
            kernarium_runtime_loader_send_touch(slot, coords.x, coords.y, 1)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        for touch in touches {
            guard let slot = activeSlots[ObjectIdentifier(touch)],
                  let coords = mappedCoordinates(for: touch.location(in: self), clamp: true) else { continue }
            kernarium_runtime_loader_send_touch(slot, coords.x, coords.y, 1)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let slot = activeSlots.removeValue(forKey: id) else { continue }
            let coords = mappedCoordinates(for: touch.location(in: self), clamp: true) ?? (0, 0)
            kernarium_runtime_loader_send_touch(slot, coords.x, coords.y, 0)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let slot = activeSlots.removeValue(forKey: id) else { continue }
            kernarium_runtime_loader_cancel_touch(slot)
        }
    }

    func cancelAllTouches() {
        for slot in activeSlots.values {
            kernarium_runtime_loader_cancel_touch(slot)
        }
        activeSlots.removeAll()
    }

    private func nextFreeSlot() -> UInt32? {
        let used = Set(activeSlots.values)
        for slot in UInt32(0)..<UInt32(KERNARIUM_RUNTIME_TOUCH_CONTACTS) where !used.contains(slot) {
            return slot
        }
        return nil
    }

    private func mappedCoordinates(for point: CGPoint, clamp: Bool = false) -> (x: UInt32, y: UInt32)? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let content = guestContentSize ?? drawableSize
        let container = bounds.size
        guard content.width > 0, content.height > 0 else { return nil }

        let scale = min(container.width / content.width, container.height / content.height)
        let viewW = content.width * scale
        let viewH = content.height * scale
        let originX = (container.width - viewW) / 2
        let originY = (container.height - viewH) / 2
        guard viewW > 0, viewH > 0 else { return nil }

        if !clamp && (point.x < originX || point.x > originX + viewW || point.y < originY || point.y > originY + viewH) {
            return nil
        }

        let normX = min(max((point.x - originX) / viewW, 0), 1)
        let normY = min(max((point.y - originY) / viewH, 0), 1)
        let maxCoord = Double(KERNARIUM_RUNTIME_TOUCH_MAXIMUM)
        return (
            UInt32((Double(normX) * maxCoord).rounded(.down)),
            UInt32((Double(normY) * maxCoord).rounded(.down))
        )
    }
}

private struct LinuxMetalDisplayRepresentable: UIViewControllerRepresentable {
    let metalView: LinuxMetalView
    @Binding var keyboardVisible: Bool

    final class HolderController: UIViewController {
        let metalView: LinuxMetalView
        init(metalView: LinuxMetalView) {
            self.metalView = metalView
            super.init(nibName: nil, bundle: nil)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func loadView() { view = metalView }
    }

    func makeUIViewController(context: Context) -> HolderController {
        metalView.onFocusChange = { focused in
            DispatchQueue.main.async {
                if keyboardVisible != focused { keyboardVisible = focused }
            }
        }
        return HolderController(metalView: metalView)
    }

    func updateUIViewController(_ controller: HolderController, context: Context) {
        if keyboardVisible {
            if !metalView.isFirstResponder { metalView.becomeFirstResponder() }
        } else if metalView.isFirstResponder {
            metalView.resignFirstResponder()
        }
    }

    static func dismantleUIViewController(_ controller: HolderController, coordinator: ()) {
        controller.metalView.onFocusChange = nil
        controller.metalView.resignFirstResponder()
    }
}

/// Interactive modal viewer for Linux's Metal framebuffer (`tty1` / Wayland / X11).
struct LinuxDisplaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var linux = LinuxVM.shared
    @State private var keyboardVisible = false
    @State private var ctrlHeld = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                LinuxMetalDisplayRepresentable(metalView: linux.displayView, keyboardVisible: $keyboardVisible)
                    .ignoresSafeArea(edges: .bottom)

                if !linux.isRunning {
                    ContentUnavailableView {
                        Label("Linux 没有在运行", systemImage: "cpu")
                    } description: {
                        Text("启动 Linux 后即可显示图形与控制台画面。")
                    } actions: {
                        Button("启动") { Task { try? await linux.start() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxHeight: .infinity)
                    .background(.black.opacity(0.65))
                }
            }
            .navigationTitle("图形画面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.black.opacity(0.6), for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Button("Esc") { tapKey(LinuxKeyboard.escape) }
                        Button("Tab") { tapKey(LinuxKeyboard.tab) }
                        Button(ctrlHeld ? "松开 Ctrl" : "按住 Ctrl") {
                            ctrlHeld.toggle()
                            kernarium_runtime_loader_send_key(LinuxKeyboard.leftCtrl, ctrlHeld ? 1 : 0)
                        }
                        Divider()
                        Button("Ctrl + C") { sendCtrlKey(46) }
                        Button("Ctrl + D") { sendCtrlKey(32) }
                        Button("↑") { tapKey(LinuxKeyboard.up) }
                        Button("↓") { tapKey(LinuxKeyboard.down) }
                        Button("←") { tapKey(LinuxKeyboard.left) }
                        Button("→") { tapKey(LinuxKeyboard.right) }
                    } label: {
                        Label("快捷键", systemImage: "command")
                    }
                    Button {
                        keyboardVisible.toggle()
                    } label: {
                        Label(keyboardVisible ? "隐藏键盘" : "键盘",
                              systemImage: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    }
                }
            }
            .onDisappear {
                if ctrlHeld {
                    kernarium_runtime_loader_send_key(LinuxKeyboard.leftCtrl, 0)
                    ctrlHeld = false
                }
            }
            .onChange(of: linux.phase) { _, _ in
                ctrlHeld = false
            }
        }
        .task {
            if !linux.isRunning { try? await linux.start() }
        }
    }

    private func tapKey(_ code: UInt16) {
        kernarium_runtime_loader_send_key(code, 1)
        kernarium_runtime_loader_send_key(code, 0)
    }

    private func sendCtrlKey(_ code: UInt16) {
        if !ctrlHeld {
            kernarium_runtime_loader_send_key(LinuxKeyboard.leftCtrl, 1)
        }
        kernarium_runtime_loader_send_key(code, 1)
        kernarium_runtime_loader_send_key(code, 0)
        if !ctrlHeld {
            kernarium_runtime_loader_send_key(LinuxKeyboard.leftCtrl, 0)
        }
    }
}
#else
struct LinuxDisplaySheet: View {
    var body: some View {
        Text("仅 iOS 支持内置 Linux 图形画面")
    }
}
#endif

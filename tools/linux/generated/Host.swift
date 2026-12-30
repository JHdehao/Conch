// 自动生成，别手改：Conch/Models/Host.swift 的 SwiftData @Model 预展开版（Linux 编译用）。
// 源文件 sha256: fd440f5136a86ba24e718254199bc6365d6fd681b28884ff6c879b6907d7c8cf
// 重新生成：tools/linux/expand-models.sh
import Foundation
import SwiftData
import SwiftUI

enum AuthMethod: String, Codable, CaseIterable, Identifiable {
    case password
    case key

    var id: String { rawValue }

    var label: String {
        switch self {
        case .password: String(localized: "密码")
        case .key: String(localized: "密钥")
        }
    }
}

enum ConnectionProtocol: String, Codable, CaseIterable, Identifiable {
    case ssh
    case mosh
    /// Remote screen (RFB). Reuses hostname / port / keychain password; no SSH involved.
    case vnc

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ssh: "SSH"
        case .mosh: "Mosh"
        case .vnc: "VNC"
        }
    }

    /// SSH and Mosh both open a terminal over SSH; VNC does not.
    var usesSSH: Bool { self != .vnc }
}

/// Tag colors: the muted hues of the Claude terminal themes (so a server's color
/// matches the palette its terminal is drawn in), a shade lighter in dark mode.
enum HostTint: String, Codable, CaseIterable, Identifiable {
    case blue, green, orange, red, purple, pink, teal, gray

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .blue: Color(light: 0x5A87B5, dark: 0x7FA8D4)
        case .green: Color(light: 0x6F8452, dark: 0x9DB37E)
        case .orange: Color(light: 0xD97757, dark: 0xE08A6C)
        case .red: Color(light: 0xB8513E, dark: 0xE0685A)
        case .purple: Color(light: 0x8C6BA8, dark: 0xB195CC)
        case .pink: Color(light: 0xA8699A, dark: 0xC58FB5)
        case .teal: Color(light: 0x4F8C85, dark: 0x7FB8B0)
        case .gray: Color(light: 0x87867F, dark: 0xA8A69E)
        }
    }
}

final class Host {
    var id: UUID = UUID() {
        @storageRestrictions(accesses: _$backingData, initializes: _id)
        init(initialValue) {
            _$backingData.setValue(forKey: \.id, to: initialValue)
            _id = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.id)
            return self.getValue(forKey: \.id)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.id) {
                self.setValue(forKey: \.id, to: newValue)
            }
        }
    }
    private var _id: _SwiftDataNoType = _SwiftDataNoType()
    var name: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _name)
        init(initialValue) {
            _$backingData.setValue(forKey: \.name, to: initialValue)
            _name = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.name)
            return self.getValue(forKey: \.name)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.name) {
                self.setValue(forKey: \.name, to: newValue)
            }
        }
    }
    private var _name: _SwiftDataNoType = _SwiftDataNoType()
    var hostname: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _hostname)
        init(initialValue) {
            _$backingData.setValue(forKey: \.hostname, to: initialValue)
            _hostname = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.hostname)
            return self.getValue(forKey: \.hostname)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.hostname) {
                self.setValue(forKey: \.hostname, to: newValue)
            }
        }
    }
    private var _hostname: _SwiftDataNoType = _SwiftDataNoType()
    var port: Int = 22 {
        @storageRestrictions(accesses: _$backingData, initializes: _port)
        init(initialValue) {
            _$backingData.setValue(forKey: \.port, to: initialValue)
            _port = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.port)
            return self.getValue(forKey: \.port)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.port) {
                self.setValue(forKey: \.port, to: newValue)
            }
        }
    }
    private var _port: _SwiftDataNoType = _SwiftDataNoType()
    var username: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _username)
        init(initialValue) {
            _$backingData.setValue(forKey: \.username, to: initialValue)
            _username = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.username)
            return self.getValue(forKey: \.username)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.username) {
                self.setValue(forKey: \.username, to: newValue)
            }
        }
    }
    private var _username: _SwiftDataNoType = _SwiftDataNoType()
    var group: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _group)
        init(initialValue) {
            _$backingData.setValue(forKey: \.group, to: initialValue)
            _group = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.group)
            return self.getValue(forKey: \.group)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.group) {
                self.setValue(forKey: \.group, to: newValue)
            }
        }
    }
    private var _group: _SwiftDataNoType = _SwiftDataNoType()
    var authMethodRaw: String = AuthMethod.password.rawValue {
        @storageRestrictions(accesses: _$backingData, initializes: _authMethodRaw)
        init(initialValue) {
            _$backingData.setValue(forKey: \.authMethodRaw, to: initialValue)
            _authMethodRaw = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.authMethodRaw)
            return self.getValue(forKey: \.authMethodRaw)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.authMethodRaw) {
                self.setValue(forKey: \.authMethodRaw, to: newValue)
            }
        }
    }
    private var _authMethodRaw: _SwiftDataNoType = _SwiftDataNoType()
    var protocolRaw: String = ConnectionProtocol.ssh.rawValue {
        @storageRestrictions(accesses: _$backingData, initializes: _protocolRaw)
        init(initialValue) {
            _$backingData.setValue(forKey: \.protocolRaw, to: initialValue)
            _protocolRaw = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.protocolRaw)
            return self.getValue(forKey: \.protocolRaw)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.protocolRaw) {
                self.setValue(forKey: \.protocolRaw, to: newValue)
            }
        }
    }
    private var _protocolRaw: _SwiftDataNoType = _SwiftDataNoType()
    var tintRaw: String = HostTint.blue.rawValue {
        @storageRestrictions(accesses: _$backingData, initializes: _tintRaw)
        init(initialValue) {
            _$backingData.setValue(forKey: \.tintRaw, to: initialValue)
            _tintRaw = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.tintRaw)
            return self.getValue(forKey: \.tintRaw)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.tintRaw) {
                self.setValue(forKey: \.tintRaw, to: newValue)
            }
        }
    }
    private var _tintRaw: _SwiftDataNoType = _SwiftDataNoType()
    var keyID: UUID? {
        @storageRestrictions(accesses: _$backingData, initializes: _keyID)
        init(initialValue) {
            _$backingData.setValue(forKey: \.keyID, to: initialValue)
            _keyID = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.keyID)
            return self.getValue(forKey: \.keyID)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.keyID) {
                self.setValue(forKey: \.keyID, to: newValue)
            }
        }
    }
    private var _keyID: _SwiftDataNoType?
    /// Remote command used to start mosh-server; empty means the default.
    var moshServerCommand: String = "" {
        /// Remote command used to start mosh-server; empty means the default.
              @storageRestrictions(accesses: _$backingData, initializes: _moshServerCommand)
        init(initialValue) {
            _$backingData.setValue(forKey: \.moshServerCommand, to: initialValue)
            _moshServerCommand = _SwiftDataNoType()
        }
        /// Remote command used to start mosh-server; empty means the default.
              get {
            _$observationRegistrar.access(self, keyPath: \.moshServerCommand)
            return self.getValue(forKey: \.moshServerCommand)
        }
        /// Remote command used to start mosh-server; empty means the default.
              set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.moshServerCommand) {
                self.setValue(forKey: \.moshServerCommand, to: newValue)
            }
        }
    }
    private var _moshServerCommand: _SwiftDataNoType = _SwiftDataNoType()
    /// tmux session to enter after connecting (and re-enter after reconnecting); empty means off.
    var tmuxSession: String = "" {
        /// tmux session to enter after connecting (and re-enter after reconnecting); empty means off.
              @storageRestrictions(accesses: _$backingData, initializes: _tmuxSession)
        init(initialValue) {
            _$backingData.setValue(forKey: \.tmuxSession, to: initialValue)
            _tmuxSession = _SwiftDataNoType()
        }
        /// tmux session to enter after connecting (and re-enter after reconnecting); empty means off.
              get {
            _$observationRegistrar.access(self, keyPath: \.tmuxSession)
            return self.getValue(forKey: \.tmuxSession)
        }
        /// tmux session to enter after connecting (and re-enter after reconnecting); empty means off.
              set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.tmuxSession) {
                self.setValue(forKey: \.tmuxSession, to: newValue)
            }
        }
    }
    private var _tmuxSession: _SwiftDataNoType = _SwiftDataNoType()
    var createdAt: Date = Date() {
        @storageRestrictions(accesses: _$backingData, initializes: _createdAt)
        init(initialValue) {
            _$backingData.setValue(forKey: \.createdAt, to: initialValue)
            _createdAt = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.createdAt)
            return self.getValue(forKey: \.createdAt)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.createdAt) {
                self.setValue(forKey: \.createdAt, to: newValue)
            }
        }
    }
    private var _createdAt: _SwiftDataNoType = _SwiftDataNoType()
    var lastConnectedAt: Date? {
        @storageRestrictions(accesses: _$backingData, initializes: _lastConnectedAt)
        init(initialValue) {
            _$backingData.setValue(forKey: \.lastConnectedAt, to: initialValue)
            _lastConnectedAt = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.lastConnectedAt)
            return self.getValue(forKey: \.lastConnectedAt)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.lastConnectedAt) {
                self.setValue(forKey: \.lastConnectedAt, to: newValue)
            }
        }
    }
    private var _lastConnectedAt: _SwiftDataNoType?
    /// Last time the settings were edited; decides which copy wins when devices share.
    /// Optional so existing stores migrate without a default.
    var updatedAt: Date? {
        /// Last time the settings were edited; decides which copy wins when devices share.
            /// Optional so existing stores migrate without a default.
                  @storageRestrictions(accesses: _$backingData, initializes: _updatedAt)
        init(initialValue) {
            _$backingData.setValue(forKey: \.updatedAt, to: initialValue)
            _updatedAt = _SwiftDataNoType()
        }
        /// Last time the settings were edited; decides which copy wins when devices share.
            /// Optional so existing stores migrate without a default.
                  get {
            _$observationRegistrar.access(self, keyPath: \.updatedAt)
            return self.getValue(forKey: \.updatedAt)
        }
        /// Last time the settings were edited; decides which copy wins when devices share.
            /// Optional so existing stores migrate without a default.
                  set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.updatedAt) {
                self.setValue(forKey: \.updatedAt, to: newValue)
            }
        }
    }
    private var _updatedAt: _SwiftDataNoType?

    init(name: String = "", hostname: String = "", port: Int = 22, username: String = "") {
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
    }

    var authMethod: AuthMethod {
        get { AuthMethod(rawValue: authMethodRaw) ?? .password }
        set { authMethodRaw = newValue.rawValue }
    }

    var connectionProtocol: ConnectionProtocol {
        get { ConnectionProtocol(rawValue: protocolRaw) ?? .ssh }
        set { protocolRaw = newValue.rawValue }
    }

    var tint: HostTint {
        get { HostTint(rawValue: tintRaw) ?? .blue }
        set { tintRaw = newValue.rawValue }
    }

    var displayName: String {
        name.isEmpty ? hostname : name
    }

    var subtitle: String {
        let target = username.isEmpty ? hostname : "\(username)@\(hostname)"
        return port == 22 ? target : "\(target):\(port)"
    }

    /// Keychain account under which this host's password is stored.
    var passwordAccount: String { "host-password-\(id.uuidString)" }

    /// When the settings last changed, for picking the newer copy while sharing.
    var modifiedAt: Date { updatedAt ?? createdAt }
    // —— @Model 成员展开 ——
    private var _$backingData: any SwiftData.BackingData<Host> = Host.createBackingData()

    public var persistentBackingData: any SwiftData.BackingData<Host> {
        get {
            return _$backingData
        }
        set {
            _$backingData = newValue
        }
    }

    class var schemaMetadata: [SwiftData.Schema.PropertyMetadata] {
      return [
        SwiftData.Schema.PropertyMetadata(name: "id", keypath: \Host.id, defaultValue: UUID(), metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "name", keypath: \Host.name, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "hostname", keypath: \Host.hostname, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "port", keypath: \Host.port, defaultValue: 22, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "username", keypath: \Host.username, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "group", keypath: \Host.group, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "authMethodRaw", keypath: \Host.authMethodRaw, defaultValue: AuthMethod.password.rawValue, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "protocolRaw", keypath: \Host.protocolRaw, defaultValue: ConnectionProtocol.ssh.rawValue, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "tintRaw", keypath: \Host.tintRaw, defaultValue: HostTint.blue.rawValue, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "keyID", keypath: \Host.keyID, defaultValue: nil, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "moshServerCommand", keypath: \Host.moshServerCommand, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "tmuxSession", keypath: \Host.tmuxSession, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "createdAt", keypath: \Host.createdAt, defaultValue: Date(), metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "lastConnectedAt", keypath: \Host.lastConnectedAt, defaultValue: nil, metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "updatedAt", keypath: \Host.updatedAt, defaultValue: nil, metadata: nil)
      ]
    }

    init(backingData: any SwiftData.BackingData<Host>) {
      _id = _SwiftDataNoType()
      _name = _SwiftDataNoType()
      _hostname = _SwiftDataNoType()
      _port = _SwiftDataNoType()
      _username = _SwiftDataNoType()
      _group = _SwiftDataNoType()
      _authMethodRaw = _SwiftDataNoType()
      _protocolRaw = _SwiftDataNoType()
      _tintRaw = _SwiftDataNoType()
      _keyID = _SwiftDataNoType()
      _moshServerCommand = _SwiftDataNoType()
      _tmuxSession = _SwiftDataNoType()
      _createdAt = _SwiftDataNoType()
      _lastConnectedAt = _SwiftDataNoType()
      _updatedAt = _SwiftDataNoType()
      self.persistentBackingData = backingData
    }

    private let _$observationRegistrar = Observation.ObservationRegistrar()

    internal nonisolated func access<_M>(
        keyPath: KeyPath<Host, _M>
    ) {
      _$observationRegistrar.access(self, keyPath: keyPath)
    }

    internal nonisolated func withMutation<_M, _MR>(
      keyPath: KeyPath<Host, _M>,
      _ mutation: () throws -> _MR
    ) rethrows -> _MR {
      try _$observationRegistrar.withMutation(of: self, keyPath: keyPath, mutation)
    }

    struct _SwiftDataNoType {
    }
}

final class SSHKey {
    var id: UUID = UUID() {
        @storageRestrictions(accesses: _$backingData, initializes: _id)
        init(initialValue) {
            _$backingData.setValue(forKey: \.id, to: initialValue)
            _id = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.id)
            return self.getValue(forKey: \.id)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.id) {
                self.setValue(forKey: \.id, to: newValue)
            }
        }
    }
    private var _id: _SwiftDataNoType = _SwiftDataNoType()
    var name: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _name)
        init(initialValue) {
            _$backingData.setValue(forKey: \.name, to: initialValue)
            _name = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.name)
            return self.getValue(forKey: \.name)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.name) {
                self.setValue(forKey: \.name, to: newValue)
            }
        }
    }
    private var _name: _SwiftDataNoType = _SwiftDataNoType()
    var keyType: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _keyType)
        init(initialValue) {
            _$backingData.setValue(forKey: \.keyType, to: initialValue)
            _keyType = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.keyType)
            return self.getValue(forKey: \.keyType)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.keyType) {
                self.setValue(forKey: \.keyType, to: newValue)
            }
        }
    }
    private var _keyType: _SwiftDataNoType = _SwiftDataNoType()
    var publicKey: String = "" {
        @storageRestrictions(accesses: _$backingData, initializes: _publicKey)
        init(initialValue) {
            _$backingData.setValue(forKey: \.publicKey, to: initialValue)
            _publicKey = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.publicKey)
            return self.getValue(forKey: \.publicKey)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.publicKey) {
                self.setValue(forKey: \.publicKey, to: newValue)
            }
        }
    }
    private var _publicKey: _SwiftDataNoType = _SwiftDataNoType()
    var createdAt: Date = Date() {
        @storageRestrictions(accesses: _$backingData, initializes: _createdAt)
        init(initialValue) {
            _$backingData.setValue(forKey: \.createdAt, to: initialValue)
            _createdAt = _SwiftDataNoType()
        }
        get {
            _$observationRegistrar.access(self, keyPath: \.createdAt)
            return self.getValue(forKey: \.createdAt)
        }
        set {
            _$observationRegistrar.withMutation(of: self, keyPath: \.createdAt) {
                self.setValue(forKey: \.createdAt, to: newValue)
            }
        }
    }
    private var _createdAt: _SwiftDataNoType = _SwiftDataNoType()

    init(name: String, keyType: String, publicKey: String) {
        self.name = name
        self.keyType = keyType
        self.publicKey = publicKey
    }

    var privateKeyAccount: String { "key-private-\(id.uuidString)" }
    var passphraseAccount: String { "key-passphrase-\(id.uuidString)" }
    // —— @Model 成员展开 ——
    private var _$backingData: any SwiftData.BackingData<SSHKey> = SSHKey.createBackingData()

    public var persistentBackingData: any SwiftData.BackingData<SSHKey> {
        get {
            return _$backingData
        }
        set {
            _$backingData = newValue
        }
    }

    class var schemaMetadata: [SwiftData.Schema.PropertyMetadata] {
      return [
        SwiftData.Schema.PropertyMetadata(name: "id", keypath: \SSHKey.id, defaultValue: UUID(), metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "name", keypath: \SSHKey.name, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "keyType", keypath: \SSHKey.keyType, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "publicKey", keypath: \SSHKey.publicKey, defaultValue: "", metadata: nil),
        SwiftData.Schema.PropertyMetadata(name: "createdAt", keypath: \SSHKey.createdAt, defaultValue: Date(), metadata: nil)
      ]
    }

    init(backingData: any SwiftData.BackingData<SSHKey>) {
      _id = _SwiftDataNoType()
      _name = _SwiftDataNoType()
      _keyType = _SwiftDataNoType()
      _publicKey = _SwiftDataNoType()
      _createdAt = _SwiftDataNoType()
      self.persistentBackingData = backingData
    }

    private let _$observationRegistrar = Observation.ObservationRegistrar()

    internal nonisolated func access<_M>(
        keyPath: KeyPath<SSHKey, _M>
    ) {
      _$observationRegistrar.access(self, keyPath: keyPath)
    }

    internal nonisolated func withMutation<_M, _MR>(
      keyPath: KeyPath<SSHKey, _M>,
      _ mutation: () throws -> _MR
    ) rethrows -> _MR {
      try _$observationRegistrar.withMutation(of: self, keyPath: keyPath, mutation)
    }

    struct _SwiftDataNoType {
    }
}

/// A snapshot of everything a session needs to connect, so connection code never
/// touches SwiftData objects off the main actor.
struct ConnectionTarget: Sendable, Hashable {
    var hostID: UUID
    var title: String
    var hostname: String
    var port: Int
    var username: String
    var authMethod: AuthMethod
    var connectionProtocol: ConnectionProtocol
    var passwordAccount: String
    var keyID: UUID?
    var moshServerCommand: String
    var tmuxSession: String

    init(host: Host) {
        hostID = host.id
        title = host.displayName
        hostname = host.hostname
        port = host.port
        username = host.username
        authMethod = host.authMethod
        connectionProtocol = host.connectionProtocol
        passwordAccount = host.passwordAccount
        keyID = host.keyID
        moshServerCommand = host.moshServerCommand
        tmuxSession = host.tmuxSession
    }

    /// The tmux session to attach to, reduced to characters safe in a shell command.
    var tmuxSessionName: String? {
        let name = tmuxSession.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return name.isEmpty ? nil : name
    }

    /// The shell command that attaches to (or creates) this host's tmux session. It also makes
    /// the wheel scroll copy mode one line per notch for Conch's own clients (tmux knows them by
    /// their XTVERSION reply, "SwiftTerm …"), so a swipe follows the finger row by row; other
    /// clients keep tmux's default of 5. Older tmux without `client_termtype` keeps 5 for all.
    /// The leading space keeps it out of history in shells that skip such lines.
    /// `setup` (no single quotes) is typed into the first pane when the session is new:
    /// panes start their own shells, which don't see what was set in this one.
    func tmuxCommand(setup: String? = nil) -> String? {
        guard let name = tmuxSessionName else { return nil }
        let wheel = ["copy-mode", "copy-mode-vi"].flatMap { table in
            [("WheelUpPane", "scroll-up"), ("WheelDownPane", "scroll-down")].map { key, action in
                #" \; bind -T \#(table) \#(key) if -F '#{m:SwiftTerm*,#{client_termtype}}' 'select-pane ; send -X \#(action)' 'select-pane ; send -X -N 5 \#(action)'"#
            }
        }
        guard let setup else { return " tmux new-session -A -s \(name)" + wheel.joined() }
        return " tmux has-session -t '=\(name)' 2>/dev/null || tmux new-session -d -s \(name)"
            + " \\; send-keys -t '=\(name):' -l '\(setup)' \\; send-keys -t '=\(name):' Enter;"
            + " tmux attach-session -t '=\(name)'" + wheel.joined()
    }
}

// —— @Model 扩展展开（Host）——
extension Host: nonisolated SwiftData.PersistentModel {
}

extension Host: nonisolated Observation.Observable {
}

@available(swift, deprecated: 5.9, message: "PersistentModels are not Sendable, consider utilizing a ModelActor or use Host's persistentModelID instead")
@available(*, unavailable, message: "PersistentModels are not Sendable, consider utilizing a ModelActor or use Host's persistentModelID instead")
extension Host: Sendable {
}

// —— @Model 扩展展开（SSHKey）——
extension SSHKey: nonisolated SwiftData.PersistentModel {
}

extension SSHKey: nonisolated Observation.Observable {
}

@available(swift, deprecated: 5.9, message: "PersistentModels are not Sendable, consider utilizing a ModelActor or use SSHKey's persistentModelID instead")
@available(*, unavailable, message: "PersistentModels are not Sendable, consider utilizing a ModelActor or use SSHKey's persistentModelID instead")
extension SSHKey: Sendable {
}

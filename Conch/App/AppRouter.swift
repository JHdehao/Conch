import Foundation
import SwiftUI

/// Centralized modal & full-screen route coordinator for `ContentView`.
/// Replaces scattered `@State` sheet booleans and fragile `Task.sleep(600ms)` transitions
/// with an `onDismiss`-driven queue so sequential transitions are atomic and race-free.
@MainActor
@Observable
final class AppRouter {
    enum SheetRoute: Identifiable {
        case hostEditor(HostEditorItem)
        case monitor(MonitorRequest)
        case shareHost(Host)
        case importShare(URL)
        #if os(iOS)
        case settings
        case servers
        #endif

        var id: String {
            switch self {
            case .hostEditor(let item): "hostEditor-\(item.id)"
            case .monitor(let req): "monitor-\(req.id.uuidString)"
            case .shareHost(let host): "shareHost-\(host.id.uuidString)"
            case .importShare(let url): "importShare-\(url.absoluteString)"
            #if os(iOS)
            case .settings: "settings"
            case .servers: "servers"
            #endif
            }
        }
    }

    #if os(iOS)
    enum FullScreenRoute: Identifiable {
        case agents
        case assistant
        case tailRemote(TailRemoteTarget)

        var id: String {
            switch self {
            case .agents: "agents"
            case .assistant: "assistant"
            case .tailRemote(let target): "tailRemote-\(target.id.uuidString)"
            }
        }
    }
    #endif

    var activeSheet: SheetRoute?
    #if os(iOS)
    var activeFullScreen: FullScreenRoute?
    #endif

    @ObservationIgnored private var pendingSheet: SheetRoute?
    /// A sheet was dismissed (or replaced) and SwiftUI hasn't called `onDismiss` yet;
    /// presenting during that window would be dropped, so queue it in `pendingSheet`.
    @ObservationIgnored private var sheetDismissing = false
    #if os(iOS)
    @ObservationIgnored private var pendingFullScreen: FullScreenRoute?
    #endif
    @ObservationIgnored private var pendingAction: (@MainActor () -> Void)?

    /// Presents a sheet, cleanly replacing any currently presented sheet or full-screen cover.
    func presentSheet(_ route: SheetRoute) {
        #if os(iOS)
        if activeFullScreen != nil {
            pendingSheet = route
            activeFullScreen = nil
            return
        }
        #endif
        if let current = activeSheet {
            if current.id == route.id { return }
            pendingSheet = route
            activeSheet = nil
            sheetDismissing = true
        } else if sheetDismissing {
            pendingSheet = route
        } else {
            activeSheet = route
        }
    }

    #if os(iOS)
    /// Presents a full-screen cover, cleanly dismissing any active sheet or cover first.
    func presentFullScreen(_ route: FullScreenRoute) {
        if activeSheet != nil {
            pendingFullScreen = route
            activeSheet = nil
            sheetDismissing = true
            return
        }
        if let current = activeFullScreen {
            if current.id == route.id { return }
            pendingFullScreen = route
            activeFullScreen = nil
        } else {
            activeFullScreen = route
        }
    }
    #endif

    /// Dismisses any active sheet/cover and runs `action` once the dismissal completes (or immediately if none is up).
    func dismissAll(then action: (@MainActor () -> Void)? = nil) {
        pendingSheet = nil
        #if os(iOS)
        pendingFullScreen = nil
        let hadModal = activeSheet != nil || activeFullScreen != nil
        if activeSheet != nil { sheetDismissing = true }
        activeSheet = nil
        activeFullScreen = nil
        #else
        let hadModal = activeSheet != nil
        if hadModal { sheetDismissing = true }
        activeSheet = nil
        #endif
        if hadModal {
            pendingAction = action
        } else {
            action?()
        }
    }

    /// Hook for `.sheet(item:onDismiss:)` and `.fullScreenCover(item:onDismiss:)`.
    func handleDismiss() {
        #if os(iOS)
        if activeSheet != nil || activeFullScreen != nil { return }
        #else
        if activeSheet != nil { return }
        #endif
        sheetDismissing = false
        #if os(iOS)
        if let next = pendingFullScreen {
            pendingFullScreen = nil
            activeFullScreen = next
            return
        }
        #endif
        if let next = pendingSheet {
            pendingSheet = nil
            activeSheet = next
            return
        }
        if let action = pendingAction {
            pendingAction = nil
            action()
        }
    }
}

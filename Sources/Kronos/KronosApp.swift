import SwiftUI
import AppKit

@main
struct KronosApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @FocusedValue(\.newChatAction) private var newChatAction
    @FocusedValue(\.canCreateNewChat) private var canCreateNewChat

    var body: some Scene {
        WindowGroup("Kronos") {
            RootView()
                .frame(minWidth: 940, minHeight: 620)
        }
        .defaultSize(width: 1220, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Chat") {
                Button("New Chat") {
                    newChatAction?()
                }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(!(canCreateNewChat ?? false))
            }

            CommandGroup(after: .sidebar) {
                Button("Toggle Sidebar") {
                    NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("b", modifiers: [.command])
            }
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

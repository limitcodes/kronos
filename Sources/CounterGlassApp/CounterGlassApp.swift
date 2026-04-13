import SwiftUI
import AppKit

@main
struct CounterGlassApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Cursor Glass") {
            ContentView()
                .frame(minWidth: 820, minHeight: 560)
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct ChatMessage: Identifiable, Hashable {
    let id = UUID()
    let role: Role
    let text: String

    enum Role {
        case user
        case assistant
    }
}

private enum SidebarItem: String, CaseIterable, Identifiable {
    case echo = "Echo Chat"

    var id: String { rawValue }
}

struct ContentView: View {
    @State private var selection: SidebarItem? = .echo
    @State private var messages: [ChatMessage] = []
    @State private var draft = ""

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.rawValue, systemImage: "message")
                    .tag(item)
            }
            .navigationTitle("Chats")
            .listStyle(.sidebar)
        } detail: {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if messages.isEmpty {
                            Text("Send a message below. Assistant will echo it.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 24)
                        } else {
                            ForEach(messages) { message in
                                MessageBubble(message: message)
                                    .id(message.id)
                            }
                        }
                    }
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                }
                .navigationTitle(selection?.rawValue ?? "Chat")
                .safeAreaInset(edge: .bottom) {
                    ComposerBar(
                        draft: $draft,
                        onSend: sendMessage
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 14)
                }
                .onChange(of: messages.count) { _, _ in
                    guard let lastID = messages.last?.id else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func sendMessage() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        messages.append(ChatMessage(role: .user, text: trimmed))
        messages.append(ChatMessage(role: .assistant, text: trimmed))
        draft = ""
    }
}

private struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            if message.role == .assistant {
                bubble
                Spacer(minLength: 80)
            } else {
                Spacer(minLength: 80)
                bubble
            }
        }
    }

    private var bubble: some View {
        Group {
            Text(message.text)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(MessageBubbleBackground(role: message.role))
    }
}

private struct MessageBubbleBackground: ViewModifier {
    let role: ChatMessage.Role

    @ViewBuilder
    func body(content: Content) -> some View {
        if role == .user {
            content.background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            }
        } else {
            content
        }
    }
}

private struct ComposerBar: View {
    @Binding var draft: String
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TextField("Type a message", text: $draft)
                .textFieldStyle(.plain)
                .onSubmit(onSend)

            if #available(macOS 26.0, *) {
                Button(action: onSend) {
                    Image(systemName: "paperplane.fill")
                }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
            } else {
                Button(action: onSend) {
                    Image(systemName: "paperplane.fill")
                }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 520)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.8)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .onSubmit(onSend)
    }
}

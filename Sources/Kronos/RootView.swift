import SwiftUI
import AppKit

private struct ChatMessage: Identifiable, Hashable {
    let id = UUID()
    let role: Role
    var text: String

    enum Role {
        case user
        case assistant
        case tool
    }
}

@MainActor
private final class AppViewModel: ObservableObject {
    enum Phase {
        case openAIAuth
        case projectSelection
        case workspace
    }

    @Published var phase: Phase = .openAIAuth
    @Published var selectedProjectURL: URL?
    @Published var conversations: [ConversationSummary] = []
    @Published var selectedConversationID: Int64?
    @Published var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published var statusText = "OpenAI provider only."
    @Published var errorText: String?
    @Published var isBusy = false

    private let sidecar = SidecarClient()
    private var storeTask: Task<Void, Never>?
    private var store: SQLiteStore?
    private var isSessionInitialized = false

    init() {
        storeTask = Task {
            do {
                self.store = try await SQLiteStore()
            } catch {
                self.errorText = error.localizedDescription
            }
        }
    }

    func loginWithOpenAI() {
        isBusy = true
        errorText = nil
        statusText = "Opening browser for OpenAI login..."
        Task {
            do {
                try await sidecar.loginWithOpenAI { progress in
                    Task { @MainActor in
                        self.statusText = progress
                    }
                }
                statusText = "OpenAI OAuth login complete."
                phase = .projectSelection
            } catch {
                errorText = error.localizedDescription
            }
            isBusy = false
        }
    }

    func pickProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Project"
        panel.message = "Choose a local project folder."

        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedProjectURL = url
        phase = .workspace
        statusText = "Project selected: \(url.lastPathComponent)"
        errorText = nil

        Task {
            await ensureSession()
            await loadConversations()
        }
    }

    func createNewConversation() {
        guard let projectPath = selectedProjectURL?.path else { return }
        Task {
            do {
                guard let store else { return }
                let convo = try await store.createConversation(projectPath: projectPath)
                conversations.insert(convo, at: 0)
                selectedConversationID = convo.id
                messages = []
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    func selectConversation(_ id: Int64?) {
        guard let id else { return }
        Task {
            do {
                guard let store else { return }
                let rows = try await store.listMessages(conversationID: id)
                messages = rows.map { row in
                    let role: ChatMessage.Role
                    switch row.role {
                    case "user": role = .user
                    case "assistant": role = .assistant
                    default: role = .tool
                    }
                    return ChatMessage(role: role, text: row.text)
                }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    func sendPrompt() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let conversationID = selectedConversationID else {
            errorText = "Create or select a chat first."
            return
        }

        draft = ""
        messages.append(ChatMessage(role: .user, text: text))
        let assistantIndex = messages.count
        messages.append(ChatMessage(role: .assistant, text: ""))
        isBusy = true
        errorText = nil

        Task {
            do {
                if let store {
                    try await store.appendMessage(conversationID: conversationID, role: "user", text: text)
                }

                let response = try await sidecar.prompt(
                    text,
                    onDelta: { delta in
                        Task { @MainActor in
                            guard self.messages.indices.contains(assistantIndex) else { return }
                            self.messages[assistantIndex].text += delta
                        }
                    },
                    onToolEvent: { event in
                        Task { @MainActor in
                            switch event {
                            case .start(let msg), .update(let msg), .end(let msg):
                                self.messages.append(ChatMessage(role: .tool, text: msg))
                            }
                        }
                    }
                )

                if messages.indices.contains(assistantIndex),
                   messages[assistantIndex].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages[assistantIndex].text = response
                }

                if let store {
                    let assistantText = messages.indices.contains(assistantIndex) ? messages[assistantIndex].text : response
                    try await store.appendMessage(conversationID: conversationID, role: "assistant", text: assistantText)
                }
                await loadConversations()
            } catch {
                errorText = error.localizedDescription
            }
            isBusy = false
        }
    }

    private func ensureSession() async {
        guard !isSessionInitialized else { return }
        guard let projectURL = selectedProjectURL else { return }

        isBusy = true
        do {
            let model = try await sidecar.initialize(projectPath: projectURL.path)
            statusText = "OpenAI connected. Model: \(model)"
            isSessionInitialized = true
        } catch {
            errorText = "Failed to initialize agent: \(error.localizedDescription)"
        }
        isBusy = false
    }

    private func loadConversations() async {
        guard let projectPath = selectedProjectURL?.path else { return }
        do {
            guard let store else { return }
            var rows = try await store.listConversations(projectPath: projectPath)
            if rows.isEmpty {
                let first = try await store.createConversation(projectPath: projectPath)
                rows = [first]
            }
            conversations = rows

            if selectedConversationID == nil || !rows.contains(where: { $0.id == selectedConversationID }) {
                selectedConversationID = rows.first?.id
            }
            selectConversation(selectedConversationID)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct RootView: View {
    @StateObject private var model = AppViewModel()

    var body: some View {
        Group {
            switch model.phase {
            case .openAIAuth:
                OpenAIAuthView(model: model)
            case .projectSelection:
                ProjectSelectionView(model: model)
            case .workspace:
                WorkspaceView(model: model)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.phase)
    }
}

private struct OpenAIAuthView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(nsColor: .windowBackgroundColor), Color(nsColor: .underPageBackgroundColor)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 18) {
                Image(systemName: "sparkles")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text("Sign In with OpenAI")
                    .font(.title2.weight(.semibold))

                Text("Other providers are disabled.")
                    .foregroundStyle(.secondary)

                Button("Login with OpenAI", action: model.loginWithOpenAI)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)

                if let errorText = model.errorText {
                    Text(errorText)
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 26)
            .background {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.regularMaterial)
            }
            .frame(maxWidth: 520)
            .padding(24)
        }
    }
}

private struct ProjectSelectionView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        VStack(spacing: 16) {
            Text("Choose a Project")
                .font(.title2.weight(.semibold))
            Text("Create a new agent workspace by selecting a local folder in Finder.")
                .foregroundStyle(.secondary)
            Button("New Project", action: model.pickProject)
                .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.regularMaterial)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(32)
    }
}

private struct WorkspaceView: View {
    @ObservedObject var model: AppViewModel

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 10) {
                Button("New Chat", action: model.createNewConversation)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .leading)

                List(selection: $model.selectedConversationID) {
                    ForEach(model.conversations) { convo in
                        Text(convo.title)
                            .tag(Optional(convo.id))
                    }
                }
                .listStyle(.sidebar)
            }
            .padding(10)
            .navigationTitle("Chats")
            .onChange(of: model.selectedConversationID) { _, value in
                model.selectConversation(value)
            }
        } detail: {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if model.messages.isEmpty {
                            Text("Ask the coding agent to inspect, edit, or run commands in your project.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 24)
                        } else {
                            ForEach(model.messages) { message in
                                MessageBubble(message: message)
                                    .id(message.id)
                            }
                        }
                    }
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 8)
                }
                .navigationTitle(model.selectedProjectURL?.lastPathComponent ?? "Agent")
                .safeAreaInset(edge: .bottom) {
                    ComposerBar(
                        draft: $model.draft,
                        isBusy: model.isBusy,
                        onSend: model.sendPrompt
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 14)
                }
                .onChange(of: model.messages.count) { _, _ in
                    guard let lastID = model.messages.last?.id else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 6) {
                        Text(model.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let errorText = model.errorText {
                            Text(errorText)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
    }
}

private struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            switch message.role {
            case .assistant:
                bubble
                Spacer(minLength: 80)
            case .user:
                Spacer(minLength: 80)
                bubble
            case .tool:
                bubble
                Spacer(minLength: 80)
            }
        }
    }

    private var bubble: some View {
        MarkdownTextView(text: message.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .modifier(MessageBubbleBackground(role: message.role))
    }
}

private struct MarkdownTextView: View {
    let text: String

    var body: some View {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )

        if let markdown = try? AttributedString(markdown: normalized, options: options) {
            Text(markdown)
                .textSelection(.enabled)
        } else {
            Text(normalized)
                .textSelection(.enabled)
        }
    }
}

private struct MessageBubbleBackground: ViewModifier {
    let role: ChatMessage.Role

    @ViewBuilder
    func body(content: Content) -> some View {
        switch role {
        case .user:
            content.background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            }
        case .assistant:
            content
        case .tool:
            content
                .font(.caption)
                .foregroundStyle(.secondary)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.thinMaterial)
                }
        }
    }
}

private struct ComposerBar: View {
    @Binding var draft: String
    let isBusy: Bool
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TextField("Ask the coding agent", text: $draft)
                .textFieldStyle(.plain)
                .onSubmit(onSend)
                .disabled(isBusy)

            if #available(macOS 26.0, *) {
                Button(action: onSend) {
                    Image(systemName: "paperplane.fill")
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(isBusy)
            } else {
                Button(action: onSend) {
                    Image(systemName: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 560)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.8)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

import SwiftUI
import AppKit
import MarkdownUI

struct NewChatActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct CanCreateNewChatKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var newChatAction: (() -> Void)? {
        get { self[NewChatActionKey.self] }
        set { self[NewChatActionKey.self] = newValue }
    }

    var canCreateNewChat: Bool? {
        get { self[CanCreateNewChatKey.self] }
        set { self[CanCreateNewChatKey.self] = newValue }
    }
}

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

private struct ProjectConversationGroup: Identifiable, Hashable {
    let project: ProjectSummary
    let conversations: [ConversationSummary]

    var id: String { project.path }
}

@MainActor
private final class AppViewModel: ObservableObject {
    private static let lastProjectPathKey = "kronos.lastProjectPath"

    enum Phase {
        case openAIAuth
        case projectSelection
        case workspace
    }

    @Published var phase: Phase = .openAIAuth
    @Published var selectedProjectURL: URL?
    @Published var projectGroups: [ProjectConversationGroup] = []
    @Published var expandedProjectPaths: Set<String> = []
    @Published var selectedConversationID: Int64?
    @Published var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published var statusText = "OpenAI provider only."
    @Published var errorText: String?
    @Published var isBusy = false

    private let sidecar = SidecarClient()
    private var storeTask: Task<Void, Never>?
    private var store: SQLiteStore?
    private var initializedProjectPath: String?
    private var conversationProjectPathByID: [Int64: String] = [:]

    init() {
        storeTask = Task {
            do {
                self.store = try await SQLiteStore()
            } catch {
                self.errorText = error.localizedDescription
            }
        }
        Task {
            await determineInitialPhase()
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
        openProject(url)
    }

    func openProject(_ url: URL) {
        selectedProjectURL = url
        phase = .workspace
        statusText = "Project selected: \(url.lastPathComponent)"
        errorText = nil
        expandedProjectPaths.insert(url.path)
        UserDefaults.standard.set(url.path, forKey: Self.lastProjectPathKey)

        Task {
            await ensureSession()
            await loadSidebarData()
        }
    }

    func createNewConversation(in projectPath: String? = nil) {
        guard let targetPath = projectPath ?? selectedProjectURL?.path else { return }
        Task {
            do {
                guard let store else { return }
                if selectedProjectURL?.path != targetPath {
                    selectedProjectURL = URL(fileURLWithPath: targetPath, isDirectory: true)
                }
                expandedProjectPaths.insert(targetPath)
                await ensureSession()
                let convo = try await store.createConversation(projectPath: targetPath)
                selectedConversationID = convo.id
                messages = []
                await loadSidebarData()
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
                if let projectPath = conversationProjectPathByID[id] {
                    if selectedProjectURL?.path != projectPath {
                        selectedProjectURL = URL(fileURLWithPath: projectPath, isDirectory: true)
                    }
                    expandedProjectPaths.insert(projectPath)
                    await ensureSession()
                }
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
                    try await store.maybeSetConversationTitleFromFirstUserMessage(conversationID: conversationID, text: text)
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
                await loadSidebarData()
            } catch {
                errorText = error.localizedDescription
            }
            isBusy = false
        }
    }

    func deleteConversation(_ id: Int64) {
        Task {
            do {
                guard let store else { return }
                try await store.deleteConversation(id: id)
                if selectedConversationID == id {
                    selectedConversationID = nil
                    messages = []
                }
                await loadSidebarData()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func ensureSession() async {
        guard let projectURL = selectedProjectURL else { return }
        guard initializedProjectPath != projectURL.path else { return }

        isBusy = true
        do {
            let model = try await sidecar.initialize(projectPath: projectURL.path)
            statusText = "OpenAI connected. Model: \(model)"
            initializedProjectPath = projectURL.path
        } catch {
            initializedProjectPath = nil
            errorText = "Failed to initialize agent: \(error.localizedDescription)"
        }
        isBusy = false
    }

    private func loadSidebarData() async {
        do {
            guard let store else { return }

            if let selectedProjectPath = selectedProjectURL?.path {
                _ = try await store.listConversations(projectPath: selectedProjectPath)
            }

            let projects = try await store.listProjects()
            var groups: [ProjectConversationGroup] = []
            var conversationMap: [Int64: String] = [:]

            for project in projects {
                var conversations = try await store.listConversations(projectPath: project.path)
                if project.path == selectedProjectURL?.path, conversations.isEmpty {
                    let first = try await store.createConversation(projectPath: project.path)
                    conversations = [first]
                }
                for convo in conversations {
                    conversationMap[convo.id] = project.path
                }
                groups.append(ProjectConversationGroup(project: project, conversations: conversations))
            }

            projectGroups = groups
            conversationProjectPathByID = conversationMap

            if let selectedProjectPath = selectedProjectURL?.path {
                expandedProjectPaths.insert(selectedProjectPath)
            }

            if let current = selectedConversationID, conversationProjectPathByID[current] != nil {
                selectConversation(current)
                return
            }

            let preferred = groups.first(where: { $0.project.path == selectedProjectURL?.path })?.conversations.first?.id
            let fallback = groups.first?.conversations.first?.id
            selectedConversationID = preferred ?? fallback
            selectConversation(selectedConversationID)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func determineInitialPhase() async {
        do {
            if try await sidecar.hasOpenAIAuth() {
                if let restoredProject = await resolveStartupProjectURL() {
                    openProject(restoredProject)
                    return
                }
                phase = .projectSelection
                statusText = "OpenAI credentials detected."
            }
        } catch {
            // Keep login phase if auth check fails.
        }
    }

    private func resolveStartupProjectURL() async -> URL? {
        if let lastPath = UserDefaults.standard.string(forKey: Self.lastProjectPathKey),
           isExistingDirectory(lastPath) {
            return URL(fileURLWithPath: lastPath, isDirectory: true)
        }

        for _ in 0..<20 where store == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let store else { return nil }

        do {
            let projects = try await store.listProjects()
            if let path = projects.first(where: { isExistingDirectory($0.path) })?.path {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        } catch {
            return nil
        }
        return nil
    }

    private func isExistingDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue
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
                    .focusedSceneValue(\.newChatAction, { model.createNewConversation() })
                    .focusedSceneValue(\.canCreateNewChat, model.selectedProjectURL != nil)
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

            VStack(spacing: 8) {
                PrimaryActionButton(
                    title: "Login with OpenAI",
                    systemImage: "lock.open.display",
                    isDisabled: model.isBusy,
                    action: model.loginWithOpenAI
                )
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

                if let errorText = model.errorText {
                    Text(errorText)
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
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
            PrimaryActionButton(
                title: "New Project",
                systemImage: "folder.badge.plus",
                action: model.pickProject
            )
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
                PrimaryActionButton(
                    title: "Open Project",
                    systemImage: "folder",
                    action: model.pickProject
                )
                    .frame(maxWidth: .infinity, alignment: .leading)

                List(selection: $model.selectedConversationID) {
                    ForEach(model.projectGroups) { group in
                        ProjectFolderHeader(
                            name: group.project.name,
                            isExpanded: model.expandedProjectPaths.contains(group.project.path),
                            onToggle: { toggleProjectExpansion(group.project.path) },
                            onNewChat: { model.createNewConversation(in: group.project.path) }
                        )
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))

                        if model.expandedProjectPaths.contains(group.project.path) {
                            ForEach(group.conversations) { convo in
                                ConversationTitleRow(
                                    title: convo.title,
                                    onDelete: { model.deleteConversation(convo.id) }
                                )
                                    .tag(Optional(convo.id))
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .onDeleteCommand {
                    guard let selectedID = model.selectedConversationID else { return }
                    model.deleteConversation(selectedID)
                }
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

    private func toggleProjectExpansion(_ projectPath: String) {
        if model.expandedProjectPaths.contains(projectPath) {
            model.expandedProjectPaths.remove(projectPath)
        } else {
            model.expandedProjectPaths.insert(projectPath)
        }
    }
}

private struct PrimaryActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .modifier(PrimaryActionStyle())
        .modifier(PointingHandCursor())
        .disabled(isDisabled)
    }
}

private struct PrimaryActionStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

private struct ConversationTitleRow: View {
    let title: String
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button(role: .destructive, action: onDelete) {
                Label("Delete Chat", systemImage: "trash")
            }
        }
    }
}

private struct ProjectFolderHeader: View {
    let name: String
    let isExpanded: Bool
    let onToggle: () -> Void
    let onNewChat: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                }
            }
            .buttonStyle(.plain)
            .modifier(PointingHandCursor())

            Spacer(minLength: 0)
            Button(action: onNewChat) {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .modifier(PointingHandCursor())
            .help("New chat in \(name)")
        }
    }
}

private struct PointingHandCursor: ViewModifier {
    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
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

    private static let chatTheme = Theme.gitHub
        .text {
            ForegroundColor(.primary)
            BackgroundColor(nil)
            FontSize(14)
        }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.85))
            ForegroundColor(.primary)
            BackgroundColor(nil)
        }
        .codeBlock { configuration in
            ScrollView(.horizontal, showsIndicators: false) {
                configuration.label
                    .padding(.vertical, 2)
                    .markdownTextStyle {
                        FontFamilyVariant(.monospaced)
                        FontSize(.em(0.9))
                        ForegroundColor(.primary)
                        BackgroundColor(nil)
                    }
            }
            .markdownMargin(top: 0, bottom: 16)
        }

    var body: some View {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let renderedMarkdown = preserveSingleLineBreaks(in: normalized)
        Markdown(renderedMarkdown)
            .markdownTheme(Self.chatTheme)
            .textSelection(.enabled)
    }

    private func preserveSingleLineBreaks(in markdown: String) -> String {
        let lines = markdown.components(separatedBy: "\n")
        guard lines.count > 1 else { return markdown }

        var output: [String] = []
        output.reserveCapacity(lines.count)
        var insideFence = false

        for index in lines.indices {
            var line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                insideFence.toggle()
            }

            if !insideFence && index < lines.count - 1 {
                let next = lines[index + 1]
                if !line.isEmpty && !next.isEmpty && !line.hasSuffix("  ") {
                    line += "  "
                }
            }
            output.append(line)
        }

        return output.joined(separator: "\n")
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
        .modifier(ComposerBarSurface())
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct ComposerBarSurface: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.clear)
                    .glassEffect()
            }
        } else {
            content
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(.regularMaterial)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.8)
                }
        }
    }
}

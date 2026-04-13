import SwiftUI
import AppKit

private struct ChatMessage: Identifiable, Hashable {
    let id = UUID()
    let role: Role
    let text: String

    enum Role {
        case user
        case assistant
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
    @Published var messages: [ChatMessage] = []
    @Published var draft = ""
    @Published var statusText = "OpenAI provider only."
    @Published var errorText: String?
    @Published var isBusy = false

    private let sidecar = SidecarClient()
    private var isSessionInitialized = false

    func loginWithOpenAI() {
        isBusy = true
        errorText = nil
        Task {
            do {
                try await sidecar.loginWithOpenAI()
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
        Task { await ensureSession() }
    }

    func sendPrompt() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        draft = ""
        messages.append(ChatMessage(role: .user, text: text))
        isBusy = true
        errorText = nil

        Task {
            await ensureSession()
            do {
                let response = try await sidecar.prompt(text)
                messages.append(ChatMessage(role: .assistant, text: response))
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
            let model = try await sidecar.initialize(
                projectPath: projectURL.path
            )
            statusText = "OpenAI connected. Model: \(model)"
            isSessionInitialized = true
        } catch {
            errorText = "Failed to initialize agent: \(error.localizedDescription)"
        }
        isBusy = false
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
            List {
                if let projectURL = model.selectedProjectURL {
                    Label(projectURL.lastPathComponent, systemImage: "folder")
                }
            }
            .navigationTitle("Projects")
            .listStyle(.sidebar)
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
        Text(message.text)
            .textSelection(.enabled)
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

import Foundation

actor SidecarClient {
    enum ToolEvent {
        case start(String)
        case update(String)
        case end(String)
    }

    private enum SidecarError: LocalizedError {
        case sidecarNotFound
        case processUnavailable
        case malformedResponse
        case requestFailed(String)

        var errorDescription: String? {
            switch self {
            case .sidecarNotFound:
                return "Could not locate sidecar/dist/index.js. Run the build script once to compile the sidecar."
            case .processUnavailable:
                return "Sidecar process is unavailable."
            case .malformedResponse:
                return "Sidecar returned malformed data."
            case .requestFailed(let message):
                return message
            }
        }
    }

    private struct SidecarRequest: Codable {
        let id: String
        let type: String
        let projectPath: String?
        let text: String?
    }

    private struct SidecarResponse: Codable {
        let id: String?
        let type: String
        let stage: String?
        let model: String?
        let text: String?
        let error: String?
    }

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var pending: [String: CheckedContinuation<SidecarResponse, Error>] = [:]
    private var readBuffer = Data()
    private var oauthProgressHandler: (@Sendable (String) -> Void)?
    private var promptDeltaHandlers: [String: (@Sendable (String) -> Void)] = [:]
    private var toolEventHandlers: [String: (@Sendable (ToolEvent) -> Void)] = [:]

    func loginWithOpenAI(onProgress: @escaping @Sendable (String) -> Void) async throws {
        try startProcessIfNeeded()
        oauthProgressHandler = onProgress
        let response = try await sendRequest(
            type: "oauth_login",
            projectPath: nil,
            text: nil
        )
        oauthProgressHandler = nil
        if response.type == "error" {
            throw SidecarError.requestFailed(response.error ?? "OAuth login failed.")
        }
    }

    func hasOpenAIAuth() async throws -> Bool {
        try startProcessIfNeeded()
        let response = try await sendRequest(
            type: "auth_status",
            projectPath: nil,
            text: nil
        )
        guard response.type == "auth_status" else {
            throw SidecarError.malformedResponse
        }
        return response.text == "true"
    }

    func initialize(projectPath: String) async throws -> String {
        try startProcessIfNeeded()
        let response = try await sendRequest(
            type: "init",
            projectPath: projectPath,
            text: nil
        )
        guard response.type == "init_ok" else {
            throw SidecarError.requestFailed(response.error ?? "Initialization failed.")
        }
        return response.model ?? "openai/unknown"
    }

    func prompt(
        _ text: String,
        onDelta: @escaping @Sendable (String) -> Void,
        onToolEvent: @escaping @Sendable (ToolEvent) -> Void
    ) async throws -> String {
        let response = try await sendRequest(
            type: "prompt",
            projectPath: nil,
            text: text,
            onDelta: onDelta,
            onToolEvent: onToolEvent
        )
        guard response.type == "prompt_result" else {
            throw SidecarError.requestFailed(response.error ?? "Prompt failed.")
        }
        return response.text ?? ""
    }

    private func startProcessIfNeeded() throws {
        if process != nil { return }

        guard let sidecarPath = locateSidecarScript() else {
            throw SidecarError.sidecarNotFound
        }

        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", sidecarPath.path]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { await self?.consumeOutputData(data) }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if let text = String(data: data, encoding: .utf8) {
                fputs("[sidecar] \(text)", stderr)
            }
        }

        process.terminationHandler = { [weak self] _ in
            Task { await self?.handleTermination() }
        }

        try process.run()

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }

    private func handleTermination() {
        for (_, continuation) in pending {
            continuation.resume(throwing: SidecarError.processUnavailable)
        }
        pending.removeAll()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        readBuffer.removeAll(keepingCapacity: false)
    }

    private func sendRequest(
        type: String,
        projectPath: String?,
        text: String?,
        onDelta: (@Sendable (String) -> Void)? = nil,
        onToolEvent: (@Sendable (ToolEvent) -> Void)? = nil
    ) async throws -> SidecarResponse {
        guard let stdin = stdinPipe?.fileHandleForWriting else {
            throw SidecarError.processUnavailable
        }

        let id = UUID().uuidString
        let request = SidecarRequest(
            id: id,
            type: type,
            projectPath: projectPath,
            text: text
        )
        let payload = try JSONEncoder().encode(request)

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            if let onDelta {
                promptDeltaHandlers[id] = onDelta
            }
            if let onToolEvent {
                toolEventHandlers[id] = onToolEvent
            }
            stdin.write(payload)
            stdin.write(Data([0x0A]))
        }
    }

    private func consumeOutputData(_ data: Data) {
        readBuffer.append(data)

        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.prefix(upTo: newlineIndex)
            readBuffer.removeSubrange(...newlineIndex)

            guard !lineData.isEmpty else { continue }
            guard let response = try? JSONDecoder().decode(SidecarResponse.self, from: lineData) else {
                continue
            }
            if response.type == "oauth_progress" {
                let progressText = response.text ?? response.stage ?? "Completing login..."
                if let handler = oauthProgressHandler {
                    handler(progressText)
                }
                continue
            }
            if response.type == "prompt_delta", let responseID = response.id {
                if let delta = response.text, let handler = promptDeltaHandlers[responseID] {
                    handler(delta)
                }
                continue
            }
            if response.type == "tool_start", let responseID = response.id {
                if let text = response.text, let handler = toolEventHandlers[responseID] {
                    handler(.start(text))
                }
                continue
            }
            if response.type == "tool_update", let responseID = response.id {
                if let text = response.text, let handler = toolEventHandlers[responseID] {
                    handler(.update(text))
                }
                continue
            }
            if response.type == "tool_end", let responseID = response.id {
                if let text = response.text, let handler = toolEventHandlers[responseID] {
                    handler(.end(text))
                }
                continue
            }
            guard let responseID = response.id else { continue }
            guard let continuation = pending.removeValue(forKey: responseID) else {
                continue
            }
            promptDeltaHandlers.removeValue(forKey: responseID)
            toolEventHandlers.removeValue(forKey: responseID)
            continuation.resume(returning: response)
        }
    }

    private func locateSidecarScript() -> URL? {
        let manager = FileManager.default
        var roots: [URL] = [URL(fileURLWithPath: manager.currentDirectoryPath)]

        if let executableURL = Bundle.main.executableURL {
            var candidate = executableURL.deletingLastPathComponent()
            for _ in 0..<4 {
                candidate.deleteLastPathComponent()
            }
            roots.append(candidate)
        }

        if let envRoot = ProcessInfo.processInfo.environment["KRONOS_ROOT"] {
            roots.append(URL(fileURLWithPath: envRoot))
        }

        for root in roots {
            let script = root.appendingPathComponent("sidecar/dist/index.js")
            if manager.fileExists(atPath: script.path) {
                return script
            }
        }

        return nil
    }
}

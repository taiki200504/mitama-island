import Foundation

/// Provider-native questions rendered through the island’s structured prompt.
public struct PaseoQuestion: Equatable, Sendable {
    public var agentID: String
    public var requestID: String
    public var sessionID: String
    public var title: String
    public var cwd: String
    public var input: ClaudeHookJSONValue
    public var prompt: QuestionPrompt
    public var isUnsupported: Bool { prompt.questions.isEmpty }
}

public enum PaseoQuestionError: Error { case invalidResponse, invalidAnswer, expired, sending }

public struct PaseoMCPClient: Sendable {
    private static let localEndpoint = URL(string: "http://127.0.0.1:6767/mcp/agents")!
    public var endpoint: URL
    public init(endpoint: URL = URL(string: "http://127.0.0.1:6767/mcp/agents")!) {
        self.endpoint = endpoint
    }

    /// One session for every call. A fresh session per call opened a new TCP
    /// connection to the daemon every few seconds (the 3 s poll plus one status
    /// call per agent). The per-request `timeoutInterval` still bounds each call.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public func call(_ name: String, arguments: ClaudeHookJSONValue) async throws -> ClaudeHookJSONValue {
        let id = UUID().uuidString
        let request = try makeRequest(name, arguments: arguments, id: id) {
            Self.localCredential()
        }
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw PaseoQuestionError.invalidResponse }
        return try Self.decode(data, id: id)
    }

    func makeRequest(
        _ name: String, arguments: ClaudeHookJSONValue, id: String, token: () -> String?
    ) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = name == "respond_to_permission" ? 10 : 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if endpoint == Self.localEndpoint, let bearer = token() {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(ClaudeHookJSONValue.object([
            "jsonrpc": .string("2.0"), "id": .string(id), "method": .string("tools/call"),
            "params": .object(["name": .string(name), "arguments": arguments])
        ]))
        return request
    }

    static func localCredential(
        home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".paseo")
    ) -> String? {
        // Paseo rotates this credential when the daemon restarts. Match its
        // published local endpoint before using the same credential as its CLI.
        let lockURL = home.appendingPathComponent("paseo.pid")
        guard let lock = try? Data(contentsOf: lockURL),
              let daemon = try? JSONSerialization.jsonObject(with: lock) as? [String: Any],
              let listen = daemon["listen"] as? String,
              ["127.0.0.1:6767", "localhost:6767", "tcp://127.0.0.1:6767"].contains(listen) else { return nil }

        let credentialURL = home.appendingPathComponent("local-credential")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: credentialURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? Int == Int(getuid()),
              attributes[.posixPermissions] as? Int == 0o600,
              let size = attributes[.size] as? Int, (43...45).contains(size),
              let contents = try? String(contentsOf: credentialURL, encoding: .utf8) else { return nil }

        let token = contents.trimmingCharacters(in: .newlines)
        return token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) == nil ? nil : token
    }

    public static func decode(_ data: Data, id: String? = nil) throws -> ClaudeHookJSONValue {
        let decoder = JSONDecoder()
        var envelopes: [ClaudeHookJSONValue] = []
        if let value = try? decoder.decode(ClaudeHookJSONValue.self, from: data) { envelopes.append(value) }
        else if let text = String(data: data, encoding: .utf8) {
            // SSE can contain unrelated notifications and multiple data lines.
            for event in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
                let payload = event.components(separatedBy: "\n").filter { $0.hasPrefix("data:") }
                    .map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
                if let value = try? decoder.decode(ClaudeHookJSONValue.self, from: Data(payload.utf8)) { envelopes.append(value) }
            }
        }
        for envelope in envelopes {
            guard let object = envelope.paseoObject, id == nil || object["id"]?.paseoString == id else { continue }
            guard object["error"] == nil, let result = object["result"]?.paseoObject,
                  result["isError"]?.paseoBool != true else { throw PaseoQuestionError.invalidResponse }
            if let structured = result["structuredContent"] { return structured }
            for block in result["content"]?.paseoArray ?? [] {
                if let text = block.paseoObject?["text"]?.paseoString,
                   let value = try? decoder.decode(ClaudeHookJSONValue.self, from: Data(text.utf8)) { return value }
            }
            throw PaseoQuestionError.invalidResponse
        }
        throw PaseoQuestionError.invalidResponse
    }
}

public struct PaseoPermissionAction: Equatable, Codable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var behavior: String
    public var variant: String?
    public var intent: String?
}

public struct PaseoPermissionContext: Equatable, Codable, Sendable {
    public var agentID: String
    public var requestID: String
    public var provider: String
    public var kind: String
    public var currentModeID: String?
    public var currentModeLabel: String?
    public var actions: [PaseoPermissionAction]
}

public struct PaseoAgentBinding: Equatable, Sendable {
    public var agentID: String
    public var sessionID: String
    public var provider: String
    public var hostProvider: String
    public var title: String
    public var cwd: String
    public var currentModeID: String?
    public var currentModeLabel: String?
    public var parentAgentID: String? = nil
    public var jumpTarget: JumpTarget {
        JumpTarget(terminalApp: "Paseo", workspaceName: cwd, paneTitle: title,
                   workingDirectory: cwd, terminalSessionID: sessionID,
                   paseoAgentID: agentID, paseoServerID: PaseoServerIdentity.read())
    }
}

enum PaseoProviderAliases {
    /// Paseo persists custom providers as `agents.providers.<id>.extends`.
    struct Configuration: Decodable {
        struct Agents: Decodable {
            struct Provider: Decodable { var extends: String? }
            var providers: [String: Provider]?
        }
        var agents: Agents?
    }
    static let values: [String: String] = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".paseo/config.json")
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return aliases(fromConfig: data)
    }()
    static func aliases(fromConfig data: Data) -> [String: String] {
        guard let config = try? JSONDecoder().decode(Configuration.self, from: data) else { return [:] }
        return config.agents?.providers?.compactMapValues(\.extends) ?? [:]
    }
    static func canonical(_ provider: String, aliases: [String: String]) -> String? {
        var value = provider
        var seen: Set<String> = []
        while let next = aliases[value] {
            guard seen.insert(value).inserted else { return nil }
            value = next
        }
        return ["claude", "codex", "opencode", "gemini", "acp"].contains(value) ? value : nil
    }
}

public enum PaseoServerIdentity {
    public static func read(url: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".paseo/server-id")) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 128,
              id.rangeOfCharacter(from: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.").inverted) == nil else { return nil }
        return id
    }
}

public struct PaseoPendingRequest: Equatable, Sendable {
    public var binding: PaseoAgentBinding
    public var requestID: String
    public var name: String
    public var kind: String
    public var input: ClaudeHookJSONValue
    public var toolUseID: String?
    public var question: PaseoQuestion?
    public var permission: PermissionRequest?
    /// Keep the entire provider request for stale-request validation.
    public var originalRequest: ClaudeHookJSONValue
    public var sessionID: String { binding.sessionID }
    public var context: PaseoPermissionContext {
        permission?.paseoContext ?? PaseoPermissionContext(
            agentID: binding.agentID, requestID: requestID, provider: binding.provider, kind: kind,
            currentModeID: binding.currentModeID, currentModeLabel: binding.currentModeLabel, actions: [])
    }
}

public enum PaseoConnectionState: String, Equatable, Sendable {
    case checking, connected, unavailable, stopped
}

@MainActor
public final class PaseoQuestionCoordinator {
    public typealias Call = @Sendable (String, ClaudeHookJSONValue) async throws -> ClaudeHookJSONValue
    private let call: Call
    private let providerAliases: [String: String]
    private var task: Task<Void, Never>?
    private var polling = false
    private var lifecycleGeneration: UInt64 = 0
    public private(set) var healthState: PaseoConnectionState = .checking
    public var onHealthChange: ((PaseoConnectionState) -> Void)?
    private var sending: Set<String> = []
    private var bindings: [String: PaseoAgentBinding] = [:]
    private var pendingCache: [String: (ids: Set<String>, pending: PaseoPendingRequest)] = [:]
    // A response may finish while a status read is suspended; never cache that stale read.
    private var cacheRevision: UInt64 = 0
    private var ambiguousBindingSessionIDs: Set<String> = []
    public private(set) var delegatedSessionIDs: Set<String> = []
    private var parentSessionIDs: [String: String] = [:]
    public func parentSessionID(for sessionID: String) -> String? { parentSessionIDs[sessionID] }
    public func knownBinding(sessionID: String) -> PaseoAgentBinding? { bindings[sessionID] }
    public var onDelegationChange: ((Set<String>) -> Void)?
    public private(set) var sessionsWithoutPending: Set<String> = []
    public private(set) var requests: [String: PaseoPendingRequest] = [:]
    public var questions: [String: PaseoQuestion] { requests.compactMapValues(\.question) }
    public var onChange: (([String: PaseoQuestion], [String: PaseoQuestion]) -> Void)?
    public var onRequestsChange: (([String: PaseoPendingRequest], [String: PaseoPendingRequest]) -> Void)?

    public init(call: @escaping Call = { name, input in try await PaseoMCPClient().call(name, arguments: input) }, providerAliases: [String: String]? = nil) {
        self.call = call
        self.providerAliases = providerAliases ?? PaseoProviderAliases.values
    }
    deinit { task?.cancel() }
    public func start() {
        guard task == nil else { return }
        pendingCache.removeAll()
        lifecycleGeneration &+= 1
        updateHealth(.checking)
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
    public func stop() {
        pendingCache.removeAll()
        lifecycleGeneration &+= 1
        task?.cancel()
        task = nil
        updateHealth(.stopped)
    }

    private func updateHealth(_ state: PaseoConnectionState) {
        guard healthState != state else { return }
        healthState = state
        onHealthChange?(state)
    }

    public func poll() async {
        guard !polling else { return }
        polling = true
        let generation = lifecycleGeneration
        var verifiedContact = false
        if healthState == .stopped { updateHealth(.checking) }
        let previousParentSessionIDs = parentSessionIDs
        defer { polling = false }
        do {
            let result = try await call("list_pending_permissions", .object([:]))
            guard generation == lifecycleGeneration else { return }
            guard let permissions = result.paseoObject?["permissions"]?.paseoArray else { throw PaseoQuestionError.invalidResponse }
            verifiedContact = true
            updateHealth(.connected)
            var requestIDs: [String: Set<String>] = [:]
            for value in permissions {
                guard let object = value.paseoObject,
                      let requestID = object["request"]?.paseoObject?["id"]?.paseoString,
                      let agentID = object["agentId"]?.paseoString, !agentID.isEmpty else { continue }
                requestIDs[agentID, default: []].insert(requestID)
            }
            pendingCache = pendingCache.filter { requestIDs[$0.key] == $0.value.ids && !sending.contains($0.key) }
            var found = requests.filter { sending.contains($0.value.binding.agentID) }
            var ambiguous: Set<String> = []
            var statusSnapshots: [String: ClaudeHookJSONValue] = [:]
            for agentID in requestIDs.keys.sorted() {
                try Task.checkCancellation()
                guard !sending.contains(agentID), let ids = requestIDs[agentID] else { continue }
                let binding: PaseoAgentBinding
                var pending: PaseoPendingRequest
                // Escalation labels can change without a new permission request ID.
                if let cached = pendingCache[agentID],
                   !(cached.pending.permission != nil && cached.pending.binding.parentAgentID != nil),
                   bindings[cached.pending.sessionID] == cached.pending.binding,
                   requests[cached.pending.sessionID] != nil {
                    pending = cached.pending
                    binding = pending.binding
                } else {
                    pendingCache.removeValue(forKey: agentID)
                    let revision = cacheRevision
                    let snapshot = try await statusSnapshot(agentID: agentID, snapshots: &statusSnapshots)
                    guard generation == lifecycleGeneration else { return }
                    guard let currentBinding = Self.binding(snapshot: snapshot, agentID: agentID, aliases: providerAliases) else { throw PaseoQuestionError.invalidResponse }
                    binding = currentBinding
                    if snapshot["pendingPermissions"]?.paseoArray?.isEmpty == true { sessionsWithoutPending.insert(binding.sessionID) }
                    else { sessionsWithoutPending.remove(binding.sessionID) }
                    guard let currentPending = Self.pending(snapshot: snapshot, binding: binding) else {
                        await updateDelegation(binding, snapshots: &statusSnapshots)
                        guard generation == lifecycleGeneration else { return }
                        bindings[binding.sessionID] = binding
                        continue
                    }
                    pending = currentPending
                    if revision == cacheRevision, !sending.contains(agentID) {
                        pendingCache[agentID] = (ids, pending)
                    }
                }
                await updateDelegation(binding, isPermission: pending.permission != nil, snapshots: &statusSnapshots)
                guard generation == lifecycleGeneration else { return }
                bindings[binding.sessionID] = binding
                if pending.question != nil && parentSessionIDs[binding.sessionID] == nil {
                    delegatedSessionIDs.remove(binding.sessionID)
                    onDelegationChange?(delegatedSessionIDs)
                }
                if ambiguous.contains(binding.sessionID) { continue }
                if let other = found[binding.sessionID], other.binding.agentID != agentID {
                    found.removeValue(forKey: binding.sessionID)
                    bindings.removeValue(forKey: binding.sessionID)
                    ambiguous.insert(binding.sessionID)
                    continue
                }
                if var permission = pending.permission,
                   let parentID = binding.parentAgentID, parentID != binding.agentID {
                    let heading = await approvalHeading(for: pending, snapshots: &statusSnapshots)
                    guard generation == lifecycleGeneration else { return }
                    permission.summary = heading + "\n" + permission.summary
                    pending.permission = permission
                }
                if let old = requests[binding.sessionID], old.requestID == pending.requestID,
                   old.originalRequest == pending.originalRequest {
                    pending.question = old.question
                    if var permission = pending.permission, let oldID = old.permission?.id {
                        permission.id = oldID
                        pending.permission = permission
                    }
                }
                found[binding.sessionID] = pending
            }
            ambiguousBindingSessionIDs.formUnion(ambiguous)
            try Task.checkCancellation()
            guard generation == lifecycleGeneration else { return }
            let previous = requests
            requests = found
            if previous != found || previousParentSessionIDs != parentSessionIDs {
                onRequestsChange?(found, previous)
                onChange?(questions, previous.compactMapValues(\.question))
            }
        } catch {
            if generation == lifecycleGeneration, !verifiedContact { updateHealth(.unavailable) }
            // An unavailable daemon never erases retained actionable cards.
        }
    }

    /// A known native identity needs one status check; only unbound sessions require discovery.
    public func resolveBinding(sessionID: String, agentID: String? = nil) async throws -> PaseoAgentBinding {
        guard !ambiguousBindingSessionIDs.contains(sessionID) else { throw PaseoQuestionError.expired }
        let known = bindings[sessionID]
        if let exactID = known?.agentID ?? agentID {
            let result = try await call("get_agent_status", .object(["agentId": .string(exactID)]))
            guard let snapshot = result.paseoObject?["snapshot"]?.paseoObject,
                  Self.parentCanHandle(snapshot: snapshot, parentID: exactID),
                  let current = Self.binding(snapshot: snapshot, agentID: exactID, aliases: providerAliases),
                  current.sessionID == sessionID,
                  known == nil || current.provider == known?.provider,
                  agentID == nil || current.agentID == agentID else { throw PaseoQuestionError.expired }
            bindings[sessionID] = current
            return current
        }
        let matches = try await reconcileBindings(sessionIDs: [sessionID])
        guard let match = matches[sessionID] else { throw PaseoQuestionError.expired }
        return try await resolveBinding(sessionID: sessionID, agentID: match.agentID)
    }

    public func reconcileBindings(sessionIDs: Set<String>) async throws -> [String: PaseoAgentBinding] {
        guard !sessionIDs.isEmpty else { return [:] }
        let result = try await call("list_agents", .object(["limit": .number(200), "sinceHours": .number(720)]))
        guard let agents = result.paseoObject?["agents"]?.paseoArray else { throw PaseoQuestionError.invalidResponse }
        var matches: [String: PaseoAgentBinding] = [:]
        var ambiguous: Set<String> = []
        var statusSnapshots: [String: ClaudeHookJSONValue] = [:]
        for agent in agents {
            try Task.checkCancellation()
            guard let id = agent.paseoObject?["id"]?.paseoString else { continue }
            let snapshot = try await statusSnapshot(agentID: id, snapshots: &statusSnapshots)
            guard let binding = Self.binding(snapshot: snapshot, agentID: id, aliases: providerAliases), sessionIDs.contains(binding.sessionID) else { continue }
            if matches[binding.sessionID] != nil { ambiguous.insert(binding.sessionID); continue }
            await updateDelegation(binding, isPermission: Self.pending(snapshot: snapshot, binding: binding)?.permission != nil,
                                   snapshots: &statusSnapshots)
            matches[binding.sessionID] = binding
            if snapshot["pendingPermissions"]?.paseoArray?.isEmpty == true { sessionsWithoutPending.insert(binding.sessionID) }
            else { sessionsWithoutPending.remove(binding.sessionID) }
        }
        ambiguousBindingSessionIDs.subtract(sessionIDs)
        ambiguousBindingSessionIDs.formUnion(ambiguous)
        for id in ambiguous { matches.removeValue(forKey: id); bindings.removeValue(forKey: id); sessionsWithoutPending.remove(id) }
        bindings.merge(matches) { _, current in current }
        return matches
    }

    private func statusSnapshot(agentID: String, snapshots: inout [String: ClaudeHookJSONValue]) async throws -> [String: ClaudeHookJSONValue] {
        if let cached = snapshots[agentID] {
            guard let snapshot = cached.paseoObject else { throw PaseoQuestionError.invalidResponse }
            return snapshot
        }
        // Also remember failed lookups so siblings never repeat them within a poll.
        snapshots[agentID] = .null
        let result = try await call("get_agent_status", .object(["agentId": .string(agentID)]))
        guard let snapshot = result.paseoObject?["snapshot"]?.paseoObject else { throw PaseoQuestionError.invalidResponse }
        snapshots[agentID] = .object(snapshot)
        return snapshot
    }

    private func approvalHeading(for pending: PaseoPendingRequest, snapshots: inout [String: ClaudeHookJSONValue]) async -> String {
        func title(_ value: String?, agentID: String) -> String {
            let title = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty || title == "Paseo" ? String(agentID.prefix(8)) : title
        }
        var ancestors: [String] = []
        var seen: Set<String> = [pending.binding.agentID]
        var parentID = pending.binding.parentAgentID
        while let id = parentID, ancestors.count < 3, seen.insert(id).inserted {
            if let parent = bindings.values.first(where: { $0.agentID == id }) {
                ancestors.append(title(parent.title, agentID: id))
                parentID = parent.parentAgentID
            } else if let snapshot = try? await statusSnapshot(agentID: id, snapshots: &snapshots),
                      snapshot["id"]?.paseoString == id {
                ancestors.append(title(snapshot["title"]?.paseoString, agentID: id))
                parentID = snapshot["labels"]?.paseoObject?["paseo.parent-agent-id"]?.paseoString?.trimmingCharacters(in: .whitespacesAndNewlines)
                if parentID?.isEmpty == true { parentID = nil }
                if let parent = Self.binding(snapshot: snapshot, agentID: id, aliases: providerAliases) {
                    bindings[parent.sessionID] = parent
                }
            } else {
                ancestors.append(title(nil, agentID: id))
                break
            }
        }
        let escalated = snapshots[pending.binding.agentID]?.paseoObject?["labels"]?.paseoObject?["approval.escalate"]?.paseoString == pending.requestID
        let prefix = escalated ? "親が本人へ上げた: " : "子の承認: "
        let lineage = ancestors.isEmpty ? "" : "（親: \(ancestors.joined(separator: " ← "))）"
        return prefix + title(pending.binding.title, agentID: pending.binding.agentID) + lineage
    }

    /// Questions are forwarded to their parent; permissions stay directly actionable.
    private func updateDelegation(_ binding: PaseoAgentBinding, isPermission: Bool = false,
                                  snapshots: inout [String: ClaudeHookJSONValue]) async {
        var delegated = false
        parentSessionIDs.removeValue(forKey: binding.sessionID)
        if !isPermission, let parentID = binding.parentAgentID, parentID != binding.agentID,
           let snapshot = try? await statusSnapshot(agentID: parentID, snapshots: &snapshots) {
            delegated = Self.parentCanHandle(snapshot: snapshot, parentID: parentID)
            if delegated, let parent = Self.binding(snapshot: snapshot, agentID: parentID, aliases: providerAliases), parent.sessionID != binding.sessionID {
                bindings[parent.sessionID] = parent
                parentSessionIDs[binding.sessionID] = parent.sessionID
            }
        }
        let previous = delegatedSessionIDs
        if delegated { delegatedSessionIDs.insert(binding.sessionID) }
        else { delegatedSessionIDs.remove(binding.sessionID) }
        if previous != delegatedSessionIDs { onDelegationChange?(delegatedSessionIDs) }
    }

    static func parentCanHandle(snapshot: [String: ClaudeHookJSONValue], parentID: String) -> Bool {
        guard snapshot["id"]?.paseoString == parentID,
              let status = snapshot["status"]?.paseoString,
              ["initializing", "idle", "running"].contains(status),
              snapshot["providerUnavailable"]?.paseoBool != true else { return false }
        if let archived = snapshot["archivedAt"], archived != .null { return false }
        return true
    }

    public func needsParentHandoff(sessionID: String) -> Bool {
        requests[sessionID]?.question != nil && bindings[sessionID]?.parentAgentID != nil && !delegatedSessionIDs.contains(sessionID)
    }

    public func answer(sessionID: String, promptID: UUID, response: QuestionPromptResponse) async throws {
        guard let pending = requests[sessionID], let question = pending.question, question.prompt.id == promptID else { throw PaseoQuestionError.expired }
        guard !question.isUnsupported else { throw PaseoQuestionError.invalidAnswer }
        var answers = response.answers
        if answers.isEmpty, question.prompt.questions.count == 1,
           let raw = response.rawAnswer, let item = question.prompt.questions.first { answers[item.responseKey] = raw }
        // Older callers keyed Codex answers by text. Convert only when text is unambiguous.
        if pending.binding.provider == "codex" {
            for item in question.prompt.questions where answers[item.responseKey] == nil {
                if question.prompt.questions.filter({ $0.question == item.question }).count == 1,
                   let value = answers.removeValue(forKey: item.question) { answers[item.responseKey] = value }
            }
        }
        let keys = Set(question.prompt.questions.map(\.responseKey))
        guard Set(answers.keys) == keys, answers.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PaseoQuestionError.invalidAnswer
        }
        var input = pending.input.paseoObject ?? [:]
        if pending.binding.provider == "claude" {
            let payload = ClaudeHookPayload(cwd: question.cwd, hookEventName: .permissionRequest,
                                           sessionID: sessionID, toolName: "AskUserQuestion", toolInput: pending.input)
            let normalized = QuestionPromptResponse(answers: answers, annotations: response.annotations)
            input = BridgeServer.mergedClaudeQuestionInput(payload: payload, prompt: question.prompt, response: normalized).paseoObject ?? [:]
        } else { input["answers"] = .object(answers.mapValues { .string($0) }) }
        try await submit(pending, response: .object(["behavior": .string("allow"), "updatedInput": .object(input)]))
    }

    public func approve(sessionID: String, requestID: String, action: ApprovalAction) async throws -> PermissionResolution {
        guard let pending = requests[sessionID], pending.requestID == requestID,
              let permission = pending.permission else { throw PaseoQuestionError.expired }
        let context = pending.context
        guard !permission.requiresTerminalApproval else { throw PaseoQuestionError.invalidAnswer }
        var response: [String: ClaudeHookJSONValue] = [:]
        var resolution: PermissionResolution
        switch action {
        case .deny:
            response["behavior"] = .string("deny")
            resolution = .deny(message: "Paseoの要求を拒否しました。", interrupt: false)
            if !context.actions.isEmpty {
                guard let offered = context.actions.first(where: { $0.behavior == "deny" }) else { throw PaseoQuestionError.invalidAnswer }
                response["selectedActionId"] = .string(offered.id)
            }
        case .allowOnce:
            response["behavior"] = .string("allow")
            resolution = .allowOnce(updatedInput: pending.input)
            if !context.actions.isEmpty {
                let preservesBypass = pending.kind == "plan" && context.actions.contains { $0.intent == "implement_resume" }
                let offered = preservesBypass
                    ? context.actions.first(where: { $0.behavior == "allow" && $0.intent == "implement_resume" })
                        ?? context.actions.first(where: { $0.behavior == "allow" && $0.intent != "implement_resume" })
                    : context.actions.first(where: { $0.behavior == "allow" && $0.intent != "implement_resume" })
                guard let offered else { throw PaseoQuestionError.invalidAnswer }
                response["selectedActionId"] = .string(offered.id)
            }
        case let .paseoAction(requestID, id):
            guard requestID == pending.requestID, let offered = context.actions.first(where: { $0.id == id }), ["allow", "deny"].contains(offered.behavior) else { throw PaseoQuestionError.invalidAnswer }
            response["behavior"] = .string(offered.behavior)
            response["selectedActionId"] = .string(id)
            resolution = offered.behavior == "allow" ? .allowOnce(updatedInput: pending.input) : .deny(message: "Paseoの要求を拒否しました。", interrupt: false)
        case let .allowWithUpdates(updates):
            guard pending.binding.provider == "claude", pending.kind == "tool", !updates.isEmpty,
                  updates.allSatisfy({ permission.suggestedUpdates.contains($0) }) else { throw PaseoQuestionError.invalidAnswer }
            response["behavior"] = .string("allow")
            response["updatedPermissions"] = try JSONDecoder().decode(ClaudeHookJSONValue.self, from: JSONEncoder().encode(updates))
            resolution = .allowOnce(updatedInput: pending.input, updatedPermissions: updates)
        }
        if response["behavior"]?.paseoString == "allow" { response["updatedInput"] = pending.input }
        try await submit(pending, response: .object(response))
        return resolution
    }

    private func submit(_ pending: PaseoPendingRequest, response: ClaudeHookJSONValue) async throws {
        guard sending.insert(pending.binding.agentID).inserted else { throw PaseoQuestionError.sending }
        cacheRevision &+= 1
        pendingCache.removeValue(forKey: pending.binding.agentID)
        defer {
            sending.remove(pending.binding.agentID)
            cacheRevision &+= 1
            pendingCache.removeValue(forKey: pending.binding.agentID)
        }
        let status = try await call("get_agent_status", .object(["agentId": .string(pending.binding.agentID)]))
        guard let snapshot = status.paseoObject?["snapshot"]?.paseoObject,
              let binding = Self.binding(snapshot: snapshot, agentID: pending.binding.agentID, aliases: providerAliases), binding.sessionID == pending.sessionID,
              binding.provider == pending.binding.provider,
              let current = Self.pending(snapshot: snapshot, binding: binding, requestID: pending.requestID),
              current.originalRequest == pending.originalRequest else { throw PaseoQuestionError.expired }
        let result = try await call("respond_to_permission", .object([
            "agentId": .string(binding.agentID), "requestId": .string(pending.requestID), "response": response
        ]))
        guard result.paseoObject?["success"]?.paseoBool == true else { throw PaseoQuestionError.invalidResponse }
        if requests[pending.sessionID]?.requestID == pending.requestID { requests.removeValue(forKey: pending.sessionID) }
    }

    static func binding(snapshot: [String: ClaudeHookJSONValue], agentID: String, aliases: [String: String] = [:]) -> PaseoAgentBinding? {
        guard snapshot["id"]?.paseoString == agentID, let hostProvider = snapshot["provider"]?.paseoString,
              let provider = PaseoProviderAliases.canonical(hostProvider, aliases: aliases),
              let persistence = snapshot["persistence"]?.paseoObject,
              persistence["provider"]?.paseoString == nil || persistence["provider"]?.paseoString == hostProvider,
              let native = persistence["sessionId"]?.paseoString ?? persistence["nativeHandle"]?.paseoString, !native.isEmpty, !native.hasPrefix("{"), !native.hasPrefix("[") else { return nil }
        let mode = snapshot["currentModeId"]?.paseoString
        let label = snapshot["availableModes"]?.paseoArray?.first { $0.paseoObject?["id"]?.paseoString == mode }?.paseoObject?["label"]?.paseoString
        let rawParent = snapshot["labels"]?.paseoObject?["paseo.parent-agent-id"]?.paseoString?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PaseoAgentBinding(agentID: agentID, sessionID: native, provider: provider, hostProvider: hostProvider,
                                 title: snapshot["title"]?.paseoString ?? "Paseo", cwd: snapshot["cwd"]?.paseoString ?? "",
                                 currentModeID: mode, currentModeLabel: label ?? mode,
                                 parentAgentID: rawParent?.isEmpty == false ? rawParent : nil)
    }

    static func pending(snapshot: [String: ClaudeHookJSONValue], binding: PaseoAgentBinding, requestID: String? = nil) -> PaseoPendingRequest? {
        var unsupportedQuestion: PaseoPendingRequest?
        var permission: PaseoPendingRequest?
        for raw in snapshot["pendingPermissions"]?.paseoArray ?? [] {
            guard let object = raw.paseoObject, let id = object["id"]?.paseoString, !id.isEmpty,
                  requestID == nil || requestID == id,
                  object["provider"]?.paseoString == nil || object["provider"]?.paseoString == binding.provider,
                  let name = object["name"]?.paseoString else { continue }
            let kind = object["kind"]?.paseoString ?? (name == "AskUserQuestion" ? "question" : "tool")
            let input = object["input"] ?? .object([:])
            let toolID = object["metadata"]?.paseoObject?["toolUseId"]?.paseoString
            var pending = PaseoPendingRequest(binding: binding, requestID: id, name: name, kind: kind,
                                             input: input, toolUseID: toolID, question: nil, permission: nil, originalRequest: raw)
            if kind == "question" || name == "AskUserQuestion" {
                let prompt = questionPrompt(input: input, provider: binding.provider)
                    ?? QuestionPrompt(title: object["description"]?.paseoString ?? name, questions: [])
                pending.question = PaseoQuestion(agentID: binding.agentID, requestID: id, sessionID: binding.sessionID,
                                                title: binding.title, cwd: binding.cwd, input: input, prompt: prompt)
            } else {
                let actions = (object["actions"]?.paseoArray ?? []).compactMap { raw -> PaseoPermissionAction? in
                    guard let value = raw.paseoObject, let id = value["id"]?.paseoString,
                          let label = value["label"]?.paseoString, let behavior = value["behavior"]?.paseoString,
                          ["allow", "deny"].contains(behavior) else { return nil }
                    return PaseoPermissionAction(id: id, label: label, behavior: behavior,
                                                 variant: value["variant"]?.paseoString, intent: value["intent"]?.paseoString)
                }
                let suggestions: [ClaudePermissionUpdate]
                if binding.provider == "claude", kind == "tool", let raw = object["suggestions"],
                   let data = try? JSONEncoder().encode(raw), let decoded = try? JSONDecoder().decode([ClaudePermissionUpdate].self, from: data) { suggestions = decoded }
                else { suggestions = [] }
                let summary = object["detail"]?.paseoObject?["command"]?.paseoString
                    ?? input.paseoObject?["command"]?.paseoString
                    ?? object["description"]?.paseoString
                    ?? object["metadata"]?.paseoObject?["planText"]?.paseoString
                    ?? input.paseoObject?["plan"]?.paseoString ?? name
                pending.permission = PermissionRequest(title: "実行の許可", summary: summary, affectedPath: binding.cwd,
                    primaryActionTitle: "今回だけ許可", secondaryActionTitle: "拒否", toolName: name, toolUseID: toolID,
                    suggestedUpdates: suggestions, requiresTerminalApproval: kind != "tool" && actions.isEmpty, paseoContext: PaseoPermissionContext(agentID: binding.agentID, requestID: id,
                        provider: binding.provider, kind: kind, currentModeID: binding.currentModeID,
                        currentModeLabel: binding.currentModeLabel, actions: actions))
            }
            if requestID != nil { return pending }
            if let question = pending.question {
                if !question.isUnsupported { return pending }
                if unsupportedQuestion == nil { unsupportedQuestion = pending }
            } else if permission == nil { permission = pending }
        }
        return unsupportedQuestion ?? permission
    }

    private static func questionPrompt(input: ClaudeHookJSONValue, provider: String) -> QuestionPrompt? {
        guard let rawQuestions = input.paseoObject?["questions"]?.paseoArray, !rawQuestions.isEmpty else { return nil }
        var questions: [QuestionPromptItem] = []
        for (index, raw) in rawQuestions.enumerated() {
            guard let object = raw.paseoObject, let text = object["question"]?.paseoString, !text.isEmpty else { return nil }
            let header = object["header"]?.paseoString ?? "Question \(index + 1)"
            var options = (object["options"]?.paseoArray ?? []).compactMap { raw -> QuestionOption? in
                guard let option = raw.paseoObject, let label = option["label"]?.paseoString else { return nil }
                return QuestionOption(label: label, description: option["description"]?.paseoString ?? "")
            }
            options.append(QuestionOption(label: "その他（自由入力）", allowsFreeform: true))
            questions.append(QuestionPromptItem(question: text, header: header, options: options,
                multiSelect: object["multiSelect"]?.paseoBool ?? false, answerKey: provider == "codex" ? header : nil))
        }
        guard Set(questions.map(\.responseKey)).count == questions.count else { return nil }
        return QuestionPrompt(title: questions.count == 1 ? questions[0].question : "質問に回答してください", questions: questions)
    }
}

private extension ClaudeHookJSONValue {
    var paseoString: String? { if case let .string(value) = self { return value }; return nil }
    var paseoBool: Bool? { if case let .boolean(value) = self { return value }; return nil }
    var paseoObject: [String: ClaudeHookJSONValue]? { if case let .object(value) = self { return value }; return nil }
    var paseoArray: [ClaudeHookJSONValue]? { if case let .array(value) = self { return value }; return nil }
}

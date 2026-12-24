import Foundation
import KWWKAgent
import KWWKAI

/// Owns the connections to a set of MCP servers and the agent tools they
/// contribute.
///
/// `start()` connects every server concurrently in the background. Tools
/// appear once their server connected; observers registered with
/// `onToolsChanged` hear about every change (servers connecting or going
/// away, `tools/list_changed`, authorization being required, shutdown).
///
/// - A dropped connection keeps its tools and reconnects in the background
///   (`MCPReconnectPolicy`); a call on it reconnects first.
/// - Only the server decides that it needs authorization: a 401 the auth
///   provider cannot recover from, or a 403 `insufficient_scope` while
///   connecting. Its tools are withdrawn, and it is not asked again until
///   the provider has a token other than the refused one; each tool search
///   checks (the provider decides what to cache). `reconnect(_:)` connects at
///   once. A server without an auth provider that answers 401, and an auth
///   provider failing by itself, are ordinary connection failures.
/// - A call refused with 403 `insufficient_scope` fails alone
///   (`MCPManagerError.insufficientScope`); the server stays connected.
/// - Servers can be added, replaced and removed while running.
/// - A tool call is never sent twice: a call that failed because the
///   connection dropped fails, and the next call reconnects.
public actor MCPManager {
    public nonisolated let clientName: String
    public nonisolated let clientVersion: String
    public nonisolated let reconnectPolicy: MCPReconnectPolicy
    public nonisolated let resultOptions: MCPResultOptions
    private let transportFactory: MCPTransportFactory
    private let onServerStateChange: (@Sendable (String, MCPServerState) -> Void)?

    private struct Server {
        var config: MCPServerConfig
        var auth: MCPTransportAuth?
        var state: MCPServerState = .connecting
        var client: MCPClient?
        var tools: [MCPTool] = []
        var serverInfo: MCPServerInfo?
        /// What the server refused, while authorization is required.
        var refused: MCPRefusedCredential?
        var connectTask: Task<MCPClient, Error>?
        var reconnectTask: Task<Void, Never>?
        /// Consecutive failed connection attempts.
        var failures = 0
        var generation = 0
        /// Orders concurrent `tools/list` refreshes; only the newest applies.
        var toolsRevision = 0
        /// Set if `notifications/tools/list_changed` arrived during `performConnect`
        /// before `server.client` was installed, so we refresh right after publishing.
        var pendingToolsRefresh = false
    }

    private var servers: [String: Server] = [:]
    private var order: [String] = []
    private var agentTools: [MCPAgentTool] = []
    private var toolsSignature: [String] = []
    private var toolObservers: [(id: UUID, handler: @Sendable ([MCPAgentTool]) async -> Void)] = []
    private var deliveryChain: Task<Void, Never>?
    private var started = false
    private var isShutDown = false
    /// Source of `Server.generation` values, unique across the manager so a
    /// server removed and added again never matches an old connect.
    private var generationCounter = 0

    private func nextGeneration() -> Int {
        generationCounter += 1
        return generationCounter
    }

    /// - Parameters:
    ///   - configs: Servers to manage. Later duplicates of a name are ignored.
    ///   - auth: Authentication per server name (HTTP servers).
    ///   - resultOptions: How tool results reach the model and where their
    ///     files and overflow are kept.
    ///   - transportFactory: Builds transports; defaults to stdio / streamable
    ///     HTTP from the config.
    public init(
        configs: [MCPServerConfig],
        auth: [String: MCPTransportAuth] = [:],
        clientName: String = "kwwk",
        clientVersion: String = "1.0.0",
        reconnectPolicy: MCPReconnectPolicy = .default,
        resultOptions: MCPResultOptions = .default,
        transportFactory: @escaping MCPTransportFactory = { try MCPTransports.make(for: $0, auth: $1) },
        onServerStateChange: (@Sendable (String, MCPServerState) -> Void)? = nil
    ) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.reconnectPolicy = reconnectPolicy
        self.resultOptions = resultOptions
        self.transportFactory = transportFactory
        self.onServerStateChange = onServerStateChange
        for config in configs where servers[config.name] == nil {
            order.append(config.name)
            servers[config.name] = Server(config: config, auth: auth[config.name])
        }
    }

    // MARK: - Lifecycle

    /// Begin connecting every server in the background. Idempotent.
    public func start() {
        guard !started, !isShutDown else { return }
        started = true
        for name in order {
            _ = ensureConnecting(name)
        }
    }

    /// Wait until every connection attempt in flight settled (connected or
    /// failed) and observers heard about the resulting tools, or `timeout`
    /// seconds passed, or `cancellation` fired. Starts the manager if needed.
    /// Returns true when everything settled in time.
    @discardableResult
    public func waitForStartup(timeout: TimeInterval, cancellation: CancellationHandle? = nil) async -> Bool {
        start()
        return await waitForConnections(timeout: timeout, cancellation: cancellation)
    }

    /// Before a tool search: retry once each server whose background
    /// reconnection gave up, and each server that needs authorization whose
    /// auth provider has a new token, then wait like `waitForStartup`. The
    /// providers are asked concurrently, within the same timeout.
    @discardableResult
    public func prepareForSearch(timeout: TimeInterval, cancellation: CancellationHandle? = nil) async -> Bool {
        start()
        let deadline = Date().addingTimeInterval(timeout)
        var refusedServers: [(
            name: String,
            generation: Int,
            auth: MCPTransportAuth,
            refused: MCPRefusedCredential?
        )] = []
        for name in order {
            guard let server = servers[name], server.connectTask == nil else { continue }
            switch server.state {
            case .failed, .disconnected:
                // Cancel any sleeping backoff timer so a live tool_search retries now
                // instead of returning empty while waiting out exponential backoff.
                _ = ensureConnecting(name)
            case .authorizationRequired:
                guard server.reconnectTask == nil else { continue }
                if let auth = server.auth { refusedServers.append((name, server.generation, auth, server.refused)) }
            default:
                break
            }
        }
        if !refusedServers.isEmpty {
            let entries = refusedServers
            let check = Task<[String], Error> {
                await withTaskGroup(of: String?.self) { group in
                    for entry in entries {
                        group.addTask {
                            await Self.hasNewCredential(entry.auth, refused: entry.refused) ? entry.name : nil
                        }
                    }
                    var names: [String] = []
                    for await name in group {
                        if let name { names.append(name) }
                    }
                    return names
                }
            }
            let renewed = (try? await MCPWait.value(
                of: check,
                timeoutSeconds: timeout,
                cancellation: cancellation,
                what: "MCP credential check"
            )) ?? []
            for entry in refusedServers where renewed.contains(entry.name) {
                // Unless something else happened to the server meanwhile.
                guard let server = servers[entry.name], server.generation == entry.generation,
                      case .authorizationRequired = server.state else { continue }
                _ = ensureConnecting(entry.name)
            }
        }
        return await waitForConnections(timeout: max(0, deadline.timeIntervalSinceNow), cancellation: cancellation)
    }

    /// Whether `auth` has a token other than the refused one. An OAuth
    /// client's stored token is read without refreshing it.
    private static func hasNewCredential(_ auth: MCPTransportAuth, refused: MCPRefusedCredential?) async -> Bool {
        let token: String?
        switch auth {
        case .provider(let provider):
            token = (try? await provider.token()) ?? nil
        case .oauth(let provider, _):
            token = (try? await provider.tokens(nil))?.accessToken
        }
        guard let token, !token.isEmpty else { return false }
        return token != refused?.token
    }

    private func waitForConnections(timeout: TimeInterval, cancellation: CancellationHandle?) async -> Bool {
        let all = Task<Void, Error> { [weak self] in
            // Loop until no connectTask remains in flight (so a reconnect/updateServer
            // replacing an in-flight connectTask does not cause early return).
            while let self {
                try Task.checkCancellation()
                let tasks = await self.inFlightConnectTasks()
                if tasks.isEmpty { break }
                for task in tasks { _ = try? await task.value }
            }
            await self?.deliveredChanges()
        }
        do {
            try await MCPWait.value(of: all, timeoutSeconds: timeout, cancellation: cancellation, what: "MCP startup")
            return true
        } catch {
            return false
        }
    }

    private func inFlightConnectTasks() -> [Task<MCPClient, Error>] {
        order.compactMap { servers[$0]?.connectTask }
    }

    /// Returns once every tool change so far reached the observers.
    private func deliveredChanges() async {
        while let chain = deliveryChain {
            await chain.value
            if deliveryChain == chain { break }
        }
    }

    /// Close every connection. Tools are withdrawn (observers receive `[]`).
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        var clients: [MCPClient] = []
        for name in order {
            guard var server = servers[name] else { continue }
            server.connectTask?.cancel()
            server.connectTask = nil
            server.reconnectTask?.cancel()
            server.reconnectTask = nil
            server.generation = nextGeneration()
            if let client = server.client { clients.append(client) }
            server.client = nil
            server.state = .closed
            servers[name] = server
        }
        await closeAll(clients)
        rebuildTools()
        await deliveryChain?.value
    }

    private func closeAll(_ clients: [MCPClient]) async {
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask { await client.close() }
            }
        }
    }

    // MARK: - Changing servers

    /// Add a server and start connecting it (once the manager started).
    /// Fails when a server of that name exists.
    public func addServer(_ config: MCPServerConfig, auth: MCPTransportAuth? = nil) throws {
        guard !isShutDown else { throw MCPManagerError.shutDown }
        guard servers[config.name] == nil else { throw MCPManagerError.duplicateServer(config.name) }
        order.append(config.name)
        servers[config.name] = Server(config: config, auth: auth)
        if started { _ = ensureConnecting(config.name) }
    }

    /// Remove a server: close its connection and withdraw its tools.
    public func removeServer(_ name: String) async {
        guard var server = servers.removeValue(forKey: name) else { return }
        order.removeAll { $0 == name }
        server.connectTask?.cancel()
        server.reconnectTask?.cancel()
        let client = server.client
        server.client = nil
        rebuildTools()
        await client?.close()
    }

    /// Replace a server's configuration and auth. When only metadata
    /// (`description` or `serverLabel`) changed and `auth` is unchanged, the
    /// configuration updates in place and tools are rebuilt without closing
    /// the live connection; otherwise the old connection closes and its tools
    /// leave until the new one connects.
    public func updateServer(_ config: MCPServerConfig, auth: MCPTransportAuth? = nil) async throws {
        guard !isShutDown else { throw MCPManagerError.shutDown }
        guard var existing = servers[config.name] else {
            try addServer(config, auth: auth)
            return
        }
        let isLiveOrConnecting: Bool
        switch existing.state {
        case .connected:
            isLiveOrConnecting = true
        case .connecting where existing.connectTask != nil:
            isLiveOrConnecting = true
        default:
            isLiveOrConnecting = false
        }
        if isLiveOrConnecting,
           Self.isMetadataOnlyChange(from: existing.config, to: config),
           Self.isSameAuth(existing.auth, auth) {
            existing.config = config
            servers[config.name] = existing
            rebuildTools()
            return
        }
        existing.connectTask?.cancel()
        existing.reconnectTask?.cancel()
        let client = existing.client
        var server = Server(config: config, auth: auth)
        server.generation = nextGeneration()
        servers[config.name] = server
        rebuildTools()
        if let client {
            Task { await client.close() }
        }
        if started { _ = ensureConnecting(config.name) }
    }

    private static func isMetadataOnlyChange(from old: MCPServerConfig, to new: MCPServerConfig) -> Bool {
        old.name == new.name
            && old.transport == new.transport
            && old.exposure == new.exposure
            && old.toolExposure == new.toolExposure
            && old.startupTimeoutSeconds == new.startupTimeoutSeconds
            && old.toolTimeoutSeconds == new.toolTimeoutSeconds
            && old.toolMaxTotalTimeoutSeconds == new.toolMaxTotalTimeoutSeconds
    }

    private static func isSameAuth(_ lhs: MCPTransportAuth?, _ rhs: MCPTransportAuth?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (.provider(let a), .provider(let b)):
            return isSameProvider(a, b)
        case (.oauth(let a, let aInteractive), .oauth(let b, let bInteractive)):
            return aInteractive == bInteractive && isSameProvider(a, b)
        default:
            return false
        }
    }

    private static func isSameProvider(_ lhs: Any, _ rhs: Any) -> Bool {
        if let lhsID = classIdentity(lhs), let rhsID = classIdentity(rhs), lhsID == rhsID {
            return true
        }
        func equal<T: Equatable>(_ x: T, _ y: Any) -> Bool {
            guard let y = y as? T else { return false }
            return x == y
        }
        if let eq = lhs as? any Equatable {
            return equal(eq, rhs)
        }
        return false
    }

    private static func classIdentity(_ value: Any) -> ObjectIdentifier? {
        guard type(of: value) is AnyClass else { return nil }
        #if canImport(ObjectiveC)
        return ObjectIdentifier(value as AnyObject)
        #else
        guard let object = value as? AnyObject else { return nil }
        return ObjectIdentifier(object)
        #endif
    }

    /// Drop the current connection (if any) and connect again now, e.g.
    /// when the host knows new credentials are in place.
    public func reconnect(_ name: String) async throws {
        guard !isShutDown else { throw MCPManagerError.shutDown }
        guard var server = servers[name] else { throw MCPManagerError.unknownServer(name) }
        server.connectTask?.cancel()
        server.connectTask = nil
        server.reconnectTask?.cancel()
        server.reconnectTask = nil
        server.failures = 0
        server.generation = nextGeneration()
        let client = server.client
        server.client = nil
        server.refused = nil
        servers[name] = server
        if let client {
            Task { await client.close() }
        }
        started = true
        _ = ensureConnecting(name)
    }

    // MARK: - Queries

    /// Agent tools of the available servers, hidden tools excluded, in
    /// config order then server order.
    public func tools() -> [MCPAgentTool] {
        agentTools
    }

    /// Status of every server, in config order.
    public func statuses() -> [MCPServerStatus] {
        order.compactMap { name in
            guard let server = servers[name] else { return nil }
            return MCPServerStatus(
                name: name,
                state: server.state,
                toolCount: server.tools.count,
                serverInfo: server.serverInfo
            )
        }
    }

    /// Servers that cannot provide tools right now, with a short reason, for
    /// `tool_search` to name. Servers still connecting, and servers whose
    /// tools stay available while they reconnect, are not listed.
    public func unavailableServers() -> [ToolSourceStatus] {
        order.compactMap { name in
            guard let server = servers[name] else { return nil }
            switch server.state {
            case .authorizationRequired:
                return ToolSourceStatus(name: name, reason: "requires authorization")
            case .failed where server.tools.isEmpty:
                return ToolSourceStatus(name: name, reason: "failed to connect")
            case .disconnected where server.tools.isEmpty:
                return ToolSourceStatus(name: name, reason: "disconnected")
            default:
                return nil
            }
        }
    }

    /// The system-prompt section listing the servers: one line each, name
    /// and description, no state. Built from configuration only.
    public func promptSection() -> String? {
        let configs = order.compactMap { servers[$0]?.config }
            .filter { $0.exposure == .deferred || $0.toolExposure.values.contains(.deferred) }
        return Self.renderPromptSection(configs)
    }

    /// The prompt section for `configs`.
    public static func renderPromptSection(_ configs: [MCPServerConfig]) -> String? {
        guard !configs.isEmpty else { return nil }
        let lines = configs.map { config -> String in
            guard let description = config.description?.split(whereSeparator: \.isNewline).first else {
                return "- \(config.name)"
            }
            return "- \(config.name): \(description.prefix(250))"
        }
        return """
        <mcp_servers>
        These MCP servers provide tools named mcp__<server>__<tool> that are not loaded upfront. \
        Use \(toolSearchToolName) to find and load them before calling them.
        \(lines.joined(separator: "\n"))
        </mcp_servers>
        """
    }

    /// Register a handler called with the full tool list whenever it changes.
    /// Calls are delivered in order. Returns a token for `removeObserver(_:)`.
    @discardableResult
    public func onToolsChanged(_ handler: @escaping @Sendable ([MCPAgentTool]) async -> Void) -> UUID {
        let id = UUID()
        toolObservers.append((id, handler))
        return id
    }

    public func removeObserver(_ id: UUID) {
        toolObservers.removeAll { $0.id == id }
    }

    /// Registered tool observers (tests).
    var observerCount: Int { toolObservers.count }

    // MARK: - Tool calls

    /// Call a tool by its server-side name, waiting for (or re-establishing)
    /// the connection first. Used by the agent tools' `execute`. A server
    /// that needs authorization fails with
    /// `MCPManagerError.authorizationRequired` without being asked, unless
    /// its auth provider has a new token; then it is connected again first.
    /// A call the server refuses for want of scope fails with
    /// `MCPManagerError.insufficientScope` and leaves the server connected.
    public func callTool(
        server name: String,
        tool: String,
        arguments: JSONValue,
        cancellation: CancellationHandle? = nil,
        onProgress: (@Sendable (MCPProgress) -> Void)? = nil
    ) async throws -> MCPCallToolResult {
        let client = try await client(for: name, cancellation: cancellation)
        let config = servers[name]?.config
        let capture = MCPRefusalCapture()
        do {
            return try await MCPRefusalCapture.$current.withValue(capture) {
                try await client.callTool(
                    name: tool,
                    arguments: arguments,
                    timeoutSeconds: config?.toolTimeoutSeconds,
                    maxTotalTimeoutSeconds: config?.toolMaxTotalTimeoutSeconds,
                    cancellation: cancellation,
                    onProgress: onProgress
                )
            }
        } catch let error as MCPAuthError where error.requiresAuthorization {
            if case .insufficientScope(let scope, _) = error {
                throw MCPManagerError.insufficientScope(name, scope)
            }
            guard let refused = Self.refusal(error, capture: capture, auth: servers[name]?.auth) else {
                throw MCPManagerError.unavailable(name, MCPClient.describe(error))
            }
            requireAuthorization(name, client: client, error: error, refused: refused)
            throw MCPManagerError.authorizationRequired(name)
        }
    }

    /// The connected client of a server, connecting if needed (bounded by the
    /// server's startup timeout).
    public func client(for name: String, cancellation: CancellationHandle? = nil) async throws -> MCPClient {
        guard !isShutDown else { throw MCPManagerError.shutDown }
        guard var server = servers[name] else { throw MCPManagerError.unknownServer(name) }
        if case .authorizationRequired = server.state {
            guard let auth = server.auth else { throw MCPManagerError.authorizationRequired(name) }
            let refused = server.refused
            let check = Task<Bool, Error> { await Self.hasNewCredential(auth, refused: refused) }
            let renewed: Bool
            do {
                renewed = try await MCPWait.value(
                    of: check,
                    timeoutSeconds: server.config.startupTimeoutSeconds,
                    cancellation: cancellation,
                    what: "MCP credential check"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                renewed = false
            }
            guard renewed else { throw MCPManagerError.authorizationRequired(name) }
            // The server may have changed while the provider was asked.
            guard let current = servers[name] else { throw MCPManagerError.unknownServer(name) }
            server = current
        }
        // A connection that dropped before its close was observed is stale.
        if case .connected = server.state, let client = server.client, await client.isConnected {
            return client
        }
        guard let task = ensureConnecting(name) else { throw MCPManagerError.shutDown }
        do {
            return try await MCPWait.value(
                of: task,
                timeoutSeconds: server.config.startupTimeoutSeconds,
                cancellation: cancellation,
                what: "connecting to MCP server \"\(name)\""
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if case .authorizationRequired? = servers[name]?.state {
                throw MCPManagerError.authorizationRequired(name)
            }
            throw MCPManagerError.unavailable(name, MCPClient.describe(error))
        }
    }

    // MARK: - Connecting

    private func ensureConnecting(_ name: String) -> Task<MCPClient, Error>? {
        guard !isShutDown, var server = servers[name] else { return nil }
        if let task = server.connectTask { return task }
        server.reconnectTask?.cancel()
        server.reconnectTask = nil
        server.generation = nextGeneration()
        let generation = server.generation
        server.state = .connecting
        let task = Task<MCPClient, Error> { [weak self] in
            guard let self else { throw MCPManagerError.shutDown }
            return try await self.performConnect(name: name, generation: generation)
        }
        server.connectTask = task
        servers[name] = server
        return task
    }

    private func performConnect(name: String, generation: Int) async throws -> MCPClient {
        guard let current = servers[name] else { throw MCPManagerError.unknownServer(name) }
        let config = current.config
        var client: MCPClient?
        let capture = MCPRefusalCapture()
        do {
            let created = MCPClient(
                transport: try transportFactory(config, current.auth),
                clientName: clientName,
                clientVersion: clientVersion,
                requestTimeoutSeconds: config.toolTimeoutSeconds
            )
            client = created
            await created.setToolsListChangedHandler { [weak self, weak created] in
                guard let created else { return }
                await self?.refreshTools(name: name, client: created, generation: generation)
            }
            await created.setCloseHandler { [weak self, weak created] error in
                guard let created else { return }
                await self?.connectionDropped(name: name, client: created, error: error)
            }
            let tools = try await MCPRefusalCapture.$current.withValue(capture) {
                try await created.connect(timeoutSeconds: config.startupTimeoutSeconds)
                return await created.supportsTools
                    ? try await created.listTools(timeoutSeconds: config.startupTimeoutSeconds)
                    : []
            }
            let info = await created.serverInfo
            let stillConnected = await created.isConnected
            guard !isShutDown, var server = servers[name], server.generation == generation else {
                await created.close()
                throw MCPManagerError.shutDown
            }
            // Never two live connections: one this replaces is closed.
            if let replaced = server.client, replaced !== created {
                Task { await replaced.close() }
            }
            let needsRefresh = server.pendingToolsRefresh
            server.pendingToolsRefresh = false
            server.client = created
            server.refused = nil
            server.tools = tools
            server.serverInfo = info
            server.state = .connected
            server.connectTask = nil
            server.failures = 0
            servers[name] = server
            rebuildTools()
            onServerStateChange?(name, server.state)
            if !stillConnected {
                connectionDropped(name: name, client: created, error: nil)
            } else if needsRefresh {
                Task { [weak self, weak created] in
                    guard let self, let created else { return }
                    await self.refreshTools(name: name, client: created, generation: generation)
                }
            }
            return created
        } catch {
            await client?.close()
            if !isShutDown, var server = servers[name], server.generation == generation {
                server.client = nil
                server.connectTask = nil
                server.pendingToolsRefresh = false
                if let refused = Self.refusal(error, capture: capture, auth: server.auth) {
                    server.state = .authorizationRequired((error as? MCPAuthError)?.errorDescription)
                    server.refused = refused
                    server.tools = []
                    server.failures = 0
                    servers[name] = server
                    rebuildTools()
                    onServerStateChange?(name, server.state)
                } else {
                    server.state = .failed(MCPClient.describe(error))
                    server.failures += 1
                    servers[name] = server
                    onServerStateChange?(name, server.state)
                    scheduleReconnect(name)
                }
            }
            throw error
        }
    }

    /// What the server refused, when `error` means it refused the
    /// credentials: an authorization error the transport saw the server
    /// answer, on a server with an auth provider. An authorization error the
    /// provider raised itself, or a 401 to a server without a provider, is an
    /// ordinary failure.
    private static func refusal(
        _ error: Error,
        capture: MCPRefusalCapture,
        auth: MCPTransportAuth?
    ) -> MCPRefusedCredential? {
        guard auth != nil, let authError = error as? MCPAuthError, authError.requiresAuthorization else { return nil }
        return capture.refusal
    }

    private func requireAuthorization(
        _ name: String,
        client: MCPClient,
        error: MCPAuthError,
        refused: MCPRefusedCredential
    ) {
        // Only the live connection's own failure counts: a late error from a
        // connection already replaced must not undo a reconnect.
        guard var server = servers[name], server.client === client else { return }
        server.state = .authorizationRequired(error.errorDescription)
        server.refused = refused
        server.tools = []
        server.client = nil
        server.reconnectTask?.cancel()
        server.reconnectTask = nil
        server.generation = nextGeneration()
        servers[name] = server
        rebuildTools()
        onServerStateChange?(name, server.state)
        Task { await client.close() }
    }

    private func scheduleReconnect(_ name: String) {
        guard !isShutDown, var server = servers[name], server.reconnectTask == nil else { return }
        let failures = max(1, server.failures)
        guard failures <= reconnectPolicy.maxAttempts else { return }
        let delay = reconnectPolicy.delay(afterFailures: failures)
        let generation = server.generation
        server.reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.backgroundReconnect(name: name, generation: generation)
        }
        servers[name] = server
    }

    private func backgroundReconnect(name: String, generation: Int) {
        guard var server = servers[name], server.generation == generation else { return }
        server.reconnectTask = nil
        servers[name] = server
        switch server.state {
        case .failed, .disconnected:
            _ = ensureConnecting(name)
        default:
            break
        }
    }

    private func refreshTools(name: String, client: MCPClient, generation: Int) async {
        guard var server = servers[name] else { return }
        if server.client == nil, server.generation == generation {
            server.pendingToolsRefresh = true
            servers[name] = server
            return
        }
        guard server.client === client else { return }
        server.toolsRevision += 1
        let revision = server.toolsRevision
        servers[name] = server
        guard let tools = try? await client.listTools(timeoutSeconds: server.config.startupTimeoutSeconds) else { return }
        guard var current = servers[name], current.client === client, current.toolsRevision == revision,
              !isShutDown else { return }
        current.tools = tools
        servers[name] = current
        rebuildTools()
    }

    private func connectionDropped(name: String, client: MCPClient, error: Error?) {
        guard var server = servers[name], server.client === client, !isShutDown else { return }
        server.client = nil
        server.state = .disconnected(error.map(MCPClient.describe) ?? "Connection closed")
        server.failures = 1
        servers[name] = server
        onServerStateChange?(name, server.state)
        scheduleReconnect(name)
    }

    // MARK: - Tools

    private func rebuildTools() {
        var entries: [(server: String, serverLabel: String?, tool: MCPTool)] = []
        if !isShutDown {
            for name in order {
                guard let server = servers[name] else { continue }
                switch server.state {
                case .authorizationRequired, .closed:
                    continue
                default:
                    break
                }
                let serverLabel = MCPToolAdapter.normalizeServerLabel(server.config.serverLabel)
                for tool in server.tools where server.config.exposure(forTool: tool.name) != .hidden {
                    entries.append((name, serverLabel, tool))
                }
            }
        }
        let names = MCPToolNaming.assignNames(entries.map { ($0.server, $0.tool.name) })
        var signature: [String] = []
        var result: [MCPAgentTool] = []
        for (index, entry) in entries.enumerated() {
            let server = entry.server
            let agentTool = MCPToolAdapter.makeAgentTool(
                server: server,
                tool: entry.tool,
                name: names[index],
                options: resultOptions,
                serverLabel: entry.serverLabel
            ) { [weak self] toolName, arguments, cancellation, onProgress in
                guard let self else { throw MCPManagerError.shutDown }
                return try await self.callTool(
                    server: server,
                    tool: toolName,
                    arguments: arguments,
                    cancellation: cancellation,
                    onProgress: onProgress
                )
            }
            result.append(MCPAgentTool(tool: agentTool, server: server))
            signature.append("\(names[index])\u{0}\(entry.serverLabel ?? "")\u{0}\(entry.tool.hashValue)")
        }
        agentTools = result
        guard signature != toolsSignature else { return }
        toolsSignature = signature
        let observers = toolObservers.map(\.handler)
        let snapshot = result
        let previous = deliveryChain
        // Deliver one change after another, in the order they happened.
        deliveryChain = Task {
            await previous?.value
            for handler in observers { await handler(snapshot) }
        }
    }
}

import Foundation
import KWWKAI
import NIOConcurrencyHelpers

/// A bidirectional channel carrying JSON-RPC messages to and from one MCP
/// server.
///
/// `start()` returns the stream of inbound messages. The stream finishes when
/// the connection closes — normally after `close()`, or with an error when the
/// server went away (process exit, HTTP failure of the listening stream).
public protocol MCPTransport: AnyObject, Sendable {
    /// Open the connection and return the inbound message stream. Called once.
    func start() async throws -> AsyncThrowingStream<JSONRPCMessage, Error>
    /// Send one message. For HTTP this posts the message and feeds whatever
    /// the server answers (JSON or an SSE stream) into the inbound stream
    /// before returning; cancelling the calling task abandons that response.
    func send(_ message: JSONRPCMessage) async throws
    /// Called as soon as `initialize` returns a negotiated protocol version,
    /// before `notifications/initialized` is sent, so HTTP transports include
    /// `MCP-Protocol-Version` on `notifications/initialized`.
    func didNegotiateProtocolVersion(_ protocolVersion: String) async
    /// Called once `initialize` succeeded, with the negotiated protocol
    /// version. HTTP transports start sending `MCP-Protocol-Version` and open
    /// the server-to-client listening stream.
    func didInitialize(protocolVersion: String) async
    /// Close the connection and release resources (terminate the process,
    /// delete the HTTP session). Idempotent.
    func close() async
    /// Extra context for error messages, such as the tail of a stdio server's
    /// stderr.
    var diagnostics: String? { get }
}

extension MCPTransport {
    public func didNegotiateProtocolVersion(_ protocolVersion: String) async {}
    public func didInitialize(protocolVersion: String) async {}
    public var diagnostics: String? { nil }
}

/// What the server refused while one connect or call ran. A transport
/// records into the capture of the task that sent the request (child tasks
/// inherit it), so `MCPManager` can tell a server refusing the credentials
/// from an authorization error the auth provider raised itself, and knows
/// which token was refused.
final class MCPRefusalCapture: Sendable {
    @TaskLocal static var current: MCPRefusalCapture?

    private let refused = NIOLockedValueBox<MCPRefusedCredential?>(nil)

    /// The last refusal, if the server refused anything.
    var refusal: MCPRefusedCredential? { refused.withLockedValue { $0 } }

    func record(token: String?) {
        refused.withLockedValue { $0 = MCPRefusedCredential(token: token) }
    }
}

/// What a refused request carried.
struct MCPRefusedCredential: Sendable, Equatable {
    /// The bearer token sent, nil when the request carried none.
    var token: String?
}

/// Builds the transport of a configured server, with the server's auth
/// (HTTP only; nil when it has none).
public typealias MCPTransportFactory = @Sendable (
    _ config: MCPServerConfig,
    _ auth: MCPTransportAuth?
) throws -> any MCPTransport

public enum MCPTransports {
    /// The default transport for a config: `MCPStdioTransport` for `.stdio`,
    /// `MCPStreamableHTTPTransport` for `.http`.
    public static func make(for config: MCPServerConfig, auth: MCPTransportAuth? = nil) throws -> any MCPTransport {
        switch config.transport {
        case .stdio(let command, let args, let env, let cwd):
            return MCPStdioTransport(command: command, args: args, env: env, cwd: cwd)
        case .http(let url, let headers):
            return MCPStreamableHTTPTransport(
                url: url,
                headers: headers,
                requestTimeoutSeconds: config.toolTimeoutSeconds,
                auth: auth
            )
        }
    }
}

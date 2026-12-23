import Foundation
import Observation

/// Runs Agent Link inside the Loupe app: listens on the private socket and answers agents.
///
/// Off until the user turns on Agent Link in Settings.
@MainActor
@Observable
public final class AgentLinkServer {

    public enum Status: Equatable {
        case off
        case listening
        case failed(String)
    }

    /// Shared so Settings can show the live status
    public static let shared = AgentLinkServer()

    public private(set) var status: Status = .off
    /// Names of the agents connected right now (e.g. "Claude Code")
    public private(set) var connectedAgents: [String] = []

    @ObservationIgnored private var socketServer: AgentLinkSocketServer?
    @ObservationIgnored private var agentNames: [AgentLinkSocketServer.ConnectionID: String] = [:]
    /// Each agent's latest request, so its next one waits its turn
    @ObservationIgnored private var latestRequests: [AgentLinkSocketServer.ConnectionID: Task<Void, Never>] = [:]
    @ObservationIgnored private let handler = MCPHandler(tools: [])
    @ObservationIgnored private let socketPath: String

    public init(socketPath: String = AgentLinkSocket.path()) {
        self.socketPath = socketPath
    }

    /// The tools agents can call
    public var tools: [AgentLinkTool] {
        get { handler.tools }
        set { handler.tools = newValue }
    }

    public var isRunning: Bool { socketServer != nil }

    /// Start or stop to match the user's setting
    public func setEnabled(_ enabled: Bool) {
        enabled ? start() : stop()
    }

    public func start() {
        guard socketServer == nil else { return }
        let server = AgentLinkSocketServer(path: socketPath)

        server.onLine = { [weak self, weak server] id, line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let server else { return }
                    self.receive(line, from: id, on: server)
                }
            }
        }
        server.onConnectionChange = { [weak self] id, connected in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if connected {
                        self.agentNames[id] = self.agentNames[id] ?? "Agent"
                    } else {
                        self.agentNames[id] = nil
                        self.latestRequests[id] = nil
                    }
                    self.refreshAgents()
                }
            }
        }

        do {
            try server.start()
            socketServer = server
            status = .listening
        } catch .alreadyInUse {
            status = .failed("Another copy of Loupe is already using Agent Link. Quit it, then try again.")
        } catch .pathTooLong {
            status = .failed("Agent Link couldn't create its connection file.")
        } catch .system(let message) {
            status = .failed("Agent Link couldn't start: \(message)")
        } catch {
            status = .failed("Agent Link couldn't start.")
        }
    }

    /// Answer one agent's requests in the order they arrive, so a list never misses the update
    /// just before it. Agents don't wait for each other: one agent's long search of the
    /// inspected app leaves the rest, and Loupe itself, free to carry on.
    private func receive(_ line: Data, from id: AgentLinkSocketServer.ConnectionID, on server: AgentLinkSocketServer) {
        let previous = latestRequests[id]
        latestRequests[id] = Task { [weak self] in
            await previous?.value
            let reply = await self?.handler.handle(line: line) { [weak self] name in
                // The agent may have disconnected while its request waited
                guard let self, self.agentNames[id] != nil else { return }
                self.agentNames[id] = name
                self.refreshAgents()
            }
            if let reply { server.send(reply, to: id) }
        }
    }

    public func stop() {
        socketServer?.stop()
        socketServer = nil
        agentNames = [:]
        latestRequests = [:]
        refreshAgents()
        status = .off
    }

    private func refreshAgents() {
        connectedAgents = agentNames.keys.sorted().compactMap { agentNames[$0] }
    }

    // MARK: - Setup

    /// Installs the loupe-notes skill, which teaches an agent the notes workflow, into agents
    /// that read standard skills from disk. Agents that support the MCP Skills extension
    /// (Claude Code 2.1.332 and later) get it from Agent Link instead (see `AgentSkill`).
    public static let skillInstallCommand = "npx skills add britchie4/Loupe"
}

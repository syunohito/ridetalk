import Foundation
import Network
import OSLog

/// Connects an iPhone to the Android local-only-hotspot host.
/// The historical type name is kept to avoid changing unrelated app code.
actor WiFiAwareMeshTransport {
    nonisolated let events: AsyncStream<TransportEvent>

    private let localHello: PeerHello
    private let configuredHost: String?
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let logger = Logger(subsystem: "RideTalk", category: "LAN")
    private let queue = DispatchQueue(label: "RideTalk.LANTransport", qos: .userInteractive)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var heartbeatTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var lastSeen: [RidePeerID: Date] = [:]
    private var isStopping = false

    init(localHello: PeerHello, host: String? = nil) {
        self.localHello = localHello
        let normalizedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines)
        configuredHost = normalizedHost?.isEmpty == false ? normalizedHost : nil
        let pair = AsyncStream.makeStream(
            of: TransportEvent.self,
            bufferingPolicy: .bufferingNewest(256)
        )
        events = pair.stream
        continuation = pair.continuation
    }

    static var isSupported: Bool { true }
    static var maximumDirectParticipantCount: Int { RideLimits.maximumParticipantCount }

    func start() throws {
        guard connection == nil, browser == nil else { return }
        isStopping = false
        continuation.yield(.status("Android親機を探索しています"))

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendHello()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        cleanupTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await self?.removeExpiredPeers()
            }
        }

        if let configuredHost {
            connect(
                to: .hostPort(
                    host: NWEndpoint.Host(configuredHost),
                    port: NWEndpoint.Port(rawValue: LANWirePacket.port)!
                )
            )
        } else {
            startBrowser()
        }
    }

    func stop() {
        isStopping = true
        heartbeatTask?.cancel()
        cleanupTask?.cancel()
        handshakeTask?.cancel()
        heartbeatTask = nil
        cleanupTask = nil
        handshakeTask = nil
        browser?.cancel()
        connection?.cancel()
        browser = nil
        connection = nil
        lastSeen.removeAll()
        continuation.yield(.status("ローカル通話を停止しました"))
    }

    /// The Android host performs fan-out, so iPhone clients don't mesh-forward packets.
    func connectedPeerIDs() -> Set<RidePeerID> { [] }

    func send(_ envelope: MeshEnvelope, to targets: Set<RidePeerID>? = nil) {
        if let targets, targets.isEmpty { return }
        send(LANWirePacket(envelope: envelope, localHello: localHello))
    }

    private func startBrowser() {
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        let newBrowser = NWBrowser(
            for: .bonjour(type: LANWirePacket.serviceType, domain: nil),
            using: parameters
        )
        browser = newBrowser
        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleBrowserState(state) }
        }
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let endpoint = results.first?.endpoint else { return }
            Task { await self?.connect(to: endpoint) }
        }
        newBrowser.start(queue: queue)
    }

    private func connect(to endpoint: NWEndpoint) {
        guard connection == nil, !isStopping else { return }
        browser?.cancel()
        browser = nil

        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        parameters.serviceClass = .interactiveVoice
        let newConnection = NWConnection(to: endpoint, using: parameters)
        connection = newConnection
        newConnection.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleConnectionState(state) }
        }
        newConnection.start(queue: queue)
        receiveNext(on: newConnection)
    }

    private func receiveNext(on activeConnection: NWConnection) {
        activeConnection.receiveMessage { [weak self, weak activeConnection] data, _, _, error in
            guard let activeConnection else { return }
            Task {
                await self?.handle(data: data, error: error)
                await self?.receiveNext(on: activeConnection)
            }
        }
    }

    private func handle(data: Data?, error: NWError?) {
        if let error {
            logger.error("receive failed: \(error.localizedDescription, privacy: .public)")
            continuation.yield(.failed("Android親機との受信に失敗しました"))
            return
        }
        guard let data,
              let packet = try? decoder.decode(LANWirePacket.self, from: data),
              packet.version == LANWirePacket.protocolVersion,
              packet.groupCode == localHello.groupCode,
              packet.senderID != localHello.peerID.rawValue else { return }

        let peerID = RidePeerID(rawValue: packet.senderID)
        handshakeTask?.cancel()
        handshakeTask = nil
        let isNew = lastSeen[peerID] == nil
        lastSeen[peerID] = Date()
        if isNew || packet.kind == .hello {
            continuation.yield(.peerJoined(packet.hello))
        }

        if packet.kind == .leaving {
            lastSeen.removeValue(forKey: peerID)
            continuation.yield(.peerLeft(peerID))
            return
        }
        if let envelope = packet.envelope {
            continuation.yield(.envelope(envelope, from: peerID))
            let now = LANWirePacketNow.milliseconds
            let latency = now >= packet.sentAtMilliseconds
                ? Double(now - packet.sentAtMilliseconds)
                : 0
            continuation.yield(
                .linkMetric(peer: peerID, signalStrength: nil, latencyMilliseconds: latency)
            )
        }
    }

    private func sendHello() {
        send(LANWirePacket(hello: localHello))
    }

    private func send(_ packet: LANWirePacket) {
        guard let connection, connection.state == .ready,
              let data = try? encoder.encode(packet) else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func removeExpiredPeers() {
        let cutoff = Date().addingTimeInterval(-7)
        let expired = lastSeen.filter { $0.value < cutoff }.map(\.key)
        for peerID in expired {
            lastSeen.removeValue(forKey: peerID)
            continuation.yield(.peerLeft(peerID))
        }
    }

    private func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            continuation.yield(.status("Android親機をBonjourで探索中"))
        case .failed(let error):
            continuation.yield(.failed("親機探索エラー: \(error.localizedDescription)"))
        default:
            break
        }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            continuation.yield(.status("Android親機が見つかりました。応答待ちです"))
            sendHello()
            handshakeTask?.cancel()
            handshakeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await self?.sendHello()
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
                await self?.sendHello()
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await self?.reportMissingHandshake()
            }
        case .waiting:
            continuation.yield(.status("Android親機への再接続を待っています"))
        case .failed(let error):
            continuation.yield(.failed("親機接続エラー: \(error.localizedDescription)"))
            connection = nil
            if configuredHost == nil, !isStopping {
                startBrowser()
            }
        case .cancelled:
            connection = nil
        default:
            break
        }
    }

    private func reportMissingHandshake() {
        guard lastSeen.isEmpty, !isStopping else { return }
        continuation.yield(.failed("親機から応答がありません。同じ参加コードと親機IPを確認してください"))
    }
}

private enum LANWirePacketNow {
    static var milliseconds: UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1_000)
    }
}

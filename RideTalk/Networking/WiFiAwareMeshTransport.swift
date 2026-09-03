import Foundation
import Network
import OSLog
import WiFiAware

typealias RideWireProtocol = Coder<RideWireMessage, RideWireMessage, NetworkJSONCoder>
typealias RideWireConnection = NetworkConnection<RideWireProtocol>

@available(iOS 26.0, *)
actor WiFiAwareMeshTransport {
    private enum Direction: Sendable {
        case incoming
        case outgoing
    }

    private struct ConnectionRecord: Sendable {
        let connection: RideWireConnection
        let direction: Direction
        let endpointKey: String?
        var peerID: RidePeerID?
    }

    nonisolated let events: AsyncStream<TransportEvent>

    private let localHello: PeerHello
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let logger = Logger(subsystem: "RideTalk", category: "WiFiAware")

    private var listenerTask: Task<Void, Never>?
    private var browserTask: Task<Void, Never>?
    private var connectionTasks: [String: Task<Void, Never>] = [:]
    private var records: [String: ConnectionRecord] = [:]
    private var pendingEndpoints: Set<String> = []

    init(localHello: PeerHello) {
        self.localHello = localHello
        let pair = AsyncStream.makeStream(
            of: TransportEvent.self,
            bufferingPolicy: .bufferingNewest(256)
        )
        self.events = pair.stream
        self.continuation = pair.continuation
    }

    static var isSupported: Bool {
        WACapabilities.supportedFeatures.contains(.wifiAware)
    }

    static var maximumDirectParticipantCount: Int {
        WACapabilities.maximumConnectableDevices + 1
    }

    private static var allowedRemotePeerCount: Int {
        min(RideLimits.maximumRemotePeerCount, WACapabilities.maximumConnectableDevices)
    }

    func start() throws {
        guard Self.isSupported else {
            throw TransportError.wifiAwareUnavailable
        }
        guard listenerTask == nil, browserTask == nil else { return }

        continuation.yield(.status("Wi-Fi Awareを開始しています"))
        listenerTask = Task { [weak self] in
            await self?.runListener()
        }
        browserTask = Task { [weak self] in
            await self?.runBrowser()
        }
    }

    func stop() {
        listenerTask?.cancel()
        browserTask?.cancel()
        connectionTasks.values.forEach { $0.cancel() }
        listenerTask = nil
        browserTask = nil
        connectionTasks.removeAll()
        records.removeAll()
        pendingEndpoints.removeAll()
        continuation.yield(.status("Wi-Fi Awareを停止しました"))
    }

    func connectedPeerIDs() -> Set<RidePeerID> {
        Set(records.values.compactMap(\.peerID))
    }

    func send(_ envelope: MeshEnvelope, to targets: Set<RidePeerID>? = nil) async {
        var sentTo: Set<RidePeerID> = []

        for record in records.values {
            guard let peerID = record.peerID else { continue }
            guard record.connection.state == .ready else { continue }
            guard targets == nil || targets?.contains(peerID) == true else { continue }
            guard sentTo.insert(peerID).inserted else { continue }

            do {
                try await record.connection.send(.envelope(envelope))
            } catch {
                logger.error("send failed: \(error.localizedDescription, privacy: .public)")
                continuation.yield(.failed("\(peerID.rawValue.uuidString.prefix(6)))への送信に失敗"))
            }
        }
    }

    private func runListener() async {
        do {
            let listener = try NetworkListener(
                for: .wifiAware(.connecting(to: .rideTalkAudio, from: .allPairedDevices)),
                using: Self.networkParameters
            )
            .newConnectionLimit(NWListener.InfiniteConnectionLimit)
            .onStateUpdate { [weak self] _, state in
                Task { await self?.reportListenerState(state) }
            }

            try await listener.run { [weak self] connection in
                guard let self else { return }
                try await self.consume(connection, direction: .incoming, endpointKey: nil)
            }
        } catch is CancellationError {
            // Normal shutdown.
        } catch {
            logger.error("listener failed: \(error.localizedDescription, privacy: .public)")
            continuation.yield(.failed("受信待機を開始できません: \(error.localizedDescription)"))
        }
    }

    private func runBrowser() async {
        do {
            let browser = NetworkBrowser(
                for: .wifiAware(.connecting(to: .allPairedDevices, from: .rideTalkAudio))
            )
            .onStateUpdate { [weak self] _, state in
                Task { await self?.reportBrowserState(state) }
            }

            try await browser.run { [weak self] endpoints in
                await self?.connectToNewEndpoints(endpoints)
            }
        } catch is CancellationError {
            // Normal shutdown.
        } catch {
            logger.error("browser failed: \(error.localizedDescription, privacy: .public)")
            continuation.yield(.failed("近くの端末を探索できません: \(error.localizedDescription)"))
        }
    }

    private func connectToNewEndpoints(_ endpoints: [WAEndpoint]) {
        for endpoint in endpoints {
            let endpointKey = String(describing: endpoint)
            guard pendingEndpoints.insert(endpointKey).inserted else { continue }

            let connection = RideWireConnection(
                to: endpoint,
                using: Self.networkParameters
            )
            let connectionID = connection.id
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.consume(
                        connection,
                        direction: .outgoing,
                        endpointKey: endpointKey
                    )
                } catch is CancellationError {
                    await self.connectionEnded(connectionID: connectionID)
                } catch {
                    await self.connectionFailed(
                        connectionID: connectionID,
                        error: error
                    )
                }
            }
            connectionTasks[connectionID] = task
        }
    }

    private func consume(
        _ connection: RideWireConnection,
        direction: Direction,
        endpointKey: String?
    ) async throws {
        let connectionID = connection.id
        records[connectionID] = ConnectionRecord(
            connection: connection,
            direction: direction,
            endpointKey: endpointKey,
            peerID: nil
        )

        connection.onStateUpdate { [weak self] connection, state in
            Task { await self?.reportConnectionState(connection.id, state: state) }
        }

        try await connection.send(.hello(localHello))

        let metricsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                await self?.sampleMetrics(for: connection, connectionID: connectionID)
            }
        }
        defer { metricsTask.cancel() }

        for try await (message, _) in connection.messages {
            try Task.checkCancellation()
            try handle(message, connectionID: connectionID)
        }

        connectionEnded(connectionID: connectionID)
    }

    private func handle(_ message: RideWireMessage, connectionID: String) throws {
        switch message {
        case .hello(let hello):
            guard hello.protocolVersion == MeshEnvelope.protocolVersion else {
                continuation.yield(.failed("互換性のないRideTalk端末を検出しました"))
                return
            }
            guard hello.peerID != localHello.peerID else { return }
            guard hello.groupCode == localHello.groupCode else {
                throw TransportError.differentGroup
            }
            guard var record = records[connectionID] else { return }
            let knownPeers = Set(records.values.compactMap(\.peerID))
            guard knownPeers.contains(hello.peerID)
                    || knownPeers.count < Self.allowedRemotePeerCount else {
                throw TransportError.groupFull
            }
            record.peerID = hello.peerID
            records[connectionID] = record
            continuation.yield(.peerJoined(hello))

        case .envelope(let envelope):
            guard let peerID = records[connectionID]?.peerID else { return }
            continuation.yield(.envelope(envelope, from: peerID))
        }
    }

    private func connectionFailed(connectionID: String, error: Error) {
        if let transportError = error as? TransportError,
           case .differentGroup = transportError {
            connectionEnded(connectionID: connectionID)
            return
        }
        logger.error("connection failed: \(error.localizedDescription, privacy: .public)")
        continuation.yield(.failed("端末間リンクが切れました。再接続を待っています"))
        connectionEnded(connectionID: connectionID)
    }

    private func connectionEnded(connectionID: String) {
        guard let removed = records.removeValue(forKey: connectionID) else { return }
        connectionTasks.removeValue(forKey: connectionID)
        if let endpointKey = removed.endpointKey {
            pendingEndpoints.remove(endpointKey)
        }
        if let peerID = removed.peerID,
           !records.values.contains(where: { $0.peerID == peerID }) {
            continuation.yield(.peerLeft(peerID))
        }
    }

    private func reportListenerState(_ state: NetworkListener<RideWireProtocol>.State) {
        switch state {
        case .ready:
            continuation.yield(.status("受信待機中"))
        case .failed(let error):
            continuation.yield(.failed("受信待機エラー: \(error.localizedDescription)"))
        default:
            break
        }
    }

    private func reportBrowserState(_ state: NetworkBrowser<WASubscriberBrowser>.State) {
        switch state {
        case .ready:
            continuation.yield(.status("ペア済み端末を探索中"))
        case .failed(let error):
            continuation.yield(.failed("探索エラー: \(error.localizedDescription)"))
        default:
            break
        }
    }

    private func reportConnectionState(
        _ connectionID: String,
        state: NetworkChannel<RideWireProtocol>.State
    ) {
        switch state {
        case .ready:
            continuation.yield(.status("端末間リンクを確立しました"))
        case .waiting:
            continuation.yield(.status("端末への再接続を待っています"))
        case .failed:
            connectionEnded(connectionID: connectionID)
        default:
            break
        }
    }

    private func sampleMetrics(
        for connection: RideWireConnection,
        connectionID: String
    ) async {
        guard let peerID = records[connectionID]?.peerID else { return }
        do {
            guard let path = try await connection.currentPath?.wifiAware else { return }
            let report = path.performance
            let latency = report.transmitLatency[.interactiveVoice]?.average
            continuation.yield(
                .linkMetric(
                    peer: peerID,
                    signalStrength: report.signalStrength,
                    latencyMilliseconds: latency.map(Self.milliseconds)
                )
            )
        } catch {
            logger.debug("metrics unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }

    private static var networkParameters: NWParametersBuilder<RideWireProtocol> {
        .parameters {
            Coder(
                receiving: RideWireMessage.self,
                sending: RideWireMessage.self,
                using: NetworkJSONCoder()
            ) {
                UDP()
            }
        }
        .wifiAware { parameters in
            parameters.performanceMode = .realtime
        }
        .serviceClass(.interactiveVoice)
    }
}

@available(iOS 26.0, *)
enum TransportError: LocalizedError {
    case wifiAwareUnavailable
    case groupFull
    case differentGroup

    var errorDescription: String? {
        switch self {
        case .wifiAwareUnavailable:
            "この端末ではWi-Fi Awareを利用できません"
        case .groupFull:
            "この通話にはすでに6台接続されています"
        case .differentGroup:
            "別のRideTalkグループです"
        }
    }
}

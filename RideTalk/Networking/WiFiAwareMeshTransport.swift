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
    private let inactivityTimeout: TimeInterval
    private let waitingTimeout: TimeInterval
    private let maintenanceInterval: Duration

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var heartbeatTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var lastSeen: [RidePeerID: Date] = [:]
    private var lastLinkMetricAt: [RidePeerID: Date] = [:]
    private var reconnectAttempt = 0
    private var handshakeReceived = false
    private var lastPacketAt: Date?
    private var waitingSince: Date?
    private var isStopping = false

    init(
        localHello: PeerHello,
        host: String? = nil,
        inactivityTimeout: TimeInterval = 8,
        waitingTimeout: TimeInterval = 8,
        maintenanceInterval: Duration = .seconds(2)
    ) {
        self.localHello = localHello
        let normalizedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines)
        configuredHost = normalizedHost?.isEmpty == false ? normalizedHost : nil
        self.inactivityTimeout = max(1, inactivityTimeout)
        self.waitingTimeout = max(1, waitingTimeout)
        self.maintenanceInterval = maintenanceInterval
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
        let maintenanceInterval = self.maintenanceInterval
        cleanupTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: maintenanceInterval)
                guard !Task.isCancelled else { return }
                await self?.performMaintenance()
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
        reconnectTask?.cancel()
        heartbeatTask = nil
        cleanupTask = nil
        handshakeTask = nil
        reconnectTask = nil
        browser?.cancel()
        connection?.cancel()
        browser = nil
        connection = nil
        lastSeen.removeAll()
        lastLinkMetricAt.removeAll()
        reconnectAttempt = 0
        handshakeReceived = false
        lastPacketAt = nil
        waitingSince = nil
        continuation.yield(.status("ローカル通話を停止しました"))
    }

    /// The Android host performs fan-out, so iPhone clients don't mesh-forward packets.
    func connectedPeerIDs() -> Set<RidePeerID> { [] }

    func send(_ envelope: MeshEnvelope, to targets: Set<RidePeerID>? = nil) {
        if let targets, targets.isEmpty { return }
        send(LANWirePacket(envelope: envelope, localHello: localHello))
    }

    func sendAndWait(
        _ envelope: MeshEnvelope,
        timeout: Duration = .milliseconds(250)
    ) async -> Bool {
        let packet = LANWirePacket(envelope: envelope, localHello: localHello)
        guard let connection,
              connection.state == .ready,
              let data = try? encoder.encode(packet) else { return false }

        let pair = AsyncStream.makeStream(
            of: Bool.self,
            bufferingPolicy: .bufferingOldest(1)
        )
        let completion = pair.continuation
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            completion.yield(error == nil)
            completion.finish()
            guard let self, let connection, let error else { return }
            Task { await self.handleSendFailure(error, from: connection) }
        })
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            completion.yield(false)
            completion.finish()
        }

        for await result in pair.stream {
            timeoutTask.cancel()
            return result
        }
        timeoutTask.cancel()
        return false
    }

    private func startBrowser() {
        guard browser == nil, connection == nil, !isStopping else { return }
        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        let newBrowser = NWBrowser(
            for: .bonjour(type: LANWirePacket.serviceType, domain: nil),
            using: parameters
        )
        browser = newBrowser
        newBrowser.stateUpdateHandler = { [weak self, weak newBrowser] state in
            guard let newBrowser else { return }
            Task { await self?.handleBrowserState(state, from: newBrowser) }
        }
        newBrowser.browseResultsChangedHandler = { [weak self, weak newBrowser] results, _ in
            guard let newBrowser else { return }
            Task { await self?.handleBrowseResults(results, from: newBrowser) }
        }
        newBrowser.start(queue: queue)
    }

    private func handleBrowseResults(
        _ results: Set<NWBrowser.Result>,
        from activeBrowser: NWBrowser
    ) {
        guard browser === activeBrowser, !isStopping else { return }
        let expectedName = "RideTalk-\(localHello.groupCode)"
        let matchingResult = results.first { result in
            guard case .service(let name, _, _, _) = result.endpoint else { return false }
            return name.hasPrefix(expectedName)
        }
        guard let endpoint = matchingResult?.endpoint else { return }
        connect(to: endpoint, discoveredBy: activeBrowser)
    }

    private func connect(to endpoint: NWEndpoint, discoveredBy sourceBrowser: NWBrowser? = nil) {
        guard connection == nil, !isStopping else { return }
        if let sourceBrowser, browser !== sourceBrowser { return }
        browser?.cancel()
        browser = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        handshakeReceived = false
        lastPacketAt = nil
        waitingSince = nil

        let parameters = NWParameters.udp
        parameters.includePeerToPeer = true
        parameters.serviceClass = .interactiveVoice
        let newConnection = NWConnection(to: endpoint, using: parameters)
        connection = newConnection
        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let newConnection else { return }
            Task { await self?.handleConnectionState(state, from: newConnection) }
        }
        newConnection.start(queue: queue)
        receiveNext(on: newConnection)
    }

    private func receiveNext(on activeConnection: NWConnection) {
        activeConnection.receiveMessage { [weak self, weak activeConnection] data, _, _, error in
            guard let activeConnection else { return }
            Task {
                guard let shouldContinue = await self?.handle(
                    data: data,
                    error: error,
                    from: activeConnection
                ), shouldContinue else { return }
                await self?.receiveNext(on: activeConnection)
            }
        }
    }

    private func handle(
        data: Data?,
        error: NWError?,
        from activeConnection: NWConnection
    ) -> Bool {
        guard !isStopping, connection === activeConnection else { return false }
        if let error {
            logger.error("receive failed: \(error.localizedDescription, privacy: .public)")
            continuation.yield(.failed("Android親機との受信に失敗しました"))
            disconnectAndScheduleReconnect(activeConnection)
            return false
        }
        guard let data,
              let packet = try? decoder.decode(LANWirePacket.self, from: data),
              packet.version == LANWirePacket.protocolVersion,
              packet.groupCode == localHello.groupCode,
              packet.senderID != localHello.peerID.rawValue else { return true }

        let peerID = RidePeerID(rawValue: packet.senderID)
        let isFirstPacketOnConnection = !handshakeReceived
        handshakeReceived = true
        lastPacketAt = Date()
        waitingSince = nil
        reconnectAttempt = 0
        handshakeTask?.cancel()
        handshakeTask = nil
        let isNew = lastSeen[peerID] == nil
        lastSeen[peerID] = Date()
        if packet.kind != .leaving, isNew || isFirstPacketOnConnection {
            continuation.yield(.peerJoined(packet.hello))
        }

        if packet.kind == .leaving {
            lastSeen.removeValue(forKey: peerID)
            lastLinkMetricAt.removeValue(forKey: peerID)
            continuation.yield(.peerLeft(peerID))
            return true
        }
        if let envelope = packet.envelope {
            continuation.yield(.envelope(envelope, from: peerID))
            let metricDate = Date()
            if lastLinkMetricAt[peerID].map({ metricDate.timeIntervalSince($0) >= 1 }) ?? true {
                lastLinkMetricAt[peerID] = metricDate
                let now = LANWirePacketNow.milliseconds
                let latency = now >= packet.sentAtMilliseconds
                    ? Double(now - packet.sentAtMilliseconds)
                    : 0
                continuation.yield(
                    .linkMetric(peer: peerID, signalStrength: nil, latencyMilliseconds: latency)
                )
            }
        }
        return true
    }

    private func sendHello() {
        send(LANWirePacket(hello: localHello))
    }

    private func send(_ packet: LANWirePacket) {
        guard let connection, connection.state == .ready,
              let data = try? encoder.encode(packet) else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, let connection, let error else { return }
            Task { await self.handleSendFailure(error, from: connection) }
        })
    }

    private func performMaintenance() {
        let cutoff = Date().addingTimeInterval(-7)
        let expired = lastSeen.filter { $0.value < cutoff }.map(\.key)
        for peerID in expired {
            lastSeen.removeValue(forKey: peerID)
            lastLinkMetricAt.removeValue(forKey: peerID)
            continuation.yield(.peerLeft(peerID))
        }

        guard let activeConnection = connection else { return }
        let now = Date()
        if let waitingSince,
           now.timeIntervalSince(waitingSince) >= waitingTimeout {
            continuation.yield(.failed("Android親機への接続待ちがタイムアウトしました"))
            disconnectAndScheduleReconnect(activeConnection)
            return
        }
        if handshakeReceived,
           let lastPacketAt,
           now.timeIntervalSince(lastPacketAt) >= inactivityTimeout {
            continuation.yield(.failed("Android親機からの応答が途絶えました。再接続します"))
            disconnectAndScheduleReconnect(activeConnection)
        }
    }

    private func handleBrowserState(_ state: NWBrowser.State, from activeBrowser: NWBrowser) {
        guard !isStopping, browser === activeBrowser else { return }
        switch state {
        case .ready:
            continuation.yield(.status("Android親機をBonjourで探索中"))
        case .failed(let error):
            continuation.yield(.failed("親機探索エラー: \(error.localizedDescription)"))
            browser = nil
            activeBrowser.cancel()
            scheduleReconnect()
        default:
            break
        }
    }

    private func handleConnectionState(_ state: NWConnection.State, from activeConnection: NWConnection) {
        guard !isStopping, connection === activeConnection else { return }
        switch state {
        case .ready:
            waitingSince = nil
            continuation.yield(.status("Android親機が見つかりました。応答待ちです"))
            sendHello()
            handshakeTask?.cancel()
            handshakeTask = Task { [weak self, weak activeConnection] in
                guard let activeConnection else { return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await self?.sendHello(ifCurrent: activeConnection)
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
                await self?.sendHello(ifCurrent: activeConnection)
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await self?.reportMissingHandshake(on: activeConnection)
            }
        case .waiting:
            if waitingSince == nil {
                waitingSince = Date()
            }
            continuation.yield(.status("Android親機への再接続を待っています"))
        case .failed(let error):
            continuation.yield(.failed("親機接続エラー: \(error.localizedDescription)"))
            disconnectAndScheduleReconnect(activeConnection)
        case .cancelled:
            connection = nil
            scheduleReconnect()
        default:
            break
        }
    }

    private func sendHello(ifCurrent activeConnection: NWConnection) {
        guard connection === activeConnection, !isStopping else { return }
        sendHello()
    }

    private func reportMissingHandshake(on activeConnection: NWConnection) {
        guard connection === activeConnection, !handshakeReceived, !isStopping else { return }
        continuation.yield(.failed("親機から応答がありません。同じ参加コードと親機IPを確認してください"))
        disconnectAndScheduleReconnect(activeConnection)
    }

    private func disconnectAndScheduleReconnect(_ activeConnection: NWConnection) {
        guard connection === activeConnection else { return }
        handshakeTask?.cancel()
        handshakeTask = nil
        connection = nil
        handshakeReceived = false
        lastPacketAt = nil
        waitingSince = nil
        activeConnection.cancel()
        scheduleReconnect()
    }

    private func handleSendFailure(_ error: NWError, from activeConnection: NWConnection) {
        guard !isStopping, connection === activeConnection else { return }
        logger.error("send failed: \(error.localizedDescription, privacy: .public)")
        continuation.yield(.failed("Android親機への送信に失敗しました。再接続します"))
        disconnectAndScheduleReconnect(activeConnection)
    }

    private func scheduleReconnect() {
        guard !isStopping, reconnectTask == nil else { return }
        reconnectAttempt += 1
        let exponent = min(reconnectAttempt - 1, 3)
        let delayMilliseconds = min(4_000, 500 * (1 << exponent))
        continuation.yield(.status("Android親機へ再接続します"))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled else { return }
            await self?.resumeConnectionAttempt()
        }
    }

    private func resumeConnectionAttempt() {
        reconnectTask = nil
        guard !isStopping, connection == nil, browser == nil else { return }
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
}

private enum LANWirePacketNow {
    static var milliseconds: UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1_000)
    }
}

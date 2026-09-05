import Foundation
import Network
import XCTest
@testable import RideTalk

final class MeshRouterTests: XCTestCase {
    @MainActor
    func testStoppingDuringPermissionRequestDoesNotRestartCall() async {
        var reply: CheckedContinuation<Bool, Never>?
        let model = RideAppModel(requestMicrophonePermission: {
            await withCheckedContinuation { reply = $0 }
        })
        model.createGroup(name: "Lifecycle regression")
        let start = Task { await model.startRide() }
        for _ in 0..<100 {
            if reply != nil { break }
            await Task.yield()
        }
        guard let permissionReply = reply else {
            start.cancel()
            return XCTFail("Permission request did not start")
        }
        await model.stopRide()
        permissionReply.resume(returning: true)
        await start.value
        XCTAssertEqual(model.state, .idle)
        XCTAssertFalse(model.isActive)
        XCTAssertTrue(model.peers.isEmpty)
    }

    func testAndroidHelloPacketDecodesOnIOS() throws {
        let json = #"{"version":1,"kind":"hello","packetID":"11111111-1111-1111-1111-111111111111","groupCode":"123456","groupName":"山道チーム","senderID":"22222222-2222-2222-2222-222222222222","senderName":"Android","sequence":0,"sentAtMilliseconds":1000,"voiceSequence":null,"level":null,"audio":null,"muted":null,"pingTimestamp":null}"#

        let packet = try JSONDecoder().decode(LANWirePacket.self, from: Data(json.utf8))

        XCTAssertEqual(packet.version, LANWirePacket.protocolVersion)
        XCTAssertEqual(packet.kind.rawValue, "hello")
        XCTAssertEqual(packet.groupCode, "123456")
        XCTAssertEqual(packet.senderName, "Android")
        XCTAssertNil(packet.envelope)
    }

    func testAndroidVoicePacketKeepsOpusBytesOnIOS() throws {
        let json = #"{"version":1,"kind":"voice","packetID":"33333333-3333-3333-3333-333333333333","groupCode":"654321","groupName":"混在グループ","senderID":"44444444-4444-4444-4444-444444444444","senderName":"Android","sequence":7,"sentAtMilliseconds":2000,"voiceSequence":9,"level":0.42,"audio":"AQIDBP8=","muted":null,"pingTimestamp":null}"#

        let packet = try JSONDecoder().decode(LANWirePacket.self, from: Data(json.utf8))
        let envelope = try XCTUnwrap(packet.envelope)

        guard case .voice(let frame) = envelope.payload else {
            return XCTFail("Android voice packet was not decoded as voice")
        }
        XCTAssertEqual(frame.voiceSequence, 9)
        XCTAssertEqual(frame.payload, Data([1, 2, 3, 4, 255]))
        XCTAssertEqual(frame.level, 0.42, accuracy: 0.001)
    }

    func testOpusRoundTripKeepsTwentyMillisecondFrame() throws {
        let encoder = try OpusVoiceEncoder()
        let decoder = try OpusVoiceDecoder()
        let samples = (0..<EncodedVoiceFrame.samplesPerFrame).map { index in
            let phase = 2 * Double.pi * 440 * Double(index) / EncodedVoiceFrame.sampleRate
            return Int16(sin(phase) * 12_000)
        }

        let packet = try XCTUnwrap(encoder.encode(samples))
        let decoded = try decoder.decode(packet)

        XCTAssertFalse(packet.isEmpty)
        XCTAssertEqual(decoded.count, EncodedVoiceFrame.samplesPerFrame)
    }

    func testNoiseGateClosesOnSilenceAndOpensOnSpeech() {
        var gate = VoiceNoiseGate()
        let silence = [Int16](repeating: 0, count: EncodedVoiceFrame.samplesPerFrame)
        let speech = [Int16](repeating: 5_000, count: EncodedVoiceFrame.samplesPerFrame)

        XCTAssertEqual(gate.process(silence).level, 0)
        XCTAssertGreaterThan(gate.process(speech).level, 0)
        XCTAssertTrue(gate.isOpen)

        for _ in 0...VoiceNoiseGate.hangoverFrames {
            _ = gate.process(silence)
        }
        XCTAssertFalse(gate.isOpen)
    }

    func testNoiseGatePreservesQuietVoiceAndWordEndings() {
        var gate = VoiceNoiseGate()
        let quietVoice = [Int16](repeating: 200, count: 320)
        let ending = [Int16](repeating: 30, count: 320)
        XCTAssertGreaterThan(gate.process(quietVoice).level, 0)
        for _ in 0..<VoiceNoiseGate.hangoverFrames {
            XCTAssertEqual(gate.process(ending).samples, ending)
        }
        XCTAssertEqual(gate.process(ending).level, 0)
        XCTAssertGreaterThan(gate.process(quietVoice).level, 0)
    }

    func testGroupInviteRoundTrip() throws {
        let invite = RideGroupInvite(groupName: "山道チーム", joinCode: "123456")
        let decoded = try XCTUnwrap(RideGroupInvite(payload: invite.payload))

        XCTAssertEqual(decoded.groupName, "山道チーム")
        XCTAssertEqual(decoded.joinCode, "123456")
        XCTAssertEqual(decoded.version, RideGroupInvite.protocolVersion)
    }

    func testInvalidGroupInviteIsRejected() {
        XCTAssertNil(RideGroupInvite(payload: "https://example.com/group/123456"))
    }

    func testLocalEnvelopeSequenceIncreases() {
        let local = RidePeerID()
        var router = MeshRouter(localPeerID: local)

        let first = router.makeLocalEnvelope(payload: .muteChanged(false), nowMilliseconds: 1)
        let second = router.makeLocalEnvelope(payload: .muteChanged(true), nowMilliseconds: 2)

        XCTAssertEqual(first.sequence, 1)
        XCTAssertEqual(second.sequence, 2)
        XCTAssertEqual(first.origin, local)
        XCTAssertEqual(first.hopCount, 0)
    }

    func testIncomingMessageIsDeliveredAndForwardedWithoutSendingBack() {
        let local = RidePeerID()
        let sender = RidePeerID()
        let next = RidePeerID()
        var router = MeshRouter(localPeerID: local)
        let incoming = MeshEnvelope(
            origin: sender,
            previousHop: sender,
            sequence: 9,
            createdAtMilliseconds: 100,
            payload: .ping(sentAtMilliseconds: 100)
        )

        let decision = router.ingest(
            incoming,
            from: sender,
            connectedPeers: [sender, next],
            nowMilliseconds: 101
        )

        XCTAssertTrue(decision.deliverLocally)
        XCTAssertEqual(decision.forwardTargets, [next])
        XCTAssertEqual(decision.forwardedEnvelope?.hopCount, 1)
        XCTAssertEqual(decision.forwardedEnvelope?.previousHop, local)
    }

    func testDuplicateIsIgnored() {
        let local = RidePeerID()
        let sender = RidePeerID()
        var router = MeshRouter(localPeerID: local)
        let incoming = MeshEnvelope(
            origin: sender,
            previousHop: sender,
            sequence: 1,
            createdAtMilliseconds: 100,
            payload: .muteChanged(false)
        )

        _ = router.ingest(incoming, from: sender, connectedPeers: [sender], nowMilliseconds: 101)
        let duplicate = router.ingest(incoming, from: sender, connectedPeers: [sender], nowMilliseconds: 102)

        XCTAssertEqual(duplicate, .ignored)
    }

    func testMaximumHopMessageIsDeliveredButNotForwarded() {
        let local = RidePeerID()
        let origin = RidePeerID()
        let sender = RidePeerID()
        let next = RidePeerID()
        var router = MeshRouter(localPeerID: local)
        let incoming = MeshEnvelope(
            origin: origin,
            previousHop: sender,
            sequence: 1,
            createdAtMilliseconds: 100,
            hopCount: 2,
            maximumHops: 2,
            payload: .leaving
        )

        let decision = router.ingest(
            incoming,
            from: sender,
            connectedPeers: [sender, next],
            nowMilliseconds: 101
        )

        XCTAssertTrue(decision.deliverLocally)
        XCTAssertNil(decision.forwardedEnvelope)
        XCTAssertTrue(decision.forwardTargets.isEmpty)
    }

    func testFourRiderLineUsesTwoRelayDevices() throws {
        let riderA = RidePeerID()
        let riderB = RidePeerID()
        let riderC = RidePeerID()
        let riderD = RidePeerID()
        var routerA = MeshRouter(localPeerID: riderA)
        var routerB = MeshRouter(localPeerID: riderB)
        var routerC = MeshRouter(localPeerID: riderC)
        var routerD = MeshRouter(localPeerID: riderD)

        let fromA = routerA.makeLocalEnvelope(
            payload: .ping(sentAtMilliseconds: 10),
            nowMilliseconds: 10
        )
        let atB = routerB.ingest(
            fromA,
            from: riderA,
            connectedPeers: [riderA, riderC],
            nowMilliseconds: 11
        )
        let fromB = try XCTUnwrap(atB.forwardedEnvelope)
        let atC = routerC.ingest(
            fromB,
            from: riderB,
            connectedPeers: [riderB, riderD],
            nowMilliseconds: 12
        )
        let fromC = try XCTUnwrap(atC.forwardedEnvelope)
        let atD = routerD.ingest(
            fromC,
            from: riderC,
            connectedPeers: [riderC],
            nowMilliseconds: 13
        )

        XCTAssertEqual(fromB.hopCount, 1)
        XCTAssertEqual(fromC.hopCount, 2)
        XCTAssertTrue(atD.deliverLocally)
        XCTAssertNil(atD.forwardedEnvelope)
    }

    func testSixRiderLineUsesFourRelayDevices() throws {
        let riderA = RidePeerID()
        let riderB = RidePeerID()
        let riderC = RidePeerID()
        let riderD = RidePeerID()
        let riderE = RidePeerID()
        let riderF = RidePeerID()
        var routerA = MeshRouter(localPeerID: riderA)
        var routerB = MeshRouter(localPeerID: riderB)
        var routerC = MeshRouter(localPeerID: riderC)
        var routerD = MeshRouter(localPeerID: riderD)
        var routerE = MeshRouter(localPeerID: riderE)
        var routerF = MeshRouter(localPeerID: riderF)

        let fromA = routerA.makeLocalEnvelope(
            payload: .ping(sentAtMilliseconds: 20),
            nowMilliseconds: 20
        )
        let fromB = try XCTUnwrap(
            routerB.ingest(
                fromA,
                from: riderA,
                connectedPeers: [riderA, riderC],
                nowMilliseconds: 21
            ).forwardedEnvelope
        )
        let fromC = try XCTUnwrap(
            routerC.ingest(
                fromB,
                from: riderB,
                connectedPeers: [riderB, riderD],
                nowMilliseconds: 22
            ).forwardedEnvelope
        )
        let fromD = try XCTUnwrap(
            routerD.ingest(
                fromC,
                from: riderC,
                connectedPeers: [riderC, riderE],
                nowMilliseconds: 23
            ).forwardedEnvelope
        )
        let fromE = try XCTUnwrap(
            routerE.ingest(
                fromD,
                from: riderD,
                connectedPeers: [riderD, riderF],
                nowMilliseconds: 24
            ).forwardedEnvelope
        )
        let atF = routerF.ingest(
            fromE,
            from: riderE,
            connectedPeers: [riderE],
            nowMilliseconds: 25
        )

        XCTAssertEqual(fromE.hopCount, RideLimits.maximumRelayCount)
        XCTAssertTrue(atF.deliverLocally)
        XCTAssertNil(atF.forwardedEnvelope)
    }

    @MainActor
    func testLANTransportExchangesHelloVoiceAndLeavingWithUDPHost() async throws {
        let groupCode = "246810"
        let localHello = PeerHello(
            protocolVersion: MeshEnvelope.protocolVersion,
            peerID: RidePeerID(),
            displayName: "iPhone",
            groupName: "Loopback",
            groupCode: groupCode
        )
        let host = try FakeAndroidUDPHost(groupCode: groupCode)
        host.start()
        defer { host.stop() }

        let hostBecameReady = await eventually { host.isReady }
        XCTAssertTrue(hostBecameReady)

        let transport = WiFiAwareMeshTransport(localHello: localHello, host: "127.0.0.1")
        let probe = TransportEventProbe()
        let eventTask = Task {
            for await event in transport.events {
                await probe.record(event)
            }
        }
        addTeardownBlock {
            await transport.stop()
            eventTask.cancel()
            await eventTask.value
        }

        try await transport.start()
        let joinedHost = await eventually { await probe.didJoinHost }
        XCTAssertTrue(joinedHost)
        let receivedHostVoice = await eventually { await probe.didReceiveHostVoice }
        XCTAssertTrue(receivedHostVoice)

        let localVoice = MeshEnvelope(
            origin: localHello.peerID,
            previousHop: localHello.peerID,
            sequence: 1,
            payload: .voice(
                EncodedVoiceFrame(
                    payload: Data([9, 8, 7]),
                    level: 0.5,
                    voiceSequence: 1
                )
            )
        )
        await transport.send(localVoice)
        let hostReceivedVoice = await eventually { host.hasReceived(kind: .voice) }
        XCTAssertTrue(hostReceivedVoice)

        let leaving = MeshEnvelope(
            origin: localHello.peerID,
            previousHop: localHello.peerID,
            sequence: 2,
            payload: .leaving
        )
        let leavingWasSent = await transport.sendAndWait(leaving)
        XCTAssertTrue(leavingWasSent)
        let hostReceivedLeaving = await eventually { host.hasReceived(kind: .leaving) }
        XCTAssertTrue(hostReceivedLeaving)
        let failureMessages = await probe.failureMessages
        XCTAssertTrue(failureMessages.isEmpty, "予期しない通信エラー: \(failureMessages)")

        await transport.stop()
        try await Task.sleep(for: .milliseconds(100))
        let packetCountAfterStop = host.receivedPacketCount
        try await Task.sleep(for: .milliseconds(2_200))
        XCTAssertEqual(host.receivedPacketCount, packetCountAfterStop)
        eventTask.cancel()
        await eventTask.value
    }

    @MainActor
    func testLANTransportReconnectsAfterHostStopsResponding() async throws {
        let groupCode = "135790"
        let localHello = PeerHello(
            protocolVersion: MeshEnvelope.protocolVersion,
            peerID: RidePeerID(),
            displayName: "iPhone",
            groupName: "Reconnect",
            groupCode: groupCode
        )
        let firstHost = try FakeAndroidUDPHost(groupCode: groupCode)
        firstHost.start()
        defer { firstHost.stop() }
        let firstHostReady = await eventually { firstHost.isReady }
        XCTAssertTrue(firstHostReady)

        let transport = WiFiAwareMeshTransport(
            localHello: localHello,
            host: "127.0.0.1",
            inactivityTimeout: 3,
            waitingTimeout: 2,
            maintenanceInterval: .milliseconds(100)
        )
        let probe = TransportEventProbe()
        let eventTask = Task {
            for await event in transport.events {
                await probe.record(event)
            }
        }
        addTeardownBlock {
            await transport.stop()
            eventTask.cancel()
            await eventTask.value
        }

        try await transport.start()
        let initiallyJoined = await eventually { await probe.hostJoinCount >= 1 }
        XCTAssertTrue(initiallyJoined)
        let initialFailures = await probe.failureMessages
        XCTAssertTrue(initialFailures.isEmpty, "予期しない通信エラー: \(initialFailures)")

        firstHost.stop()
        let detectedOutage = await eventually(timeout: .seconds(6)) {
            await probe.hasFailure
        }
        XCTAssertTrue(detectedOutage, "親機の無応答を検出できません")

        try await Task.sleep(for: .milliseconds(250))
        let restartedHost = try FakeAndroidUDPHost(groupCode: groupCode)
        restartedHost.start()
        defer { restartedHost.stop() }
        let restartedHostReady = await eventually { restartedHost.isReady }
        XCTAssertTrue(restartedHostReady)
        let rejoined = await eventually(timeout: .seconds(6)) { await probe.hostJoinCount >= 2 }
        XCTAssertTrue(rejoined, "親機の再起動後に再接続できません")

        let failureCountAtRecovery = await probe.failureMessages.count
        try await Task.sleep(for: .seconds(1))
        let failureCountAfterRecovery = await probe.failureMessages.count
        XCTAssertEqual(failureCountAfterRecovery, failureCountAtRecovery, "再接続後も通信エラーが続いています")

        await transport.stop()
        eventTask.cancel()
        await eventTask.value
    }
}

private actor TransportEventProbe {
    private(set) var didJoinHost = false
    private(set) var didReceiveHostVoice = false
    private(set) var hostJoinCount = 0
    private(set) var failureMessages: [String] = []

    var hasFailure: Bool { !failureMessages.isEmpty }

    func record(_ event: TransportEvent) {
        switch event {
        case .peerJoined(let hello):
            didJoinHost = hello.displayName == "AndroidHost"
            if didJoinHost {
                hostJoinCount += 1
            }
        case .envelope(let envelope, _):
            if case .voice(let frame) = envelope.payload {
                didReceiveHostVoice = frame.payload == Data([1, 2, 3])
            }
        case .failed(let message):
            failureMessages.append(message)
        default:
            break
        }
    }
}

private final class FakeAndroidUDPHost: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "RideTalkTests.FakeAndroidUDPHost")
    private let lock = NSLock()
    private let hostHello: PeerHello
    private var connections: [NWConnection] = []
    private var receivedKinds: [LANWirePacket.Kind] = []
    private var ready = false
    private var sentGreeting = false

    init(groupCode: String) throws {
        hostHello = PeerHello(
            protocolVersion: MeshEnvelope.protocolVersion,
            peerID: RidePeerID(),
            displayName: "AndroidHost",
            groupName: "Loopback",
            groupCode: groupCode
        )
        listener = try NWListener(
            using: .udp,
            on: NWEndpoint.Port(rawValue: LANWirePacket.port)!
        )
    }

    var isReady: Bool {
        lock.withLock { ready }
    }

    var receivedPacketCount: Int {
        lock.withLock { receivedKinds.count }
    }

    func hasReceived(kind: LANWirePacket.Kind) -> Bool {
        lock.withLock { receivedKinds.contains(kind) }
    }

    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            self?.markReady()
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        let activeConnections = lock.withLock { () -> [NWConnection] in
            let result = connections
            connections.removeAll()
            return result
        }
        activeConnections.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        receiveNext(on: connection)
    }

    private func markReady() {
        lock.withLock { ready = true }
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, error == nil else { return }
            if let data, let packet = try? JSONDecoder().decode(LANWirePacket.self, from: data) {
                self.lock.withLock { self.receivedKinds.append(packet.kind) }
                if packet.kind == .hello {
                    self.respondToHello(on: connection)
                }
            }
            self.receiveNext(on: connection)
        }
    }

    private func respondToHello(on connection: NWConnection) {
        send(LANWirePacket(hello: hostHello), on: connection)
        let shouldSendVoice = lock.withLock { () -> Bool in
            guard !sentGreeting else { return false }
            sentGreeting = true
            return true
        }
        guard shouldSendVoice else { return }

        let voice = MeshEnvelope(
            origin: hostHello.peerID,
            previousHop: hostHello.peerID,
            sequence: 1,
            payload: .voice(
                EncodedVoiceFrame(
                    payload: Data([1, 2, 3]),
                    level: 0.4,
                    voiceSequence: 1
                )
            )
        )
        send(LANWirePacket(envelope: voice, localHello: hostHello), on: connection)
    }

    private func send(_ packet: LANWirePacket, on connection: NWConnection) {
        guard let data = try? JSONEncoder().encode(packet) else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}

private func eventually(
    timeout: Duration = .seconds(4),
    condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return await condition()
}

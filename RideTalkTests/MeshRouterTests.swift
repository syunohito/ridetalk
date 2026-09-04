import Foundation
import XCTest
@testable import RideTalk

final class MeshRouterTests: XCTestCase {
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
}

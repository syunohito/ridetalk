import Foundation

/// Flat JSON packet shared by the iOS and Android applications.
struct LANWirePacket: Codable, Sendable {
    static let protocolVersion: UInt8 = 1
    static let serviceType = "_ridetalk._udp"
    static let port: UInt16 = 42_424

    enum Kind: String, Codable, Sendable {
        case hello
        case voice
        case mute
        case leaving
        case ping
        case pong
    }

    let version: UInt8
    let kind: Kind
    let packetID: UUID
    let groupCode: String
    let groupName: String
    let senderID: UUID
    let senderName: String
    let sequence: UInt64
    let sentAtMilliseconds: UInt64
    let voiceSequence: UInt32?
    let level: Float?
    let audio: Data?
    let muted: Bool?
    let pingTimestamp: UInt64?

    init(hello: PeerHello) {
        version = Self.protocolVersion
        kind = .hello
        packetID = UUID()
        groupCode = hello.groupCode
        groupName = hello.groupName
        senderID = hello.peerID.rawValue
        senderName = hello.displayName
        sequence = 0
        sentAtMilliseconds = Self.nowMilliseconds
        voiceSequence = nil
        level = nil
        audio = nil
        muted = nil
        pingTimestamp = nil
    }

    init(envelope: MeshEnvelope, localHello: PeerHello) {
        var packetKind: Kind
        var packetSenderID = envelope.origin.rawValue
        var packetSenderName = localHello.displayName
        var packetVoiceSequence: UInt32?
        var packetLevel: Float?
        var packetAudio: Data?
        var packetMuted: Bool?
        var packetPingTimestamp: UInt64?

        switch envelope.payload {
        case .voice(let frame):
            packetKind = .voice
            packetVoiceSequence = frame.voiceSequence
            packetLevel = frame.level
            packetAudio = frame.payload
        case .presence(let presence):
            packetKind = .hello
            packetSenderID = presence.hello.peerID.rawValue
            packetSenderName = presence.hello.displayName
        case .muteChanged(let value):
            packetKind = .mute
            packetMuted = value
        case .leaving:
            packetKind = .leaving
        case .ping(let timestamp):
            packetKind = .ping
            packetPingTimestamp = timestamp
        case .pong(let timestamp):
            packetKind = .pong
            packetPingTimestamp = timestamp
        }

        version = Self.protocolVersion
        kind = packetKind
        packetID = envelope.id
        groupCode = localHello.groupCode
        groupName = localHello.groupName
        senderID = packetSenderID
        senderName = packetSenderName
        sequence = envelope.sequence
        sentAtMilliseconds = envelope.createdAtMilliseconds
        voiceSequence = packetVoiceSequence
        level = packetLevel
        audio = packetAudio
        muted = packetMuted
        pingTimestamp = packetPingTimestamp
    }

    var hello: PeerHello {
        PeerHello(
            protocolVersion: MeshEnvelope.protocolVersion,
            peerID: RidePeerID(rawValue: senderID),
            displayName: senderName,
            groupName: groupName,
            groupCode: groupCode
        )
    }

    var envelope: MeshEnvelope? {
        let payload: RidePayload
        switch kind {
        case .hello:
            return nil
        case .voice:
            guard let audio, let level, let voiceSequence else { return nil }
            payload = .voice(
                EncodedVoiceFrame(
                    payload: audio,
                    level: level,
                    voiceSequence: voiceSequence
                )
            )
        case .mute:
            payload = .muteChanged(muted ?? false)
        case .leaving:
            payload = .leaving
        case .ping:
            payload = .ping(sentAtMilliseconds: pingTimestamp ?? sentAtMilliseconds)
        case .pong:
            payload = .pong(sentAtMilliseconds: pingTimestamp ?? sentAtMilliseconds)
        }

        return MeshEnvelope(
            id: packetID,
            origin: RidePeerID(rawValue: senderID),
            previousHop: RidePeerID(rawValue: senderID),
            sequence: sequence,
            createdAtMilliseconds: sentAtMilliseconds,
            maximumHops: 0,
            payload: payload
        )
    }

    private static var nowMilliseconds: UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1_000)
    }
}

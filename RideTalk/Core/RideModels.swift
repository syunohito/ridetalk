import Foundation

enum RideLimits {
    static let preferredParticipantCount = 4
    static let maximumParticipantCount = 6
    static let maximumRemotePeerCount = maximumParticipantCount - 1
    static let maximumRelayCount: UInt8 = UInt8(maximumParticipantCount - 2)
}

struct RidePeerID: Codable, Hashable, Comparable, Identifiable, Sendable {
    let rawValue: UUID

    var id: UUID { rawValue }

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.uuidString < rhs.rawValue.uuidString
    }
}

struct RidePeer: Identifiable, Equatable, Sendable {
    enum Connection: Equatable, Sendable {
        case connecting
        case direct
        case relayed(hops: Int)
        case disconnected
    }

    let id: RidePeerID
    var displayName: String
    var connection: Connection
    var isSpeaking: Bool
    var lastSeen: Date
    var signalStrength: Double?
    var transmitLatencyMilliseconds: Double?
}

struct PeerHello: Codable, Equatable, Sendable {
    let protocolVersion: UInt8
    let peerID: RidePeerID
    let displayName: String
    let groupName: String
    let groupCode: String
}

struct EncodedVoiceFrame: Codable, Equatable, Sendable {
    static let sampleRate: Double = 16_000
    static let channelCount: UInt32 = 1
    static let frameDurationMilliseconds: UInt16 = 20
    static let samplesPerFrame = 320

    let payload: Data
    let level: Float
    let voiceSequence: UInt32
}

struct PeerPresence: Codable, Equatable, Sendable {
    let hello: PeerHello
    let linksFromAnnouncer: UInt8
}

enum RidePayload: Codable, Equatable, Sendable {
    case voice(EncodedVoiceFrame)
    case presence(PeerPresence)
    case muteChanged(Bool)
    case leaving
    case ping(sentAtMilliseconds: UInt64)
    case pong(sentAtMilliseconds: UInt64)
}

struct MeshEnvelope: Codable, Equatable, Identifiable, Sendable {
    static let protocolVersion: UInt8 = 3

    let id: UUID
    let version: UInt8
    let origin: RidePeerID
    var previousHop: RidePeerID
    let sequence: UInt64
    let createdAtMilliseconds: UInt64
    var hopCount: UInt8
    let maximumHops: UInt8
    let payload: RidePayload

    init(
        id: UUID = UUID(),
        origin: RidePeerID,
        previousHop: RidePeerID,
        sequence: UInt64,
        createdAtMilliseconds: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000),
        hopCount: UInt8 = 0,
        maximumHops: UInt8 = RideLimits.maximumRelayCount,
        payload: RidePayload
    ) {
        self.id = id
        self.version = Self.protocolVersion
        self.origin = origin
        self.previousHop = previousHop
        self.sequence = sequence
        self.createdAtMilliseconds = createdAtMilliseconds
        self.hopCount = hopCount
        self.maximumHops = maximumHops
        self.payload = payload
    }
}

enum RideWireMessage: Codable, Equatable, Sendable {
    case hello(PeerHello)
    case envelope(MeshEnvelope)
}

enum TransportEvent: Sendable {
    case peerJoined(PeerHello)
    case peerLeft(RidePeerID)
    case envelope(MeshEnvelope, from: RidePeerID)
    case linkMetric(peer: RidePeerID, signalStrength: Double?, latencyMilliseconds: Double?)
    case status(String)
    case failed(String)
}

enum RideSessionState: Equatable, Sendable {
    case idle
    case pairing
    case connecting
    case riding
    case degraded
    case failed(String)
}

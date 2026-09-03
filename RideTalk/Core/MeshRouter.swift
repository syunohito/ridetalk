import Foundation

struct RoutingDecision: Equatable, Sendable {
    let deliverLocally: Bool
    let forwardedEnvelope: MeshEnvelope?
    let forwardTargets: Set<RidePeerID>

    static let ignored = RoutingDecision(
        deliverLocally: false,
        forwardedEnvelope: nil,
        forwardTargets: []
    )
}

struct MeshRouter: Sendable {
    private(set) var localPeerID: RidePeerID
    private var nextSequence: UInt64 = 0
    private var seenMessages: [UUID: UInt64] = [:]
    private let cacheLifetimeMilliseconds: UInt64

    init(localPeerID: RidePeerID, cacheLifetimeMilliseconds: UInt64 = 30_000) {
        self.localPeerID = localPeerID
        self.cacheLifetimeMilliseconds = cacheLifetimeMilliseconds
    }

    mutating func makeLocalEnvelope(
        payload: RidePayload,
        nowMilliseconds: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000)
    ) -> MeshEnvelope {
        nextSequence &+= 1
        let envelope = MeshEnvelope(
            origin: localPeerID,
            previousHop: localPeerID,
            sequence: nextSequence,
            createdAtMilliseconds: nowMilliseconds,
            payload: payload
        )
        seenMessages[envelope.id] = nowMilliseconds
        prune(nowMilliseconds: nowMilliseconds)
        return envelope
    }

    mutating func ingest(
        _ envelope: MeshEnvelope,
        from directPeer: RidePeerID,
        connectedPeers: Set<RidePeerID>,
        nowMilliseconds: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000)
    ) -> RoutingDecision {
        guard envelope.version == MeshEnvelope.protocolVersion else {
            return .ignored
        }
        guard envelope.origin != localPeerID else {
            return .ignored
        }
        guard seenMessages[envelope.id] == nil else {
            return .ignored
        }

        seenMessages[envelope.id] = nowMilliseconds
        prune(nowMilliseconds: nowMilliseconds)

        guard envelope.hopCount < envelope.maximumHops else {
            return RoutingDecision(
                deliverLocally: true,
                forwardedEnvelope: nil,
                forwardTargets: []
            )
        }

        let targets = connectedPeers.subtracting([directPeer, envelope.previousHop, envelope.origin])
        guard !targets.isEmpty else {
            return RoutingDecision(
                deliverLocally: true,
                forwardedEnvelope: nil,
                forwardTargets: []
            )
        }

        var forwarded = envelope
        forwarded.previousHop = localPeerID
        forwarded.hopCount &+= 1

        return RoutingDecision(
            deliverLocally: true,
            forwardedEnvelope: forwarded,
            forwardTargets: targets
        )
    }

    private mutating func prune(nowMilliseconds: UInt64) {
        guard seenMessages.count > 512 else { return }
        let cutoff = nowMilliseconds > cacheLifetimeMilliseconds
            ? nowMilliseconds - cacheLifetimeMilliseconds
            : 0
        seenMessages = seenMessages.filter { $0.value >= cutoff }
    }
}

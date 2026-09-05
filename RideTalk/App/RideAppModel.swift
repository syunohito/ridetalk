import AVFAudio
import Foundation
import SwiftUI
import UIKit

@MainActor
final class RideAppModel: ObservableObject {
    @Published var displayName: String
    @Published var lanHostAddress: String {
        didSet {
            UserDefaults.standard.set(lanHostAddress, forKey: Self.lanHostAddressKey)
        }
    }
    @Published private(set) var state: RideSessionState = .idle
    @Published private(set) var peers: [RidePeer] = []
    @Published private(set) var statusText = "出発前に端末をペアリングしてください"
    @Published private(set) var audioRoute = "未確認"
    @Published private(set) var eventLog: [String] = []
    @Published private(set) var groups: [RideGroup]
    @Published private(set) var selectedGroupCode: String?
    @Published private(set) var mutedPeerIDs: Set<RidePeerID> = []
    @Published private(set) var peerVolumes: [RidePeerID: Float] = [:]
    @Published var outputVolume: Float {
        didSet {
            let normalized = min(1, max(0, outputVolume))
            audioEngine.setMasterVolume(normalized)
            UserDefaults.standard.set(normalized, forKey: Self.outputVolumeKey)
        }
    }
    @Published var isMuted = false {
        didSet {
            audioEngine.isMuted = isMuted
            guard state == .riding || state == .degraded else { return }
            Task { [weak self] in
                await self?.broadcast(payload: .muteChanged(self?.isMuted ?? false))
            }
        }
    }

    let localPeerID: RidePeerID
    let localNetworkSupported: Bool
    let deviceDirectParticipantCapacity: Int

    private var router: MeshRouter
    private let audioEngine = RideAudioEngine()
    private var transport: WiFiAwareMeshTransport?
    private var eventTask: Task<Void, Never>?
    private var voiceTask: Task<Void, Never>?
    private var voiceContinuation: AsyncStream<EncodedVoiceFrame>.Continuation?
    private var speakingResetTasks: [RidePeerID: Task<Void, Never>] = [:]
    private var lastSpeakingActivity: [RidePeerID: Date] = [:]
    private let requestMicrophonePermission: @MainActor () async -> Bool

    private static let groupsKey = "RideTalk.groups"
    private static let selectedGroupCodeKey = "RideTalk.selectedGroupCode"
    private static let outputVolumeKey = "RideTalk.outputVolume"
    private static let peerVolumesKey = "RideTalk.peerVolumes"
    private static let lanHostAddressKey = "RideTalk.lanHostAddress"

    init(requestMicrophonePermission: @escaping @MainActor () async -> Bool = {
        await AVAudioApplication.requestRecordPermission()
    }) {
        self.requestMicrophonePermission = requestMicrophonePermission
        let defaults = UserDefaults.standard
        lanHostAddress = defaults.string(forKey: Self.lanHostAddressKey) ?? ""
        let loadedGroups: [RideGroup]
        if let data = defaults.data(forKey: Self.groupsKey),
           let savedGroups = try? JSONDecoder().decode([RideGroup].self, from: data) {
            loadedGroups = savedGroups
        } else {
            loadedGroups = []
        }
        groups = loadedGroups
        let savedGroupCode = defaults.string(forKey: Self.selectedGroupCodeKey)
        if let savedGroupCode,
           loadedGroups.contains(where: { $0.joinCode == savedGroupCode }) {
            selectedGroupCode = savedGroupCode
        } else {
            selectedGroupCode = loadedGroups.first?.joinCode
        }
        if defaults.object(forKey: Self.outputVolumeKey) == nil {
            outputVolume = 1
        } else {
            outputVolume = min(1, max(0, defaults.float(forKey: Self.outputVolumeKey)))
        }
        if let data = defaults.data(forKey: Self.peerVolumesKey),
           let stored = try? JSONDecoder().decode([String: Float].self, from: data) {
            var loadedVolumes: [RidePeerID: Float] = [:]
            for (key, value) in stored {
                guard let uuid = UUID(uuidString: key) else { continue }
                loadedVolumes[RidePeerID(rawValue: uuid)] = min(1, max(0, value))
            }
            peerVolumes = loadedVolumes
        }

        if let saved = defaults.string(forKey: "RideTalk.localPeerID"),
           let uuid = UUID(uuidString: saved) {
            localPeerID = RidePeerID(rawValue: uuid)
        } else {
            let generated = RidePeerID()
            localPeerID = generated
            defaults.set(generated.rawValue.uuidString, forKey: "RideTalk.localPeerID")
        }

        displayName = defaults.string(forKey: "RideTalk.displayName") ?? "ライダー"
        localNetworkSupported = WiFiAwareMeshTransport.isSupported
        deviceDirectParticipantCapacity = WiFiAwareMeshTransport.maximumDirectParticipantCount
        router = MeshRouter(localPeerID: localPeerID)
        audioEngine.setMasterVolume(outputVolume)
        peerVolumes.forEach { audioEngine.setVolume($0.value, for: $0.key) }
        observeAudioEvents()
    }

    var isActive: Bool {
        state == .riding || state == .degraded || state == .connecting
    }

    var selectedGroup: RideGroup? {
        guard let selectedGroupCode else { return nil }
        return groups.first { $0.joinCode == selectedGroupCode }
    }

    func saveDisplayName() {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        displayName = trimmed.isEmpty ? "ライダー" : String(trimmed.prefix(24))
        UserDefaults.standard.set(displayName, forKey: "RideTalk.displayName")
    }

    @discardableResult
    func createGroup(name: String) -> RideGroup {
        var code = RideGroup.makeJoinCode()
        while groups.contains(where: { $0.joinCode == code }) {
            code = RideGroup.makeJoinCode()
        }
        let group = RideGroup(
            name: name,
            joinCode: code,
            memberIDs: [localPeerID]
        )
        groups.append(group)
        groups.sort { $0.createdAt > $1.createdAt }
        selectGroup(code: group.joinCode)
        saveGroups()
        appendLog("グループ「\(group.name)」を作成しました")
        return group
    }

    @discardableResult
    func joinGroup(code: String, name: String? = nil) throws -> RideGroup {
        let normalized = RideGroup.normalizedCode(code)
        guard normalized.count == 6 else { throw RideGroupError.invalidJoinCode }

        if let index = groups.firstIndex(where: { $0.joinCode == normalized }) {
            if let name {
                groups[index].name = RideGroup.normalizedName(name)
                saveGroups()
            }
            selectGroup(code: groups[index].joinCode)
            return groups[index]
        }

        let group = RideGroup(
            name: name ?? "グループ \(normalized)",
            joinCode: normalized,
            memberIDs: [localPeerID]
        )
        groups.append(group)
        groups.sort { $0.createdAt > $1.createdAt }
        selectGroup(code: group.joinCode)
        saveGroups()
        appendLog("グループ「\(group.name)」へ参加しました")
        return group
    }

    @discardableResult
    func joinGroup(invitePayload: String) throws -> RideGroup {
        guard let invite = RideGroupInvite(payload: invitePayload) else {
            throw RideGroupError.invalidInvite
        }
        return try joinGroup(code: invite.joinCode, name: invite.groupName)
    }

    func selectGroup(code: String) {
        guard groups.contains(where: { $0.joinCode == code }) else { return }
        selectedGroupCode = code
        UserDefaults.standard.set(code, forKey: Self.selectedGroupCodeKey)
        statusText = "「\(selectedGroup?.name ?? "グループ")」で通話できます"
    }

    func deleteGroup(code: String) {
        guard !isActive else { return }
        groups.removeAll { $0.joinCode == code }
        if selectedGroupCode == code {
            selectedGroupCode = groups.first?.joinCode
        }
        if let selectedGroupCode {
            UserDefaults.standard.set(selectedGroupCode, forKey: Self.selectedGroupCodeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedGroupCodeKey)
        }
        saveGroups()
    }

    func volume(for peerID: RidePeerID) -> Float {
        peerVolumes[peerID] ?? 1
    }

    func setVolume(_ volume: Float, for peerID: RidePeerID) {
        let normalized = min(1, max(0, volume))
        peerVolumes[peerID] = normalized
        audioEngine.setVolume(mutedPeerIDs.contains(peerID) ? 0 : normalized, for: peerID)
        savePeerVolumes()
    }

    func toggleMute(for peerID: RidePeerID) {
        if mutedPeerIDs.contains(peerID) {
            mutedPeerIDs.remove(peerID)
            audioEngine.setVolume(volume(for: peerID), for: peerID)
        } else {
            mutedPeerIDs.insert(peerID)
            audioEngine.setVolume(0, for: peerID)
        }
    }

    func pairingDidChange() {
        lanHostAddress = lanHostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        appendLog("Android親機の接続情報を更新しました")
        statusText = "Android親機のWi-Fiへ接続して通話を開始できます"
    }

    private var callGeneration = UUID()
    private var isStopping = false

    func startRide() async {
        guard !isActive, !isStopping else { return }
        guard let selectedGroup else {
            statusText = "先にグループを作成するか、参加してください"
            appendLog(statusText)
            return
        }
        guard localNetworkSupported else {
            state = .failed("ローカルネットワーク通信を利用できません")
            return
        }

        saveDisplayName()
        state = .connecting
        let generation = UUID()
        callGeneration = generation
        statusText = "マイクと端末間通信を開始しています"

        do {
            let permission = await requestMicrophonePermission()
            guard callGeneration == generation, !isStopping else { return }
            guard permission else {
                throw RideAppError.microphonePermissionDenied
            }

            let hello = PeerHello(
                protocolVersion: MeshEnvelope.protocolVersion,
                peerID: localPeerID,
                displayName: displayName,
                groupName: selectedGroup.name,
                groupCode: selectedGroup.joinCode
            )
            let transport = WiFiAwareMeshTransport(
                localHello: hello,
                host: lanHostAddress
            )
            self.transport = transport
            let voiceStream = AsyncStream.makeStream(of: EncodedVoiceFrame.self, bufferingPolicy: .bufferingNewest(4))
            voiceContinuation = voiceStream.continuation
            voiceTask = Task.detached {
                for await frame in voiceStream.stream {
                    guard !Task.isCancelled else { break }
                    let envelope = MeshEnvelope(
                        origin: hello.peerID, previousHop: hello.peerID,
                        sequence: UInt64(frame.voiceSequence), payload: .voice(frame)
                    )
                    await transport.send(envelope)
                }
            }
            try audioEngine.start { frame in voiceStream.continuation.yield(frame) }
            audioRoute = audioEngine.currentRouteDescription
            eventTask = Task { [weak self] in
                for await event in transport.events {
                    guard !Task.isCancelled else { break }
                    guard self?.callGeneration == generation, self?.isStopping == false else { break }
                    await self?.handle(event)
                }
            }
            try await transport.start()
            guard callGeneration == generation, !isStopping else {
                await transport.stop()
                return
            }

            state = .riding
            statusText = "Android親機を探索中"
            appendLog("オフライン通話を開始しました")
        } catch {
            guard callGeneration == generation, !isStopping else { return }
            isStopping = true
            defer { isStopping = false }
            audioEngine.stop()
            voiceContinuation?.finish()
            voiceContinuation = nil
            voiceTask?.cancel()
            voiceTask = nil
            eventTask?.cancel()
            eventTask = nil
            await transport?.stop()
            transport = nil
            state = .failed(error.localizedDescription)
            statusText = error.localizedDescription
            appendLog("開始エラー: \(error.localizedDescription)")
        }
    }

    func stopRide() async {
        guard !isStopping, isActive || transport != nil else { return }
        isStopping = true
        callGeneration = UUID()
        defer { isStopping = false }
        audioEngine.stop()
        voiceContinuation?.finish()
        voiceContinuation = nil
        voiceTask?.cancel()
        await voiceTask?.value
        voiceTask = nil
        if let transport {
            let leaving = router.makeLocalEnvelope(payload: .leaving)
            _ = await transport.sendAndWait(leaving)
        }
        eventTask?.cancel()
        eventTask = nil
        await transport?.stop()
        transport = nil
        speakingResetTasks.values.forEach { $0.cancel() }
        speakingResetTasks.removeAll()
        lastSpeakingActivity.removeAll()
        peers.removeAll()
        mutedPeerIDs.removeAll()
        isMuted = false
        state = .idle
        statusText = "通話を終了しました"
        appendLog("オフライン通話を終了しました")
    }

    func refreshAudioRoute() {
        audioRoute = audioEngine.currentRouteDescription
    }

    private func broadcast(payload: RidePayload) async {
        guard let transport else { return }
        let envelope = router.makeLocalEnvelope(payload: payload)
        await transport.send(envelope)
    }

    private func handle(_ event: TransportEvent) async {
        switch event {
        case .peerJoined(let hello):
            upsertPeer(hello, connection: .direct)
            state = .riding
            statusText = "\(peers.count + 1)人で接続中"
            appendLog("\(hello.displayName)が接続しました")

        case .peerLeft(let peerID):
            if let peer = peers.first(where: { $0.id == peerID }) {
                appendLog("\(peer.displayName)とのリンクが切れました")
            }
            audioEngine.removePeer(peerID)
            speakingResetTasks[peerID]?.cancel()
            speakingResetTasks.removeValue(forKey: peerID)
            lastSpeakingActivity.removeValue(forKey: peerID)
            peers.removeAll { $0.id == peerID }
            state = peers.isEmpty ? .degraded : .riding
            statusText = peers.isEmpty ? "ほかの端末を探索中" : "\(peers.count + 1)人で接続中"

        case .envelope(let envelope, let directPeer):
            guard let transport else { return }
            let generation = callGeneration
            let connected = await transport.connectedPeerIDs()
            guard generation == callGeneration, !isStopping else { return }
            let decision = router.ingest(
                envelope,
                from: directPeer,
                connectedPeers: connected
            )
            guard decision.deliverLocally else { return }
            deliver(envelope)
            if let forwarded = decision.forwardedEnvelope,
               !decision.forwardTargets.isEmpty {
                await transport.send(forwarded, to: decision.forwardTargets)
            }

        case .linkMetric(let peerID, let signalStrength, let latencyMilliseconds):
            guard let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
            peers[index].signalStrength = signalStrength
            peers[index].transmitLatencyMilliseconds = latencyMilliseconds
            peers[index].lastSeen = Date()

        case .status(let message):
            statusText = message
            appendLog(message)

        case .failed(let message):
            state = .degraded
            statusText = message
            appendLog(message)
        }
    }

    private func deliver(_ envelope: MeshEnvelope) {
        switch envelope.payload {
        case .voice(let frame):
            if !peers.contains(where: { $0.id == envelope.origin }) {
                let fallbackName = "ライダー \(envelope.origin.rawValue.uuidString.prefix(4))"
                upsertPeer(
                    PeerHello(
                        protocolVersion: MeshEnvelope.protocolVersion,
                        peerID: envelope.origin,
                        displayName: fallbackName,
                        groupName: selectedGroup?.name ?? "グループ",
                        groupCode: selectedGroupCode ?? ""
                    ),
                    connection: .relayed(hops: max(1, Int(envelope.hopCount) + 1))
                )
            }
            audioEngine.play(frame, from: envelope.origin)
            markSpeaking(envelope.origin, level: frame.level)

        case .presence(let presence):
            guard let selectedGroupCode,
                  presence.hello.peerID != localPeerID,
                  presence.hello.groupCode == selectedGroupCode else { return }
            let links = max(
                1,
                Int(presence.linksFromAnnouncer) + Int(envelope.hopCount) + 1
            )
            upsertPeer(presence.hello, connection: .relayed(hops: links))

        case .muteChanged:
            touch(envelope.origin)

        case .leaving:
            peers.removeAll { $0.id == envelope.origin }

        case .ping(let sentAt):
            Task { [weak self] in
                await self?.broadcast(payload: .pong(sentAtMilliseconds: sentAt))
            }

        case .pong:
            touch(envelope.origin)
        }
    }

    private func upsertPeer(_ hello: PeerHello, connection: RidePeer.Connection) {
        if let index = peers.firstIndex(where: { $0.id == hello.peerID }) {
            peers[index].displayName = hello.displayName
            if case .direct = peers[index].connection {
                // Never downgrade an existing direct radio link to a relayed view.
            } else {
                peers[index].connection = connection
            }
            peers[index].lastSeen = Date()
        } else {
            guard peers.count < RideLimits.maximumRemotePeerCount else { return }
            peers.append(
                RidePeer(
                    id: hello.peerID,
                    displayName: hello.displayName,
                    connection: connection,
                    isSpeaking: false,
                    lastSeen: Date(),
                    signalStrength: nil,
                    transmitLatencyMilliseconds: nil
                )
            )
            peers.sort { $0.id < $1.id }
            rememberPeer(hello.peerID)
            audioEngine.setVolume(
                mutedPeerIDs.contains(hello.peerID) ? 0 : volume(for: hello.peerID),
                for: hello.peerID
            )
        }
    }

    private func touch(_ peerID: RidePeerID) {
        guard let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
        peers[index].lastSeen = Date()
    }

    private func markSpeaking(_ peerID: RidePeerID, level: Float) {
        guard level > 0.025,
              let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
        lastSpeakingActivity[peerID] = Date()
        if !peers[index].isSpeaking {
            peers[index].isSpeaking = true
        }
        guard speakingResetTasks[peerID] == nil else { return }
        speakingResetTasks[peerID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                guard let lastActivity = self.lastSpeakingActivity[peerID],
                      Date().timeIntervalSince(lastActivity) < 0.25 else {
                    if let index = self.peers.firstIndex(where: { $0.id == peerID }) {
                        self.peers[index].isSpeaking = false
                    }
                    self.lastSpeakingActivity.removeValue(forKey: peerID)
                    self.speakingResetTasks.removeValue(forKey: peerID)
                    return
                }
            }
        }
    }

    private func rememberPeer(_ peerID: RidePeerID) {
        guard let selectedGroupCode,
              let index = groups.firstIndex(where: { $0.joinCode == selectedGroupCode }),
              !groups[index].memberIDs.contains(peerID) else { return }
        groups[index].memberIDs.append(peerID)
        saveGroups()
    }

    private func saveGroups() {
        guard let data = try? JSONEncoder().encode(groups) else { return }
        UserDefaults.standard.set(data, forKey: Self.groupsKey)
    }

    private func savePeerVolumes() {
        let stored = Dictionary(
            uniqueKeysWithValues: peerVolumes.map { peerID, volume in
                (peerID.rawValue.uuidString, volume)
            }
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: Self.peerVolumesKey)
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        eventLog.insert("\(formatter.string(from: Date()))  \(message)", at: 0)
        if eventLog.count > 100 {
            eventLog.removeLast(eventLog.count - 100)
        }
    }

    private func observeAudioEvents() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleAudioRouteChange(rawReason: rawReason)
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                self?.handleAudioInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        }
    }

    private func handleAudioRouteChange(rawReason: UInt?) {
        refreshAudioRoute()
        guard isActive,
              let rawReason,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

        switch reason {
        case .oldDeviceUnavailable where !audioEngine.hasHeadsetOutput:
            isMuted = true
            audioEngine.setPlaybackMuted(true)
            statusText = "ヘッドセット切断 — 音声を停止しました"
            appendLog(statusText)

        case .newDeviceAvailable where audioEngine.hasHeadsetOutput:
            audioEngine.setPlaybackMuted(false)
            statusText = "ヘッドセットを再接続しました"
            appendLog(statusText)

        default:
            break
        }
    }

    private func handleAudioInterruption(rawType: UInt?, rawOptions: UInt) {
        guard isActive,
              let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            state = .degraded
            statusText = "電話またはシステム音声により一時停止中"
            appendLog(statusText)

        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            guard options.contains(.shouldResume) else {
                statusText = "音声を再開できません。停止して再接続してください"
                appendLog(statusText)
                return
            }
            do {
                try audioEngine.resumeAfterInterruption()
                state = peers.isEmpty ? .degraded : .riding
                statusText = "音声を再開しました"
                appendLog(statusText)
            } catch {
                state = .degraded
                statusText = "音声の再開に失敗しました"
                appendLog("\(statusText): \(error.localizedDescription)")
            }

        @unknown default:
            break
        }
    }
}

enum RideAppError: LocalizedError {
    case microphonePermissionDenied

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            "マイクの使用が許可されていません"
        }
    }
}

import AVFAudio
import Foundation
import OSLog

final class RideAudioEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let logger = Logger(subsystem: "RideTalk", category: "Audio")
    private let playbackQueue = DispatchQueue(label: "RideTalk.AudioPlayback")
    private var playerNodes: [RidePeerID: AVAudioPlayerNode] = [:]
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var pendingCaptureSamples: [Int16] = []
    private var onCapturedFrame: (@Sendable (EncodedVoiceFrame) -> Void)?
    private var voiceEncoder: OpusVoiceEncoder?
    private var voiceDecoders: [RidePeerID: OpusVoiceDecoder] = [:]
    private var lastVoiceSequences: [RidePeerID: UInt32] = [:]
    private var nextVoiceSequence: UInt32 = 0
    private var noiseGate = VoiceNoiseGate()
    private var isInputTapInstalled = false
    private var peerVolumes: [RidePeerID: Float] = [:]
    private var masterVolume: Float = 1
    private(set) var isRunning = false
    var isMuted = false
    private var isPlaybackMuted = false

    func start(onCapturedFrame: @escaping @Sendable (EncodedVoiceFrame) -> Void) throws {
        guard !isRunning else { return }
        let voiceEncoder = try OpusVoiceEncoder()
        self.onCapturedFrame = onCapturedFrame

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetoothHFP, .defaultToSpeaker]
        )
        try session.setPreferredSampleRate(EncodedVoiceFrame.sampleRate)
        try session.setPreferredIOBufferDuration(
            TimeInterval(EncodedVoiceFrame.frameDurationMilliseconds) / 1_000
        )
        try session.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0,
              let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: EncodedVoiceFrame.sampleRate,
                channels: AVAudioChannelCount(EncodedVoiceFrame.channelCount),
                interleaved: false
              ),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioEngineError.unsupportedInputFormat
        }

        self.targetFormat = targetFormat
        self.converter = converter
        self.voiceEncoder = voiceEncoder
        nextVoiceSequence = 0
        noiseGate = VoiceNoiseGate()
        input.installTap(onBus: 0, bufferSize: 960, format: inputFormat) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
        isInputTapInstalled = true

        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop() {
        if isInputTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            isInputTapInstalled = false
        }
        engine.stop()

        playbackQueue.sync {
            playerNodes.values.forEach { $0.stop() }
            playerNodes.removeAll()
            voiceDecoders.removeAll()
            lastVoiceSequences.removeAll()
        }

        converter = nil
        targetFormat = nil
        pendingCaptureSamples.removeAll(keepingCapacity: false)
        voiceEncoder = nil
        onCapturedFrame = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
    }

    func removePeer(_ peerID: RidePeerID) {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            if let player = self.playerNodes.removeValue(forKey: peerID) {
                player.stop()
                self.engine.detach(player)
            }
            self.voiceDecoders.removeValue(forKey: peerID)
            self.lastVoiceSequences.removeValue(forKey: peerID)
            self.peerVolumes.removeValue(forKey: peerID)
        }
    }

    func play(_ frame: EncodedVoiceFrame, from peerID: RidePeerID) {
        guard isRunning, !isPlaybackMuted, !frame.payload.isEmpty else { return }

        playbackQueue.async { [weak self] in
            guard let self, let targetFormat = self.targetFormat else { return }
            do {
                let decoder = try self.voiceDecoder(for: peerID)
                if let lastSequence = self.lastVoiceSequences[peerID] {
                    let distance = frame.voiceSequence &- lastSequence
                    guard distance > 0, distance < UInt32.max / 2 else { return }

                    if distance > 1 {
                        let missingBeforeFEC = min(Int(distance - 2), 2)
                        for _ in 0..<missingBeforeFEC {
                            let concealed = try decoder.decode(nil)
                            self.schedule(concealed, for: peerID, format: targetFormat)
                        }

                        let recovered = try decoder.decode(frame.payload, usingFEC: true)
                        self.schedule(recovered, for: peerID, format: targetFormat)
                    }
                }

                let decoded = try decoder.decode(frame.payload)
                self.lastVoiceSequences[peerID] = frame.voiceSequence
                self.schedule(decoded, for: peerID, format: targetFormat)
            } catch {
                self.logger.error(
                    "Opus playback failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    var currentRouteDescription: String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let outputs = route.outputs.map(\.portName)
        return outputs.isEmpty ? "音声出力なし" : outputs.joined(separator: ", ")
    }

    var hasHeadsetOutput: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { output in
            switch output.portType {
            case .bluetoothHFP, .bluetoothA2DP, .headphones, .usbAudio:
                true
            default:
                false
            }
        }
    }

    func setPlaybackMuted(_ muted: Bool) {
        isPlaybackMuted = muted
        playbackQueue.async { [weak self] in
            guard let self else { return }
            for (peerID, node) in self.playerNodes {
                node.volume = muted ? 0 : (self.peerVolumes[peerID] ?? 1)
                if muted {
                    node.stop()
                }
            }
            if muted {
                self.voiceDecoders.removeAll()
                self.lastVoiceSequences.removeAll()
            }
        }
    }

    func setMasterVolume(_ volume: Float) {
        let normalized = min(1, max(0, volume))
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.masterVolume = normalized
            self.engine.mainMixerNode.outputVolume = normalized
        }
    }

    func setVolume(_ volume: Float, for peerID: RidePeerID) {
        let normalized = min(1, max(0, volume))
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.peerVolumes[peerID] = normalized
            self.playerNodes[peerID]?.volume = self.isPlaybackMuted ? 0 : normalized
        }
    }

    func resumeAfterInterruption() throws {
        guard isRunning else { return }
        try AVAudioSession.sharedInstance().setActive(true)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    private func playerNode(for peerID: RidePeerID, format: AVAudioFormat) -> AVAudioPlayerNode {
        if let existing = playerNodes[peerID] {
            return existing
        }

        let node = AVAudioPlayerNode()
        node.volume = isPlaybackMuted ? 0 : (peerVolumes[peerID] ?? 1)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        playerNodes[peerID] = node
        engine.mainMixerNode.outputVolume = masterVolume
        return node
    }

    private func voiceDecoder(for peerID: RidePeerID) throws -> OpusVoiceDecoder {
        if let existing = voiceDecoders[peerID] {
            return existing
        }

        let decoder = try OpusVoiceDecoder()
        voiceDecoders[peerID] = decoder
        return decoder
    }

    private func schedule(
        _ samples: [Int16],
        for peerID: RidePeerID,
        format: AVAudioFormat
    ) {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let channel = buffer.floatChannelData?[0] else { return }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        for index in samples.indices {
            channel[index] = Float(samples[index]) / Float(Int16.max)
        }

        let player = playerNode(for: peerID, format: format)
        player.scheduleBuffer(buffer)
        if !player.isPlaying {
            player.play()
        }
    }

    private func capture(_ inputBuffer: AVAudioPCMBuffer) {
        guard !isMuted,
              let converter,
              let targetFormat else { return }

        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let capacity = max(1, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)))
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: capacity
        ) else { return }

        var didSupplyInput = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, outputStatus in
            if didSupplyInput {
                outputStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outputStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error,
              conversionError == nil,
              converted.frameLength > 0,
              let channel = converted.floatChannelData?[0] else {
            if let conversionError {
                logger.error("audio conversion failed: \(conversionError.localizedDescription, privacy: .public)")
            }
            return
        }

        let sampleCount = Int(converted.frameLength)
        var samples = [Int16](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            let value = max(-1, min(1, channel[index]))
            samples[index] = Int16(value * Float(Int16.max))
        }

        pendingCaptureSamples.append(contentsOf: samples)
        let samplesPerFrame = EncodedVoiceFrame.samplesPerFrame

        while pendingCaptureSamples.count >= samplesPerFrame {
            let frameSamples = Array(pendingCaptureSamples.prefix(samplesPerFrame))
            pendingCaptureSamples.removeFirst(samplesPerFrame)
            let gated = noiseGate.process(frameSamples)

            do {
                guard let payload = try voiceEncoder?.encode(gated.samples) else { continue }
                nextVoiceSequence &+= 1
                onCapturedFrame?(
                    EncodedVoiceFrame(
                        payload: payload,
                        level: gated.level,
                        voiceSequence: nextVoiceSequence
                    )
                )
            } catch {
                logger.error(
                    "Opus capture failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}

enum AudioEngineError: LocalizedError {
    case unsupportedInputFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedInputFormat:
            "マイクの音声形式を16kHzモノラルへ変換できません"
        }
    }
}

import AVFAudio
import Foundation
import OSLog

final class RideAudioEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let logger = Logger(subsystem: "RideTalk", category: "Audio")
    private let captureQueue = DispatchQueue(label: "RideTalk.AudioCapture", qos: .userInteractive)
    private let playbackQueue = DispatchQueue(label: "RideTalk.AudioPlayback")
    private let captureStateLock = NSLock()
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
    private var scheduledPlaybackFrames: [RidePeerID: Int] = [:]
    private var playbackGenerations: [RidePeerID: UInt64] = [:]
    private var masterVolume: Float = 1
    private var acceptingPlayback = false
    private var captureGeneration: UInt64 = 0
    private var acceptingCapture = false
    private var microphoneMuted = false
    private var pendingCaptureBuffers = 0
    private(set) var isRunning = false
    private var isPlaybackMuted = false

    private static let maximumScheduledPlaybackFrames = 5

    var isMuted: Bool {
        get { captureStateLock.withLock { microphoneMuted } }
        set { setMicrophoneMuted(newValue) }
    }

    func setMicrophoneMuted(_ muted: Bool) {
        captureStateLock.withLock { microphoneMuted = muted }
    }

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
        // Cancel remote playback picked up by this microphone before transmitting it back.
        try input.setVoiceProcessingEnabled(true)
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

        captureQueue.sync {
            self.targetFormat = targetFormat
            self.converter = converter
            self.voiceEncoder = voiceEncoder
            self.pendingCaptureSamples.removeAll(keepingCapacity: true)
            self.nextVoiceSequence = 0
            self.noiseGate = VoiceNoiseGate()
            self.onCapturedFrame = onCapturedFrame
        }
        let generation = captureStateLock.withLock { () -> UInt64 in
            captureGeneration &+= 1
            acceptingCapture = true
            return captureGeneration
        }
        input.installTap(onBus: 0, bufferSize: 960, format: inputFormat) { [weak self] buffer, _ in
            self?.enqueueCapture(buffer, generation: generation)
        }
        isInputTapInstalled = true

        engine.prepare()
        try engine.start()
        playbackQueue.sync {
            isPlaybackMuted = false
            acceptingPlayback = true
        }
        isRunning = true
    }

    func stop() {
        captureStateLock.withLock {
            acceptingCapture = false
            captureGeneration &+= 1
        }
        if isInputTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            isInputTapInstalled = false
        }
        playbackQueue.sync {
            acceptingPlayback = false
        }
        engine.stop()

        captureQueue.sync {
            converter = nil
            targetFormat = nil
            pendingCaptureSamples.removeAll(keepingCapacity: false)
            voiceEncoder = nil
            onCapturedFrame = nil
        }

        playbackQueue.sync {
            for node in playerNodes.values {
                node.stop()
                engine.detach(node)
            }
            playerNodes.removeAll()
            voiceDecoders.removeAll()
            lastVoiceSequences.removeAll()
            scheduledPlaybackFrames.removeAll()
            playbackGenerations = playbackGenerations.mapValues { $0 &+ 1 }
        }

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
            self.scheduledPlaybackFrames.removeValue(forKey: peerID)
            self.playbackGenerations[peerID, default: 0] &+= 1
            self.peerVolumes.removeValue(forKey: peerID)
        }
    }

    func play(_ frame: EncodedVoiceFrame, from peerID: RidePeerID) {
        playbackQueue.async { [weak self] in
            guard let self,
                  self.acceptingPlayback,
                  !self.isPlaybackMuted,
                  !frame.payload.isEmpty,
                  let targetFormat = self.captureQueue.sync(execute: { self.targetFormat }) else { return }
            do {
                var lastSequence = self.lastVoiceSequences[peerID]
                var recoveryFrameCount = 0
                if let lastSequence {
                    let distance = frame.voiceSequence &- lastSequence
                    guard distance > 0, distance < UInt32.max / 2 else { return }
                    if distance > 1 {
                        recoveryFrameCount = min(Int(distance - 2), 2) + 1
                    }
                }

                let alreadyScheduled = self.scheduledPlaybackFrames[peerID, default: 0]
                if alreadyScheduled + recoveryFrameCount + 1
                    > Self.maximumScheduledPlaybackFrames {
                    self.flushPlayback(for: peerID)
                    lastSequence = nil
                }

                let decoder = try self.voiceDecoder(for: peerID)
                if let lastSequence {
                    let distance = frame.voiceSequence &- lastSequence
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
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.isPlaybackMuted = muted
            for (peerID, node) in self.playerNodes {
                node.volume = muted ? 0 : (self.peerVolumes[peerID] ?? 1)
                if muted {
                    node.stop()
                }
            }
            if muted {
                self.voiceDecoders.removeAll()
                self.lastVoiceSequences.removeAll()
                self.scheduledPlaybackFrames.removeAll()
                self.playbackGenerations = self.playbackGenerations.mapValues { $0 &+ 1 }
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
        let generation = playbackGenerations[peerID, default: 0]
        scheduledPlaybackFrames[peerID, default: 0] += 1
        player.scheduleBuffer(
            buffer,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            self?.playbackQueue.async { [weak self] in
                guard let self,
                      self.playbackGenerations[peerID, default: 0] == generation else { return }
                self.scheduledPlaybackFrames[peerID] = max(
                    0,
                    self.scheduledPlaybackFrames[peerID, default: 1] - 1
                )
            }
        }
        if !player.isPlaying {
            player.play()
        }
    }

    private func flushPlayback(for peerID: RidePeerID) {
        playerNodes[peerID]?.stop()
        playbackGenerations[peerID, default: 0] &+= 1
        scheduledPlaybackFrames[peerID] = 0
        voiceDecoders.removeValue(forKey: peerID)
        lastVoiceSequences.removeValue(forKey: peerID)
    }

    private func enqueueCapture(_ inputBuffer: AVAudioPCMBuffer, generation: UInt64) {
        let shouldCapture = captureStateLock.withLock { () -> Bool in
            guard acceptingCapture, captureGeneration == generation,
                  !microphoneMuted, pendingCaptureBuffers < 3 else { return false }
            pendingCaptureBuffers += 1
            return true
        }
        guard shouldCapture else { return }
        guard let copiedBuffer = Self.copyPCMBuffer(inputBuffer) else {
            captureStateLock.withLock { pendingCaptureBuffers -= 1 }
            return
        }

        captureQueue.async { [weak self] in
            guard let self else { return }
            defer { self.captureStateLock.withLock { self.pendingCaptureBuffers -= 1 } }
            guard self.isCaptureGenerationActive(generation) else { return }
            self.capture(copiedBuffer.buffer, generation: generation)
        }
    }

    private func capture(_ inputBuffer: AVAudioPCMBuffer, generation: UInt64) {
        guard isCaptureGenerationActive(generation),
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
            guard isCaptureGenerationActive(generation) else { return }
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

    private func isCaptureGenerationActive(_ generation: UInt64) -> Bool {
        captureStateLock.withLock {
            acceptingCapture && captureGeneration == generation && !microphoneMuted
        }
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> SendablePCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else { return nil }
        copy.frameLength = source.frameLength

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return nil }
        for index in sourceBuffers.indices {
            let sourceBuffer = sourceBuffers[index]
            var destinationBuffer = destinationBuffers[index]
            guard let sourceData = sourceBuffer.mData,
                  let destinationData = destinationBuffer.mData else { return nil }
            let byteCount = min(sourceBuffer.mDataByteSize, destinationBuffer.mDataByteSize)
            memcpy(destinationData, sourceData, Int(byteCount))
            destinationBuffer.mDataByteSize = byteCount
            destinationBuffers[index] = destinationBuffer
        }
        return SendablePCMBuffer(buffer: copy)
    }
}

private final class SendablePCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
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

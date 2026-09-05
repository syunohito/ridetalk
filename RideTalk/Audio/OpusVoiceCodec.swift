import Foundation

enum OpusVoiceConfiguration {
    static let bitrate: Int32 = 24_000
    static let maximumPacketBytes = 1_276
}

final class OpusVoiceEncoder {
    private var handle: RTOpusEncoderRef?

    init() throws {
        var error: Int32 = 0
        handle = rt_opus_encoder_create(
            Int32(EncodedVoiceFrame.sampleRate),
            Int32(EncodedVoiceFrame.channelCount),
            OpusVoiceConfiguration.bitrate,
            &error
        )
        guard handle != nil else {
            throw OpusCodecError.initialization(operation: "encoder", code: error)
        }
    }

    deinit {
        rt_opus_encoder_destroy(handle)
    }

    func encode(_ samples: [Int16]) throws -> Data? {
        guard samples.count == EncodedVoiceFrame.samplesPerFrame else {
            throw OpusCodecError.invalidFrameSize(samples.count)
        }

        var packet = [UInt8](
            repeating: 0,
            count: OpusVoiceConfiguration.maximumPacketBytes
        )
        let encodedLength = samples.withUnsafeBufferPointer { input in
            packet.withUnsafeMutableBufferPointer { output in
                rt_opus_encode(
                    handle,
                    input.baseAddress,
                    Int32(samples.count),
                    output.baseAddress,
                    Int32(output.count)
                )
            }
        }

        guard encodedLength >= 0 else {
            throw OpusCodecError.operation(operation: "encode", code: encodedLength)
        }

        // RFC 6716 DTX frames are at most two bytes and do not need transmission.
        guard encodedLength > 2 else { return nil }
        return Data(packet.prefix(Int(encodedLength)))
    }
}

final class OpusVoiceDecoder {
    private var handle: RTOpusDecoderRef?

    init() throws {
        var error: Int32 = 0
        handle = rt_opus_decoder_create(
            Int32(EncodedVoiceFrame.sampleRate),
            Int32(EncodedVoiceFrame.channelCount),
            &error
        )
        guard handle != nil else {
            throw OpusCodecError.initialization(operation: "decoder", code: error)
        }
    }

    deinit {
        rt_opus_decoder_destroy(handle)
    }

    func decode(_ packet: Data?, usingFEC: Bool = false) throws -> [Int16] {
        var output = [Int16](
            repeating: 0,
            count: EncodedVoiceFrame.samplesPerFrame
        )

        let decodedCount: Int32
        if let packet, !packet.isEmpty {
            decodedCount = packet.withUnsafeBytes { bytes in
                output.withUnsafeMutableBufferPointer { pcm in
                    rt_opus_decode(
                        handle,
                        bytes.bindMemory(to: UInt8.self).baseAddress,
                        Int32(packet.count),
                        pcm.baseAddress,
                        Int32(pcm.count),
                        usingFEC ? 1 : 0
                    )
                }
            }
        } else {
            decodedCount = output.withUnsafeMutableBufferPointer { pcm in
                rt_opus_decode(
                    handle,
                    nil,
                    0,
                    pcm.baseAddress,
                    Int32(pcm.count),
                    0
                )
            }
        }

        guard decodedCount >= 0 else {
            throw OpusCodecError.operation(operation: "decode", code: decodedCount)
        }
        return Array(output.prefix(Int(decodedCount)))
    }
}

struct VoiceNoiseGate {
    static let openThreshold: Float = 0.003
    static let closeThreshold: Float = 0.0015
    // Keep quiet syllables and word endings for 500 ms without buffering audio.
    static let hangoverFrames = 25

    private(set) var isOpen = false
    private var remainingHangoverFrames = 0

    mutating func process(_ samples: [Int16]) -> (samples: [Int16], level: Float) {
        guard !samples.isEmpty else { return ([], 0) }

        let sumOfSquares = samples.reduce(Double.zero) { partial, sample in
            let normalized = Double(sample) / Double(Int16.max)
            return partial + normalized * normalized
        }
        let rms = Float(sqrt(sumOfSquares / Double(samples.count)))

        if rms >= Self.openThreshold {
            isOpen = true
            remainingHangoverFrames = Self.hangoverFrames
        } else if isOpen, rms >= Self.closeThreshold {
            remainingHangoverFrames = Self.hangoverFrames
        } else if isOpen, remainingHangoverFrames > 0 {
            remainingHangoverFrames -= 1
        } else {
            isOpen = false
        }

        return isOpen ? (samples, rms) : ([Int16](repeating: 0, count: samples.count), 0)
    }
}

enum OpusCodecError: LocalizedError {
    case initialization(operation: String, code: Int32)
    case operation(operation: String, code: Int32)
    case invalidFrameSize(Int)

    var errorDescription: String? {
        switch self {
        case .initialization(let operation, let code):
            "Opus \(operation)の初期化に失敗しました: \(message(for: code))"
        case .operation(let operation, let code):
            "Opus \(operation)に失敗しました: \(message(for: code))"
        case .invalidFrameSize(let count):
            "Opusの音声フレーム長が不正です: \(count) samples"
        }
    }

    private func message(for code: Int32) -> String {
        guard let pointer = rt_opus_error_string(code) else { return "error \(code)" }
        return String(cString: pointer)
    }
}

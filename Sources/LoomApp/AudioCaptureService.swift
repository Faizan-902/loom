import AVFAudio
import Foundation

/// Errors thrown while configuring or starting microphone audio capture.
enum AudioCaptureError: Error, Sendable, LocalizedError {
    case invalidInputFormat(sampleRate: Double, channels: UInt32)
    case converterCreationFailed
    case targetFormatCreationFailed
    case failedToStart(String)

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat(let sampleRate, let channels):
            return "Invalid microphone input format (sampleRate=\(sampleRate), channels=\(channels))."
        case .converterCreationFailed:
            return "Failed to create audio converter for 16 kHz mono PCM."
        case .targetFormatCreationFailed:
            return "Failed to create target 16 kHz mono PCM audio format."
        case .failedToStart(let detail):
            return "Failed to start audio capture: \(detail)"
        }
    }
}

/// Captures microphone audio via `AVAudioEngine`, resamples to mono 16 kHz 16-bit signed LE PCM,
/// and emits ~100 ms chunks (`1600` samples = `3200` bytes).
///
/// Never logs audio contents.
final class AudioCaptureService: @unchecked Sendable {
    typealias ChunkHandler = @Sendable (Data) -> Void

    static let targetSampleRate: Double = 16_000
    static let targetChannels: AVAudioChannelCount = 1
    static let chunkSampleCount = 1_600
    static let bytesPerSample = MemoryLayout<Int16>.size
    static let chunkByteCount = chunkSampleCount * bytesPerSample // 3200 bytes (~100 ms)

    private struct MutableState {
        var engine: AVAudioEngine?
        var converter: AVAudioConverter?
        var targetFormat: AVAudioFormat?
        var pcmBuffer = Data()
        var isMuted = false
        var isRunning = false
        var onChunk: ChunkHandler?
    }

    private let lock = NSLock()
    private var state = MutableState()

    /// When `true`, chunks are suppressed and pending PCM bytes are discarded while the engine stays running.
    var isMuted: Bool {
        get {
            lock.withLock { state.isMuted }
        }
        set {
            lock.withLock {
                state.isMuted = newValue
                if newValue {
                    state.pcmBuffer.removeAll(keepingCapacity: true)
                }
            }
            DebugLog.shared.info(newValue ? "Audio capture muted." : "Audio capture unmuted.", category: "audio")
        }
    }

    var isRunning: Bool {
        lock.withLock { state.isRunning }
    }

    /// Starts capturing microphone audio and delivering 3200-byte PCM chunks to `onChunk`.
    func start(onChunk: @escaping ChunkHandler) throws {
        stop()

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            interleaved: true
        ) else {
            throw AudioCaptureError.targetFormatCreationFailed
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat(
                sampleRate: inputFormat.sampleRate,
                channels: inputFormat.channelCount
            )
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        let tapBufferSize = AVAudioFrameCount(max(1024, min(4096, Int(inputFormat.sampleRate * 0.05))))
        lock.withLock {
            state.engine = engine
            state.converter = converter
            state.targetFormat = targetFormat
            state.pcmBuffer.removeAll(keepingCapacity: true)
            state.onChunk = onChunk
        }

        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.processIncomingBuffer(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            lock.withLock {
                state.engine = nil
                state.converter = nil
                state.targetFormat = nil
                state.pcmBuffer.removeAll(keepingCapacity: false)
                state.onChunk = nil
                state.isRunning = false
            }
            throw AudioCaptureError.failedToStart(error.localizedDescription)
        }

        lock.withLock {
            state.isRunning = true
        }
        DebugLog.shared.info("Audio capture started (16 kHz mono Int16 PCM, 3200-byte chunks).", category: "audio")
    }

    /// Removes the input tap, stops `AVAudioEngine`, clears buffered audio, and clears the callback.
    func stop() {
        let (activeEngine, wasRunning) = lock.withLock { () -> (AVAudioEngine?, Bool) in
            let current = state.engine
            let running = state.isRunning || current != nil
            state.engine = nil
            state.converter = nil
            state.targetFormat = nil
            state.pcmBuffer.removeAll(keepingCapacity: false)
            state.onChunk = nil
            state.isRunning = false
            return (current, running)
        }

        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
            activeEngine.reset()
        }

        if wasRunning {
            DebugLog.shared.info("Audio capture stopped.", category: "audio")
        }
    }

    deinit {
        stop()
    }

    private func processIncomingBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard inputBuffer.frameLength > 0 else { return }

        let context: (converter: AVAudioConverter, targetFormat: AVAudioFormat)? = lock.withLock {
            guard state.isRunning, !state.isMuted,
                  let converter = state.converter,
                  let targetFormat = state.targetFormat else {
                return nil
            }
            return (converter, targetFormat)
        }
        guard let context else { return }

        let inputSampleRate = inputBuffer.format.sampleRate
        guard inputSampleRate > 0 else { return }

        let ratio = context.targetFormat.sampleRate / inputSampleRate
        let outputCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 64))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: context.targetFormat,
            frameCapacity: outputCapacity
        ) else {
            return
        }

        let inputFlag = OneShotInputBox(buffer: inputBuffer)
        var conversionError: NSError?
        let status = context.converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if let next = inputFlag.take() {
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        if status == .error || conversionError != nil {
            if let conversionError {
                DebugLog.shared.warning(
                    "Audio conversion error: \(conversionError.localizedDescription)",
                    category: "audio"
                )
            }
            return
        }

        let frameCount = Int(outputBuffer.frameLength)
        guard frameCount > 0, let channelData = outputBuffer.int16ChannelData else { return }

        let byteCount = frameCount * Self.bytesPerSample
        let convertedData = Data(bytes: channelData[0], count: byteCount)

        var readyChunks: [Data] = []
        let handler: ChunkHandler? = lock.withLock {
            guard state.isRunning, !state.isMuted else { return nil }
            state.pcmBuffer.append(convertedData)
            while state.pcmBuffer.count >= Self.chunkByteCount {
                let chunk = Data(state.pcmBuffer.prefix(Self.chunkByteCount))
                state.pcmBuffer.removeFirst(Self.chunkByteCount)
                readyChunks.append(chunk)
            }
            return state.onChunk
        }

        guard let handler else { return }
        for chunk in readyChunks {
            handler(chunk)
        }
    }
}

private final class OneShotInputBox: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

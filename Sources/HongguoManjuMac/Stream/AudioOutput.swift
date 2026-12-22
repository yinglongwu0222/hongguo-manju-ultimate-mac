import AudioDSP
import AVFoundation
import Foundation

/// One session per render graph. The source node retains its own buffer until
/// Core Audio has finished using it, even across a Bluetooth route change.
private final class PCMBuffer: @unchecked Sendable {
    let handle: OpaquePointer

    init(gain: Float, frames: UInt32) throws {
        guard let buffer = hg_create(gain, frames, 2_304) else { throw CocoaError(.fileWriteOutOfSpace) }
        handle = buffer
    }

    deinit { hg_destroy(handle) }
}

@MainActor
final class AudioOutput {
    enum Source: String {
        case direct = "Android 混音直连"
        case fallback = "模拟器备用通道"
    }

    // The network-side lock protects a single producer and graph changes.
    // The real-time render callback never takes this lock.
    private final class Input: @unchecked Sendable {
        let lock = NSLock()
        var buffer: PCMBuffer?
        var source: Source?
    }
    private nonisolated let input = Input()
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var restore: Task<Void, Never>?
    private var gain: Float = 0.54
    private(set) var source: Source?
    var onLog: ((String) -> Void)?
    var onFailure: (() -> Void)?

    nonisolated func receive(_ data: Data, from source: Source) {
        input.lock.withLock {
            guard input.source == source, let buffer = input.buffer else { return }
            data.withUnsafeBytes { hg_write(buffer.handle, $0.baseAddress, $0.count) }
        }
    }

    func stats() -> HGStats? {
        input.lock.withLock { input.buffer.map { hg_stats($0.handle) } }
    }

    func setVolumeGain(_ multiplier: Double) {
        gain = multiplier == 0 ? 0 : Float(min(1.8, max(0.5, multiplier))) * 0.54
        input.lock.withLock {
            if let buffer = input.buffer { hg_gain(buffer.handle, gain) }
        }
    }

    func start(_ source: Source) throws {
        stop()
        try configure(source)
    }

    private func configure(_ source: Source) throws {
        let engine = AVAudioEngine()
        let buffer = try PCMBuffer(gain: gain, frames: source == .direct ? 3_840 : 4_224)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw NSError(domain: "AudioOutput", code: 6100, userInfo: [NSLocalizedDescriptionKey: "没有可用的音频输出设备"])
        }
        let node = AVAudioSourceNode(format: format) { _, _, count, buffers in
            let channels = UnsafeMutableAudioBufferListPointer(buffers)
            guard channels.count == 2,
                  let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = channels[1].mData?.assumingMemoryBound(to: Float.self) else {
                return kAudio_ParamError
            }
            hg_render(buffer.handle, left, right, Int(count))
            return noErr
        }
        engine.attach(node)
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
        #else
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #endif
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.source = source
        input.lock.withLock {
            input.source = source
            input.buffer = buffer
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            Task { @MainActor in
                guard let self, let engine, self.engine === engine else { return }
                self.recover(source)
            }
        }
    }

    private func recover(_ source: Source) {
        stop()
        self.source = source
        restore = Task { [weak self] in
            for delay in [150, 450, 1000, 2000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self else { return }
                do {
                    try self.configure(source)
                    self.onLog?("音频输出设备已重新连接")
                    return
                } catch { continue }
            }
            self?.onFailure?()
        }
    }

    func stop() {
        restore?.cancel()
        restore = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        input.lock.withLock {
            input.buffer = nil
            input.source = nil
        }
        source = nil
        engine?.stop()
        engine = nil
    }
}

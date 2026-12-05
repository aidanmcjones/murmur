import AVFoundation
import ObjCCatch

enum Resample {
    static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    static func to16kMono(_ converter: AVAudioConverter, _ buffer: AVAudioPCMBuffer) -> [Float] {
        let ratio = 16000 / buffer.format.sampleRate
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let ch = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }

    static func loadFile(_ url: URL) throws -> [Float] {
        let f = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return [] }
        try f.read(into: buf)
        guard let conv = AVAudioConverter(from: f.processingFormat, to: target) else { return [] }
        return to16kMono(conv, buf)
    }
}

/// Converter keyed on the format the tap actually delivers. Only touched from the tap's
/// render thread, which calls serially, so it needs no lock.
private final class ConverterCache {
    private var conv: AVAudioConverter?
    func converter(for fmt: AVAudioFormat) -> AVAudioConverter? {
        if let c = conv, c.inputFormat == fmt { return c }
        conv = AVAudioConverter(from: fmt, to: Resample.target)
        return conv
    }
}

final class AudioRecorder {
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    /// Last start failure, for the user-facing message.
    private(set) var lastError: String?
    private let lock = NSLock()
    private var samples: [Float] = []
    private(set) var running = false
    var onLevel: ((Float) -> Void)?
    /// Fired on main per buffer with (rms, total sample count after this buffer).
    var onBuffer: ((Float, Int) -> Void)?
    /// Fired on main when capture has to end early (max duration hit, or the input device
    /// vanished mid-recording); the owner should run its normal stop path.
    var onLimit: (() -> Void)?
    static let maxSeconds: TimeInterval = 360
    private var generation = 0
    private var restarts = 0
    private static let maxRestarts = 3

    /// Starts capture on a fresh engine, retrying once.
    ///
    /// A fresh engine every time matters: AVAudioEngine caches the input device's format, and a
    /// Bluetooth headset (AirPods, Beats) switches from 48 kHz to 16/24 kHz the moment its mic
    /// opens. Reusing the old engine then hands installTap a stale format, and AVAudioEngine
    /// raises an Objective-C exception that Swift cannot catch (crash 2026-12-05).
    func start() -> Bool {
        guard !running else { return true }
        lastError = nil
        lock.lock(); samples.removeAll(keepingCapacity: true); lock.unlock()
        guard startEngineWithRetry() else { return false }
        restarts = 0
        running = true
        generation += 1
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxSeconds) { [weak self] in
            guard let self, self.running, self.generation == g else { return }
            self.onLimit?()
        }
        return true
    }

    /// A Bluetooth mic can report a 0 Hz format for a moment while its profile switches, so the
    /// second attempt waits briefly instead of failing the same way.
    private func startEngineWithRetry() -> Bool {
        if startEngine() { return true }
        usleep(150_000)
        return startEngine()
    }

    /// Builds an engine, taps its input and starts it. Appends to `samples` without clearing,
    /// so a mid-recording restart keeps what was already captured.
    private func startEngine() -> Bool {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let hw = input.inputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else {
            DebugLog.log("recorder start failed: no usable input format \(hw)")
            lastError = "No microphone input available"
            return false
        }
        let cache = ConverterCache()
        // format: nil taps in whatever format the node delivers, so it can never mismatch the
        // hardware; the converter follows the buffer's real format.
        let exc = ObjCCatch {
            input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buf, _ in
                guard let self, let conv = cache.converter(for: buf.format) else { return }
                let out = Resample.to16kMono(conv, buf)
                if out.isEmpty { return }
                self.lock.lock(); self.samples.append(contentsOf: out); let n = self.samples.count; self.lock.unlock()
                let level = SpeechGate.rms(out[...])
                DispatchQueue.main.async { self.onLevel?(level); self.onBuffer?(level, n) }
            }
        }
        if let exc {
            DebugLog.log("installTap raised \(exc.name.rawValue): \(exc.reason ?? "") hw=\(hw)")
            lastError = "Microphone format changed; try again"
            return false
        }
        do { try eng.start() } catch {
            DebugLog.log("engine.start failed: \(error)")
            lastError = (error as NSError).code == 2003329396
                ? "macOS couldn't start the microphone (out of locked memory; large local models loaded?)"
                : "Microphone failed to start (\((error as NSError).code))"
            input.removeTap(onBus: 0); return false
        }
        engine = eng
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main
        ) { [weak self, weak eng] _ in
            guard let eng else { return }
            self?.restartAfterConfigChange(eng)
        }
        return true
    }

    /// The system stops the engine when the input device or its format changes (headset
    /// profile switch, mic unplugged). Rebuild so the recording keeps going.
    private func restartAfterConfigChange(_ eng: AVAudioEngine) {
        guard running, engine === eng else { return }
        restarts += 1
        DebugLog.log("audio config changed mid-recording; restarting engine (#\(restarts))")
        teardown()
        // A device that reconfigures on every new engine would otherwise loop forever.
        if restarts > Self.maxRestarts {
            lastError = "Microphone keeps changing; recording stopped"
        } else if startEngineWithRetry() {
            return
        }
        DebugLog.log("restart after config change failed; ending recording: \(lastError ?? "")")
        Toast.show(lastError ?? "Microphone disconnected", seconds: 4)
        onLimit?()
    }

    private func teardown() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = nil
        if let eng = engine {
            if let exc = ObjCCatch({ eng.inputNode.removeTap(onBus: 0); eng.stop() }) {
                DebugLog.log("teardown raised \(exc.name.rawValue): \(exc.reason ?? "")")
            }
        }
        engine = nil
    }

    /// Thread-safe copy of the samples captured so far.
    func samplesSoFar() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return samples
    }

    func stop() -> [Float] {
        guard running else { return [] }
        teardown()
        running = false
        lock.lock(); defer { lock.unlock() }
        return samples
    }
}

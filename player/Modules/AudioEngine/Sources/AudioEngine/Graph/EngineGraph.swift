@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import Observability

// MARK: - EngineGraph

/// Owns and configures the `AVAudioEngine` signal chain.
///
/// Chain:  PlayerNode → DSPChain (TimePitch → EQ → BassBoost → Crossfeed → StereoExpander → Limiter) → Mixer → Output
///
/// The canonical internal format is:
/// - `Float32`, non-interleaved, stereo
/// - Sample rate: output device's native rate (queried on `prepare()`; updated on device change)
///
/// Thread-safety: all mutations are serialised by the owning `AudioEngine` actor.
/// `@unchecked Sendable`: AVFoundation node types are not annotated Sendable;
/// safety is guaranteed because only `AudioEngine` ever mutates this object.
public final class EngineGraph: @unchecked Sendable {
    // Remove @unchecked once AVFoundation adopts Sendable annotations (FB13119463).
    // MARK: - Properties

    public let engine: AVAudioEngine
    public let playerNode: AVAudioPlayerNode
    /// The full DSP processing chain (ADR-013).
    public let dsp: DSPChain
    let mixer: AVAudioMixerNode

    private let log = AppLogger.make(.audio)
    private let configurationChanges = ConfigurationChanges()
    private var configurationObserver: NSObjectProtocol?

    /// Read synchronously before reusing a pump, even if the notification's
    /// actor task is still waiting behind a user transport command.
    var configurationGeneration: UInt64 {
        self.configurationChanges.generation
    }

    func onConfigurationChange(_ handler: @Sendable @escaping () -> Void) {
        self.configurationChanges.setHandler(handler)
    }

    // MARK: - Computed properties

    /// The output sample rate as reported by the hardware (after `prepare()`).
    public var outputSampleRate: Double {
        if self.engine.isInManualRenderingMode {
            return self.engine.manualRenderingFormat.sampleRate
        }
        return self.engine.outputNode.outputFormat(forBus: 0).sampleRate
    }

    // MARK: - Init

    public init() {
        self.engine = AVAudioEngine()
        self.playerNode = AVAudioPlayerNode()
        self.dsp = DSPChain()
        self.mixer = self.engine.mainMixerNode // already attached by AVAudioEngine

        // Attach nodes.
        self.engine.attach(self.playerNode)
        self.dsp.attach(to: self.engine)

        // Initial connect with nil format — AVAudioEngine will choose the hardware format.
        self.dsp.connect(
            format: nil,
            engine: self.engine,
            from: self.playerNode,
            to: self.mixer
        )

        // The callback runs on AVFoundation's queue. Only mark invalidation
        // here; the owning actor rebuilds the graph and pump under its gate.
        let changes = self.configurationChanges
        let log = self.log
        self.configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: self.engine,
            queue: nil
        ) { _ in
            changes.changed()
            log.debug("engine.configChange")
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    // MARK: - Public API

    /// Prepare and start the engine.
    public func start() throws {
        guard !self.engine.isRunning else { return }

        // Reconnect the entire signal chain with the confirmed hardware rate.
        // With format:nil AVAudioEngine can cache a stale rate from a prior run
        // (e.g. 44100 Hz) even when the device is now at a different rate
        // (e.g. 48000 Hz). Scheduling 48000 Hz buffers onto a 44100 Hz node plays
        // them at 44100/48000× speed — audibly slower/lower-pitched.
        // outputNode.outputFormat is provided by the system device driver and is valid
        // before prepare(); graph modifications must not happen after prepare().
        let hwRate = self.outputSampleRate
        guard hwRate.isFinite, hwRate > 0, let fmt = StereoLayout.format(sampleRate: hwRate) else {
            throw AudioEngineError.outputDeviceUnavailable
        }
        self.dsp.disconnect(engine: self.engine, playerNode: self.playerNode)
        self.dsp.connect(
            format: fmt,
            engine: self.engine,
            from: self.playerNode,
            to: self.mixer
        )

        // Request a larger hardware I/O buffer to tolerate scheduling jitter
        // from WindowServer activity (menu tracking, window compositing, new
        // window creation). Default is typically 512 frames ≈ 10.7 ms at 48 kHz —
        // tight enough that a single missed cycle produces an audible pop.
        // 1024 frames ≈ 21.3 ms: doubles the HAL deadline with no perceptible
        // latency increase for music playback (not a real-time DAW).
        if !self.engine.isInManualRenderingMode {
            self.configureIOBufferSize(frames: 1024)
        }

        self.engine.prepare()
        do {
            try self.engine.start()
            self.log.debug("engine.started", ["sampleRate": self.outputSampleRate])
        } catch {
            throw AudioEngineError.engineStartFailed(underlying: error)
        }
    }

    // MARK: - I/O buffer configuration

    /// Set the output device's hardware buffer frame size.
    ///
    /// A larger buffer gives the CoreAudio HAL more time per render cycle,
    /// reducing the chance of `HALC_ProxyIOContext::IOWorkLoop: skipping cycle
    /// due to overload` errors that cause audible pops during heavy UI activity.
    ///
    /// This affects the system-wide buffer for the output device. For a music
    /// player (no real-time monitoring) this is safe — 1024 frames at 48 kHz is
    /// only 21 ms, well below the threshold of perceptible latency.
    private func configureIOBufferSize(frames: UInt32) {
        guard let device = DeviceRouter.defaultOutputDevice() else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // Read current size first — only change if smaller than requested.
        var currentSize: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device.id, &address, 0, nil, &dataSize, &currentSize) == noErr,
           currentSize >= frames {
            self.log.debug("engine.ioBuffer.ok", ["current": currentSize])
            return
        }

        var requestedFrames = frames
        let status = AudioObjectSetPropertyData(
            device.id,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &requestedFrames
        )
        if status == noErr {
            self.log.debug("engine.ioBuffer.set", ["frames": frames, "was": currentSize])
        } else {
            self.log.warning("engine.ioBuffer.failed", ["status": status, "requested": frames])
        }
    }

    /// Stop the engine without tearing down the graph.
    public func stop() {
        self.engine.stop()
        self.log.debug("engine.stopped")
    }

    /// Reset the engine graph for reuse (e.g. after a device change).
    public func reset() {
        self.engine.stop()
        self.engine.reset()
        self.log.debug("engine.reset")
    }
}

/// Notification delivery is outside the audio actor. Protect just the
/// invalidation counter and callback; AVFoundation mutations stay on the actor.
private final class ConfigurationChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    private var handler: (@Sendable () -> Void)?

    var generation: UInt64 {
        self.lock.withLock { self.value }
    }

    func setHandler(_ handler: @Sendable @escaping () -> Void) {
        self.lock.withLock { self.handler = handler }
    }

    func changed() {
        let callback = self.lock.withLock {
            self.value &+= 1
            return self.handler
        }
        callback?()
    }
}

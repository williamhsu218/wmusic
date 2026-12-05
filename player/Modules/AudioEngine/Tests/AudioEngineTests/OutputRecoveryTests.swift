@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import AudioEngine

@Suite("Output interruption recovery", .serialized)
struct OutputRecoveryTests {
    @Test("Play rebuilds a stopped engine even when transport still says playing")
    func playAfterEngineStopped() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        let oldPump = try #require(await engine.pump)
        await engine.stopOutputForRecoveryTest()

        try await engine.play()

        #expect(await engine.graph.engine.isRunning)
        #expect(await engine.graph.playerNode.isPlaying)
        #expect(await engine.pump !== oldPump)
        #expect(await engine.playbackState == .playing)
        await engine.stop()
    }

    @Test("Resume discards a paused pump after the output engine stopped")
    func resumeAfterEngineStopped() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        await engine.pause()
        let position = await engine.currentTime
        let oldPump = try #require(await engine.pump)
        await engine.stopOutputForRecoveryTest()

        try await engine.play()

        #expect(await engine.pump !== oldPump)
        #expect(await engine.graph.engine.isRunning)
        #expect(await engine.currentTime >= position)
        await engine.stop()
    }

    @Test("A configuration notification invalidates a paused pump without changing the default device")
    func configurationChangeWhilePaused() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        await engine.pause()
        let position = await engine.currentTime
        await engine.postOutputConfigurationChangeForRecoveryTest()
        let deadline = ContinuousClock.now + .seconds(2)
        while await engine.pump != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(await engine.pump == nil)
        #expect(await engine.playbackState == .paused)
        #expect(await engine.currentTime == position)
        await engine.stop()
    }

    @Test("Ordinary pause and redundant Play keep the healthy FIFO")
    func healthyPumpIsReused() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        let pump = try #require(await engine.pump)
        try await engine.play()
        #expect(await engine.pump === pump)
        await engine.pause()
        try await engine.play()
        #expect(await engine.pump === pump)
        await engine.stop()
    }

    @Test("Play repairs a silent stopped player node while the engine still runs")
    func stoppedNodeIsRebuilt() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        _ = try await self.render(engine, seconds: 0.3, sampleRate: 44100)
        let position = await engine.currentTime
        let pump = try #require(await engine.pump)
        await engine.stopNodeForRecoveryTest()

        try await engine.play()

        #expect(await engine.pump !== pump)
        #expect(await engine.graph.playerNode.isPlaying)
        let decoder = try #require(await engine.decoder as? ScriptedDecoder)
        #expect(decoder.seekTargets.contains { abs($0 - position) < 0.001 })
        await engine.stop()
    }

    @Test("User Pause wins over a queued configuration recovery")
    func queuedRecoveryKeepsUserPause() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        await engine.acquireTransport()
        await engine.postOutputConfigurationChangeForRecoveryTest()
        // Apply the user's pause while the configuration task waits for the gate.
        await engine.performPause()
        await engine.releaseTransport()
        let deadline = ContinuousClock.now + .seconds(2)
        while await engine.pump != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await engine.playbackState == .paused)
        #expect(await engine.pump == nil)
        await engine.stop()
    }

    @Test("Recovery preserves tone pitch, time and source position across output rates",
          arguments: [(44100.0, 48000.0), (48000.0, 44100.0), (48000.0, 96000.0)])
    func rateChangeRendersCorrectPitch(rates: (Double, Double)) async throws {
        let engine = try await self.makeEngine(sampleRate: rates.0)
        try await engine.play()
        _ = try await self.render(engine, seconds: 0.3, sampleRate: rates.0)
        let before = await engine.currentTime
        // DSP look-ahead and render quanta offset the player clock.
        #expect(before > 0.15 && before < 0.45)
        let oldPump = try #require(await engine.pump)
        try await engine.changeOfflineOutputForRecoveryTest(sampleRate: rates.1)

        try await engine.play()
        var samples = try await self.render(engine, seconds: 0.2, sampleRate: rates.1)
        let middle = await engine.currentTime
        samples += try await self.render(engine, seconds: 0.2, sampleRate: rates.1)
        let after = await engine.currentTime
        let pump = try #require(await engine.pump)
        #expect(pump !== oldPump)
        #expect(await pump.current.outputFormat.sampleRate == rates.1)
        #expect(await engine.graph.playerNode.outputFormat(forBus: 0).sampleRate == rates.1)
        #expect(abs(after - middle - 0.2) < 0.025, "playhead advances within one DSP render quantum")
        // Ignore the DSP's startup latency; estimate pitch over the stable tail.
        let tail = Array(samples.dropFirst(Int(rates.1 * 0.15)))
        var crossings: [Int] = []
        for index in 1 ..< tail.count where tail[index - 1] <= 0 && tail[index] > 0 {
            crossings.append(index)
        }
        let first = try #require(crossings.first)
        let last = try #require(crossings.last)
        let frequency = Double(crossings.count - 1) * rates.1 / Double(last - first)
        #expect(abs(frequency - 440) < 1, "expected 440 Hz, rendered \(frequency) Hz")
        #expect(tail.contains { abs($0) > 0.01 }, "recovered output must contain audio")
        let decoder = try #require(await engine.decoder as? ScriptedDecoder)
        #expect(decoder.seekTargets.contains { abs($0 - before) < 0.001 }, "rewind read-ahead to heard position")
        await engine.stop()
    }

    @Test("Configuration recovery while playing rebuilds once and leaves the tap restartable")
    func configurationChangeWhilePlaying() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        _ = await engine.startTap()
        let oldPump = try #require(await engine.pump)
        await engine.postOutputConfigurationChangeForRecoveryTest()
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let pump = await engine.pump
            if pump != nil, pump !== oldPump { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Wait for the recovery's Play/fade to release the transport gate.
        await engine.acquireTransport()
        await engine.releaseTransport()
        #expect(await engine.pump !== oldPump)
        #expect(await engine.playbackState == .playing)
        #expect(await engine.graph.engine.isRunning)
        #expect(await engine.tap == nil)
        _ = await engine.startTap()
        #expect(await engine.tap != nil)
        await engine.stopTap()
        await engine.stop()
    }

    @Test("Rebuilding a CUE segment keeps its offset and only its remaining frame budget")
    func cueRecoveryKeepsBoundary() async throws {
        let engine = try await self.makeEngine()
        try await engine.setSegment(start: 10, end: 12)
        try await engine.play()
        _ = try await self.render(engine, seconds: 0.3, sampleRate: 44100)
        let position = await engine.currentTime
        await engine.stopOutputForRecoveryTest()

        try await engine.play()

        let decoder = try #require(await engine.decoder as? ScriptedDecoder)
        #expect(decoder.seekTargets.contains { abs($0 - 10 - position) < 0.001 })
        let budget = try #require(await engine.pump?.current.maxFrames)
        #expect(abs(Double(budget) / 44100 - (2 - position)) < 0.001)
        await engine.stop()
    }

    @Test("A running graph with an old-format paused pump is also rebuilt")
    func formatMismatchInRunningGraph() async throws {
        let engine = try await self.makeEngine(sampleRate: 44100)
        try await engine.play()
        await engine.pause()
        let oldPump = try #require(await engine.pump)
        try await engine.changeOfflineOutputForRecoveryTest(sampleRate: 48000)
        try await engine.startOutputForRecoveryTest()
        #expect(await engine.graph.engine.isRunning)

        try await engine.play()

        #expect(await engine.pump !== oldPump)
        #expect(await engine.pump?.current.outputFormat.sampleRate == 48000)
        await engine.stop()
    }

    @Test("A configuration notification that leaves the output healthy keeps the pump")
    func healthyConfigurationChangeKeepsPump() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        let pump = try #require(await engine.pump)
        // Engine still running at the pump's format, as after the I/O buffer
        // resize EngineGraph.start makes on the device itself.
        await engine.postHealthyConfigurationChangeForRecoveryTest()
        try await engine.waitForConfigurationAdopted()

        #expect(await engine.pump === pump)
        #expect(await engine.playbackState == .playing)
        try await engine.play()
        #expect(await engine.pump === pump, "a redundant Play after the notification is still a no-op")
        await engine.stop()
    }

    @Test("Play does not rebuild a healthy output for a notification still waiting for the gate")
    func playIgnoresHealthyPendingNotification() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        await engine.pause()
        let pump = try #require(await engine.pump)
        await engine.acquireTransport()
        await engine.postHealthyConfigurationChangeForRecoveryTest()

        try await engine.performPlay()

        #expect(await engine.pump === pump, "the paused FIFO resumes warm")
        await engine.releaseTransport()
        try await engine.waitForConfigurationAdopted()
        #expect(await engine.pump === pump)
        #expect(await engine.playbackState == .playing)
        await engine.stop()
    }

    @Test("Rebuilding during a track that a crossfade led into resumes where the listener is")
    func rebuildAfterHeardCrossfadeKeepsPosition() async throws {
        let engine = try await self.makeEngine()
        try await engine.play()
        _ = try await self.render(engine, seconds: 0.3, sampleRate: 44100)
        let position = await engine.currentTime
        try #require(position > 0.15)
        // The pump keeps reporting the crossfade into this track as heard
        // until the next one is armed, long after its transition settled.
        let pump = try #require(await engine.pump)
        await pump.markLastCrossfadeHeardForRecoveryTest()
        try #require(await engine.pendingCrossfade == nil)
        await engine.stopOutputForRecoveryTest()

        try await engine.play()

        let decoder = try #require(await engine.decoder as? ScriptedDecoder)
        let target = try #require(decoder.seekTargets.last)
        #expect(abs(target - position) < 0.001, "rewound to \(position), not the track's start (\(target))")
        #expect(await engine.currentTime >= position)
        await engine.stop()
    }

    private func render(_ engine: AudioEngine, seconds: Double, sampleRate: Double) async throws -> [Float] {
        let pump = try #require(await engine.pump)
        let frames = Int(seconds * sampleRate)
        let deadline = ContinuousClock.now + .seconds(3)
        while await pump.framesScheduledSinceFlush < frames, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(await pump.framesScheduledSinceFlush >= frames)
        let graph = await engine.graph
        let output = try PCMBuffers.empty(capacity: 1024, format: graph.engine.manualRenderingFormat)
        var samples: [Float] = []
        while samples.count < frames {
            let count = min(1024, frames - samples.count)
            let status = try await pump.runOnExecutor {
                try graph.engine.renderOffline(AVAudioFrameCount(count), to: output)
            }
            try #require(status == .success)
            samples.append(contentsOf: try PCMBuffers.samples(output))
        }
        return samples
    }

    private func makeEngine(sampleRate: Double = 44100) async throws -> AudioEngine {
        let engine = AudioEngine()
        try await engine.installOfflineOutputForRecoveryTest(sampleRate: sampleRate)
        return engine
    }
}

private extension AudioEngine {
    func installOfflineOutputForRecoveryTest(sampleRate: Double) throws {
        let format = try PCMBuffers.stereo(sampleRate: sampleRate)
        try self.graph.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        self.decoder = ScriptedDecoder(
            format: try PCMBuffers.stereo(), frames: 44100 * 60,
            signal: .sine(frequency: 440, amplitude: 0.1)
        )
        self._duration = 60
        self.emit(.ready)
    }

    func stopOutputForRecoveryTest() {
        self.graph.engine.stop()
    }

    func stopNodeForRecoveryTest() {
        self.graph.playerNode.stop()
    }

    func startOutputForRecoveryTest() throws {
        try self.graph.start()
    }

    func changeOfflineOutputForRecoveryTest(sampleRate: Double) throws {
        self.graph.engine.stop()
        self.graph.engine.disableManualRenderingMode()
        try self.graph.engine.enableManualRenderingMode(
            .offline, format: PCMBuffers.stereo(sampleRate: sampleRate), maximumFrameCount: 4096
        )
    }

    func postOutputConfigurationChangeForRecoveryTest() {
        self.graph.engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self.graph.engine)
    }

    func postHealthyConfigurationChangeForRecoveryTest() {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self.graph.engine)
    }

    /// Waits until the notification's task has run and the pump carries the
    /// graph's current generation, or two seconds pass.
    func waitForConfigurationAdopted() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while self.pumpConfigurationGeneration != self.graph.configurationGeneration,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // The handler may still hold the gate: let it finish.
        await self.acquireTransport()
        self.releaseTransport()
    }
}

private extension BufferPump {
    /// Test seam: the flag a heard crossfade leaves for the rest of its incoming track.
    func markLastCrossfadeHeardForRecoveryTest() {
        self.overlapHeard = true
    }
}

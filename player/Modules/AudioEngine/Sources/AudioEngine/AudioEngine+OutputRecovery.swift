import Foundation

extension AudioEngine {
    /// A pump can outlive HAL, its player node, or the format it was built for.
    /// Check all three before taking a warm resume or redundant-play shortcut.
    ///
    /// A configuration notification alone is not proof of damage: resizing
    /// the device's I/O buffer (which `EngineGraph.start` does itself) can
    /// post one while the engine keeps running at the pump's format. When the
    /// output is still healthy, the pump adopts the new generation instead of
    /// being rebuilt, so starting playback never triggers a second rebuild.
    func outputNeedsRebuild() async -> Bool {
        guard let pump = self.pump else { return false }
        let format = await pump.current.outputFormat
        let nodeFormat = self.graph.playerNode.outputFormat(forBus: 0)
        let generation = self.graph.configurationGeneration
        let needsRebuild = !self.graph.engine.isRunning
            || (self._state == .playing && !self.graph.playerNode.isPlaying)
            || format.sampleRate != self.graph.outputSampleRate
            || format.sampleRate != nodeFormat.sampleRate
            || format.channelCount != nodeFormat.channelCount
        guard needsRebuild else {
            if self.pumpConfigurationGeneration != generation {
                self.log.debug("audio.output.configuration.unchanged", [
                    "outputRate": self.graph.outputSampleRate,
                ])
                self.pumpConfigurationGeneration = generation
            }
            return false
        }
        self.log.notice("audio.output.stale", [
            "pumpRate": format.sampleRate,
            "nodeRate": nodeFormat.sampleRate,
            "outputRate": self.graph.outputSampleRate,
            "engineRunning": self.graph.engine.isRunning,
            "nodePlaying": self.graph.playerNode.isPlaying,
        ])
        return true
    }

    /// Same-device sample-rate changes (including Bluetooth profile changes)
    /// do not necessarily trigger the default-device listener. Handle the
    /// engine notification too, serialized with every user transport command.
    func handleOutputConfigurationChange() async {
        guard await self.acquireTransport() else { return }
        defer { self.releaseTransport() }
        // Play or the route listener may already have rebuilt this generation
        // while the notification's task waited for the gate.
        guard self.pumpConfigurationGeneration != self.graph.configurationGeneration else { return }
        self.stopTap()
        // A healthy output adopts the new generation inside the check.
        guard await self.outputNeedsRebuild() else { return }
        let resumeAfter = self.isPlaying
        self.log.notice("audio.output.configuration.rebuild", ["wasPlaying": resumeAfter])
        do {
            try await self.rebuildOutput(resumeAfter: resumeAfter)
        } catch {
            self.log.error("audio.output.configuration.failed", ["error": String(reflecting: error)])
        }
    }
}

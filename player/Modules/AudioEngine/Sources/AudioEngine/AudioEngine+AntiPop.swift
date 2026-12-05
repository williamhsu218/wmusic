import Foundation

/// ADR-002 audit #19/#20/#21 + #6/#8: anti-pop fades and default-output-device
/// wiring, factored out of `AudioEngine.swift` to keep that file under the
/// SwiftLint length cap.
///
/// All members are `internal` and live in an `extension AudioEngine` so they
/// share the actor's isolation domain and have access to the private graph.
public extension AudioEngine {
    // MARK: - Fade helpers (anti-pop)

    /// Ramp the player node's `volume` from its current value to `target`
    /// over ~`durationMs` ms in `steps` linear segments.  Used before any
    /// operation that is known to truncate playback mid-cycle (`stop`,
    /// `pause`, track change, seek).
    ///
    /// 10 ms is short enough to be inaudible as a "fade" but long enough to
    /// hide the discontinuity click at every sample rate up to 192 kHz.
    internal func fadePlayerNode(to target: Float, durationMs: Int = 10, steps: Int = 5) async {
        let node = self.graph.playerNode
        let from = node.volume
        guard from != target, steps > 0 else {
            node.volume = target
            return
        }
        let stepNanos = UInt64(durationMs) * 1_000_000 / UInt64(steps)
        for i in 1 ... steps {
            let progress = Float(i) / Float(steps)
            node.volume = from + (target - from) * progress
            try? await Task.sleep(nanoseconds: stepNanos)
        }
        node.volume = target
    }

    // MARK: - Device-change wiring

    /// Begin observing default-output-device changes.  Called by the App
    /// once after construction.  On change, the engine is reset and
    /// reconnected at the new hardware sample rate.
    func startObservingOutputDeviceChanges() async {
        await self.deviceRouter.startObserving { [weak self] device in
            guard let self else { return }
            Task { await self.handleDefaultDeviceChange(device) }
        }
    }

    /// Stop observing device changes.  Symmetric with `startObserving…`.
    func stopObservingOutputDeviceChanges() async {
        await self.deviceRouter.stopObserving()
    }

    /// Put the decoder back where the listener is before a pump rebuild, so
    /// the new pump starts there and not at the decoder's read position, up
    /// to four buffers (~0.8 s) ahead, which it would otherwise skip. Also
    /// restarts the position clock from there, as a seek does, since the
    /// rebuilt node counts from its own frame 0.
    ///
    /// A live stream cannot seek. CUE positions are relative to the segment.
    func rewindForRebuild(to position: TimeInterval, on before: (any Decoder)?) async {
        guard let decoder = self.decoder, decoder === before else { return }
        self._currentTime = position
        self._playerTimeOffset = 0
        guard !self.isLiveStream else { return }
        do {
            try await decoder.seek(to: self.segmentStart + position)
        } catch {
            // The rebuilt pump plays on from the decoder's read position.
            self.log.warning("audio.device.rewind.failed", [
                "position": position,
                "error": String(reflecting: error),
            ])
        }
    }

    /// Reconfigure the graph for a new default output device.  Runs on the
    /// engine actor — the CoreAudio listener fires on a HAL thread, so the hop
    /// onto this actor is mandatory before mutating AVFoundation state.
    ///
    /// This is how output routing actually takes effect: selecting a device sets
    /// the system default output, the HAL listener fires, and the engine follows
    /// it here. The `device` is logged so the routing path is traceable.
    func handleDefaultDeviceChange(_ device: DeviceInfo? = nil) async {
        // Serialized with the user transport ops (play/seek/pause/stop): a device
        // change tears down and rebuilds the pump, so it must not interleave with
        // one of those at an await point. Uses performPlay() below, not play(),
        // because it already holds the gate.
        guard await self.acquireTransport() else { return }
        defer { self.releaseTransport() }
        let resumeAfter = self.isPlaying
        self.log.notice("audio.device.reconfigure.start", [
            "device": device?.name ?? "system-default",
            "wasPlaying": resumeAfter,
        ])
        do {
            try await self.rebuildOutput(resumeAfter: resumeAfter)
        } catch {
            self.log.error("audio.device.reconfigure.resume.failed", ["error": String(reflecting: error)])
        }
    }

    /// Shared by route changes, configuration notifications and Play's health
    /// check. Caller holds the transport gate; no old-format FIFO survives.
    internal func rebuildOutput(resumeAfter: Bool) async throws {
        let heardPosition = await self.currentTime
        self.stopTap()
        await self.fadePlayerNode(to: 0)
        self.graph.playerNode.stop()
        // A crossfade or gapless hand-over lives in the pump, which the
        // rebuild replaces. A heard one completes, so the resume below plays
        // the incoming track. An unheard one keeps its decoder open and is
        // armed again on the new pump; reopening its file could fail in the
        // sandbox, where the player has already let go of the file's scope.
        let unheard = self.pendingCrossfade
        let outgoing = self.decoder
        let oldPump = self.pump
        // Ignore already-queued callbacks from the retiring pump during awaits.
        self.pump = nil
        let heard = await oldPump?.stop(keepingOpen: unheard?.decoder) ?? false
        var carried: PendingCrossfade?
        if heard {
            await self.settleCrossfade(heard: true, reason: "device")
        } else {
            carried = unheard
            self.pendingCrossfade = nil
        }
        // Separate gapless pumps also contain output-rate converters.
        await self.cancelGaplessNext()
        self.graph.reset()
        // The pump reports the last crossfade heard for the whole incoming
        // track, long after its transition moved the engine onto it, so
        // `heard` alone does not mean the track changed here. Only a
        // transition settled just now puts the listener at the incoming
        // track's start; otherwise they are still on the track that was
        // playing, at the heard position. A load that replaced the track
        // during the awaits positions itself and is left alone.
        if heard, let settled = unheard?.decoder, self.decoder === settled {
            await self.rewindForRebuild(to: self._currentTime, on: settled)
        } else {
            await self.rewindForRebuild(to: heardPosition, on: outgoing)
        }
        if resumeAfter {
            do {
                try await self.performPlay()
                self.log.notice("audio.device.reconfigure.resumed")
                if let carried {
                    await self.rearm(carried, after: outgoing)
                }
            } catch {
                self.log.error("audio.device.reconfigure.resume.failed", ["error": String(reflecting: error)])
                await carried?.decoder.close()
                let ae = error as? AudioEngineError ?? .engineStartFailed(underlying: error)
                self.emit(.failed(ae))
                throw ae
            }
        } else {
            // Paused: the next play builds a pump from scratch, and the
            // boundary becomes a normal load, as before.
            await carried?.decoder.close()
            self.log.notice("audio.device.reconfigure.end")
        }
    }
}

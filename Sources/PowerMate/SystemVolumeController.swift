import Foundation

/// The main-thread side of system volume control: the knob's running
/// target (VolumeTarget), the background writer (VolumeWriter), and cached
/// volume and mute values for feedback and the LED, so that a knob count
/// costs no CoreAudio call on the main thread.
///
/// Main-thread only: every method and every property here, including the
/// callbacks, which are invoked on the writer's delivery queue (main in the
/// app). The only state shared with another thread lives in VolumeWriter.
///
/// Per count (`adjust`): no device read unless the target needs an anchor
/// (first count of a turn, a pause longer than VolumeTarget.idleTimeout, a
/// device change, or a change made by somebody else). Mute comes from the
/// cache: "turning while muted unmutes first" queues an unmute ahead of
/// the volume write on the same serial writer, so the order holds.
///
/// External changes: the system's change notifications (SystemAudioObserver)
/// call `audioDidChange`, which queues a probe behind any write in flight.
/// A probe is a plain read whose result is compared with the previous
/// reading, so the app's own writes (whose readings always come first in
/// the writer's order) are never mistaken for somebody else's. While a
/// target of ours is still waiting the probe is skipped: that write is
/// about to overwrite the device anyway, so during an active turn the knob
/// wins over a simultaneous volume key press, and once the knob rests the
/// next notification's probe re-anchors the target.
final class SystemVolumeController {
    /// The device has settled on `volume` after the knob's latest target,
    /// and it differs from the target that was shown. Feedback only.
    var onSettled: ((Double) -> Void)?
    /// Cached volume or mute changed; refresh the LED (throttled there).
    var onStateChange: (() -> Void)?

    private let defaultDevice: () -> UInt32?
    private let clock: () -> TimeInterval
    private var writer: VolumeWriter!

    private var target = VolumeTarget()
    /// The device the caches describe.
    private var cacheDevice: UInt32?
    private var cachedVolume: Double?
    private var cachedMuted: Bool?
    /// Sequence number of the newest volume target / mute change queued
    /// but not yet reflected by a reading. While set, readings older than
    /// it do not overwrite the optimistic cache.
    private var awaitingVolumeSeq: UInt64?
    private var awaitingMuteSeq: UInt64?

    init(io: VolumeIO, deliveryQueue: DispatchQueue = .main,
         defaultDevice: @escaping () -> UInt32?,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.defaultDevice = defaultDevice
        self.clock = clock
        writer = VolumeWriter(io: io, deliveryQueue: deliveryQueue) { [weak self] reading in
            self?.handle(reading)
        }
    }

    /// One knob adjustment of `delta` (signed volume fraction). Returns the
    /// new target for immediate feedback, or nil when there is no usable
    /// output device.
    func adjust(by delta: Double) -> Double? {
        guard let device = defaultDevice() else { return nil }
        follow(device)
        var anchorReading: VolumeReading?
        let value = target.next(adding: delta, device: device, now: clock()) {
            let reading = writer.readNow(device)
            anchorReading = reading
            return reading.volume.map { (value: $0, stamp: reading.stamp) }
        }
        if let anchorReading { applyToCache(anchorReading) }
        guard let value else { return nil }
        if cachedMuted ?? false {
            if let seq = writer.submit(.mute(false), device: device) { awaitingMuteSeq = seq }
            cachedMuted = false
        }
        if let seq = writer.submit(.volume(value), device: device) { awaitingVolumeSeq = seq }
        cachedVolume = value
        return value
    }

    /// Flips mute through the writer, after any write still queued.
    /// Returns the volume to show and the new mute state.
    func toggleMute() -> (volume: Double, muted: Bool)? {
        guard let device = defaultDevice() else { return nil }
        follow(device)
        // Read fresh when nothing of ours is in the way; otherwise the
        // optimistic cache already says where queued work will leave it.
        if writer.isIdle || cachedMuted == nil {
            applyToCache(writer.readNow(device))
        }
        let muted = !(cachedMuted ?? false)
        if let seq = writer.submit(.mute(muted), device: device) { awaitingMuteSeq = seq }
        cachedMuted = muted
        // Software mute moves the volume itself; start the next turn fresh.
        target.reset()
        return (cachedVolume ?? 0, muted)
    }

    /// The system reported a volume, mute or default device change.
    func audioDidChange() {
        guard let device = defaultDevice() else {
            onStateChange?()
            return
        }
        let switched = follow(device)
        writer.submit(.probe, device: device)
        if switched { onStateChange?() }
    }

    /// Volume and mute for the LED: the cache when it describes the current
    /// device, otherwise one synchronous read that also seeds the cache.
    func currentState() -> (volume: Double?, muted: Bool)? {
        guard let device = defaultDevice() else { return nil }
        follow(device)
        if cachedVolume == nil || cachedMuted == nil {
            applyToCache(writer.readNow(device))
        }
        return (cachedVolume, cachedMuted ?? false)
    }

    /// Forget cached values (after sleep, for example) so the next
    /// `currentState` reads the device.
    func invalidateCache() {
        if awaitingVolumeSeq == nil { cachedVolume = nil }
        if awaitingMuteSeq == nil { cachedMuted = nil }
    }

    /// Switches every cache to `device` when the default output changed,
    /// dropping work still queued for the old one. Returns whether it did.
    @discardableResult
    private func follow(_ device: UInt32) -> Bool {
        guard device != cacheDevice else { return false }
        writer.cancel(exceptDevice: device)
        cacheDevice = device
        cachedVolume = nil
        cachedMuted = nil
        awaitingVolumeSeq = nil
        awaitingMuteSeq = nil
        target.reset()
        return true
    }

    private func handle(_ reading: VolumeReading) {
        guard reading.device == cacheDevice else { return }
        switch reading.kind {
        case .wrote, .muted:
            target.record(readBack: reading.volume, device: reading.device, stamp: reading.stamp)
        case .probe:
            target.observe(probe: reading.volume, device: reading.device, stamp: reading.stamp)
        case .direct:
            break
        }
        let settledLatest = awaitingVolumeSeq.map { reading.stamp >= $0 } ?? false
        let shown = cachedVolume
        applyToCache(reading)
        if settledLatest, case .wrote = reading.kind,
           let volume = reading.volume, let shown, abs(volume - shown) > 1e-6 {
            onSettled?(volume)
        }
        onStateChange?()
    }

    /// Takes a reading into the caches unless queued work of ours is newer
    /// than it, in which case the optimistic value stays.
    private func applyToCache(_ reading: VolumeReading) {
        guard reading.device == cacheDevice else { return }
        if awaitingVolumeSeq.map({ reading.stamp >= $0 }) ?? true {
            awaitingVolumeSeq = nil
            if let volume = reading.volume { cachedVolume = volume }
        }
        if let muted = reading.muted, awaitingMuteSeq.map({ reading.stamp >= $0 }) ?? true {
            awaitingMuteSeq = nil
            cachedMuted = muted
        }
    }
}

import Foundation

/// The running volume target behind knob rotation in volume mode.
///
/// Why it exists: output devices quantize the volume scalar. The Studio
/// Display XDR Speakers accept only levels about 0.0125 to 0.0132 apart
/// (measured 2026-11-30) and round every write to the nearest one. The old
/// read-modify-write (read the device, add the step, write) therefore
/// moved about 1.25% per 1% count, so one turn of ~96 counts swept the
/// whole range, and any step below half a level (about 0.0063, which
/// includes the 0.5% Fine sensitivity and Fine Volume press-and-turn)
/// rounded back to the level just read and never moved at all.
///
/// The fix accumulates the knob's requests in a target of its own and
/// writes that, so rounding never feeds back into the next step: twenty
/// 1% counts move about 20%, and 0.5% counts change the level every
/// second or third count. The target re-anchors to the device whenever
/// it may no longer describe what the user hears.
///
/// Since the writes moved off the main thread (VolumeWriter.swift), the
/// device readings this type sees lag the target: while writes are
/// coalesced, the newest reading describes an older target. Readings
/// therefore never move the target. They only serve to notice changes
/// somebody else made, and only probe readings (a plain read with no
/// write of ours before it) are compared. Every reading carries the
/// writer's stamp, its position in the writer's serial order, so a
/// reading taken before the current anchor is recognized as stale and
/// ignored.
///
/// Pure value type with no CoreAudio or AppKit dependency so it can be
/// tested against a simulated quantizing device.
struct VolumeTarget {
    /// Pause in knob adjustments after which the next one starts from the
    /// device's actual level again, dropping any sub-level remainder.
    var idleTimeout: TimeInterval = 1.5

    /// How far a probe reading may differ from the previous reading before
    /// we conclude someone else changed the volume. Float32 noise is around
    /// 1e-7 and the measured device levels are about 0.0125 apart, so 0.001
    /// cannot misfire on noise yet catches any real level change.
    var tolerance: Double = 0.001

    private(set) var target: Double?
    private(set) var device: UInt32?
    /// The newest device reading by stamp, for `device`.
    private(set) var reading: Double?
    private var lastAdjustAt: TimeInterval?
    /// Stamp of the newest reading seen; older readings are stale.
    private var newestStamp: UInt64 = 0

    /// Returns the value to write for one adjustment of `delta` on
    /// `device`, at monotonic time `now` in seconds. When the target has to
    /// start again from the device, `anchor` is called for a fresh reading
    /// and the writer stamp it was taken at; nil from it (the device could
    /// not be read) makes the whole adjustment fail with nil.
    mutating func next(
        adding delta: Double, device: UInt32, now: TimeInterval,
        anchor: () -> (value: Double, stamp: UInt64)?
    ) -> Double? {
        if needsAnchor(device: device, now: now) {
            guard let fresh = anchor() else {
                reset()
                return nil
            }
            target = fresh.value
            self.device = device
            reading = fresh.value
            newestStamp = max(newestStamp, fresh.stamp)
        }
        let value = min(1, max(0, (target ?? 0) + delta))
        target = value
        lastAdjustAt = now
        return value
    }

    /// Whether the next adjustment has to read the device first.
    func needsAnchor(device: UInt32, now: TimeInterval) -> Bool {
        guard target != nil, self.device == device, let lastAdjustAt else { return true }
        return now - lastAdjustAt > idleTimeout
    }

    /// Records the device's reading after one of our own writes (volume or
    /// mute). It never moves the target: with coalesced writes it lags the
    /// target by design. A failed read (nil) forgets the target, so the
    /// next adjustment re-anchors.
    mutating func record(readBack: Double?, device: UInt32, stamp: UInt64) {
        guard accept(device: device, stamp: stamp) else { return }
        guard let readBack else {
            forgetTarget()
            return
        }
        reading = readBack
    }

    /// Records a probe: a reading taken with no write of ours just before
    /// it, because the system reported a volume or mute change. Returns
    /// true when the device no longer holds what our previous reading
    /// showed, which means someone else moved it; the target is then
    /// dropped and the next adjustment re-anchors on the new level.
    @discardableResult
    mutating func observe(probe value: Double?, device: UInt32, stamp: UInt64) -> Bool {
        guard accept(device: device, stamp: stamp) else { return false }
        guard let value else {
            forgetTarget()
            return false
        }
        let previous = reading
        reading = value
        guard target != nil, let previous else { return false }
        if abs(value - previous) > tolerance {
            forgetTarget()
            return true
        }
        return false
    }

    mutating func reset() {
        target = nil
        device = nil
        reading = nil
        lastAdjustAt = nil
    }

    private mutating func forgetTarget() {
        target = nil
        lastAdjustAt = nil
    }

    /// Readings for another device are irrelevant, and readings older than
    /// the newest one seen (including the anchor) are stale.
    private mutating func accept(device: UInt32, stamp: UInt64) -> Bool {
        guard device == self.device, stamp > newestStamp else { return false }
        newestStamp = stamp
        return true
    }
}

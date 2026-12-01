import Foundation

/// Moves system volume and mute writes off the main thread.
///
/// Why: on the Studio Display XDR Speakers a CoreAudio volume write that
/// changes the level blocks for a median 12.9 ms and up to 30 ms, and reads
/// cost up to 54 ms while writes are in flight (measured 2026-11-30,
/// dist/knob-lag-2026-11-30/). The knob can report every 8 ms, so doing
/// the writes on the main thread (where the HID callback runs) queued the
/// counts behind them: the volume trailed the hand and then lurched.
///
/// The writer owns one serial queue. The main thread hands it operations
/// and returns at once. At most one operation runs at a time; a new
/// volume target replaces any target still waiting (latest wins), so
/// during a fast turn only the first and the newest of a burst are
/// written. After every operation the writer reads the device back on its
/// queue and delivers a `VolumeReading` on the delivery queue (main in the
/// app), in operation order.

/// One thing for the writer to do to a device.
enum VolumeOp: Equatable {
    /// Write this volume scalar.
    case volume(Double)
    /// Set (true) or clear (false) mute.
    case mute(Bool)
    /// Write nothing; just read, so the main thread can tell whether
    /// somebody else changed the device.
    case probe

    var isVolume: Bool {
        if case .volume = self { return true }
        return false
    }
}

/// The writer's pending operations: a pure state machine, so the
/// coalescing rules can be tested without threads or CoreAudio.
///
/// Rules:
/// - Every accepted operation gets the next sequence number. The writer
///   performs operations in sequence order, so a reading stamped with an
///   operation's sequence number describes the device after it.
/// - A volume target drops every volume target still waiting (only the
///   newest is worth writing) and joins the end of the queue.
/// - An operation for another device drops everything still waiting for
///   the old one (the default output changed).
/// - A probe is dropped when a probe or a volume target is already
///   waiting: the target's own reading will be newer anyway, and a write
///   of ours is about to overwrite whatever the probe would have seen.
/// - The operation being performed is not in the queue and cannot be
///   cancelled.
struct VolumeOpQueue {
    struct Entry: Equatable {
        let seq: UInt64
        let device: UInt32
        let op: VolumeOp
    }

    private(set) var pending: [Entry] = []
    private(set) var lastSeq: UInt64 = 0

    /// Queues `op` and returns its sequence number, or nil when it was
    /// dropped as redundant (probes only).
    mutating func submit(_ op: VolumeOp, device: UInt32) -> UInt64? {
        pending.removeAll { $0.device != device }
        switch op {
        case .volume:
            pending.removeAll { $0.op.isVolume }
        case .probe:
            if pending.contains(where: { $0.op == .probe || $0.op.isVolume }) { return nil }
        case .mute:
            break
        }
        lastSeq += 1
        pending.append(Entry(seq: lastSeq, device: device, op: op))
        return lastSeq
    }

    mutating func popFirst() -> Entry? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    /// Drops everything waiting, or only what waits for other devices.
    mutating func cancel(exceptDevice keep: UInt32? = nil) {
        if let keep {
            pending.removeAll { $0.device != keep }
        } else {
            pending.removeAll()
        }
    }
}

/// What the device read after one of the writer's operations.
struct VolumeReading: Equatable {
    enum Kind: Equatable {
        /// After writing this target.
        case wrote(Double)
        /// After setting mute.
        case muted(Bool)
        /// After a probe (no write).
        case probe
        /// A synchronous read requested by the main thread (`readNow`).
        case direct
    }

    let device: UInt32
    /// Sequence number of the operation this reading followed; for a
    /// direct read, that of the last operation performed before it.
    let stamp: UInt64
    let kind: Kind
    /// nil when the read failed (the device went away, for example).
    let volume: Double?
    /// nil when not read (after a volume write) or the read failed.
    let muted: Bool?
}

/// Device access the writer performs, injectable for tests. Every function
/// is called on the writer's queue only (or, for `readNow`, inside a sync
/// block on it), never concurrently.
struct VolumeIO {
    var setVolume: (UInt32, Double) -> Void
    var setMuted: (UInt32, Bool) -> Void
    var readVolume: (UInt32) -> Double?
    var readMuted: (UInt32) -> Bool?
}

/// Thread safety: `ops` and `draining` are shared between the caller's
/// thread and the queue and are guarded by `lock`. `lastProcessedSeq` is
/// confined to `queue`. `io`, `deliver` and the queues are immutable.
/// Callers use `submit`, `cancel`, `readNow` and `isIdle` from one thread
/// (main in the app); `readNow` must not be called from `queue` itself or
/// from inside `deliver` on a queue that `queue` waits on.
final class VolumeWriter: @unchecked Sendable {
    private let io: VolumeIO
    private let queue = DispatchQueue(
        label: "io.perimtr.powermate.volume-writer", qos: .userInitiated)
    private let deliveryQueue: DispatchQueue
    private let deliver: (VolumeReading) -> Void

    private let lock = NSLock()
    private var ops = VolumeOpQueue()  // guarded by lock
    private var draining = false  // guarded by lock
    private var lastProcessedSeq: UInt64 = 0  // queue only

    init(io: VolumeIO, deliveryQueue: DispatchQueue = .main,
         deliver: @escaping (VolumeReading) -> Void) {
        self.io = io
        self.deliveryQueue = deliveryQueue
        self.deliver = deliver
    }

    /// Queues an operation and returns at once with its sequence number,
    /// or nil when it was dropped as redundant.
    @discardableResult
    func submit(_ op: VolumeOp, device: UInt32) -> UInt64? {
        lock.lock()
        let seq = ops.submit(op, device: device)
        let start = seq != nil && !draining
        if start { draining = true }
        lock.unlock()
        if start {
            queue.async { self.performNext() }
        }
        return seq
    }

    /// Drops operations that have not started, all of them or only those
    /// for devices other than `keep`.
    func cancel(exceptDevice keep: UInt32? = nil) {
        lock.lock()
        ops.cancel(exceptDevice: keep)
        lock.unlock()
    }

    /// True when nothing is running or waiting.
    var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !draining && ops.pending.isEmpty
    }

    /// Reads the device synchronously, in order with the writer's work: it
    /// waits for the operation in flight (if any) to finish, so the result
    /// is stamped consistently with the readings delivered later. Used to
    /// anchor a new turn, which is rare; never per count.
    func readNow(_ device: UInt32) -> VolumeReading {
        queue.sync {
            VolumeReading(
                device: device, stamp: lastProcessedSeq, kind: .direct,
                volume: io.readVolume(device), muted: io.readMuted(device))
        }
    }

    /// Performs one operation, then yields the queue before the next, so a
    /// `readNow` waits for at most one operation.
    private func performNext() {
        lock.lock()
        guard let entry = ops.popFirst() else {
            draining = false
            lock.unlock()
            return
        }
        lock.unlock()

        let kind: VolumeReading.Kind
        var muted: Bool?
        switch entry.op {
        case .volume(let value):
            io.setVolume(entry.device, value)
            kind = .wrote(value)
        case .mute(let value):
            io.setMuted(entry.device, value)
            kind = .muted(value)
            muted = io.readMuted(entry.device)
        case .probe:
            kind = .probe
            muted = io.readMuted(entry.device)
        }
        let reading = VolumeReading(
            device: entry.device, stamp: entry.seq, kind: kind,
            volume: io.readVolume(entry.device), muted: muted)
        lastProcessedSeq = entry.seq
        let deliver = self.deliver
        deliveryQueue.async { deliver(reading) }
        queue.async { self.performNext() }
    }
}

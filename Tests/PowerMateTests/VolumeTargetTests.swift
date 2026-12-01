import XCTest
@testable import PowerMate

/// A stand-in for an output device that quantizes its volume like the
/// Studio Display XDR Speakers (levels about 0.0128 apart, measured
/// 2026-11-30): every write rounds to the nearest level.
private struct QuantizingDevice {
    static let spacing = 0.0128
    var id: UInt32 = 79
    private(set) var volume: Double

    init(volume: Double, id: UInt32 = 79) {
        self.id = id
        self.volume = 0
        set(volume)
    }

    mutating func set(_ value: Double) {
        let clamped = min(1, max(0, value))
        let level = (clamped / Self.spacing).rounded() * Self.spacing
        // The top of the range is a level of its own.
        volume = abs(1 - clamped) < abs(level - clamped) ? 1 : min(1, level)
    }
}

final class VolumeTargetTests: XCTestCase {
    private var device = QuantizingDevice(volume: 0.40)
    private var target = VolumeTarget()
    private var clock: TimeInterval = 1000
    /// The writer's stamp: one per operation, as VolumeWriter numbers them.
    private var stamp: UInt64 = 0
    private var anchors = 0

    override func setUp() {
        device = QuantizingDevice(volume: 0.40)
        target = VolumeTarget()
        clock = 1000
        stamp = 0
        anchors = 0
    }

    private func nextTarget(_ delta: Double) -> Double {
        target.next(adding: delta, device: device.id, now: clock) {
            anchors += 1
            return (device.volume, stamp)
        }!
    }

    /// One knob count with the write and its read-back completing at once
    /// (a writer that keeps up).
    @discardableResult
    private func turn(_ delta: Double, after gap: TimeInterval = 0.05) -> Double {
        clock += gap
        let value = nextTarget(delta)
        device.set(value)
        stamp += 1
        target.record(readBack: device.volume, device: device.id, stamp: stamp)
        return device.volume
    }

    /// The system notified a change and the writer read the device.
    @discardableResult
    private func probe() -> Bool {
        stamp += 1
        return target.observe(probe: device.volume, device: device.id, stamp: stamp)
    }

    /// The pre-1.9 behavior, for contrast.
    private func oldTurn(_ delta: Double) {
        device.set(device.volume + delta)
    }

    func testOnePercentStepsMoveTwentyPercentNotTwentyFive() {
        let start = device.volume
        for _ in 0..<20 { turn(0.01) }
        XCTAssertEqual(device.volume - start, 0.20, accuracy: QuantizingDevice.spacing / 2)

        // The old read-modify-write moved a whole level per count.
        device = QuantizingDevice(volume: 0.40)
        for _ in 0..<20 { oldTurn(0.01) }
        XCTAssertEqual(device.volume - start, 0.256, accuracy: 0.001)
    }

    func testHalfPercentStepsMoveAndNeverStall() {
        let start = device.volume
        var unchangedRun = 0
        var longestUnchanged = 0
        var changes = 0
        for _ in 0..<40 {
            let before = device.volume
            turn(0.005)
            if device.volume == before {
                unchangedRun += 1
                longestUnchanged = max(longestUnchanged, unchangedRun)
            } else {
                unchangedRun = 0
                changes += 1
            }
        }
        XCTAssertEqual(device.volume - start, 0.20, accuracy: QuantizingDevice.spacing / 2)
        // 0.0128 / 0.005 = 2.56: the level changes every second or third count.
        XCTAssertLessThanOrEqual(longestUnchanged, 2)
        XCTAssertGreaterThanOrEqual(changes, 14)

        // The old read-modify-write never moved at this step.
        device = QuantizingDevice(volume: 0.40)
        for _ in 0..<40 { oldTurn(0.005) }
        XCTAssertEqual(device.volume, start)
    }

    func testReversalReturnsWithinOneLevel() {
        let start = device.volume
        for _ in 0..<20 { turn(0.01) }
        for _ in 0..<20 { turn(-0.01) }
        XCTAssertEqual(device.volume, start, accuracy: QuantizingDevice.spacing + 1e-9)

        for _ in 0..<13 { turn(0.005) }
        for _ in 0..<13 { turn(-0.005) }
        XCTAssertEqual(device.volume, start, accuracy: QuantizingDevice.spacing + 1e-9)

        // Alternating jitter neither drifts nor doubles counts.
        for i in 0..<50 { turn(i % 2 == 0 ? 0.005 : -0.005) }
        XCTAssertEqual(device.volume, start, accuracy: QuantizingDevice.spacing + 1e-9)
    }

    func testClampsAtBothEnds() {
        device = QuantizingDevice(volume: 0.0256)
        for _ in 0..<10 { turn(-0.01) }
        XCTAssertEqual(device.volume, 0)
        XCTAssertEqual(target.target, 0)
        // No hidden negative debt: the first count up is heard.
        turn(0.01)
        XCTAssertEqual(device.volume, QuantizingDevice.spacing, accuracy: 1e-9)

        device = QuantizingDevice(volume: 0.97)
        XCTAssertTrue(probe())  // the system reports the jump
        for _ in 0..<10 { turn(0.01) }
        XCTAssertEqual(device.volume, 1)
        XCTAssertEqual(target.target, 1)
        turn(-0.01)
        XCTAssertLessThan(device.volume, 1)
    }

    func testExternalChangeReanchors() {
        for _ in 0..<5 { turn(0.005) }
        device.set(0.80)  // volume keys or another app
        let external = device.volume
        XCTAssertTrue(probe())
        turn(0.01)
        XCTAssertEqual(target.target!, external + 0.01, accuracy: 1e-9)
    }

    func testProbeAfterOwnWriteIsNotExternal() {
        for _ in 0..<5 { turn(0.005) }
        // The observer fires for our own writes; the probe reads what the
        // last read-back read.
        XCTAssertFalse(probe())
        XCTAssertFalse(probe())
        let before = target.target!
        turn(0.005)
        XCTAssertEqual(target.target!, before + 0.005, accuracy: 1e-9)
        XCTAssertEqual(anchors, 1)
    }

    /// The knob rests for less than the idle timeout, somebody presses a
    /// volume key, and the knob turns again: the probe the key's
    /// notification caused makes the next count start from the new level.
    func testExternalChangeDuringIdleGapReanchors() {
        for _ in 0..<5 { turn(0.01) }
        clock += 0.5
        device.set(0.20)
        XCTAssertTrue(probe())
        let level = device.volume
        turn(0.01, after: 0.5)
        XCTAssertEqual(target.target!, level + 0.01, accuracy: 1e-9)
        XCTAssertEqual(anchors, 2)
    }

    /// Writes coalesced behind a slow device: read-backs arrive late and
    /// describe old targets, probes in between match them. None of that may
    /// re-anchor, drop a count, or drift.
    func testLaggingReadBacksNeitherReanchorNorLoseCounts() {
        let start = device.volume
        var queued: [Double] = []
        for count in 1...60 {
            clock += 0.008
            queued.append(nextTarget(0.005))
            // Every third count the writer finishes one write (the newest
            // queued, the rest skipped) and its read-back is delivered.
            if count % 3 == 0, let newest = queued.last {
                queued.removeAll()
                device.set(newest)
                stamp += 1
                target.record(readBack: device.volume, device: device.id, stamp: stamp)
                // A probe caused by that very write's notification.
                if count % 6 == 0 { XCTAssertFalse(probe()) }
            }
        }
        XCTAssertEqual(anchors, 1)
        XCTAssertEqual(target.target!, start + 60 * 0.005, accuracy: 1e-9)
        // The writer always writes the last target.
        if let last = queued.last { device.set(last) }
        let expected = QuantizingDevice(volume: start + 0.30).volume
        XCTAssertEqual(device.volume, expected, accuracy: 1e-9)
    }

    /// A reading taken before the current anchor but delivered after it is
    /// stale and must not count as an external change.
    func testStaleReadingAfterAnchorIsIgnored() {
        stamp = 10
        turn(0.01)  // anchors at stamp 10, writes, read-back stamp 11
        let anchoredLevel = device.volume
        // A late read-back stamped 5 with a much older level.
        target.record(readBack: 0.1, device: device.id, stamp: 5)
        XCTAssertEqual(target.reading!, anchoredLevel, accuracy: 1e-9)
        XCTAssertFalse(target.observe(probe: 0.1, device: device.id, stamp: 6))
        XCTAssertFalse(probe())
        turn(0.01)
        XCTAssertEqual(anchors, 1)
    }

    func testReadingsForAnotherDeviceAreIgnored() {
        turn(0.01)
        XCTAssertFalse(target.observe(probe: 0.9, device: device.id + 1, stamp: 99))
        turn(0.01)
        XCTAssertEqual(anchors, 1)
    }

    func testIdleReanchors() {
        let level = device.volume
        turn(0.005)
        XCTAssertEqual(device.volume, level)  // half a level: rounds back
        XCTAssertEqual(target.target!, level + 0.005, accuracy: 1e-9)

        // Within the timeout the remainder carries over.
        turn(0.005, after: 1.0)
        XCTAssertEqual(target.target!, level + 0.010, accuracy: 1e-9)

        let settled = device.volume  // the 0.010 target rounded up one level
        XCTAssertEqual(settled, level + QuantizingDevice.spacing, accuracy: 1e-9)

        // After a pause the next count starts from the device again.
        turn(0.005, after: 2.0)
        XCTAssertEqual(target.target!, settled + 0.005, accuracy: 1e-9)
    }

    func testDeviceChangeReanchors() {
        for _ in 0..<3 { turn(0.005) }
        device = QuantizingDevice(volume: 0.60, id: 80)
        let other = device.volume
        turn(0.01)
        XCTAssertEqual(target.target!, other + 0.01, accuracy: 1e-9)
    }

    func testFailedReadBackForgetsTarget() {
        turn(0.005)
        stamp += 1
        target.record(readBack: nil, device: device.id, stamp: stamp)
        XCTAssertNil(target.target)
    }

    func testFailedAnchorFailsAdjustment() {
        let value = target.next(adding: 0.01, device: 1, now: 0) { nil }
        XCTAssertNil(value)
        XCTAssertNil(target.target)
    }
}

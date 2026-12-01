import XCTest
@testable import PowerMate

/// A simulated output device shared between the test (main thread) and
/// the writer's queue: quantizes like the Studio Display XDR Speakers,
/// records every operation, and can hold the first write open or make
/// every write slow.
final class FakeDevice: @unchecked Sendable {
    static let spacing = 0.0128

    private let lock = NSLock()
    private var volumes: [UInt32: Double] = [:]
    private var mutes: [UInt32: Bool] = [:]
    private var log: [String] = []
    private var writeCount = 0

    /// Seconds each volume write blocks, like the real 13 ms median.
    var writeDelay: TimeInterval = 0
    /// When set, the first volume write signals `firstWriteStarted` and
    /// waits for `releaseFirstWrite`.
    var holdFirstWrite = false
    let firstWriteStarted = DispatchSemaphore(value: 0)
    let releaseFirstWrite = DispatchSemaphore(value: 0)

    init(volume: Double = 0.4, muted: Bool = false, id: UInt32 = 79) {
        volumes[id] = Self.quantize(volume)
        mutes[id] = muted
    }

    static func quantize(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        let level = (clamped / spacing).rounded() * spacing
        return abs(1 - clamped) < abs(level - clamped) ? 1 : min(1, level)
    }

    func volume(_ id: UInt32) -> Double? { lock.withLock { volumes[id] } }
    func muted(_ id: UInt32) -> Bool? { lock.withLock { mutes[id] } }
    var operations: [String] { lock.withLock { log } }
    var writes: Int { lock.withLock { writeCount } }
    var writtenValues: [Double] {
        lock.withLock { log.compactMap { $0.hasPrefix("vol ") ? Double($0.dropFirst(4)) : nil } }
    }

    /// A change made by somebody else (volume keys, another app).
    func externalSet(_ value: Double, id: UInt32 = 79) {
        lock.withLock { volumes[id] = Self.quantize(value) }
    }

    func unplug(_ id: UInt32) { lock.withLock { volumes[id] = nil; mutes[id] = nil } }
    func plug(_ id: UInt32, volume: Double) {
        lock.withLock { volumes[id] = Self.quantize(volume); mutes[id] = false }
    }

    var io: VolumeIO {
        VolumeIO(
            setVolume: { [self] id, value in
                let first: Bool = lock.withLock {
                    writeCount += 1
                    log.append("vol \(value)")
                    if volumes[id] != nil { volumes[id] = Self.quantize(value) }
                    return writeCount == 1
                }
                if first && holdFirstWrite {
                    firstWriteStarted.signal()
                    releaseFirstWrite.wait()
                }
                if writeDelay > 0 { Thread.sleep(forTimeInterval: writeDelay) }
            },
            setMuted: { [self] id, muted in
                lock.withLock {
                    log.append("mute \(muted)")
                    if mutes[id] != nil { mutes[id] = muted }
                }
            },
            readVolume: { [self] id in volume(id) },
            readMuted: { [self] id in muted(id) })
    }
}

final class VolumeOpQueueTests: XCTestCase {
    func testVolumeTargetsCoalesceToTheNewest() {
        var queue = VolumeOpQueue()
        for i in 1...10 { _ = queue.submit(.volume(Double(i) / 100), device: 1) }
        XCTAssertEqual(queue.pending.map(\.op), [.volume(0.10)])
        XCTAssertEqual(queue.pending.first?.seq, 10)
    }

    func testMuteKeepsItsPlaceAheadOfTheVolume() {
        var queue = VolumeOpQueue()
        _ = queue.submit(.mute(false), device: 1)
        _ = queue.submit(.volume(0.2), device: 1)
        _ = queue.submit(.volume(0.3), device: 1)
        XCTAssertEqual(queue.pending.map(\.op), [.mute(false), .volume(0.3)])
    }

    func testProbeIsDroppedWhileATargetOrProbeWaits() {
        var queue = VolumeOpQueue()
        XCTAssertNotNil(queue.submit(.probe, device: 1))
        XCTAssertNil(queue.submit(.probe, device: 1))
        _ = queue.submit(.volume(0.2), device: 1)
        XCTAssertNil(queue.submit(.probe, device: 1))
        XCTAssertEqual(queue.pending.map(\.op), [.probe, .volume(0.2)])
    }

    func testAnotherDeviceDropsEverythingPending() {
        var queue = VolumeOpQueue()
        _ = queue.submit(.mute(false), device: 1)
        _ = queue.submit(.volume(0.2), device: 1)
        _ = queue.submit(.volume(0.5), device: 2)
        XCTAssertEqual(queue.pending.map(\.device), [2])
        queue.cancel()
        XCTAssertTrue(queue.pending.isEmpty)
    }
}

final class VolumeWriterTests: XCTestCase {
    func testTargetsDuringOneSlowWriteProduceExactlyTwoWrites() {
        let device = FakeDevice()
        device.holdFirstWrite = true
        var readings: [VolumeReading] = []
        let delivered = expectation(description: "two read-backs")
        delivered.expectedFulfillmentCount = 2
        let writer = VolumeWriter(io: device.io) { reading in
            readings.append(reading)
            delivered.fulfill()
        }
        writer.submit(.volume(0.01), device: 79)
        XCTAssertEqual(device.firstWriteStarted.wait(timeout: .now() + 2), .success)
        for i in 2...50 { writer.submit(.volume(Double(i) / 100), device: 79) }
        device.releaseFirstWrite.signal()
        wait(for: [delivered], timeout: 2)

        XCTAssertEqual(device.writtenValues, [0.01, 0.50])
        // Read-backs in order, the last one for the final target.
        XCTAssertEqual(readings.map(\.kind), [.wrote(0.01), .wrote(0.50)])
        XCTAssertEqual(readings.map(\.stamp), [1, 50])
        XCTAssertEqual(readings.last?.volume, FakeDevice.quantize(0.50))
        settle(writer)
        XCTAssertEqual(device.writes, 2)
    }

    func testReadingsAreDeliveredInOperationOrder() {
        let device = FakeDevice()
        device.writeDelay = 0.003
        var stamps: [UInt64] = []
        let writer = VolumeWriter(io: device.io) { stamps.append($0.stamp) }
        for i in 1...30 {
            writer.submit(i % 4 == 0 ? .mute(false) : .volume(Double(i) / 100), device: 79)
            if i % 3 == 0 { RunLoop.main.run(until: Date() + 0.004) }
        }
        settle(writer)
        XCTAssertFalse(stamps.isEmpty)
        XCTAssertEqual(stamps, stamps.sorted())
        XCTAssertEqual(Set(stamps).count, stamps.count)
        XCTAssertEqual(device.writtenValues.last, 0.30)  // the last target is always written
    }

    func testDeviceChangeDropsPendingTargets() {
        let device = FakeDevice()
        device.plug(80, volume: 0.6)
        device.holdFirstWrite = true
        let writer = VolumeWriter(io: device.io) { _ in }
        writer.submit(.volume(0.11), device: 79)
        XCTAssertEqual(device.firstWriteStarted.wait(timeout: .now() + 2), .success)
        writer.submit(.mute(false), device: 79)
        writer.submit(.volume(0.12), device: 79)
        writer.submit(.volume(0.70), device: 80)
        device.releaseFirstWrite.signal()
        settle(writer)
        XCTAssertEqual(device.operations, ["vol 0.11", "vol 0.7"])
        XCTAssertEqual(device.volume(80), FakeDevice.quantize(0.70))
    }

    func testReadNowWaitsForTheWriteInFlight() {
        let device = FakeDevice()
        device.holdFirstWrite = true
        let writer = VolumeWriter(io: device.io) { _ in }
        writer.submit(.volume(0.8), device: 79)
        XCTAssertEqual(device.firstWriteStarted.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            device.releaseFirstWrite.signal()
        }
        let reading = writer.readNow(79)
        XCTAssertEqual(reading.volume, FakeDevice.quantize(0.8))
        XCTAssertEqual(reading.stamp, 1)
        XCTAssertEqual(reading.kind, .direct)
    }

    func testUnpluggedDeviceDeliversNilReading() {
        let device = FakeDevice()
        var readings: [VolumeReading] = []
        let writer = VolumeWriter(io: device.io) { readings.append($0) }
        device.unplug(79)
        writer.submit(.volume(0.5), device: 79)
        settle(writer)
        XCTAssertEqual(readings.count, 1)
        XCTAssertNil(readings.first?.volume)
    }
}

/// Spins the main run loop until the writer is idle and its deliveries
/// have run.
func settle(_ writer: VolumeWriter, timeout: TimeInterval = 3) {
    let deadline = Date() + timeout
    while !writer.isIdle && Date() < deadline {
        RunLoop.main.run(until: Date() + 0.002)
    }
    RunLoop.main.run(until: Date() + 0.02)
}

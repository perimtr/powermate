import XCTest
@testable import PowerMate

/// The whole main-side pipeline (SystemVolumeController with its
/// VolumeTarget and VolumeWriter) against the simulated device.
final class SystemVolumeControllerTests: XCTestCase {
    private var clock: TimeInterval = 1000
    private var deviceID: UInt32? = 79

    override func setUp() {
        clock = 1000
        deviceID = 79
    }

    private func makeController(_ device: FakeDevice) -> SystemVolumeController {
        SystemVolumeController(
            io: device.io, defaultDevice: { [unowned self] in self.deviceID },
            clock: { [unowned self] in self.clock })
    }

    /// Pumps the main run loop for `seconds` (deliveries arrive there).
    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date() + seconds)
    }

    private func waitIdle(_ device: FakeDevice, _ controller: SystemVolumeController) {
        // The controller's writer is private; poll the device until writes
        // stop changing, then let deliveries run.
        var last = -1
        var stable = 0
        while stable < 5 {
            pump(0.02)
            let now = device.operations.count
            stable = now == last ? stable + 1 : 0
            last = now
        }
    }

    /// The acceptance simulation: 200 one-count adjustments 8 ms apart into
    /// a device whose writes take 15 ms and round to 0.0128 levels.
    func testThroughputTwoHundredCountsAtEightMilliseconds() {
        let device = FakeDevice(volume: 0.30)
        device.writeDelay = 0.015
        let controller = makeController(device)
        let step = 0.002
        var costs: [Double] = []
        var lastTarget = 0.0
        let start = Date()
        for i in 0..<200 {
            clock += 0.008
            let t0 = DispatchTime.now().uptimeNanoseconds
            lastTarget = controller.adjust(by: step)!
            let t1 = DispatchTime.now().uptimeNanoseconds
            costs.append(Double(t1 - t0) / 1e6)
            // Keep the 8 ms cadence, delivering read-backs in between.
            let due = start + 0.008 * Double(i + 1)
            pump(max(0, due.timeIntervalSinceNow))
        }
        waitIdle(device, controller)

        let sorted = costs.sorted()
        let median = sorted[sorted.count / 2]
        let steady = Array(costs.dropFirst())
        let first = costs[0]
        let steadyMax = steady.max()!
        let expected = FakeDevice.quantize(lastTarget)
        print("""
            THROUGHPUT counts=200 spacing=8ms writeDelay=15ms spacing=0.0128
            THROUGHPUT main-side per count: first(anchor)=\(String(format: "%.3f", first)) ms \
            median=\(String(format: "%.4f", median)) ms \
            p99=\(String(format: "%.4f", sorted[197])) ms \
            max(after anchor)=\(String(format: "%.4f", steadyMax)) ms
            THROUGHPUT device writes performed=\(device.writes) (of 200 targets)
            THROUGHPUT final target=\(lastTarget) expected device=\(expected) \
            device=\(device.volume(79)!)
            """)
        XCTAssertLessThan(median, 0.5)
        XCTAssertLessThan(steadyMax, 1.0)
        XCTAssertLessThan(device.writes, 200)
        XCTAssertGreaterThan(device.writes, 50)
        XCTAssertEqual(lastTarget, FakeDevice.quantize(0.30) + 200 * step, accuracy: 1e-9)
        XCTAssertEqual(device.writtenValues.last!, lastTarget, accuracy: 1e-12)
        XCTAssertEqual(device.volume(79)!, expected, accuracy: 1e-12)
    }

    func testTurningWhileMutedUnmutesBeforeTheVolumeWrite() {
        let device = FakeDevice(volume: 0.5, muted: true)
        let controller = makeController(device)
        _ = controller.adjust(by: 0.01)
        _ = controller.adjust(by: 0.01)
        waitIdle(device, controller)
        XCTAssertEqual(device.operations.first, "mute false")
        XCTAssertEqual(device.operations.filter { $0.hasPrefix("mute") }.count, 1)
        XCTAssertEqual(device.muted(79), false)
        XCTAssertEqual(controller.currentState()?.muted, false)
    }

    func testMuteFromElsewhereIsTrackedThroughTheObserver() {
        let device = FakeDevice(volume: 0.5)
        let controller = makeController(device)
        _ = controller.adjust(by: 0.01)
        waitIdle(device, controller)
        // Somebody mutes; the system notifies.
        device.io.setMuted(79, true)
        controller.audioDidChange()
        waitIdle(device, controller)
        XCTAssertEqual(controller.currentState()?.muted, true)
        clock += 0.1
        _ = controller.adjust(by: 0.01)
        waitIdle(device, controller)
        XCTAssertEqual(device.muted(79), false)
    }

    func testOwnWritesAreNotExternalButARealChangeIs() {
        let device = FakeDevice(volume: 0.5)
        device.writeDelay = 0.005
        let controller = makeController(device)
        var settled: [Double] = []
        controller.onSettled = { settled.append($0) }
        for _ in 0..<20 {
            clock += 0.008
            _ = controller.adjust(by: 0.005)
            controller.audioDidChange()  // our own write's notification
            pump(0.008)
        }
        waitIdle(device, controller)
        let base = FakeDevice.quantize(0.5)
        XCTAssertEqual(device.volume(79)!, FakeDevice.quantize(base + 0.1), accuracy: 1e-12)
        // Settled feedback only ever shows real device levels (here the
        // writer keeps up, so most counts' read-backs are the latest).
        XCTAssertFalse(settled.isEmpty)
        for value in settled { XCTAssertEqual(value, FakeDevice.quantize(value), accuracy: 1e-12) }

        // Within the idle timeout somebody sets 0.2; the next count must
        // start from there, not from our old target.
        clock += 0.5
        device.externalSet(0.2)
        controller.audioDidChange()
        waitIdle(device, controller)
        clock += 0.1
        let next = controller.adjust(by: 0.01)!
        XCTAssertEqual(next, FakeDevice.quantize(0.2) + 0.01, accuracy: 1e-9)
    }

    func testToggleMuteGoesThroughTheWriterAfterQueuedWrites() {
        let device = FakeDevice(volume: 0.5)
        device.writeDelay = 0.01
        let controller = makeController(device)
        _ = controller.adjust(by: 0.01)
        _ = controller.adjust(by: 0.01)
        let result = controller.toggleMute()
        XCTAssertEqual(result?.muted, true)
        waitIdle(device, controller)
        XCTAssertEqual(device.operations.last, "mute true")
        XCTAssertEqual(device.muted(79), true)
        XCTAssertEqual(controller.currentState()?.muted, true)
    }

    func testDefaultDeviceChangeDropsWritesForTheOldOne() {
        let device = FakeDevice(volume: 0.5)
        device.plug(80, volume: 0.3)
        device.holdFirstWrite = true
        let controller = makeController(device)
        _ = controller.adjust(by: 0.01)  // in flight, held
        XCTAssertEqual(device.firstWriteStarted.wait(timeout: .now() + 2), .success)
        clock += 0.008
        _ = controller.adjust(by: 0.01)  // pending for 79
        deviceID = 80
        controller.audioDidChange()  // device switched
        device.releaseFirstWrite.signal()
        waitIdle(device, controller)
        XCTAssertEqual(device.writes, 1)
        clock += 0.008
        let next = controller.adjust(by: 0.01)!
        XCTAssertEqual(next, FakeDevice.quantize(0.3) + 0.01, accuracy: 1e-9)
    }

    func testUnpluggedDeviceReanchorsOnTheNextCount() {
        let device = FakeDevice(volume: 0.5)
        let controller = makeController(device)
        _ = controller.adjust(by: 0.01)
        waitIdle(device, controller)
        device.unplug(79)
        clock += 0.01
        _ = controller.adjust(by: 0.01)  // write fails, read-back nil
        waitIdle(device, controller)
        clock += 0.01
        XCTAssertNil(controller.adjust(by: 0.01))  // anchor read fails: n/a
    }
}

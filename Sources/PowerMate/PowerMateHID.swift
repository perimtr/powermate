import Foundation
import IOKit
import IOKit.hid

/// Talks to the Griffin PowerMate USB knob (vendor 0x077D, product 0x0410) via
/// the IOKit HID Manager. Reports arrive as raw input reports whose layout is
/// known from the Linux kernel driver (drivers/input/misc/powermate.c):
///   byte 0, bit 0 - button state
///   byte 1        - signed rotation delta since the last report
final class PowerMateHID {
    static let vendorID = 0x077D
    static let productID = 0x0410

    /// kIOReturnNotPermitted - the C macro doesn't import into Swift.
    private static let notPermitted = IOReturn(bitPattern: 0xE00002E2)

    /// Hold this long without rotating and the long-press action fires.
    private static let longPressDelay: TimeInterval = 0.5
    /// Second click within this window makes a double-click.
    private static let doubleClickWindow: TimeInterval = 0.35
    /// Rotation counts per press-and-turn step (~1/5 turn between steps).
    private static let pressedTurnChunk = 5

    var onConnect: ((IOHIDDevice) -> Void)?
    var onDisconnect: (() -> Void)?
    /// Rotation delta; positive = clockwise. Magnitude grows when spun fast.
    var onRotate: ((Int) -> Void)?
    /// Button released quickly with no rotation (fires after the double-click
    /// window when double-click is enabled).
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    /// Button held ≥ longPressDelay without rotation; fires at the threshold.
    var onLongPress: (() -> Void)?
    /// One step of rotate-while-pressed; argument is +1 (clockwise) or -1.
    var onPressedRotate: ((Int) -> Void)?
    var onPermissionDenied: (() -> Void)?

    /// When false, clicks fire immediately instead of waiting out the
    /// double-click window. Set by the app when no double-click action is bound.
    var doubleClickEnabled = true

    private(set) var device: IOHIDDevice?
    /// True when the device was opened with exclusive access (seized), which
    /// detaches it from the system's event stack.
    private(set) var seized = false
    /// Held aside while the device is closed for display sleep.
    private var releasedDevice: IOHIDDevice?
    /// While true, newly matched devices are noted but not opened: closing a
    /// seized device makes the HID system re-publish it, which would
    /// otherwise re-trigger our own matching callback and instantly undo the
    /// release.
    private var displaySleeping = false
    private var manager: IOHIDManager?
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var buttonIsDown = false
    private var rotatedWhileDown = false
    private var longPressFired = false
    private var longPressTimer: Timer?
    private var pendingClickTimer: Timer?
    private var pressedRotationAccum = 0

    func start() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager

        let matching: [String: Any] = [
            kIOHIDVendorIDKey: Self.vendorID,
            kIOHIDProductIDKey: Self.productID,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            Unmanaged<PowerMateHID>.fromOpaque(context!).takeUnretainedValue().deviceMatched(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            Unmanaged<PowerMateHID>.fromOpaque(context!).takeUnretainedValue().deviceRemoved(device)
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result == Self.notPermitted {
            onPermissionDenied?()
        } else if result != kIOReturnSuccess {
            logger.error("IOHIDManagerOpen failed: \(result, privacy: .public)")
        }
    }

    private func deviceMatched(_ device: IOHIDDevice) {
        guard self.device == nil else { return }
        if displaySleeping {
            releasedDevice = device  // note it for wake; keep it closed for now
            return
        }
        releasedDevice = nil  // a fresh match supersedes any released device

        // Seize the device so its reports stop reaching the system event
        // stack. The PowerMate enumerates as a consumer-control device, and
        // macOS treats every report it emits - including LED-state echoes and
        // electrical noise - as user activity, which keeps the display awake.
        // Seized, only this app sees the reports; AppDelegate re-declares
        // user activity explicitly for genuine gestures.
        var openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if openResult == kIOReturnSuccess {
            seized = true
            logger.info("Device seized - system no longer sees knob events")
        } else if openResult != Self.notPermitted {
            seized = false
            logger.error("Seize failed (\(openResult, privacy: .public)); using shared open")
            openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        if openResult == Self.notPermitted {
            logger.error("HID device open not permitted - Input Monitoring access needed")
            onPermissionDenied?()
            return
        }

        self.device = device
        buttonIsDown = false
        rotatedWhileDown = false

        // The timestamp variant hands over when the report arrived (mach
        // absolute time), so the log can show how long it waited for the
        // main thread before being handled.
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(
            device, reportBuffer, 64, { context, _, _, _, _, report, length, timeStamp in
                Unmanaged<PowerMateHID>.fromOpaque(context!).takeUnretainedValue()
                    .handleReport(report, length: length, timeStamp: timeStamp)
            }, context)

        logger.info("PowerMate connected")
        onConnect?(device)
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        if let released = releasedDevice, CFEqual(released, device) {
            releasedDevice = nil  // unplugged while released for display sleep
            return
        }
        guard let current = self.device, CFEqual(current, device) else { return }
        self.device = nil
        logger.info("PowerMate disconnected")
        onDisconnect?()
    }

    /// Closes the device so it can suspend on the USB bus. An open client
    /// keeps the device active, and the kernel holds a USB assertion for
    /// active external devices that blocks system idle sleep. While released,
    /// the system event service reattaches - so physically touching the knob
    /// wakes the display, after which the app re-seizes the device.
    func releaseForDisplaySleep() {
        displaySleeping = true
        guard let device else { return }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        releasedDevice = device
        self.device = nil
        seized = false
        logger.info("Device released so it can suspend (display asleep)")
        onDisconnect?()
    }

    func reacquireAfterDisplayWake() {
        displaySleeping = false
        guard device == nil, let released = releasedDevice else { return }
        releasedDevice = nil
        deviceMatched(released)
    }

    /// Close the device and reopen it with seize, without a USB bus reset:
    /// the gentle cure for the stuck activity wedge (AGENTS.md, item 7).
    /// Closing a seized device makes the HID system re-publish it, so the
    /// matching callback normally reopens the fresh object within a second;
    /// if nothing is re-published, the old object is reopened instead.
    func reseize() {
        guard !displaySleeping, let device else { return }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        releasedDevice = device
        self.device = nil
        seized = false
        logger.notice("Device released for re-seize")
        onDisconnect?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.device == nil, let released = self.releasedDevice else { return }
            self.releasedDevice = nil
            self.deviceMatched(released)
        }
    }

    /// mach_absolute_time ticks to nanoseconds: numer / denom.
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Milliseconds from the report's timestamp (mach absolute time) until
    /// now, or -1 when the timestamp is missing or in the future.
    private static func latencyMilliseconds(since timeStamp: UInt64) -> Double {
        let now = mach_absolute_time()
        guard timeStamp != 0, now >= timeStamp else { return -1 }
        let nanos = Double(now - timeStamp) * Double(timebase.numer) / Double(timebase.denom)
        return nanos / 1_000_000
    }

    private func handleReport(
        _ report: UnsafeMutablePointer<UInt8>, length: CFIndex, timeStamp: UInt64
    ) {
        let latency = Self.latencyMilliseconds(since: timeStamp)
        guard length >= 2 else { return }
        let pressed = report[0] & 0x01 != 0
        let delta = Int(Int8(bitPattern: report[1]))
        // Info level, not debug: macOS 26 never surfaces this process's
        // debug-level messages in log stream, and these lines are the only
        // view into what the knob sends. Bytes 2+ echo LED state when the
        // report carries them. lat is how long the report waited between
        // its arrival timestamp and this handler (main thread backlog).
        let echo = (2..<length).map { String(format: "%02x", report[$0]) }.joined()
        let lat = String(format: "%.1f", latency)
        logger.info("report btn=\(report[0], privacy: .public) delta=\(delta, privacy: .public) echo=\(echo, privacy: .public) lat=\(lat, privacy: .public)ms")

        if delta != 0 {
            if buttonIsDown {
                if !rotatedWhileDown {
                    rotatedWhileDown = true
                    longPressTimer?.invalidate()
                }
                handlePressedRotation(delta)
            } else {
                onRotate?(delta)
            }
        }

        if pressed != buttonIsDown {
            buttonIsDown = pressed
            if pressed {
                buttonWentDown()
            } else {
                buttonWentUp()
            }
        }
    }

    private func buttonWentDown() {
        rotatedWhileDown = false
        longPressFired = false
        pressedRotationAccum = 0
        longPressTimer?.invalidate()
        longPressTimer = Timer.scheduledTimer(
            withTimeInterval: Self.longPressDelay, repeats: false
        ) { [weak self] _ in
            guard let self, self.buttonIsDown, !self.rotatedWhileDown else { return }
            self.longPressFired = true
            self.onLongPress?()
        }
    }

    private func buttonWentUp() {
        longPressTimer?.invalidate()
        guard !rotatedWhileDown, !longPressFired else { return }

        if pendingClickTimer != nil {
            pendingClickTimer?.invalidate()
            pendingClickTimer = nil
            onDoubleClick?()
        } else if doubleClickEnabled {
            pendingClickTimer = Timer.scheduledTimer(
                withTimeInterval: Self.doubleClickWindow, repeats: false
            ) { [weak self] _ in
                self?.pendingClickTimer = nil
                self?.onClick?()
            }
        } else {
            onClick?()
        }
    }

    private func handlePressedRotation(_ delta: Int) {
        pressedRotationAccum += delta
        while pressedRotationAccum >= Self.pressedTurnChunk {
            pressedRotationAccum -= Self.pressedTurnChunk
            onPressedRotate?(1)
        }
        while pressedRotationAccum <= -Self.pressedTurnChunk {
            pressedRotationAccum += Self.pressedTurnChunk
            onPressedRotate?(-1)
        }
    }

    deinit {
        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        reportBuffer.deallocate()
    }
}

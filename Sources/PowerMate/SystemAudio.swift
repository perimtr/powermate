import CoreAudio
import Foundation

/// System output volume/mute via CoreAudio - needs no special permissions and
/// works with the default output device, following it when the user switches.
enum SystemAudio {
    /// Elements to try, in order: the main (master) element, then stereo channels.
    fileprivate static let elements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]

    // Software-mute fallback for output devices without a hardware mute
    // control. Guarded by softwareMuteLock: since 1.9 setMuted runs on the
    // VolumeWriter queue while isMuted is also called from the main thread.
    private static let softwareMuteLock = NSLock()
    private static var softwareMuted = false
    private static var restoreVolume: Float32 = 0.5

    static func defaultOutputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
    }

    // MARK: - Volume

    static func volume(of device: AudioDeviceID) -> Float32? {
        for element in elements {
            var addr = address(kAudioDevicePropertyVolumeScalar, element: element)
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr {
                return value
            }
        }
        return nil
    }

    static func setVolume(_ volume: Float32, of device: AudioDeviceID) {
        var value = min(1, max(0, volume))
        for element in elements {
            var addr = address(kAudioDevicePropertyVolumeScalar, element: element)
            var settable = DarwinBoolean(false)
            guard AudioObjectHasProperty(device, &addr),
                  AudioObjectIsPropertySettable(device, &addr, &settable) == noErr,
                  settable.boolValue
            else { continue }
            let status = AudioObjectSetPropertyData(
                device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
            // Setting the main element covers all channels; stop there.
            if status == noErr && element == kAudioObjectPropertyElementMain { return }
        }
    }

    // MARK: - Mute

    static func isMuted(_ device: AudioDeviceID) -> Bool {
        if let hardware = hardwareMute(device) { return hardware }
        return withSoftwareMute { muted, _ in muted }
    }

    /// Safe from any thread, but calls for one device should come from one
    /// queue (the app sends them all through VolumeWriter).
    static func setMuted(_ muted: Bool, of device: AudioDeviceID) {
        if setHardwareMute(muted, device) {
            withSoftwareMute { flag, _ in flag = false }
            return
        }
        if muted {
            let restore = volume(of: device) ?? 0.5
            setVolume(0, of: device)
            withSoftwareMute { flag, volume in
                volume = restore
                flag = true
            }
        } else {
            let restore: Float32? = withSoftwareMute { flag, volume in
                defer { flag = false }
                return flag ? volume : nil
            }
            if let restore { setVolume(restore, of: device) }
        }
    }

    @discardableResult
    private static func withSoftwareMute<T>(
        _ body: (inout Bool, inout Float32) -> T
    ) -> T {
        softwareMuteLock.lock()
        defer { softwareMuteLock.unlock() }
        return body(&softwareMuted, &restoreVolume)
    }

    private static func hardwareMute(_ device: AudioDeviceID) -> Bool? {
        for element in elements {
            var addr = address(kAudioDevicePropertyMute, element: element)
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var value = UInt32(0)
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr {
                return value != 0
            }
        }
        return nil
    }

    // MARK: - Output devices

    /// UID prefix of the private aggregate devices the Frontmost App Volume
    /// engines create (AppVolume.swift). A private aggregate is hidden from
    /// other processes but fully visible to this one, so the output list has
    /// to leave them out: cycling onto one would route the system through
    /// the app's own gain stage.
    static let appVolumeAggregateUIDPrefix = "io.perimtr.powermate.appvolume."

    /// Every device that can play audio, sorted by name so cycling through
    /// them is deterministic. The app's own app-volume aggregates are
    /// excluded.
    static func outputDevices() -> [(id: AudioDeviceID, name: String)] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
            size > 0
        else { return [] }
        var ids = [AudioDeviceID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.filter { hasOutputStreams($0) && !isAppVolumeAggregate($0) }
            .compactMap { id in name(of: id).map { (id: id, name: $0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func hasOutputStreams(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr
            && size > 0
    }

    private static func isAppVolumeAggregate(_ device: AudioDeviceID) -> Bool {
        uid(of: device)?.hasPrefix(appVolumeAggregateUIDPrefix) ?? false
    }

    static func name(of device: AudioDeviceID) -> String? {
        stringProperty(kAudioObjectPropertyName, of: device)
    }

    static func uid(of device: AudioDeviceID) -> String? {
        stringProperty(kAudioDevicePropertyDeviceUID, of: device)
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector, of device: AudioDeviceID
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    @discardableResult
    static func setDefaultOutputDevice(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = device
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    private static func setHardwareMute(_ muted: Bool, _ device: AudioDeviceID) -> Bool {
        var succeeded = false
        for element in elements {
            var addr = address(kAudioDevicePropertyMute, element: element)
            var settable = DarwinBoolean(false)
            guard AudioObjectHasProperty(device, &addr),
                  AudioObjectIsPropertySettable(device, &addr, &settable) == noErr,
                  settable.boolValue
            else { continue }
            var value: UInt32 = muted ? 1 : 0
            let status = AudioObjectSetPropertyData(
                device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            if status == noErr {
                succeeded = true
                if element == kAudioObjectPropertyElementMain { break }
            }
        }
        return succeeded
    }
}

extension VolumeIO {
    /// The real device access behind VolumeWriter.
    static let system = VolumeIO(
        setVolume: { device, value in SystemAudio.setVolume(Float32(value), of: device) },
        setMuted: { device, muted in SystemAudio.setMuted(muted, of: device) },
        readVolume: { device in SystemAudio.volume(of: device).map(Double.init) },
        readMuted: { device in SystemAudio.isMuted(device) })
}

/// Watches the default output device and its volume/mute so the app can
/// react to changes made anywhere (keyboard volume keys, other apps, the
/// menu bar sound slider), not only to its own knob actions. Listeners are
/// re-attached whenever the default device itself changes.
final class SystemAudioObserver {
    /// Called on the main queue after any volume, mute, or device change.
    /// The app's own writes trigger it too (one call per changed element).
    var onChange: (() -> Void)?

    /// The default output device as of the last device-change notification,
    /// so callers need not query CoreAudio for it on every knob count.
    /// Main thread only, like every member here.
    var device: AudioDeviceID? {
        observedDevice == kAudioObjectUnknown ? nil : observedDevice
    }

    private var observedDevice = AudioDeviceID(kAudioObjectUnknown)
    private var observedAddresses: [AudioObjectPropertyAddress] = []
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var valueListener: AudioObjectPropertyListenerBlock?

    func start() {
        deviceListener = { [weak self] _, _ in
            self?.attachToDefaultDevice()
            self?.onChange?()
        }
        valueListener = { [weak self] _, _ in
            self?.onChange?()
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, deviceListener!)
        attachToDefaultDevice()
    }

    private func attachToDefaultDevice() {
        guard let valueListener else { return }
        if observedDevice != kAudioObjectUnknown {
            for var address in observedAddresses {
                AudioObjectRemovePropertyListenerBlock(
                    observedDevice, &address, .main, valueListener)
            }
            observedAddresses.removeAll()
            observedDevice = AudioDeviceID(kAudioObjectUnknown)
        }
        guard let device = SystemAudio.defaultOutputDevice() else { return }
        observedDevice = device
        for selector in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
            for element in SystemAudio.elements {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioDevicePropertyScopeOutput,
                    mElement: element)
                guard AudioObjectHasProperty(device, &address),
                      AudioObjectAddPropertyListenerBlock(
                          device, &address, .main, valueListener) == noErr
                else { continue }
                observedAddresses.append(address)
            }
        }
    }
}

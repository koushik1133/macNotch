import AppKit
import CoreAudio

/// Which level a volume key goes to. Pure, so it can be tested.
enum VolumeKeyMath {
    /// A level SparkV asked for, newest last in `VolumeKeyTap.recent`.
    struct Write: Equatable, Sendable {
        var level: Float
        /// Seconds since it was asked for.
        var age: TimeInterval
    }

    /// How long a wired output may lag behind a write.
    static let settle: TimeInterval = 0.25
    /// Bluetooth outputs report old levels for seconds after a write.
    static let bluetoothSettle: TimeInterval = 3

    /// The next level for a press.
    ///
    /// Held keys step from the level last asked for, since the device reports
    /// it late. Something else may have changed the volume since (Control
    /// Center, macOS, another app), so that level is dropped as soon as it
    /// can't be trusted. On wired outputs "down" never ends above, and "up"
    /// never below, what the device reports.
    static func next(current: Float, recent: [Write], isBluetooth: Bool, step: Float, up: Bool) -> Float {
        let life = isBluetooth ? bluetoothSettle : settle
        let live = recent.filter { $0.age < life }
        guard let target = live.last?.level else {
            return HUDStepMath.stepped(current, step: step, up: up)
        }
        if isBluetooth {
            // A level SparkV never asked for came from somewhere else.
            let isOurs = live.contains { abs($0.level - current) < 0.02 }
            return HUDStepMath.stepped(isOurs ? target : current, step: step, up: up)
        }
        let level = HUDStepMath.stepped(target, step: step, up: up)
        return up ? max(level, current) : min(level, current)
    }
}

/// Catches the volume and mute keys on a thread of its own.
///
/// macOS waits about a second for an event tap, then handles the key itself.
/// On the main thread a busy moment was enough for that: macOS and SparkV both
/// changed the volume, and it could rise while being lowered. Here a key is
/// taken at once and applied on a serial queue, whatever the main thread does.
///
/// `tap`, `runLoop` and `wanted` are guarded by `lock`; the levels are only
/// touched on `queue`.
final class VolumeKeyTap: @unchecked Sendable {
    struct Config: Equatable, Sendable {
        /// SparkV draws a volume HUD; false leaves the keys to macOS.
        var showsFeedback = true
        var divisions = HUDStepMath.defaultDivisions
    }

    private let lock = NSLock()
    private var config = Config()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var wanted = false

    private let queue = DispatchQueue(label: "com.sparkv.volume-keys", qos: .userInteractive)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var isBluetooth = false
    private var recent: [(level: Float, at: Date)] = []
    private var pending: Float?
    private var writeScheduled = false
    private var lastWrite = Date.distantPast
    /// Key repeat is about 30 Hz; only the latest level goes to the device.
    private static let writeInterval: TimeInterval = 0.12

    /// Called on the main actor after a key was handled.
    private let onHandled: @MainActor @Sendable (Int) -> Void

    /// A key was left to macOS because the copied setting said so.
    private let onDeclined: @MainActor @Sendable () -> Void

    init(onHandled: @escaping @MainActor @Sendable (Int) -> Void,
         onDeclined: @escaping @MainActor @Sendable () -> Void = {}) {
        self.onDeclined = onDeclined
        self.onHandled = onHandled
    }

    func update(_ new: Config) {
        lock.withLock { config = new }
    }

    /// Needs Accessibility; the caller checks.
    func start() {
        let alreadyWanted = lock.withLock { () -> Bool in
            defer { wanted = true }
            return wanted
        }
        guard !alreadyWanted else { return }
        let thread = Thread { [self] in run() }
        thread.name = "SparkV volume keys"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        let (oldTap, oldLoop) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            defer { wanted = false; tap = nil; runLoop = nil }
            return (tap, runLoop)
        }
        if let oldTap {
            CGEvent.tapEnable(tap: oldTap, enable: false)
            CFMachPortInvalidate(oldTap)
        }
        if let oldLoop { CFRunLoopStop(oldLoop) }
    }

    private func run() {
        let mask = CGEventMask(1) << CGEventMask(NSEvent.EventType.systemDefined.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: volumeKeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            AppLog.log("HUD: volume key tap unavailable")
            lock.withLock { wanted = false }
            return
        }
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
        let proceed = lock.withLock { () -> Bool in
            guard wanted, tap == nil else { return false }
            tap = port
            runLoop = loop
            return true
        }
        guard proceed else {
            CFMachPortInvalidate(port)
            return
        }
        CGEvent.tapEnable(tap: port, enable: true)
        // Ends when stop() invalidates the port (its source goes with it).
        CFRunLoopRun()
    }

    fileprivate func reenable() {
        if let port = lock.withLock({ tap }) { CGEvent.tapEnable(tap: port, enable: true) }
    }

    /// Tap thread. True when the key is SparkV's and must be swallowed.
    fileprivate func handle(subtype: Int16, data1: Int, flags: NSEvent.ModifierFlags) -> Bool {
        guard let key = SystemKeyEvent(subtype: subtype, data1: data1),
              [SystemKeyEvent.soundUp, SystemKeyEvent.soundDown, SystemKeyEvent.mute].contains(key.keyCode) else { return false }
        let config = lock.withLock { self.config }
        if !config.showsFeedback, key.isKeyDown, !key.isRepeat {
            // The copy may be stale (it also depends on which display the
            // pointer is on): have it read again for the next press.
            let onDeclined = onDeclined
            Task { @MainActor in onDeclined() }
        }
        guard config.showsFeedback,
              let step = SystemKeyInterceptor.step(for: key.keyCode, flags: flags, divisions: config.divisions),
              let device = HUDVolumeControl.defaultOutput() else { return false }
        if key.keyCode == SystemKeyEvent.mute {
            // Without a mute control macOS knows best (it may hide the key).
            guard HUDVolumeControl.hasMute(device) else { return false }
            if key.isKeyDown, !key.isRepeat {
                queue.async { [self] in
                    // A level still waiting to be written would unmute right
                    // after this toggle: write it first.
                    writePending()
                    HUDVolumeControl.setMuted(device, !HUDVolumeControl.isMuted(device))
                    report(key.keyCode)
                }
            }
            return true
        }
        // HDMI, AirPlay: no volume control, the key stays macOS's.
        guard HUDVolumeControl.canSetVolume(device), HUDVolumeControl.volume(device) != nil else { return false }
        if key.isKeyDown {
            queue.async { [self] in press(up: key.keyCode == SystemKeyEvent.soundUp, step: step, on: device, keyCode: key.keyCode) }
        }
        return true
    }

    // MARK: - On `queue`

    private func press(up: Bool, step: Float, on newDevice: AudioObjectID, keyCode: Int) {
        if newDevice != device {
            device = newDevice
            isBluetooth = Self.isBluetooth(newDevice)
            recent = []
            pending = nil
        }
        guard let current = HUDVolumeControl.volume(device) else { return }
        let now = Date()
        recent.removeAll { now.timeIntervalSince($0.at) > VolumeKeyMath.bluetoothSettle }
        // The level before the first press counts as known: Bluetooth keeps
        // reporting it for a while.
        if recent.isEmpty { recent.append((current, now)) }
        let level = VolumeKeyMath.next(
            current: current,
            recent: recent.map { .init(level: $0.level, age: now.timeIntervalSince($0.at)) },
            isBluetooth: isBluetooth, step: step, up: up
        )
        recent.append((level, now))
        pending = level
        let wait = Self.writeInterval - now.timeIntervalSince(lastWrite)
        if wait <= 0 {
            writePending()
        } else if !writeScheduled {
            writeScheduled = true
            queue.asyncAfter(deadline: .now() + wait) { [self] in
                writeScheduled = false
                writePending()
            }
        }
        report(keyCode)
    }

    private func writePending() {
        guard let level = pending else { return }
        pending = nil
        lastWrite = Date()
        // Either volume key unmutes, like macOS, except on the way to 0 %.
        if level > 0, HUDVolumeControl.isMuted(device) { HUDVolumeControl.setMuted(device, false) }
        HUDVolumeControl.setVolume(device, level)
    }

    private func report(_ keyCode: Int) {
        let onHandled = onHandled
        Task { @MainActor in onHandled(keyCode) }
    }

    private static func isBluetooth(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return false }
        return value == kAudioDeviceTransportTypeBluetooth || value == kAudioDeviceTransportTypeBluetoothLE
    }
}

/// C callback for the volume tap; runs on its own thread.
private func volumeKeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<VolumeKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        tap.reenable()
        return Unmanaged.passUnretained(event)
    }
    guard let key = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
    return tap.handle(subtype: key.subtype.rawValue, data1: key.data1, flags: key.modifierFlags) ? nil : Unmanaged.passUnretained(event)
}

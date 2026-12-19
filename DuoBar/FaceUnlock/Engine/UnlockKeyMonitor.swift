import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import os

/// Listens for the configured unlock shortcut while the lock-screen tab is shown.
///
/// Measured on macOS 27.3: while the screen is locked neither `IOHIDManager`
/// callbacks nor `CGEventSource.keyState` deliver keyboard state (Secure Event
/// Input), but WindowServer's key-down counters keep updating. Three detectors
/// run together:
///
/// * key-press fallback — `CGEventSource.secondsSinceLastEventType(.keyDown)`
///   and `counterForEventType(.keyDown)`: a fresh press after a quiet second
///   counts as the shortcut (the same fallback Glance uses for Space). Needs
///   no permission. It cannot say *which* key went down, so it stays quiet
///   when one of the exact detectors is alive.
/// * key-state poll — `CGEventSource.keyState` + `flagsState` for the exact
///   combo wherever the system exposes key state.
/// * raw IOKit HID (`IOHIDManager`) when Input Monitoring is granted.
///
/// Either detector fires `onShortcut` once per press. Only the shortcut key and
/// the fact that a key went down are looked at; nothing is recorded.
@MainActor
final class UnlockKeyMonitor {
    var onShortcut: (() -> Void)?

    private static let usagePageKeyboard: UInt32 = 0x07
    private static let pollInterval: TimeInterval = 0.04
    /// Only a press after this much keyboard silence counts as a shortcut, so
    /// typing the password does not restart a scan on every key.
    private static let freshPressIdleGap: CFTimeInterval = 1.0
    /// Wait this long for an exact detector to claim the press first.
    private static let fallbackConfirmationDelay: Duration = .milliseconds(160)
    private static let logger = Logger(subsystem: FaceUnlock.logSubsystem, category: "UnlockKey")

    private var manager: IOHIDManager?
    private var shortcut: UnlockShortcut = .standard
    private var held: Set<UInt32> = []
    private var pollTimer: Timer?
    private var activity: NSObjectProtocol?
    private var pollFired = false
    private var lastKeyDownAge: CFTimeInterval = 0
    private var lastKeyDownCounter: UInt32 = 0
    private var counterAtStart: UInt32 = 0
    private var pressesSeen = 0
    private var lastExactFire: ContinuousClock.Instant?
    private var lastHIDActivity: ContinuousClock.Instant?
    private var fallbackTask: Task<Void, Never>?
    // Diagnostics, logged on stop: which detector heard anything this lock.
    private var hidKeyDowns = 0
    private var keyStateHits = 0
    private var fallbackFires = 0
    private var flagsSeen: CGEventFlags = []

    /// True between a successful `start(shortcut:)` and `stop()`.
    var isRunning: Bool { pollTimer != nil }

    /// Input Monitoring, which IOKit needs to see keys on the lock screen.
    static var isAllowed: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    /// Shows macOS's prompt; call from the app UI, never from the lock screen.
    @discardableResult
    static func requestAccess() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    func start(shortcut: UnlockShortcut) {
        guard !isRunning, shortcut.isValid else { return }
        self.shortcut = shortcut
        held.removeAll()
        pollFired = false
        lastExactFire = nil
        lastHIDActivity = nil
        hidKeyDowns = 0
        keyStateHits = 0
        fallbackFires = 0
        flagsSeen = []
        lastKeyDownAge = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        lastKeyDownCounter = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
        counterAtStart = lastKeyDownCounter
        pressesSeen = 0
        // App Nap must not stretch the poll timer while the app sits behind
        // the lock screen.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "Lock-screen shortcut listening"
        )
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        Self.logger.notice("Listening for \(shortcut.display, privacy: .public) on the lock screen")
        startHIDMonitor()
    }

    func stop() {
        guard isRunning else { return }
        pollTimer?.invalidate()
        pollTimer = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
        held.removeAll()
        pollFired = false
        let counted = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) &- counterAtStart
        Self.logger.notice("Shortcut monitor stopped; system counted \(counted) key press(es), HID heard \(self.hidKeyDowns), keyState hits \(self.keyStateHits), fallback fires \(self.fallbackFires), flags seen \"\(Self.describe(self.flagsSeen), privacy: .public)\"")
    }

    // MARK: - Poll: key-state combo and key-down counter fallback

    private func poll() {
        let age = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let counter = CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
        let keyDown = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(shortcut.keyCode))
        let flags = CGEventSource.flagsState(.hidSystemState)
        flagsSeen.formUnion(flags)

        if keyDown {
            keyStateHits += 1
            if !pollFired, shortcut.matches(keyDown: true, flags: flags) {
                pollFired = true
                fire("key-state poll")
            }
        } else {
            pollFired = false
        }

        // A fresh key-down: the first press after the tab appeared always
        // counts (the screen may have just been locked with ⌃⌘Q), later ones
        // only after a quiet second — so typing the password does not restart
        // the scan on every key.
        if counter != lastKeyDownCounter {
            pressesSeen += 1
            if pressesSeen == 1 || lastKeyDownAge >= Self.freshPressIdleGap {
                scheduleFallback()
            }
        }
        lastKeyDownCounter = counter
        lastKeyDownAge = age
    }

    private func scheduleFallback() {
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fallbackConfirmationDelay)
            guard !Task.isCancelled, let self, self.isRunning else { return }
            // An exact detector is alive: it either handled the press itself or
            // saw that it was some other key.
            if self.keyStateHits > 0 { return }
            let now = ContinuousClock.now
            if let fired = self.lastExactFire, now - fired < .milliseconds(400) { return }
            if let heard = self.lastHIDActivity, now - heard < .milliseconds(400) { return }
            self.fallbackFires += 1
            self.fire("key-press fallback")
        }
    }

    // MARK: - Raw HID reads (Input Monitoring)

    private func startHIDMonitor() {
        guard Self.isAllowed else {
            Self.logger.notice("Input Monitoring is off; the shortcut relies on the poll")
            return
        }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Physical keyboards only (Generic Desktop page, Keyboard usage).
        let match: [String: Int] = [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x06]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { context, _, _, value in
            guard let context else { return }
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == UnlockKeyMonitor.usagePageKeyboard else { return }
            let usage = IOHIDElementGetUsage(element)
            let down = IOHIDValueGetIntegerValue(value) != 0
            let monitor = Unmanaged<UnlockKeyMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.handle(usage: usage, down: down) }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            Self.logger.error("HID keyboard monitor could not open; polling continues")
            return
        }
        Self.logger.notice("HID keyboard monitor is listening too")
        self.manager = manager
    }

    private func handle(usage: UInt32, down: Bool) {
        lastHIDActivity = .now
        if UnlockShortcut.allModifierUsages.contains(usage) {
            if down { held.insert(usage) } else { held.remove(usage) }
            return
        }
        guard down, (0x04...0xDF).contains(usage) else { return }
        hidKeyDowns += 1
        guard usage == shortcut.hidUsage, shortcut.matches(usage: usage, heldModifiers: held) else { return }
        pollFired = true
        fire("HID")
    }

    private func fire(_ source: String) {
        lastExactFire = .now
        Self.logger.notice("Unlock shortcut pressed (\(source, privacy: .public))")
        onShortcut?()
    }

    private static func describe(_ flags: CGEventFlags) -> String {
        var parts: [String] = []
        if flags.contains(.maskControl) { parts.append("⌃") }
        if flags.contains(.maskAlternate) { parts.append("⌥") }
        if flags.contains(.maskShift) { parts.append("⇧") }
        if flags.contains(.maskCommand) { parts.append("⌘") }
        return parts.joined()
    }
}

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum KeystrokeError: LocalizedError, Equatable {
    case accessibilityNotGranted
    case loginWindowNotFound
    case emptyPassword
    case undecodablePassword
    case unsupportedCharacter
    case eventCreationFailed
    case lockScreenDismissed

    var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            "Нужно разрешение «Универсальный доступ». Откройте его в настройках macOS для T-DuoBar."
        case .loginWindowNotFound:
            "Не удалось найти окно входа этой сессии."
        case .emptyPassword:
            "Сохранённый пароль пуст."
        case .undecodablePassword:
            "Пароль сохранён в неизвестной кодировке."
        case .unsupportedCharacter:
            "Пароль содержит управляющий символ, который нельзя ввести построчно. Сохраните пароль заново."
        case .eventCreationFailed:
            "macOS не смогла подготовить событие клавиатуры."
        case .lockScreenDismissed:
            "Экран блокировки закрылся во время ввода. Оставшиеся клавиши не отправлены."
        }
    }
}

/// Describes exactly what will be sent, without touching the keyboard.
///
/// The field is cleared with ⌘→ then ⌘⌫ — positional keys, so the sequence is
/// the same in every keyboard layout, unlike ⌘A whose "A" moves with layout.
/// The password follows as Unicode batches (layout-independent). Then Return.
enum KeystrokeStep: Equatable, Sendable {
    case command(CGKeyCode)
    case text([UInt16])
    case returnKey
}

enum PasswordKeystrokes {
    static let commandKey: CGKeyCode = 0x37
    static let rightArrow: CGKeyCode = 0x7C
    static let deleteBackward: CGKeyCode = 0x33
    static let returnKey: CGKeyCode = 0x24

    /// Quartz reliably delivers only a small Unicode payload per keyboard
    /// event; longer payloads were observed to be truncated.
    static let maximumBatch = 20

    /// Splits UTF-16 into batches without separating a surrogate pair.
    static func batches(_ units: [UInt16]) -> [[UInt16]] {
        var result: [[UInt16]] = []
        var start = 0
        while start < units.count {
            var end = min(start + maximumBatch, units.count)
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) {
                end -= 1
            }
            result.append(Array(units[start..<end]))
            start = end
        }
        return result
    }

    static func plan(for password: Data) throws -> [KeystrokeStep] {
        guard !password.isEmpty else { throw KeystrokeError.emptyPassword }
        guard let text = String(data: password, encoding: .utf8) else { throw KeystrokeError.undecodablePassword }
        guard !text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
            throw KeystrokeError.unsupportedCharacter
        }
        let textSteps = batches(Array(text.utf16)).map(KeystrokeStep.text)
        return [.command(rightArrow), .command(deleteBackward)] + textSteps + [.returnKey]
    }
}

enum KeystrokeInjector {
    static let settle: TimeInterval = 0.012
    static let unicodeInterval: TimeInterval = 0.004

    /// Accessibility trust (to post into another process) and the event-post
    /// preflight must both be granted. Neither call shows a prompt.
    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }

    @discardableResult
    static func promptForAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// The lock screen UI of this login session belongs to its loginwindow.
    /// `runningApplications` lists only the current GUI session, so with Fast
    /// User Switching another user's loginwindow is never selected.
    static func loginWindowProcessID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow")
            .first?.processIdentifier
    }

    /// Types the saved password into loginwindow and presses Return.
    ///
    /// Events are sent to loginwindow's process, not the HID tap: a HID event
    /// goes to whatever has focus when it is delivered, and right after an
    /// unlock the previous app regains focus. A key delivered to loginwindow
    /// after the lock screen is gone has no text field to land in.
    /// `canContinue` is asked before every key-down; once it says no, the
    /// error is thrown with every pressed key already released.
    static func typeAndReturn(_ password: Data, canContinue: @escaping @Sendable () -> Bool) throws {
        guard isAccessibilityTrusted else { throw KeystrokeError.accessibilityNotGranted }
        guard let pid = loginWindowProcessID() else { throw KeystrokeError.loginWindowNotFound }
        let steps = try PasswordKeystrokes.plan(for: password)
        try send(steps, to: pid, canContinue: canContinue,
                 post: { event, target in event.postToPid(target) },
                 pause: { Thread.sleep(forTimeInterval: $0) })
    }

    /// Posts an inspectable step list. Used directly by tests with recording
    /// `post` and `pause` closures; production passes `postToPid` and sleep.
    static func send(
        _ steps: [KeystrokeStep], to pid: pid_t, canContinue: () -> Bool,
        post: (CGEvent, pid_t) -> Void, pause: (TimeInterval) -> Void
    ) throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else { throw KeystrokeError.eventCreationFailed }
        for step in steps {
            switch step {
            case .command(let key):
                try sendCommandWrapped(key, source: source, pid: pid, canContinue: canContinue, post: post, pause: pause)
            case .text(let units):
                let pair = try pair(source: source, key: 0, unicode: units)
                guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
                post(pair.down, pid)
                pause(unicodeInterval)
                post(pair.up, pid)
                pause(unicodeInterval)
            case .returnKey:
                let pair = try pair(source: source, key: PasswordKeystrokes.returnKey)
                // Checked separately: a Return that leaks to a desktop app is
                // the worst case (it sends messages and submits forms).
                guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
                post(pair.down, pid)
                pause(settle)
                post(pair.up, pid)
                pause(settle)
            }
        }
    }

    private static func sendCommandWrapped(
        _ key: CGKeyCode, source: CGEventSource, pid: pid_t, canContinue: () -> Bool,
        post: (CGEvent, pid_t) -> Void, pause: (TimeInterval) -> Void
    ) throws {
        let target = try pair(source: source, key: key, flags: .maskCommand)
        let command = try pair(source: source, key: PasswordKeystrokes.commandKey, flags: .maskCommand)
        command.up.flags = []
        guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
        post(command.down, pid)
        pause(settle)
        // Released on every exit, including an abort below, so ⌘ is never held.
        defer {
            post(command.up, pid)
            pause(settle)
        }
        guard canContinue() else { throw KeystrokeError.lockScreenDismissed }
        post(target.down, pid)
        pause(settle)
        post(target.up, pid)
        pause(settle)
    }

    static func pair(
        source: CGEventSource, key: CGKeyCode, unicode: [UInt16]? = nil, flags: CGEventFlags = []
    ) throws -> (down: CGEvent, up: CGEvent) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw KeystrokeError.eventCreationFailed
        }
        if let unicode {
            unicode.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
            }
        }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        }
        return (down, up)
    }
}

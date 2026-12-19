import AppKit
import CoreGraphics
import Foundation
import os

/// The current login session as seen by the CoreGraphics session server.
///
/// `CGSessionCopyCurrentDictionary` is the authoritative source for "is this
/// session locked". Distributed notifications are only a hint: any process of
/// the same user can post them, and they can be missed while the app sleeps.
/// A session is accepted only when it belongs to this user, is on the console,
/// has finished login and still reports the screen as locked.
struct ConsoleSession: Equatable, Sendable {
    let userID: UInt32
    let identifier: String

    static let screenLockedKey = "CGSSessionScreenIsLocked"
    static let onConsoleKey = "kCGSSessionOnConsoleKey"
    static let loginDoneKey = "kCGSessionLoginDoneKey"
    static let userIDKey = "kCGSSessionUserIDKey"
    static let sessionIDKey = "CGSSessionUniqueSessionUUID"

    static func validated(_ values: [String: Any]?, owner: UInt32 = geteuid()) -> Self? {
        guard let values,
              values[screenLockedKey] as? Bool == true,
              values[onConsoleKey] as? Bool == true,
              values[loginDoneKey] as? Bool == true,
              let userID = values[userIDKey] as? UInt32, userID == owner,
              let identifier = values[sessionIDKey] as? String,
              UUID(uuidString: identifier) != nil
        else { return nil }
        return Self(userID: userID, identifier: identifier)
    }

    static func lockedCurrent() -> Self? {
        validated(CGSessionCopyCurrentDictionary() as? [String: Any])
    }
}

enum ScreenLock {
    enum Store {
        static func read() -> [String: Any]? {
            CGSessionCopyCurrentDictionary() as? [String: Any]
        }
    }

    /// `nil` means the state could not be read and callers must not proceed.
    static func isLocked(_ values: [String: Any]? = Store.read()) -> Bool? {
        guard let values else { return nil }
        return values[ConsoleSession.screenLockedKey] as? Bool ?? false
    }

    static var isLockedNow: Bool? { isLocked() }
    static var displayIsAwake: Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }
}

enum DisplayWake {
    /// `caffeinate -u` declares user activity so a dark display turns back on.
    static func wake() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        task.arguments = ["-u", "-t", "1"]
        try? task.run()
    }
}

/// "Is the lock screen still up?" asked before every key-down.
///
/// Two independent answers are combined: a counter bumped by unlock
/// notifications (fast, but only ever a stop signal) and the authoritative
/// session check. A guard is spent as soon as the counter moves or the
/// session is no longer locked, so a key posted after the screen unlocked
/// can no longer pass the check.
struct LockScreenGuard: Sendable {
    private static let unlockCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let unlockCountAtStart: UInt64
    private let session: ConsoleSession

    static func noteUnlock() {
        unlockCounter.withLock { $0 &+= 1 }
    }

    static func begin(for session: ConsoleSession) -> Self {
        Self(unlockCountAtStart: unlockCounter.withLock { $0 }, session: session)
    }

    func isStillLocked() -> Bool {
        guard Self.unlockCounter.withLock({ $0 }) == unlockCountAtStart else { return false }
        return ConsoleSession.lockedCurrent() == session
    }
}

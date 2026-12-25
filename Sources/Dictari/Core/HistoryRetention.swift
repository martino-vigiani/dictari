// HistoryRetention.swift
// Dictari — when "Keep History" removes an entry, and when it looks.
//
// Dictari starts at login and stays open for days, so a check at launch alone would let "1 hour"
// keep a password for as long as the Mac is on.

import AppKit
import Foundation

enum HistoryRetentionPolicy {
    /// Counted from when the text was written: a recovered recording is dated when it was spoken,
    /// which can already be past the limit.
    static func isExpired(_ entry: HistoryEntry, retentionMinutes: Int, now: Date) -> Bool {
        guard retentionMinutes > 0 else { return false }
        return max(entry.date, entry.storedAt ?? entry.date) < now.addingTimeInterval(-Double(retentionMinutes) * 60)
    }

    /// How often to look while the app runs: every 5 minutes for "1 hour", hourly for the longer
    /// choices. Nil when everything is kept, so no timer exists at all.
    static func sweepInterval(retentionMinutes: Int) -> TimeInterval? {
        guard retentionMinutes > 0 else { return nil }
        return min(Double(retentionMinutes) * 60 / 12, 60 * 60)
    }
}

/// Calls `sweep` at the pace `HistoryRetentionPolicy` asks for, and on wake: timers do not count
/// the hours a Mac spends asleep.
@MainActor
final class HistoryRetentionTimer {
    private let sweep: @MainActor () -> Void
    private var timer: Timer?
    private var wakeObserver: (any NSObjectProtocol)?

    init(sweep: @escaping @MainActor () -> Void) {
        self.sweep = sweep
    }

    var isRunning: Bool { timer != nil }

    /// Call at launch and whenever the setting changes.
    func start(retentionMinutes: Int) {
        stop()
        guard let interval = HistoryRetentionPolicy.sweepInterval(retentionMinutes: retentionMinutes) else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep() }
        }
        // Nobody waits for this: let macOS batch it with other wake-ups.
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }
}

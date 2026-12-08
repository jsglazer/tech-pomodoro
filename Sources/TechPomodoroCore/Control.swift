import Foundation

// What another program on this Mac (the Stream Deck plugin) sees of the app, and what it may ask for.
// Sent over `ControlServer`'s socket as one JSON object per line; commands come back as one word per line.

/// A request from the Stream Deck. Each acts on whichever is in progress, the timer or the tracked
/// sitting (the stopwatch); the two never run together.
public enum ControlCommand: String, Sendable, Equatable, CaseIterable {
    case pause
    case resume
}

public struct ControlStatus: Codable, Sendable, Equatable {
    /// What is in progress.
    public enum Source: String, Codable, Sendable {
        case none
        /// This Mac's timer.
        case timer
        /// Paper time tracked without the timer.
        case sitting
        /// The iPhone's timer, display only: it cannot be paused from here.
        case phone
    }

    public var source: Source
    public var paused: Bool
    /// The timer's phase, e.g. `Work`; nil without a timer.
    public var phase: String?
    /// Minutes left in the phase, rounded up as in the menu bar; nil without a timer.
    public var remainingMinutes: Int?
    /// Whole minutes of the paper sitting in progress: the stopwatch's, or the paper-tagged Work
    /// interval's. Nil without one.
    public var sittingMinutes: Int?

    public init(source: Source = .none, paused: Bool = false, phase: String? = nil, remainingMinutes: Int? = nil, sittingMinutes: Int? = nil) {
        self.source = source
        self.paused = paused
        self.phase = phase
        self.remainingMinutes = remainingMinutes
        self.sittingMinutes = sittingMinutes
    }

    /// Same precedence as the menu bar: this Mac's timer, then the stopwatch, then the iPhone's timer.
    public static func make(state: PomodoroState, stopwatch: PaperStopwatch?, phone: PomodoroState?, at now: Date) -> ControlStatus {
        if state.activity != .idle { return timer(state, source: .timer, at: now) }
        if let stopwatch {
            return ControlStatus(source: .sitting, paused: !stopwatch.isRunning, sittingMinutes: Int(stopwatch.seconds(at: now)) / 60)
        }
        if let phone, phone.activity != .idle { return timer(phone, source: .phone, at: now) }
        return ControlStatus()
    }

    private static func timer(_ state: PomodoroState, source: Source, at now: Date) -> ControlStatus {
        // The iPhone's stretches are not mirrored, so only this Mac's timer reports a sitting.
        let sitting = source == .timer && state.isPaperWork
            ? Int(state.workSpans(at: now).reduce(0) { $0 + $1.duration }) / 60
            : nil
        return ControlStatus(
            source: source,
            paused: state.activity == .paused,
            phase: state.phase.title,
            remainingMinutes: Int(ceil(state.remaining(at: now) / 60)),
            sittingMinutes: sitting
        )
    }

    /// One line of JSON, newline included.
    public func line() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return ((try? encoder.encode(self)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}

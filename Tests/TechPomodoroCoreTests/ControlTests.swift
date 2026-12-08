import Foundation
import Testing
@testable import TechPomodoroCore

@Suite("Control: what the Stream Deck sees")
struct ControlTests {
    let tag = PaperTag(className: "Data - POGO 511", kind: .read, note: nil)

    private func at(_ minutes: Double) -> Date { Fixture.start.plus(minutes: minutes) }
    private func make(_ state: PomodoroState, _ watch: PaperStopwatch? = nil, phone: PomodoroState? = nil, at now: Date) -> ControlStatus {
        ControlStatus.make(state: state, stopwatch: watch, phone: phone, at: now)
    }

    @Test("The timer: minutes left rounded up, frozen while paused, no sitting without a paper tag")
    func timer() {
        let running = PomodoroState(settings: Fixture.settings()).applying([(.start, at(0))])
        #expect(make(running, at: at(0.5)) == ControlStatus(source: .timer, phase: "Work", remainingMinutes: 25))
        let paused = running.applying([(.pause, at(10))])
        #expect(make(paused, at: at(60)) == ControlStatus(source: .timer, paused: true, phase: "Work", remainingMinutes: 15))
    }

    @Test("Paper-tagged Work also reports the sitting, pauses left out; Rest does not")
    func taggedWork() {
        let work = PomodoroState(settings: Fixture.settings())
            .applying([(.setPaperTag(tag), at(0)), (.start, at(0)), (.pause, at(5)), (.resume, at(20))])
        #expect(make(work, at: at(27)).sittingMinutes == 12)
        #expect(make(work.applying([(.skip, at(27))]), at: at(28)).sittingMinutes == nil)
    }

    @Test("The stopwatch: whole minutes tracked, no minutes left")
    func stopwatch() {
        var watch = PaperStopwatch(tag: tag, startedAt: at(0))
        #expect(make(PomodoroState(), watch, at: at(12.9)) == ControlStatus(source: .sitting, sittingMinutes: 12))
        watch.pause(at: at(75))
        #expect(make(PomodoroState(), watch, at: at(90)) == ControlStatus(source: .sitting, paused: true, sittingMinutes: 75))
    }

    @Test("The iPhone's timer shows only while nothing runs here")
    func phone() {
        let phone = PomodoroState(settings: Fixture.settings()).applying([(.start, at(0))])
        #expect(make(PomodoroState(), phone: phone, at: at(5)) == ControlStatus(source: .phone, phase: "Work", remainingMinutes: 20))
        #expect(make(PomodoroState(), PaperStopwatch(tag: tag, startedAt: at(0)), phone: phone, at: at(5)).source == .sitting)
        #expect(make(PomodoroState(), at: at(5)) == ControlStatus())
    }
}

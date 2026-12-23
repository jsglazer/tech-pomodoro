import AppKit
import Combine
import SwiftUI
import TechPomodoroControl
import TechPomodoroCore
import TechPomodoroSync

/// The OS shell around the pure core.
///
/// It owns the one runloop timer, the stores, and the AppKit services; every decision about *what*
/// the timer does is delegated to `PomodoroReducer`. Nothing here computes elapsed time.
@MainActor
final class AppController: ObservableObject {

    @Published private(set) var state: PomodoroState
    @Published private(set) var analytics: AnalyticsSummary = .empty
    @Published private(set) var history: [IntervalRecord] = []
    @Published var loginItemWarning: String?
    /// The iCloud sync row in Settings.
    @Published private(set) var syncStatus: CloudSyncStatus = .off

    /// The focus picture of the Work interval in progress; nil outside Work or before the first poll.
    @Published private(set) var focus: FocusSnapshot?
    /// `Live`, `Offline — …`, `Off`, or `Waiting for Work`, for the popover.
    @Published private(set) var focusStatus: String = "Waiting for Work"
    /// The summary line of the Work interval that ended last.
    @Published private(set) var lastFocusLine: String?
    /// The document sensor's status line for the Focus tab.
    @Published private(set) var documentSensorStatus: DocumentSensorEngine.Status = .waiting
    /// Paper corrections (edits and deletions), applied when the history is read.
    @Published private(set) var paperCorrections: [PaperCorrection] = []
    /// The end-of-Work dialog's paper line, e.g. `Paper · Data · Read · 25 min`.
    @Published private(set) var lastPaperLine: String?
    /// Paper time tracked without the timer, while it runs or is paused; nil otherwise.
    @Published private(set) var stopwatch: PaperStopwatch?

    /// Republished once a second purely so SwiftUI re-renders the countdown.
    ///
    /// Only while the popover is actually on screen: with it closed there is no SwiftUI view left to
    /// re-render (`AppDelegate` tears the hosting controller down), so publishing a new date every
    /// second would only wake observers for nothing. The menu bar reads `now` instead, which is
    /// always current.
    @Published private(set) var displayNow: Date

    /// The last date a reduction ran at. Unlike `displayNow` this is never gated, so the menu bar
    /// countdown keeps ticking whether or not the popover is open.
    private var now: Date

    private var isPopoverVisible = false

    let soundCatalog: SystemSoundCatalog

    private let dateProvider: DateProvider
    private let calendar: Calendar
    private let intervalStore: any IntervalStore
    private let settingsStore: any SettingsStoring
    private let soundPlayer: any SoundPlaying
    private let popupPresenter: any PopupPresenting
    private let loginItem: any LoginItemControlling
    private let paperTagStore: any PaperTagStoring
    private let correctionStore: any PaperCorrectionStoring
    private let stopwatchStore: any PaperStopwatchStoring
    private weak var presenter: StatusItemPresenter?

    /// Writes paper sittings to ActivityWatch and the vault, when this Mac's switch is on.
    let paperPublisher = PaperPublisher()
    /// Reads class meetings from the calendar, when publishing and "Count class meetings" are on.
    let classCalendar = ClassCalendarReader()
    /// The class meetings last read from the calendar; empty unless both switches are on.
    @Published private(set) var classMeetings: [PaperSittingView] = []

    /// Set for the duration of `popupPresenter.present`, whose `NSAlert.runModal()` pumps a nested
    /// run loop that would otherwise let the `.common`-mode refresh timer re-enter `send` while this
    /// reduction is still on the stack, corrupting the state read after `handle(effects:)` returns.
    private var isPresentingPopup = false

    /// Focus tracking of the Work interval in progress; its results are republished above.
    private lazy var focusController: FocusController = {
        let focus = FocusController(now: { [unowned self] in self.dateProvider.now() }, currentState: { [unowned self] in self.state })
        focus.onUpdate = { [weak self] in self?.focusDidUpdate() }
        focus.onDriftAlert = { [weak self] snapshot in self?.presentDriftAlert(snapshot) }
        focus.canAlert = { [weak self] in !(self?.isPresentingPopup ?? true) }
        return focus
    }()

    /// Display refresh only. It never advances the timer by itself: every reduction is handed the
    /// date from `dateProvider`, and remaining time is always derived from `phaseEndsAt`.
    private var refreshTimer: Timer?

    /// Settings and history sync through iCloud; nil until `startSync()`.
    private var cloudSync: CloudSync?
    private var syncStatusSubscription: AnyCancellable?

    /// Pushes this Mac's timer to the iPhone's Live Activity.
    let mirror = MirrorPusher()

    /// The iPhone's own timer, shown here display only while this Mac's timer is idle.
    private lazy var phoneTimer = PhoneTimerWatcher(apns: mirror.apns) { [weak self] in self?.mirror.credentials }
    /// What the menu bar and popover show of the iPhone's timer; nil while this Mac's own timer runs.
    @Published private(set) var phoneDisplay: PhoneTimerWatcher.Display?

    /// Reports the front app's open documents to ActivityWatch; independent of the timer.
    private var documentSensor: DocumentSensorService?

    /// The Stream Deck plugin's socket; nil until `startControlServer()`.
    private var controlServer: ControlServer?

    init(
        dateProvider: DateProvider = .system,
        calendar: Calendar = .current,
        intervalStore: any IntervalStore,
        settingsStore: any SettingsStoring,
        soundPlayer: any SoundPlaying = SystemSoundPlayer(),
        soundCatalog: SystemSoundCatalog = SystemSoundCatalog(),
        popupPresenter: any PopupPresenting = NSAlertPopupPresenter(),
        loginItem: any LoginItemControlling = SMAppServiceLoginItem(),
        paperTagStore: any PaperTagStoring = UserDefaultsPaperTagStore(defaults: .standard),
        correctionStore: any PaperCorrectionStoring = MemoryPaperCorrectionStore(),
        stopwatchStore: any PaperStopwatchStoring = UserDefaultsPaperStopwatchStore(defaults: .standard)
    ) {
        self.dateProvider = dateProvider
        self.calendar = calendar
        self.intervalStore = intervalStore
        self.settingsStore = settingsStore
        self.soundPlayer = soundPlayer
        self.soundCatalog = soundCatalog
        self.popupPresenter = popupPresenter
        self.loginItem = loginItem
        self.paperTagStore = paperTagStore
        self.correctionStore = correctionStore
        self.stopwatchStore = stopwatchStore
        self.stopwatch = stopwatchStore.load()
        let start = dateProvider.now()
        self.displayNow = start
        self.now = start

        var settings = settingsStore.load()
        // A sound that no longer exists on this macOS version falls back rather than going silent.
        let resolved = soundCatalog.resolvedName(for: settings.soundName)
        if resolved != settings.soundName {
            settings.soundName = resolved
            settingsStore.save(settings)
        }
        // The timer always starts idle: in-progress state is deliberately not persisted. The paper
        // tag is the exception: it is sticky across relaunches, so it is kept on its own.
        var initial = PomodoroState(settings: settings)
        initial.paperTag = paperTagStore.load()
        self.state = initial

        paperCorrections = correctionStore.load()
        reloadHistory()
        classCalendar.onChange = { [weak self] in self?.publishPaper() }
    }

    var settings: PomodoroSettings { state.settings }

    // MARK: - Wiring

    func attach(presenter: StatusItemPresenter) {
        self.presenter = presenter
        refreshPresentation()
    }

    /// Starts the document sensor for the life of the app. It never consults the timer state, so it
    /// samples while the timer is idle, paused, in Work or in Rest alike.
    func startDocumentSensor() {
        guard documentSensor == nil else { return }
        let sensor = DocumentSensorService(
            settings: { [weak self] in self?.state.settings.focus ?? FocusSettings() },
            onStatus: { [weak self] status in self?.documentSensorStatus = status }
        )
        documentSensor = sensor
        sensor.start()
    }

    func startRefreshing() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(.tick) }
        }
        // A tick that lands a fraction of a second late costs nothing — the countdown is derived from
        // `phaseEndsAt`, never accumulated — so allowing slack lets macOS coalesce this wakeup with
        // others instead of forcing the CPU out of idle on its own schedule once a second.
        timer.tolerance = 0.25
        // Common mode, so the countdown keeps updating while a menu or the popover is tracking.
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// Called by `AppDelegate` as the popover opens and closes. While it is closed there is no
    /// SwiftUI view graph to drive, so the per-second `displayNow` republish is skipped entirely.
    func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        // Opening: hand SwiftUI the current time up front, so the countdown is right on the first
        // frame rather than showing the stale date until the next tick.
        if visible {
            displayNow = now
            cloudSync?.fetchNow()
            phoneTimer.refreshNow()
            // A meeting in progress grows; the popover's Paper today line should show it.
            if countsClassMeetings { refreshClassMeetings() }
        }
    }

    func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(.willSleep) }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.send(.didWake)
                // Another device may have logged intervals or changed settings while this Mac slept.
                self?.cloudSync?.fetchNow()
                self?.phoneTimer.refreshNow()
            }
        }
    }

    /// Brings up iCloud sync, honouring the per-device switch in Settings.
    func startSync() {
        let sync = CloudSync(
            intervalStore: intervalStore,
            settingsStore: settingsStore,
            correctionStore: correctionStore,
            stateURL: CloudSync.defaultStateURL(),
            calendar: calendar
        ) { [weak self] change in
            self?.applySynced(change)
        }
        cloudSync = sync
        syncStatusSubscription = sync.$status.sink { [weak self] status in
            self?.syncStatus = status
        }
        sync.setEnabled(state.settings.cloudSyncEnabled)

        mirror.onForceRepush = { [weak self] in
            guard let self else { return }
            self.mirror.stateDidChange(self.state, at: self.dateProvider.now())
        }
        mirror.setEnabled(state.settings.mirrorEnabled, state: state, at: dateProvider.now())
        phoneTimer.setEnabled(state.settings.mirrorEnabled)
        applyMigrations()
        moveLogToCurrentTerm()
    }

    private static let logPathLevelKey = "paper.logPathMigrationLevel"

    /// Once per Mac and term: points the vault file at the new term's folder, which its Landing pages
    /// read. Waits for a later launch if that folder isn't on this Mac yet. The old file is left as is.
    private func moveLogToCurrentTerm() {
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: Self.logPathLevelKey) < PaperMigrations.latestLogPath else { return }
        if let path = PaperMigrations.currentTermLogPath(state.settings.paperLogPath) {
            var isDirectory: ObjCBool = false
            let folder = (path as NSString).deletingLastPathComponent
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { return }
            var settings = state.settings
            settings.paperLogPath = path
            update(settings: settings)
        }
        defaults.set(PaperMigrations.latestLogPath, forKey: Self.logPathLevelKey)
    }

    /// Applies any pending one-time settings migration as an ordinary edit, so it is saved and
    /// synced to the other devices like a change made in Settings.
    private func applyMigrations() {
        guard let migrated = SettingsMigrations.migrate(state.settings) else { return }
        update(settings: migrated)
    }

    /// On quit, tells the iPhone this Mac's timer has stopped. Bounded, so quitting never hangs.
    func shutdownMirror() async {
        let now = dateProvider.now()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.mirror.shutdown(at: now) }
            group.addTask { try? await Task.sleep(for: .seconds(4)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Something another device changed, already written to the local stores by `CloudSync`.
    private func applySynced(_ change: CloudSync.Change) {
        switch change {
        case .history(let records):
            history = records
            recomputeAnalytics(at: dateProvider.now())
            publishPaper()
        case .corrections(let corrections):
            paperCorrections = corrections
            publishPaper()
        case .settings(let settings):
            // The synced copy replaces any edit still being typed; committing that draft now would
            // push it over the newer settings that just arrived.
            draftCommitTask?.cancel()
            draftCommitTask = nil
            settingsDraft.discard()
            // Straight to the reducer: routing through `update(settings:)` would stamp it as a local
            // edit and push it straight back.
            send(.settingsChanged(settings))
            // A copy from a device that has not migrated yet gets migrated here (and pushed once).
            applyMigrations()
        }
    }

    // MARK: - Events

    func send(_ event: PomodoroEvent) {
        // The refresh timer keeps firing into the nested run loop a popup's `runModal()` pumps;
        // nothing needs to reduce while that alert is up, and doing so would corrupt the state this
        // very reduction is about to read back out of `handle(effects:)`.
        guard !isPresentingPopup else { return }
        // The stopwatch and the timer never run together: one sitting would be logged twice.
        if stopwatch != nil, state.activity == .idle, event == .start || event == .toggleRunning { return }
        let now = dateProvider.now()
        self.now = now
        if isPopoverVisible { displayNow = now }
        let previousActivity = state.activity
        let previousTag = state.paperTag
        state = PomodoroReducer.reduce(state, event, now)
        if state.paperTag != previousTag { paperTagStore.save(state.paperTag) }
        focusController.notePause(from: previousActivity, to: state.activity, at: now)
        notePaper(state.pendingRecords)
        // The record of a Work interval that just ended takes its focus summary before tracking moves
        // on to whatever phase began, and before a boundary popup wants to quote it.
        let records = focusController.attach(to: state.pendingRecords)
        trackFocusInterval()
        handle(effects: state.pendingEffects)
        persist(records: records, at: now)
        focusController.pollIfDue(at: now)
        showPhoneTimer(at: now)
        refreshPresentation()
        mirror.stateDidChange(state, at: now)
    }

    /// Moves the iPhone's timer on and, while this Mac's own timer is idle, shows it and sounds its
    /// boundaries. Its history is the iPhone's to log; it reaches here through iCloud sync.
    private func showPhoneTimer(at now: Date) {
        let effects = phoneTimer.tick(settings: state.settings, at: now)
        let shown = state.activity == .idle ? phoneTimer.display : nil
        if shown != phoneDisplay { phoneDisplay = shown }
        if state.activity == .idle, !effects.isEmpty, !isPresentingPopup {
            handle(effects: effects, fromPhone: true)
        }
    }

    /// Settings shown at once but not yet committed (see `draft(settings:)`).
    private var settingsDraft = SettingsDraft()
    private var draftCommitTask: Task<Void, Never>?
    /// How long editing must pause before a drafted change commits.
    static let draftCommitDelay: Duration = .seconds(1)

    /// A discrete change (a toggle, a stepper, a menu): saved, synced and acted on now.
    func update(settings newSettings: PomodoroSettings) {
        commitSettingsDraft()
        apply(from: state.settings, to: newSettings)
    }

    /// A continuous edit — a keystroke in a text field, a tick of a colour drag. The timer and the
    /// views see it at once; saving, syncing and the side effects wait until editing pauses, so one
    /// edit is one save and one CloudKit upload rather than one per keystroke.
    func draft(settings newSettings: PomodoroSettings) {
        guard newSettings != state.settings else { return }
        settingsDraft.edit(replacing: state.settings)
        send(.settingsChanged(newSettings))
        draftCommitTask?.cancel()
        draftCommitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.draftCommitDelay)
            guard !Task.isCancelled else { return }
            self?.commitSettingsDraft()
        }
    }

    /// Commits a pending draft now: on the debounce, before any discrete change, and on quit.
    func commitSettingsDraft() {
        draftCommitTask?.cancel()
        draftCommitTask = nil
        guard let change = settingsDraft.commit(current: state.settings) else { return }
        apply(from: change.old, to: change.new, alreadyShown: true)
    }

    private func apply(from old: PomodoroSettings, to newSettings: PomodoroSettings, alreadyShown: Bool = false) {
        settingsStore.save(newSettings)
        cloudSync?.settingsChanged(from: old, to: newSettings)
        if !alreadyShown { send(.settingsChanged(newSettings)) }
        if old.cloudSyncEnabled != newSettings.cloudSyncEnabled {
            cloudSync?.setEnabled(newSettings.cloudSyncEnabled)
        }
        if old.mirrorEnabled != newSettings.mirrorEnabled {
            mirror.setEnabled(newSettings.mirrorEnabled, state: state, at: dateProvider.now())
            phoneTimer.setEnabled(newSettings.mirrorEnabled)
        }
        if old.focus.documents != newSettings.focus.documents || old.focus.serverURL != newSettings.focus.serverURL {
            documentSensor?.sampleNow()
        }
        let meetingsWereOn = old.paperPublishEnabled && old.paperMeetingsEnabled
        let meetingsAreOn = newSettings.paperPublishEnabled && newSettings.paperMeetingsEnabled
        if meetingsAreOn, !meetingsWereOn { classCalendar.requestAccess() }
        if meetingsWereOn, !meetingsAreOn { classCalendar.stop() }
        if old.paperPublishEnabled != newSettings.paperPublishEnabled || old.paperLogPath != newSettings.paperLogPath
            || old.focus.serverURL != newSettings.focus.serverURL
            || old.paperMeetingsEnabled != newSettings.paperMeetingsEnabled
            || old.paperMeetingsCalendar != newSettings.paperMeetingsCalendar
            || (meetingsAreOn && old.paperClasses != newSettings.paperClasses) {
            publishPaper()
        }
    }

    /// Adds a running app to the document sensor's list (PDFs by default; edit the extensions after).
    func addWatchedApp(_ app: NSRunningApplication) {
        guard let bundleID = app.bundleIdentifier else { return }
        var settings = state.settings
        guard settings.focus.documents.app(bundleID: bundleID) == nil else { return }
        settings.focus.documents.apps.append(
            WatchedApp(name: app.localizedName ?? bundleID, bundleID: bundleID, extensions: ["pdf"])
        )
        update(settings: settings)
    }

    func removeWatchedApp(bundleID: String) {
        var settings = state.settings
        settings.focus.documents.apps.removeAll { $0.bundleID == bundleID }
        update(settings: settings)
    }

    /// Comma-separated extensions of one watched app, as a text field binding.
    func extensionsBinding(bundleID: String) -> Binding<String> {
        Binding(
            get: { self.state.settings.focus.documents.app(bundleID: bundleID)?.extensions.joined(separator: ", ") ?? "" },
            set: { newValue in
                var settings = self.state.settings
                guard let i = settings.focus.documents.apps.firstIndex(where: { $0.bundleID == bundleID }) else { return }
                settings.focus.documents.apps[i].extensions = newValue
                    .split(whereSeparator: { $0 == "," || $0 == " " })
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }
                    .filter { !$0.isEmpty }
                self.draft(settings: settings)
            }
        )
    }

    /// `Last sent 4 s ago · PDF Expert · 1 file`, or why it is not sending.
    var documentSensorStatusText: String {
        switch documentSensorStatus {
        case .off: return "Off"
        case .waiting: return "Waiting for a watched app with a document open"
        case .error(let message): return "Not sending — \(message)"
        case .sent(let app, let files, let at):
            let ago = max(0, Int(dateProvider.now().timeIntervalSince(at).rounded()))
            return "Last sent \(ago) s ago · \(app) · \(files) \(files == 1 ? "file" : "files")"
        }
    }

    /// Mutates one field of the settings and persists the result.
    func bind<Value>(_ keyPath: WritableKeyPath<PomodoroSettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.state.settings[keyPath: keyPath] },
            set: { newValue in
                var settings = self.state.settings
                settings[keyPath: keyPath] = newValue
                self.update(settings: settings)
            }
        )
    }

    /// `bind(_:)` for a text field: each keystroke is drafted, committed once typing pauses.
    func bindText(_ keyPath: WritableKeyPath<PomodoroSettings, String>) -> Binding<String> {
        Binding(
            get: { self.state.settings[keyPath: keyPath] },
            set: { newValue in
                var settings = self.state.settings
                settings[keyPath: keyPath] = newValue
                self.draft(settings: settings)
            }
        )
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let result = loginItem.setEnabled(enabled)
        loginItemWarning = result.warning
        var settings = state.settings
        settings.launchAtLogin = result.isEnabled
        update(settings: settings)
    }

    func previewSound() {
        soundPlayer.play(named: state.settings.soundName, times: state.settings.dingRepeatCount)
    }

    /// The menu bar text colour, as a SwiftUI binding for the settings picker.
    var menuBarTextColor: Binding<Color> {
        hexBinding(\.menuBarTextColorHex)
    }

    /// The rest-phase colour, as a SwiftUI binding for the settings picker.
    var restColor: Binding<Color> {
        hexBinding(\.restColorHex)
    }

    /// The drift colour, as a SwiftUI binding for the focus settings picker.
    var driftColor: Binding<Color> {
        hexBinding(\.focus.driftColorHex)
    }

    /// A list setting edited as one line per entry. Lines are kept as typed, blanks included, so the
    /// editor never swallows the newline you just entered; every matcher skips blank entries.
    func linesBinding(_ keyPath: WritableKeyPath<PomodoroSettings, [String]>) -> Binding<String> {
        Binding(
            get: { self.state.settings[keyPath: keyPath].joined(separator: "\n") },
            set: { newValue in
                var settings = self.state.settings
                settings[keyPath: keyPath] = newValue.components(separatedBy: "\n")
                self.draft(settings: settings)
            }
        )
    }

    /// Bridges a `ColorPicker` to a `#RRGGBB` settings field, so a selection persists as the same
    /// hex the menu bar parses back.
    private func hexBinding(_ keyPath: WritableKeyPath<PomodoroSettings, String>) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: Theme.color(hexString: self.state.settings[keyPath: keyPath])) },
            set: { newValue in
                var settings = self.state.settings
                settings[keyPath: keyPath] = Theme.hexString(NSColor(newValue))
                self.draft(settings: settings)
            }
        )
    }

    // MARK: - Effects

    /// `fromPhone` when the alerts are the iPhone's timer's. This Mac's own alert settings apply either way.
    private func handle(effects: [PomodoroEffect], fromPhone: Bool = false) {
        for effect in effects {
            guard case .alert = effect else { continue }
            if state.settings.dingEnabled {
                soundPlayer.play(named: state.settings.soundName, times: state.settings.dingRepeatCount)
            }
            if state.settings.flashEnabled {
                presenter?.flash(times: state.settings.flashRepeatCount)
            }
            if state.settings.popupEnabled {
                presentPopup(for: effect, fromPhone: fromPhone)
            }
        }
    }

    private func presentPopup(for effect: PomodoroEffect, fromPhone: Bool = false) {
        guard case .alert(let kind) = effect else { return }
        var (title, message) = popupText(for: kind)
        if fromPhone {
            // `state` is this Mac's idle timer; the phase starting is the iPhone's.
            if kind == .sessionComplete {
                message = "The iPhone's schedule has finished."
            } else if let phone = phoneTimer.display {
                message = "\(phone.state.phase.title) is starting on \(phone.phoneName)."
            }
        }
        isPresentingPopup = true
        let limit = state.settings.popupDismissSeconds
        popupPresenter.present(title: title, message: message, dismissAfter: limit > 0 ? TimeInterval(limit) : nil)
        isPresentingPopup = false
    }

    /// `state.phase` already reflects the phase the reducer just moved *into*, so it names what's
    /// starting rather than what just finished.
    private func popupText(for kind: AlertKind) -> (title: String, message: String) {
        switch kind {
        case .intervalEnd, .cycleEnd, .sessionEnd:
            // Leaving Work, the line says what that pomodoro actually went on.
            if state.phase != .work {
                let lines = [lastPaperLine, lastFocusLine].compactMap { $0 }
                if !lines.isEmpty {
                    return ("Time's up", "\(state.phase.title) is starting.\n" + lines.joined(separator: "\n"))
                }
            }
            return ("Time's up", "\(state.phase.title) is starting.")
        case .sessionComplete:
            return ("Session complete", "The full schedule has finished.")
        }
    }

    private func persist(records: [IntervalRecord], at now: Date) {
        guard !records.isEmpty else { return }
        do {
            history = try intervalStore.append(records, now: now, calendar: calendar)
            recomputeAnalytics(at: now)
            cloudSync?.recordsAdded(records)
            if records.contains(where: { $0.paper != nil }) { publishPaper() }
        } catch {
            // A failed history write must never take the timer down with it.
            NSLog("tech-pomodoro: could not write interval history: \(error.localizedDescription)")
        }
    }

    private func reloadHistory() {
        history = (try? intervalStore.load()) ?? []
        recomputeAnalytics(at: dateProvider.now())
    }

    private func recomputeAnalytics(at now: Date) {
        analytics = AnalyticsAggregator.summarize(records: history, now: now, calendar: calendar)
    }

    /// Refreshes the analytics on demand, so hovering shows current numbers without a timer.
    func refreshAnalytics() {
        recomputeAnalytics(at: dateProvider.now())
    }

    /// Serves the Stream Deck plugin for the life of the app. Without the socket only the plugin is lost.
    func startControlServer() {
        guard controlServer == nil, let history = try? FileIntervalStore.applicationSupportURL() else { return }
        let folder = history.deletingLastPathComponent()
        let server = ControlServer(path: folder.appendingPathComponent("control.sock").path) { [weak self] command in
            self?.perform(command)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try server.start()
            controlServer = server
            refreshPresentation()
        } catch {
            NSLog("Stream Deck socket unavailable: \(error)")
        }
    }

    /// Pauses or resumes whichever is in progress; does nothing if it is already so, or if nothing is.
    private func perform(_ command: ControlCommand) {
        if state.activity != .idle {
            send(command == .pause ? .pause : .resume)
        } else if let stopwatch, stopwatch.isRunning == (command == .pause) {
            toggleStopwatchPause()
        }
    }

    private func refreshPresentation() {
        controlServer?.publish(ControlStatus.make(state: state, stopwatch: stopwatch, phone: phoneDisplay?.state, at: now))
        if let stopwatch, state.activity == .idle {
            presenter?.apply(MenuBarFormatter.stopwatchPresentation(stopwatch, at: now, settings: settings))
            let text = "\(stopwatch.tag.label) · \(PaperStopwatch.elapsedText(stopwatch.seconds(at: now)))"
            presenter?.setTooltip("Tracking " + text)
            presenter?.setHoverInfo(HoverInfo(
                title: stopwatch.isRunning ? "Tracking — \(stopwatch.tag.shortLabel)" : "Tracking paused — \(stopwatch.tag.shortLabel)",
                detail: PaperStopwatch.elapsedText(stopwatch.seconds(at: now))
            ))
            return
        }
        if let phone = phoneDisplay {
            // The iPhone's timer, drawn like this Mac's own; the hover says whose it is.
            presenter?.apply(MenuBarFormatter.presentation(for: phone.state, at: now, focus: nil))
            presenter?.setTooltip("\(MenuBarFormatter.hoverText(for: phone.state, at: now)) — on \(phone.phoneName)")
            let info = MenuBarFormatter.hoverInfo(for: phone.state, at: now, focus: nil)
            presenter?.setHoverInfo(HoverInfo(title: "\(info.title) · \(phone.phoneName)", detail: info.detail))
            return
        }
        presenter?.apply(MenuBarFormatter.presentation(for: state, at: now, focus: focus))
        presenter?.setTooltip(MenuBarFormatter.hoverText(for: state, at: now))
        presenter?.setHoverInfo(MenuBarFormatter.hoverInfo(for: state, at: now, focus: focus))
    }

    // MARK: - Focus

    /// Projects seen so far this interval, most time first, for the anchor override menu.
    var focusProjects: [FocusProject] { focusController.projects }

    /// Pins the anchor by hand for the rest of this interval; nil goes back to inferring it.
    func setAnchor(_ project: FocusProject?) {
        focusController.setAnchor(project)
    }

    /// Republishes what `FocusController` holds, and redraws the menu bar with it.
    private func focusDidUpdate() {
        if focus != focusController.snapshot { focus = focusController.snapshot }
        if focusStatus != focusController.status { focusStatus = focusController.status }
        if lastFocusLine != focusController.lastLine { lastFocusLine = focusController.lastLine }
        refreshPresentation()
    }

    private func trackFocusInterval() {
        focusController.trackInterval()
        // Republished without a redraw: `send` redraws once at the end of the reduction.
        if focus != focusController.snapshot { focus = focusController.snapshot }
        if focusStatus != focusController.status { focusStatus = focusController.status }
        if lastFocusLine != focusController.lastLine { lastFocusLine = focusController.lastLine }
    }

    /// Per-task totals from the history, for the popover.
    func projectTotals(days: Int) -> [ProjectTotal] {
        FocusAnalytics.projectTotals(records: history, now: dateProvider.now(), calendar: calendar, days: days)
    }

    func meanFocusShare(days: Int) -> Double? {
        FocusAnalytics.meanFocusShare(records: history, now: dateProvider.now(), calendar: calendar, days: days)
    }

    // MARK: - Paper

    /// Sets the paper tag. During Work a change of class or kind splits the record (see the reducer).
    func setPaperTag(_ tag: PaperTag) {
        send(.setPaperTag(tag))
        // Retagging while tracking files the tracked sitting under the new class, kind or note.
        if var watch = stopwatch, watch.tag != tag {
            watch.tag = tag
            setStopwatch(watch)
        }
    }

    // MARK: - Stopwatch

    /// Starts tracking paper time without the timer, under the current paper tag. Idle timer only.
    func startStopwatch() {
        guard stopwatch == nil, state.activity == .idle, let tag = state.paperTag else { return }
        setStopwatch(PaperStopwatch(tag: tag, startedAt: dateProvider.now()))
    }

    func toggleStopwatchPause() {
        guard var watch = stopwatch else { return }
        let now = dateProvider.now()
        if watch.isRunning { watch.pause(at: now) } else { watch.resume(at: now) }
        setStopwatch(watch)
    }

    /// Ends tracking and saves what was tracked as a paper sitting.
    func stopStopwatch() {
        guard let watch = stopwatch else { return }
        let now = dateProvider.now()
        setStopwatch(nil)
        if let record = watch.record(at: now) {
            persist(records: [record], at: now)
        }
    }

    /// Ends tracking without saving anything.
    func discardStopwatch() {
        setStopwatch(nil)
    }

    private func setStopwatch(_ watch: PaperStopwatch?) {
        stopwatch = watch
        stopwatchStore.save(watch)
        refreshPresentation()
    }

    func clearPaperTag() {
        send(.clearPaperTag)
    }

    /// The iPhone whose own timer is running right now, if any — tagging here too would log one
    /// sitting twice.
    var otherDeviceTimerName: String? {
        phoneTimer.display.flatMap { $0.state.activity == .idle ? nil : $0.phoneName }
    }

    /// Every paper sitting in the history, corrections applied.
    var paperSittings: [PaperSittingView] {
        PaperHistory.sittings(records: history, corrections: paperCorrections)
    }

    /// Paper sittings and class meetings together, same-class overlap counted once as Class.
    var paperAndMeetings: [PaperSittingView] {
        ClassMeetings.combined(sittings: paperSittings, meetings: classMeetings)
    }

    /// The last 14 days of sittings and class meetings, newest first.
    var recentPaperSittings: [PaperSittingView] {
        let now = dateProvider.now()
        guard let start = AnalyticsAggregator.startOfWindow(now: now, calendar: calendar, days: 14) else { return [] }
        return paperAndMeetings.filter { $0.start >= start }.reversed()
    }

    /// Today's paper minutes by class, e.g. `Data 1h 05m · Econ 25m`; nil when none.
    var paperTodayLine: String? { paperLine(days: 1) }

    /// Paper minutes by class over the calendar-day window; nil when none.
    func paperLine(days: Int) -> String? {
        PaperHistory.lineText(PaperHistory.totals(sittings: paperAndMeetings, now: dateProvider.now(), calendar: calendar, days: days))
    }

    /// Opens the Settings window; set by the app delegate.
    var openSettingsHandler: ((SettingsSection?) -> Void)?

    func openSettings(_ section: SettingsSection? = nil) {
        openSettingsHandler?(section)
    }

    /// The one thing that needs attention, for the popover's warning line; nil when all is well.
    var attentionLine: (text: String, section: SettingsSection)? {
        if syncStatus.isProblem { return ("iCloud: \(syncStatus.label)", .devices) }
        if mirror.status.isProblem { return ("iPhone mirror: \(mirror.status.label)", .devices) }
        if settings.focus.enabled, focusStatus.hasPrefix("Offline") { return ("ActivityWatch: \(focusStatus)", .focus) }
        if let error = paperPublisher.status.lastError { return ("Paper publishing: \(error)", .paper) }
        if let warning = loginItemWarning { return (warning, .devices) }
        return nil
    }

    /// Logs a past sitting: a manual Work record with `paper`, never a rep, no work time.
    func addPaperSitting(tag: PaperTag, span: DateInterval) {
        guard span.duration > 0 else { return }
        persist(records: [ManualSitting.record(tag: tag, span: span)], at: dateProvider.now())
    }

    /// Edits a sitting. Times are honoured for manual sittings only.
    func editPaperSitting(_ id: UUID, className: String, kind: PaperKind, note: String, start: Date? = nil, end: Date? = nil) {
        addCorrection(PaperCorrection(targetID: id, modifiedAt: dateProvider.now(), className: className, kind: kind, note: note, start: start, end: end))
    }

    func deletePaperSitting(_ id: UUID) {
        addCorrection(PaperCorrection(targetID: id, modifiedAt: dateProvider.now(), deleted: true))
    }

    private func addCorrection(_ correction: PaperCorrection) {
        do {
            paperCorrections = try correctionStore.add([correction], now: dateProvider.now(), calendar: calendar)
            cloudSync?.correctionsAdded([correction])
            publishPaper()
        } catch {
            NSLog("tech-pomodoro: could not write a paper correction: \(error.localizedDescription)")
        }
    }

    /// Hands the sittings to the publisher (a no-op unless this Mac's switch is on).
    func publishPaper() {
        refreshClassMeetings()
        paperPublisher.update(sittings: paperAndMeetings, settings: state.settings, calendar: calendar)
    }

    /// Class meetings count only on the publishing Mac with "Count class meetings" on.
    private var countsClassMeetings: Bool {
        settings.paperPublishEnabled && settings.paperMeetingsEnabled
    }

    /// Re-reads the class meetings from the calendar (or clears them when the switches are off).
    private func refreshClassMeetings() {
        let meetings = countsClassMeetings
            ? classCalendar.meetings(
                calendarTitle: settings.paperMeetingsCalendar,
                classes: ClassMeetings.matchable(classes: settings.paperClasses, logged: paperSittings.map(\.className)),
                corrections: paperCorrections, now: dateProvider.now(), calendar: calendar)
            : []
        if meetings != classMeetings { classMeetings = meetings }
    }

    /// The end-of-Work line for a tagged record that reached its end.
    private func notePaper(_ records: [IntervalRecord]) {
        guard let record = records.last(where: { $0.kind == .work && $0.completed }) else { return }
        guard let paper = record.paper else {
            lastPaperLine = nil
            return
        }
        let minutes = Int((Double(record.elapsedSeconds) / 60).rounded())
        lastPaperLine = "Paper · \(PaperTag(className: paper.className, kind: paper.kind).shortLabel) · \(minutes) min"
    }

    /// The drift alert `FocusController` decided is due.
    private func presentDriftAlert(_ snapshot: FocusSnapshot) {
        if settings.dingEnabled {
            soundPlayer.play(named: settings.soundName, times: settings.dingRepeatCount)
        }
        if settings.flashEnabled {
            presenter?.flash(times: settings.flashRepeatCount)
        }
        let off = Int(snapshot.offAnchorSeconds.rounded())
        let anchor = snapshot.anchor.map { "Your focus: \($0.displayName)." } ?? "No project yet this interval."
        let message = "\(off) s off task — now on \(snapshot.current.label).\n\(anchor)"
        isPresentingPopup = true
        let limit = settings.popupDismissSeconds
        popupPresenter.present(title: "Drifting", message: message, dismissAfter: limit > 0 ? TimeInterval(limit) : nil)
        isPresentingPopup = false
    }

    // MARK: - Export

    func exportHistory(as format: ExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = format == .csv ? "tech-pomodoro.csv" : "tech-pomodoro.json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            switch format {
            case .csv:
                try Data(AnalyticsExporter.csv(records: history).utf8).write(to: url, options: .atomic)
            case .json:
                try AnalyticsExporter.json(records: history).write(to: url, options: .atomic)
            }
        } catch {
            NSLog("tech-pomodoro: export failed: \(error.localizedDescription)")
        }
    }

    enum ExportFormat {
        case csv
        case json
    }
}

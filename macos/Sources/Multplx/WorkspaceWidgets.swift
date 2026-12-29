import Foundation
import Observation

extension NativeHostSnapshot {
    // Reuse the original home's keys for pre-session work. Preferences and
    // local tools stay home-wide, but activity and replies follow the graph.
    var widgetScope: String { orbitDeckScope(home: homeID) }
}

/// Window-independent state. Review Groups must stay subscribed while the
/// workspace window is closed, but only for an explicitly enabled home.
@MainActor @Observable final class WorkspaceWidgets {
    let defaults: UserDefaults
    let groups: ReviewGroupsStore
    let awake: StayAwakeSession
    let handoff = WidgetHandoff()
    let extensions = WidgetExtensionRegistry()
    let presentation = WidgetPresentation()
    var quitting: Bool { handoff.pending }
    @ObservationIgnored lazy var copyTrayWrites = CopyTrayWrites(handoff: handoff)
    @ObservationIgnored private var questionReviews: [String?: QuestionsWidgetReview] = [:]
    @ObservationIgnored lazy var resumePoints = ResumePointsStore()
    @ObservationIgnored lazy var notes = WidgetNotesStore(handoff: handoff)
    private(set) var groupsEnabled = false
    var rememberVisits = false
    @ObservationIgnored private var awakeVisible = false
    private(set) var homeID: String?

    init(defaults: UserDefaults, awake: StayAwakeSession? = nil) {
        self.awake = awake ?? StayAwakeSession(power: .system, lid: .system)
        self.defaults = defaults
        groups = ReviewGroupsStore(defaults: defaults)
    }

    func questions(in snapshot: NativeHostSnapshot?) -> QuestionsWidgetReview {
        let scope = snapshot?.widgetScope
        if let review = questionReviews[scope] { return review }
        let review = QuestionsWidgetReview()
        questionReviews[scope] = review
        return review
    }

    func recoverSleepIfNeeded(demo: Bool) {
        #if !MULTPLX_UI_TESTS
        guard !demo, Bundle.main.bundleURL.pathExtension == "app" else { return }
        awake.recover()
        #endif
    }

    func activate(_ homeID: String, layout: WidgetLayout? = nil) {
        guard self.homeID != homeID || layout != nil else { return }
        let previous = self.homeID
        self.homeID = homeID
        let key = WidgetPreferences.key(homeID)
        let preferences = layout ?? WidgetLayout(data: defaults.data(forKey: key) ?? Data())
        let visible = preferences[.stayAwake].visible
        if awakeVisible && (!visible || previous != homeID) { awake.stop() }
        awakeVisible = visible
        let enabled = preferences[.reviewGroups].enabled
        if groupsEnabled != enabled { groupsEnabled = enabled }
    }
}

extension Workspace {
    var reviewGroups: ReviewGroupsStore { widgets.groups }
    var reviewGroupsEnabled: Bool { widgets.groupsEnabled }
    var questionsWidgetReview: QuestionsWidgetReview { widgets.questions(in: host.snapshot) }
    var resumePoints: ResumePointsStore { widgets.resumePoints }
    var copyTrayWrites: CopyTrayWrites { widgets.copyTrayWrites }
    var widgetNotes: WidgetNotesStore { widgets.notes }
    var widgetDefaults: UserDefaults { widgets.defaults }
    var resumePointsEnabled: Bool {
        get { widgets.rememberVisits }
        set { widgets.rememberVisits = newValue }
    }

    func updateWidgets(in homeID: String, layout: WidgetLayout? = nil) {
        guard !demo, host.snapshot?.homeID == homeID else { return }
        widgets.activate(homeID, layout: layout)
    }
}

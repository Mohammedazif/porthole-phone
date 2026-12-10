import AVFoundation
import MediaPlayer
import UIKit

/// While the screen is shared with sound on "PC", the iPhone stays silent and
/// its volume buttons change the PC's volume.
///
/// The shared app's sound reaches the PC over Wi-Fi at full level whatever
/// the iPhone's volume, so on engaging this saves the iPhone's volume and
/// holds it at zero, and puts it back when sharing ends or the choice changes.
/// iOS gives an app no volume button events, so each press is read as a
/// change of the system volume and the level is put back through a hidden
/// system volume slider. At zero a volume-down press can't move the level:
/// iOS reports it inside Porthole only, so from other apps down is the
/// Control Center and Dynamic Island buttons, or the PC's own keys. (Any
/// level above zero is audible, and iOS reports levels only in whole 1/16
/// steps, so a hold under the lowest step hides the down press too.)
/// Notes go to the PC's log, the log we can read while testing. Main thread only.
final class VolumeButtonRelay {
    private let inactiveReason: () -> String?
    private let press: (_ louder: Bool) -> Void
    private let stuck: () -> Void
    private let note: (String) -> Void
    private let didRestore: () -> Void
    private var observation: NSKeyValueObservation?
    private var notificationObservers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var volumeView: MPVolumeView?
    /// The session reports in 1/16 steps and the system notice rounds, so
    /// each source keeps its own last level.
    private var lastBySource: [String: Float] = [:]
    private var engaged = false
    /// The iPhone's own volume, kept across launches so a level this relay
    /// set (zero) is never taken for the person's choice.
    private static let ownVolumeKey = "porthole.volume-buttons.own-volume"
    private static let holdingKey = "porthole.volume-buttons.holding"
    var needsRestoration: Bool { UserDefaults.standard.bool(forKey: Self.holdingKey) }
    private var ownVolume: Float? {
        get { (UserDefaults.standard.object(forKey: Self.ownVolumeKey) as? NSNumber)?.floatValue }
        set { UserDefaults.standard.set(newValue.map { NSNumber(value: $0) }, forKey: Self.ownVolumeKey) }
    }
    private var lastFloorPress: (at: Date, sequence: Int?)?
    private var restoring: Float?
    /// iOS reported the level `restoring` asked for.
    private var restoreConfirmed = false
    /// The level before our last correction, and when: iOS can refuse a
    /// correction (inside Porthole, with its audio session off) and report
    /// the old level again, which is not a press.
    private var undone: (level: Float, at: Date)?
    private var restoreCheck: DispatchWorkItem?
    private var lastRecoveryAttempt = Date.distantPast
    private var heardFrom: Set<String> = []
    private var lastReason: String?
    private var notesLeft = 0

    /// Where the iPhone's volume is held while its sound plays on the PC.
    private static let holdLevel: Float = 0
    /// Closer than this is the same level: well under one 1/16 step.
    private static let sameLevel: Float = 0.004
    /// The person's own level is anything clearly above the hold.
    private static let ownLevelFloor: Float = 0.03
    /// In the background Porthole's audio session reports exact levels; in
    /// the app, with its session off, iOS's system notice does. One source at
    /// a time, so a press counts once.
    private var foreground = true

    func setForeground(_ value: Bool) {
        foreground = value
    }

    /// The source that reports where the volume really is.
    private var primarySource: String {
        foreground || !heardFrom.contains("session") ? "system" : "session"
    }

    /// The volume now. In the app Porthole's audio session is off and its
    /// reading can be stale (it once said 100% just after iOS said 0%), so
    /// iOS's own last notice counts first there.
    private func currentLevel() -> Float {
        if primarySource == "system", let level = lastBySource["system"] { return level }
        return AVAudioSession.sharedInstance().outputVolume
    }

    init(inactiveReason: @escaping () -> String?, press: @escaping (_ louder: Bool) -> Void,
         stuck: @escaping () -> Void, note: @escaping (String) -> Void,
         didRestore: @escaping () -> Void) {
        self.inactiveReason = inactiveReason
        self.press = press
        self.stuck = stuck
        self.note = note
        self.didRestore = didRestore
    }

    deinit {
        observation?.invalidate()
        timer?.invalidate()
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Builds the hidden system volume slider. iOS builds it only once the
    /// view is laid out in a window, which may not happen in the background.
    func prepare() {
        installVolumeView()
    }

    func start() {
        guard observation == nil else { return }
        installVolumeView()
        let session = AVAudioSession.sharedInstance()
        lastBySource = [:]
        heardFrom = []
        lastReason = nil
        lastFloorPress = nil
        notesLeft = 60
        let current = session.outputVolume
        if current > 0.01, !UserDefaults.standard.bool(forKey: Self.holdingKey) { ownVolume = current }
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            DispatchQueue.main.async { self?.volumeChanged(to: value, from: "session", reason: nil, sequence: nil) }
        }
        // iOS also posts these while a system volume view is in a window. They
        // carry the reason, and may come even when a press can't move the level.
        // (The older AVSystemController name would report each press twice.)
        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name("SystemVolumeDidChange"), object: nil, queue: .main) { [weak self] notification in
            let info = notification.userInfo ?? [:]
            guard let value = (info["Volume"] as? NSNumber)?.floatValue else { return }
            let reason = info["Reason"] as? String
            let sequence = (info["SequenceNumber"] as? NSNumber)?.intValue
            self?.volumeChanged(to: value, from: "system", reason: reason, sequence: sequence)
        })
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.evaluate() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.async { [weak self] in
            guard let self, self.observation != nil else { return }
            self.installVolumeView()
            self.send(note: "watching at \(Self.percent(session.outputVolume)), slider \(self.slider() != nil ? "ready" : "missing")")
            self.evaluate()
        }
    }

    /// Stops watching, giving the iPhone its volume back first.
    func stop() {
        disengage()
        observation?.invalidate()
        observation = nil
        timer?.invalidate()
        timer = nil
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers = []
        restoreCheck?.cancel()
        restoreCheck = nil
        restoring = nil
        lastBySource = [:]
    }

    /// Engages while sharing with sound on the PC, and lets go otherwise.
    private func evaluate() {
        let reason = inactiveReason()
        if reason == nil, !engaged {
            engaged = true
            let current = currentLevel()
            // Zero is not taken as the person's level: it is what this relay
            // holds, and what an interrupted hold could have left behind.
            if !needsRestoration { ownVolume = current }
            UserDefaults.standard.set(true, forKey: Self.holdingKey)
            send(note: "engaged: iPhone volume \(Self.percent(ownVolume ?? 0)) remembered, held at \(Self.percent(Self.holdLevel))")
            if current > Self.holdLevel + Self.sameLevel { undone = (current, Date()) }
            put(Self.holdLevel)
        } else if let reason, engaged {
            send(note: "released: \(reason)")
            disengage()
        } else if reason != nil, !engaged, needsRestoration {
            restoreOwnVolume()
        } else if let reason, reason != lastReason {
            send(note: "idle: \(reason)")
        }
        lastReason = reason
    }

    private func disengage() {
        guard engaged else { return }
        engaged = false
        lastRecoveryAttempt = .distantPast
        restoreOwnVolume()
    }

    private func restoreOwnVolume() {
        guard restoring == nil, Date().timeIntervalSince(lastRecoveryAttempt) >= 3,
              let own = ownVolume, (0...1).contains(own) else { return }
        lastRecoveryAttempt = .now
        if abs(currentLevel() - own) < Self.sameLevel {
            confirmRestoration()
        } else {
            put(own, releasingHold: true)
        }
    }

    private func confirmRestoration() {
        UserDefaults.standard.set(false, forKey: Self.holdingKey)
        didRestore()
    }

    private var systemReportsNoted = 0

    private func volumeChanged(to value: Float, from source: String, reason: String?, sequence: Int?) {
        if heardFrom.insert(source).inserted { send(note: "first volume report from \(source)") }
        if source == "system", systemReportsNoted < 6 {
            systemReportsNoted += 1
            send(note: "system report \(Self.percent(value)), reason \(reason ?? "none")")
        }
        let explicit = reason == "ExplicitVolumeChange"
        let previous = lastBySource[source] ?? value
        lastBySource[source] = value
        if explicit, !engaged, restoring == nil, needsRestoration, source == primarySource, inactiveReason() != nil {
            ownVolume = value
            confirmRestoration()
            return
        }
        evaluate()
        guard engaged else {
            if let target = restoring, source == primarySource, abs(value - target) < Self.sameLevel {
                restoreConfirmed = true
                return
            }
            // The person's own level, unless it is this relay putting one back.
            if value > Self.ownLevelFloor, restoring.map({ abs(value - $0) >= Self.sameLevel }) ?? true,
               !UserDefaults.standard.bool(forKey: Self.holdingKey) {
                ownVolume = value
            }
            return
        }
        // One press, two reports: count the source that reports where we are.
        guard source == primarySource else { return }
        if let target = restoring, abs(value - target) < Self.sameLevel {
            restoreConfirmed = true
            return  // our own correction
        }
        if let undone, Date().timeIntervalSince(undone.at) < 1.5, abs(value - undone.level) < Self.sameLevel {
            self.undone = nil
            return  // iOS put back the level our correction replaced
        }
        if abs(value - previous) >= Self.sameLevel {
            press(value > previous)
            put(Self.holdLevel)
        } else if source == "system", explicit, value < Self.sameLevel {
            // At zero a volume-down press can't move the level, but iOS still
            // says so, twice: count one press per sequence number, or per moment.
            let now = Date()
            if let last = lastFloorPress,
               (sequence != nil && last.sequence == sequence) || now.timeIntervalSince(last.at) < 0.12 {
                return
            }
            lastFloorPress = (now, sequence)
            press(false)
        }
    }

    private func put(_ value: Float, releasingHold: Bool = false) {
        restoring = value
        restoreConfirmed = false
        installVolumeView()
        guard let slider = slider() else {
            restoring = nil
            send(note: "no system volume slider")
            stuck()
            return
        }
        slider.setValue(value, animated: false)
        slider.sendActions(for: .valueChanged)
        restoreCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.restoring == value else { return }
            self.restoring = nil
            let now = self.currentLevel()
            if self.restoreConfirmed || abs(now - value) < Self.sameLevel {
                if releasingHold && !self.engaged { self.confirmRestoration() }
            } else {
                self.send(note: "volume stayed at \(Self.percent(now)), wanted \(Self.percent(value))")
                self.stuck()
            }
        }
        restoreCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: check)
    }

    private func send(note text: String) {
        guard notesLeft > 0 else { return }
        notesLeft -= 1
        note(text)
    }

    private static func percent(_ value: Float) -> String {
        value > 0 && value < 0.1 ? String(format: "%.1f%%", value * 100) : "\(Int((value * 100).rounded()))%"
    }

    private func slider() -> UISlider? {
        guard let view = volumeView else { return nil }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return Self.findSlider(in: view)
    }

    private static func findSlider(in view: UIView) -> UISlider? {
        for child in view.subviews {
            if let slider = child as? UISlider { return slider }
            if let slider = findSlider(in: child) { return slider }
        }
        return nil
    }

    /// The system slider only moves the volume while it is in a window.
    private func installVolumeView() {
        if let view = volumeView, view.window != nil { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
        // In the window at almost no opacity: iOS skips building views placed
        // far outside it.
        let view = volumeView ?? MPVolumeView(frame: CGRect(x: 0, y: 0, width: 120, height: 40))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        window.addSubview(view)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        volumeView = view
    }
}

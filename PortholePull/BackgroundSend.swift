import ActivityKit
import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

/// The progress of a file going to the PC (or, as `receiving`, coming from
/// it) where the person sees it outside Porthole. First iOS's own transfer
/// card (iOS 26): it looks like a notification, with the progress and iOS's
/// stop button. If iOS won't give that (it checks the app's identity, which
/// an installer can change), a Live Activity with the same content.
/// iOS lets either start only while Porthole is open.
final class BackgroundSend {
    static let shared = BackgroundSend(incoming: false)
    /// The same for a file arriving from the PC.
    static let receiving = BackgroundSend(incoming: true)

    private let incoming: Bool
    private var task: AnyObject?
    private var systemCard = false
    private var activity: Activity<TransferActivityAttributes>?
    private var onExpire: ((Bool) -> Void)?
    private var amount = ""
    private var fraction = 0.0
    private var transferID: String?
    private var presentationID: String?
    private var shownAt = Date.distantPast
    private var stopObserver: NSObjectProtocol?

    private init(incoming: Bool) {
        self.incoming = incoming
        stopObserver = NotificationCenter.default.addObserver(forName: .portholeStopTransfer, object: nil,
                                                              queue: .main) { [weak self] note in
            guard let self, (note.userInfo?["incoming"] as? Bool) == self.incoming,
                  let identity = note.userInfo?["presentationID"] as? String,
                  self.presentationID == identity else { return }
            DiagnosticLog.note("progress: Stop tapped (\(self.incoming ? "receiving" : "sending"))")
            let expire = self.onExpire
            self.end(success: false)
            expire?(true)
        }
    }

    /// From the foreground, as the person taps Send (or as a file starts
    /// arriving). True is reserved for the explicit Stop intent.
    func begin(transferID: String, fraction: Double = 0, amount: String = "",
               onExpire: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            self.end(success: false)
            self.transferID = transferID
            self.presentationID = UUID().uuidString
            self.onExpire = onExpire
            self.amount = amount
            self.fraction = fraction
            if self.startSystemCard() { return }
            self.startLiveActivity()
        }
    }

    private var progressTitle: String { incoming ? "Receiving files" : "Sending files" }

    /// iOS's own card. Its identifier starts with the app's identity as
    /// installed (an installer may add to it), which Info.plist allows with
    /// a wildcard.
    private func startSystemCard() -> Bool {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *), let presentationID else { return false }
        let bundle = Bundle.main.bundleIdentifier ?? "local.porthole.pull"
        let identifier = "\(bundle).transfer.\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            guard let continued = task as? BGContinuedProcessingTask, let self else {
                task.setTaskCompleted(success: false)
                return
            }
            self.attach(continued, presentationID: presentationID)
        }
        guard registered else {
            DiagnosticLog.note("progress: iOS didn't accept \(identifier) (not in Info.plist); using a Live Activity")
            return false
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: progressTitle,
                                                       subtitle: amount.isEmpty ? "Starting" : amount)
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            systemCard = true
            DiagnosticLog.note("progress: iOS's own card for \(progressTitle)")
            return true
        } catch {
            DiagnosticLog.note("progress: iOS refused its own card (\(error)); using a Live Activity")
            return false
        }
        #else
        return false
        #endif
    }

    private func startLiveActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            DiagnosticLog.note("progress: Live Activities are turned off for Porthole in Settings")
            return
        }
        let state = TransferActivityAttributes.ContentState(fraction: fraction, name: "", amount: amount)
        do {
            activity = try Activity.request(attributes: TransferActivityAttributes(title: progressTitle, incoming: incoming,
                                                                                   presentationID: presentationID),
                                            content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            shownAt = Date()
            DiagnosticLog.note("progress: Live Activity for \(progressTitle)")
        } catch {
            DiagnosticLog.note("progress: iOS refused the Live Activity for \(progressTitle): \(error)")
        }
    }

    func update(transferID: String, fraction: Double, amount: String) {
        DispatchQueue.main.async {
            guard self.transferID == transferID else { return }
            let next = min(1, max(0, fraction))
            self.fraction = next
            self.amount = amount
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), let task = self.task as? BGContinuedProcessingTask {
                task.progress.completedUnitCount = Int64(next * 1000)
                task.updateTitle(self.progressTitle, subtitle: amount)
                return
            }
            #endif
            // About once a second: iOS limits how often a Live Activity redraws.
            guard let activity = self.activity, Date().timeIntervalSince(self.shownAt) >= 1 else { return }
            self.shownAt = Date()
            let state = TransferActivityAttributes.ContentState(fraction: next, name: "", amount: amount)
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        }
    }

    /// Progress is showing outside Porthole. Main thread.
    var isRunning: Bool { systemCard || activity != nil }

    func finish(transferID: String, success: Bool) {
        DispatchQueue.main.async {
            guard self.transferID == transferID else { return }
            self.end(success: success)
        }
    }

    private func end(success: Bool) {
        transferID = nil
        presentationID = nil
        onExpire = nil
        systemCard = false
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        }
        #endif
        task = nil
        guard let activity else { return }
        self.activity = nil
        let state = TransferActivityAttributes.ContentState(fraction: success ? 1 : fraction, name: "",
                                                             amount: success ? "Done" : amount)
        Task {
            await activity.end(ActivityContent(state: state, staleDate: nil),
                               dismissalPolicy: success ? .after(.now + 4) : .immediate)
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask, presentationID: String) {
        guard self.presentationID == presentationID else {
            task.setTaskCompleted(success: false)
            return
        }
        self.task = task
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64(fraction * 1000)
        task.updateTitle(progressTitle, subtitle: amount.isEmpty ? "Starting" : amount)
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.presentationID == presentationID else { return }
                // iOS does not distinguish a Stop tap from other expiration causes.
                DiagnosticLog.note("progress: iOS ended transfer activity")
                let expire = self.onExpire
                self.end(success: false)
                expire?(false)
            }
        }
    }
    #endif

    static var appInForeground: Bool {
        if Thread.isMainThread { return UIApplication.shared.applicationState == .active }
        return DispatchQueue.main.sync { UIApplication.shared.applicationState == .active }
    }
}

/// Notifications about sending to the PC. Shown when Porthole is not on
/// screen; tapping one opens Porthole where it continues.
enum SendNotice {
    static let key = "porthole.send"
    enum Action: String { case resume, handoff, open }

    static func sent(to pc: String, first: String, more: Int, thumbnail: URL?) {
        post(title: "Sent to \(pc)", body: more > 0 ? "\(first) and \(more) more" : first,
             action: .open, thumbnail: thumbnail)
    }

    static func paused(_ reference: OutboundTransferReference) {
        post(title: "Sending paused", body: "Open Porthole to review the remaining files.",
             action: .resume, thumbnail: nil, details: reference.notification)
    }

    static func post(title: String, body: String, action: Action, thumbnail: URL?, details: [String: String] = [:]) {
        // File notifications off in Settings: no alert about a send either.
        guard PhoneNotice.enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = details.merging([key: action.rawValue]) { _, action in action }
        content.threadIdentifier = key
        if let thumbnail, let attachment = try? UNNotificationAttachment(identifier: "thumbnail", url: thumbnail) {
            content.attachments = [attachment]
        }
        let request = UNNotificationRequest(identifier: "\(key).\(action.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func clear() {
        let ids = [Action.resume, .handoff, .open].map { "\(key).\($0.rawValue)" }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
}

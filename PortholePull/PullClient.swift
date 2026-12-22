import Combine
import Foundation
import ImageIO
import CryptoKit
import Network
import Photos
import UIKit
import UniformTypeIdentifiers
import UserNotifications

extension Notification.Name {
    static let portholeOpenReceived = Notification.Name("porthole.openReceived")
    static let portholeSendNotice = Notification.Name("porthole.sendNotice")
}

enum PhoneNotice {
    static let enabledKey = "porthole.fileNotificationsEnabled"
    static let receivedID = "porthole.receive.ready"
    static let progressID = "porthole.receive.show"
    // Main queue, like the published Activity history.
    private static var inboxRevision = 0
    private static var unread: [ReceivedFileReference] = []
    private static var announceReceived = false

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static func syncReceived(_ files: [ReceivedFileReference], newReceipt: Bool) {
        guard enabled, inboxRevision == 0 || unread != files || newReceipt else { return }
        unread = files
        announceReceived = !files.isEmpty && (announceReceived || newReceipt)
        inboxRevision += 1
        let revision = inboxRevision
        let center = UNUserNotificationCenter.current()
        if files.isEmpty { remove([receivedID]) }
        center.getDeliveredNotifications { notifications in
            DispatchQueue.main.async {
                guard enabled, revision == inboxRevision else { return }
                let requests = notifications.map(\.request)
                let previous = requests.first { $0.identifier == receivedID }
                let announce = announceReceived
                announceReceived = false
                let unreadIDs = Set(files.map(\.id))
                let unreadNames = Set(files.map(\.name))
                let legacy = requests.filter { $0.content.userInfo["file"] is String }
                let obsolete = legacy.filter { request in
                    if announce || previous != nil { return true }
                    if let file = reference(in: request.content.userInfo) { return !unreadIDs.contains(file.id) }
                    return !unreadNames.contains(request.content.userInfo["file"] as? String ?? "")
                }
                if !obsolete.isEmpty { remove(obsolete.map(\.identifier)) }
                guard !files.isEmpty, announce || previous != nil else { return }
                let content = UNMutableNotificationContent()
                content.title = "Porthole"
                content.body = files.count == 1 ? "A received file is ready." : "\(files.count) received files are ready."
                content.threadIdentifier = "porthole.receive"
                if files.count == 1, let file = files.first, let encoded = try? JSONEncoder().encode(file) {
                    content.userInfo["reference"] = encoded
                }
                if let previous, previous.content.body == content.body,
                   reference(in: previous.content.userInfo) == reference(in: content.userInfo) { return }
                if announce && previous == nil && legacy.isEmpty { content.sound = .default }
                else { content.interruptionLevel = .passive }
                center.add(UNNotificationRequest(identifier: receivedID, content: content, trigger: nil)) { _ in
                    DispatchQueue.main.async {
                        if !enabled || unread.isEmpty { remove([receivedID]) }
                    }
                }
            }
        }
    }

    static func reference(in payload: [AnyHashable: Any]) -> ReceivedFileReference? {
        (payload["reference"] as? Data).flatMap { try? JSONDecoder().decode(ReceivedFileReference.self, from: $0) }
    }

    static func remove(_ identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// A photo or video dragged to the PC from the shared screen. Quiet (no
    /// sound, no lit screen: the person is watching the PC), and grouped so
    /// several drags stack into one entry.
    static func originalSent(_ name: String, to pc: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Sent to \(pc)"
        content.body = name
        content.threadIdentifier = "porthole.drag"
        content.interruptionLevel = .passive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "porthole.drag.\(UUID().uuidString)",
                                                                    content: content, trigger: nil))
    }

    static func removePreviousFileAlerts() {
        guard !enabled else { return }
        inboxRevision += 1
        unread = []
        announceReceived = false
        remove([receivedID, progressID])
        let center = UNUserNotificationCenter.current()
        func shouldRemove(_ request: UNNotificationRequest) -> Bool {
            request.content.userInfo["file"] is String || request.identifier.hasPrefix("porthole.drag.")
                || request.identifier.hasPrefix(SendNotice.key + ".")
        }
        center.getPendingNotificationRequests { requests in
            center.removePendingNotificationRequests(withIdentifiers: requests.filter(shouldRemove).map(\.identifier))
            center.getDeliveredNotifications { notifications in
                center.removeDeliveredNotifications(withIdentifiers: notifications.map(\.request)
                    .filter(shouldRemove).map(\.identifier))
            }
        }
    }
}

final class NoticeDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NoticeDelegate()
    private static var pendingFiles: [ReceivedFileReference] = []
    private static var pendingReceiveDestination: WidgetDestination?
    private static var pendingSendAction: (action: SendNotice.Action, batchID: UUID?)?

    static func takeSendAction(canResume: Bool) -> (action: SendNotice.Action, batchID: UUID?)? {
        guard pendingSendAction?.action != .resume || canResume else { return nil }
        defer { pendingSendAction = nil }
        return pendingSendAction
    }

    static func takePendingFiles() -> [ReceivedFileReference] {
        defer { pendingFiles.removeAll() }
        return pendingFiles
    }

    static func takeReceiveDestination() -> WidgetDestination? {
        defer { pendingReceiveDestination = nil }
        return pendingReceiveDestination
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // The in-app glass arrival banner is the foreground presentation.
        let offer = notification.request.content.categoryIdentifier == RemoteFileAlerts.category
        completionHandler(PhoneNotice.enabled ? (offer ? [.banner, .list] : [.list]) : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        let payload = request.content.userInfo
        if request.content.categoryIdentifier == RemoteFileAlerts.category,
           request.trigger is UNPushNotificationTrigger,
           [UNNotificationDefaultActionIdentifier, RemoteFileAlerts.accept].contains(response.actionIdentifier),
           let fingerprint = payload["pc"] as? String, TrustedPeer.isChannelTicket(fingerprint) {
            DispatchQueue.main.async {
                RemoteFileAlerts.didOpen(fingerprint)
                completionHandler()
            }
            return
        }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { completionHandler(); return }
        if let action = (payload[SendNotice.key] as? String).flatMap(SendNotice.Action.init(rawValue:)) {
            let batchID = (payload["porthole.send.batch"] as? String).flatMap(UUID.init(uuidString:))
            DispatchQueue.main.async {
                Self.pendingSendAction = (action, batchID)
                NotificationCenter.default.post(name: .portholeSendNotice, object: nil)
                completionHandler()
            }
            return
        }
        let reference = PhoneNotice.reference(in: payload)
            ?? (payload["file"] as? String).flatMap { ReceivedFileWriter.validName($0) ? ReceivedFileReference(name: $0) : nil }
        DispatchQueue.main.async {
            if let reference {
                Self.pendingFiles.append(reference)
            } else if request.identifier == PhoneNotice.receivedID {
                Self.pendingReceiveDestination = .received
            } else if request.identifier == PhoneNotice.progressID {
                Self.pendingReceiveDestination = .transfer
            }
            if reference != nil || Self.pendingReceiveDestination != nil {
                NotificationCenter.default.post(name: .portholeOpenReceived, object: nil)
            }
            completionHandler()
        }
    }
}

final class PullClient: ObservableObject {
    @Published var status = ""
    @Published var address = ""
    @Published private(set) var linked = false
    /// The PC's hostname, as advertised on this Wi-Fi.
    @Published private(set) var deviceName = ""
    @Published private(set) var clipStatus = ""
    @Published private(set) var clipboardSyncEnabled = true
    private let clipboardPreference = ClipboardSyncPreference()
    private var inputPreference = InputControlPreference()
    private var expectedInputReceipt: String?
    private var requestedInputID: String?
    private var inputVerification: InputVerificationAttempt?
    private var inputVerificationTimer: DispatchWorkItem?
    private var expectedClipboardReceipt: String?
    private var proposedClipboardGeneration: Int?
    private var acceptedClipboardGeneration: Int?
    private var clipboardReceiptTimer: DispatchWorkItem?
    private var pairingKey: String?
    private var savedPCSearch: SavedPCConnection?
    private var pairingCommitted = false
    private var enrolling = false
    private var pendingPairingCapabilities: [String] = []
    private var originalReceipt: (id: UUID, name: String, bytes: Int64, source: TransferSource)?
    private var originalTimer: DispatchWorkItem?
    private var sendingOriginal = false
    private var originalBodyQueued = false
    private var originalEarlyReceipt: Bool?
    private var originalDownload: PhotoExportStaging?
    private var originalAccessMonitor: DispatchSourceTimer?
    private var choiceTimer: DispatchWorkItem?
    private final class CancellationFlag {
        private let lock = NSLock()
        private var stopped = false
        func cancel() { lock.lock(); stopped = true; lock.unlock() }
        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }
    }
    private var matchCancellation: CancellationFlag?
    /// The thumbnails around the one the next PULL asks for.
    private var pullGrid: GridMatch.Query?
    /// Several photos dragged at once are asked for one after another: the next ask can
    /// arrive just before the last file is finished with here.
    private var nextPull: (line: String, grid: GridMatch.Query?)?
    private struct DeferredLine {
        let text: String
        let queued: (() -> Void)?
    }
    private var deferredLines: [DeferredLine] = []
    @Published private(set) var clipboardLinkReady = false
    @Published private(set) var inputControlsEnabled = true
    @Published private(set) var inputScreenSharingOnly = true
    @Published private(set) var inputControlSupported = false
    @Published private(set) var inputSettingsApplied = false
    @Published private(set) var inputVerificationSupported = false
    @Published private(set) var inputVerificationStatus: InputVerificationStatus = .required
    struct Arrival: Equatable {
        var id = UUID()
        var name: String
        var file: URL?
        var reference: ReceivedFileReference? = nil
        var warning: String? = nil
    }
    @Published var arrival: Arrival?
    struct ReceiveProgress: Equatable {
        typealias Phase = WidgetInboxSnapshot.ReceivePhase
        let transferID: String
        let name: String
        let bytes: Int
        let received: Int
        let phase: Phase
        /// The PC's own name, as everywhere else in Porthole.
        var from = "PC"
        var failure: String?

        var fraction: Double { bytes > 0 ? min(1, Double(received) / Double(bytes)) : 0 }
        var amount: String {
            let got = ByteCountFormatter.string(fromByteCount: Int64(received), countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            return "\(got) of \(total)"
        }

        var message: String {
            switch phase {
            case .receiving: return "Receiving from \(from)"
            case .saving: return "Saving to Files"
            case .interrupted: return "Transfer interrupted. It continues when \(from) is back."
            case .failed: return failure ?? "Unable to save the file. Send it again from \(from)."
            }
        }
    }
    @Published private(set) var receiveProgress: ReceiveProgress?
    private var readyToPresentReceive: (id: String, since: ContinuousClock.Instant)?
    private var lastReceiveNotice: (time: Date, percent: Int, phase: ReceiveProgress.Phase)?
    @Published private(set) var choiceIDs: [String] = []
    /// Counts the questions: the same items can be asked about again.
    private(set) var choiceRound = 0
    /// Files and copies that moved between this iPhone and the PC, newest first.
    typealias ActivityItem = ActivityRecord
    @Published private(set) var history: [ActivityItem] = []
    @Published private(set) var saveFolderName = "On My iPhone › Porthole"
    @Published private(set) var usesCustomSaveFolder = false
    @Published private(set) var unreadReceived = 0
    @Published private(set) var fileNotificationsEnabled = PhoneNotice.enabled
    @Published private(set) var notificationAuthorization: UNAuthorizationStatus?
    private var requestingNotificationPermission = false
    private let widgetInbox = WidgetInboxPublisher()
    private var hasReceivedFiles = UserDefaults.standard.bool(forKey: "porthole.hasReceivedFiles")
    @Published var activityMessage = ""
    @Published var storageMessage = ""
    @Published private(set) var cacheMessage = ""
    @Published private(set) var clearingCache = false
    private var cacheSuccessDismissal: DispatchWorkItem?
    @Published private(set) var unfinishedReceiveBytes: Int64 = 0
    @Published private(set) var clipboardHistoryEnabled = UserDefaults.standard.bool(forKey: "porthole.clipboardHistory")
    // Access historyRecords and its load state only on historyQueue.
    private var historyLoaded = false
    private var historyRecords: [ActivityItem] = []
    private var historyAllowsClipboard = UserDefaults.standard.bool(forKey: "porthole.clipboardHistory")
    private let fileQueue = DispatchQueue(label: "porthole.files")
    private let sessionStartedAt = Date()
    private let fileStorage: ReceivedFileStorage = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return ReceivedFileStorage(defaultFolder: docs,
                                   legacyDefaultFolder: docs.appendingPathComponent("Porthole", isDirectory: true),
                                   previewFolder: FileManager.default.temporaryDirectory.appendingPathComponent("PortholePreviews", isDirectory: true))
    }()
    private let historyStore: ActivityHistoryStore = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return ActivityHistoryStore(root: support.appendingPathComponent("PortholeActivity", isDirectory: true))
    }()
    private let queue = DispatchQueue(label: "porthole.pull")
    /// The link to a PC through the USB cable (no Wi-Fi needed).
    private let cableTunnel = CableTunnel()
    private var connection: NWConnection?
    private var buffer = Data()
    private var greeted = false
    private var remoteAlertsReady = false
    private var transportPeer: TrustedPeer?
    private var handshakeTimer: DispatchWorkItem?
    private var waitingForLocalNetwork = false
    private var frameTimer: DispatchWorkItem?
    private var inputReceiptTimer: DispatchWorkItem?
    private var matching = false
    private let matchQueue = DispatchQueue(label: "porthole.match", qos: .userInitiated)
    private let clipboardImageQueue = DispatchQueue(label: "porthole.clipboard.images", qos: .userInitiated)
    private let historyQueue = DispatchQueue(label: "porthole.history", qos: .utility)
    private var requestedPeer: TrustedPeer?
    private var disconnectedByPC = false
    /// The PC is using another saved iPhone: no reconnecting on its own until
    /// the person opens Porthole or connects.
    private var waitingForOtherIPhone = false
    /// On `queue`: this connection asks to become the PC's active iPhone.
    private var claimsWhenOther = false
    private var connecting = false
    @Published private(set) var fileSendPeer: TrustedPeer? {
        didSet {
            guard fileSendPeer?.id != oldValue?.id else { return }
            cableNotice = nil
            cableQuestion = nil
            heldWanted = false
            heldOrientation.stop()
            // The PC tells a reconnecting app again while the cable is still shared.
            cableSharing = nil
            cableReady = false
        }
    }
    @Published private(set) var broadcastStatus: TrustedBroadcastStatus?
    /// The PC asks whether its cable picture is this iPhone's screen
    /// (CableControl). Main thread.
    @Published private(set) var cableQuestion: CableControl.Question?
    /// The screen is shared through the cable (this iPhone confirmed it). Main thread.
    @Published private(set) var cableSharing: CableControl.Sharing?
    /// An iPhone is on the PC's cable and can be shown: Share Screen offers Over Cable. Main thread.
    @Published private(set) var cableReady = false
    /// The PC asked how the phone is held (HELD?): told while its cable
    /// picture is shown. Main thread.
    private var heldWanted = false
    private let heldOrientation = HeldOrientation()
    /// The connection runs through USB; the ways the app can reach the PC now.
    @Published private(set) var connectedViaUSB = false
    @Published private(set) var usbRoute = false
    @Published private(set) var wifiRoute = false
    /// Chosen Wi-Fi while USB is there (until unplugged). Main thread.
    private var preferWiFi = false
    private var wifiReachable = false
    private var wifiCheckedAt: Date?
    private var nextWiFiCheck = Date.distantPast
    private var sentRoutes: String?
    private var routeTimer: Timer?
    /// What Share was last told (CableOnlyHint), and when.
    private var cableOnlyNoted: (fingerprint: String?, at: Date)?
    private var cableNotice: CableControl.Notice?
    /// When sharing through the cable began, kept across reconnects of the app.
    private var cableStart: (serial: UInt32, pairing: UUID, since: Date)?
    private let cableAllowance = CableAllowance()
    @Published private(set) var sharedPairingReady = false
    /// Saved PCs, in the order they were added, and the selected one's ID.
    @Published private(set) var savedPCs: [SavedPC] = []
    @Published private(set) var selectedPCID: String?
    private var savedPCRegistry = SavedPCRegistry()
    /// False while the list couldn't be written; the next change tries again.
    private var savedPCsPersisted = true
    private static let localSavedPCs = SavedPCStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PortholePairing", isDirectory: true))
    /// In the App Group, so Share › Porthole lists the same PCs. Without it the list
    /// stays in the app, and Share offers only the selected PC as before.
    private var savedPCStore: SavedPCStore { SavedPCStore.shared() ?? Self.localSavedPCs }
    private let savedPeerKey = "porthole.secure-peer"
    private let lineLimit = 24 * 1024
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    private var backgroundAudio: CompanionBackgroundAudio?
    // Experiment: the volume buttons change the PC's volume while sharing with sound there.
    private lazy var volumeRelay = VolumeButtonRelay(
        inactiveReason: { [weak self] in
            // Not `self?.volumeButtonsIdleReason() ?? ...`: nil there means active.
            guard let self else { return "no connection" }
            return self.volumeButtonsIdleReason()
        },
        press: { [weak self] louder in self?.sendVolume(louder ? "up" : "down") },
        stuck: { [weak self] in self?.sendVolume("stuck") },
        note: { [weak self] text in self?.sendVolume("note " + text) })
    // Main thread copy of volumeReady.
    private var volumeLinkReady = false
    private weak var index: PhotoIndex?
    // Accessed only on queue. Explicit selection bypasses visual matching once.
    private var syncReady = false
    // Accessed only on queue. The PC accepts the sound choice.
    private var soundReady = false
    // Accessed only on queue. The PC takes volume button presses.
    private var volumeReady = false
    private var didReclaimStaging = false
    private var receivingRecoveryScheduled = false
    private var foreground = true
    private var exporting = false
    private var bodyLeft = 0
    private var bodyKind: Character = "T"
    private var bodyClipboardGeneration: Int?
    private var body = Data()
    private var pendingData: Data?
    private var pendingClipboardGeneration: Int?
    private var pendingKind: Character = "T"
    private var seenCount = -1
    private var writingRemote = false
    private var lastRemoteClipboardAt: DispatchTime?
    private var decodingRemoteClipboard = false
    private var choicePending = false
    private var pushLeft = 0
    private var pushChunkLeft = 0
    private var chunkedPush = false
    /// The person cancelled the file arriving now: its remaining bytes are
    /// let go until the PC confirms with ENDPUSH.
    private var pushStopping = false
    /// A file the PC paused to let a drag through: how far it got, and its
    /// checksum so far, so it continues without reading that part again.
    private var pausedPush: (id: String, offset: Int, hasher: SHA256?)?
    /// Files cancelled while being saved, read on the saving queue.
    private var pushCancellation: CancellationFlag?
    private var activeObserver: NSObjectProtocol?
    private var lastReceiveProgressAt = DispatchTime(uptimeNanoseconds: 0)
    private var pushStage: IncomingTransferStore.Stage?
    /// The checksum of an incoming file, taken as it arrives, so a large
    /// file isn't read a second time to check it.
    private var pushHasher: SHA256?
    private var pushTransfer: IncomingTransfer?
    private var incomingOperation: UUID?
    private var incomingHeartbeat: DispatchWorkItem?
    // Only the main queue touches UIKit background task identifiers.
    private var receiveBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private let incomingQueue = DispatchQueue(label: "porthole.incoming", qos: .utility)
    private let incomingStore = IncomingTransferStore(root: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PortholeIncoming", isDirectory: true))

    init() {
        saveFolderName = fileStorage.folderName
        usesCustomSaveFolder = fileStorage.usesCustomFolder
        clipboardSyncEnabled = clipboardPreference.generation != nil
        inputControlsEnabled = inputPreference.enabled
        inputScreenSharingOnly = inputPreference.screenSharingOnly
        // iOS starts the Lock Screen progress only while Porthole is open:
        // a file that began arriving in the background gets it now.
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            guard let self, let receive = self.receiveProgress else { return }
            self.showReceiveProgress(receive)
        }
        loadSavedPCs()
        cableTunnel.onArrival = { [weak self] fingerprint in
            DispatchQueue.main.async { self?.cableLinkArrived(fingerprint) }
        }
        // Files go the way the session goes: through the cable when it does.
        let tunnel = cableTunnel
        TrustedPeerTransport.cableRoute = { peer, port in
            guard port.rawValue == 47733, let fingerprint = TrustedPeer.normalizeFingerprint(peer.fingerprint),
                  tunnel.carries(fingerprint) else { return nil }
            return NWEndpoint.Port(rawValue: CableControl.filesRelayPort)
        }
        cableTunnel.start()
        routeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateRoutes()
        }
    }

    /// Which ways reach the PC now, shown here and told to the PC (ROUTES).
    /// Main thread, every 2 s.
    private func updateRoutes() {
        let fingerprint = requestedPeer.flatMap { TrustedPeer.normalizeFingerprint($0.fingerprint) }
        let viaUSB = linked && fingerprint.map { cableTunnel.carries($0) } == true
        let usb = viaUSB || fingerprint.map { cableTunnel.isAvailable(for: $0) } == true
        if !usb { preferWiFi = false } // unplugged: USB first again next time
        // Over USB, a quiet check now and then says whether Wi-Fi reaches the PC too.
        if viaUSB, foreground, let peer = requestedPeer, Date() >= nextWiFiCheck {
            nextWiFiCheck = Date().addingTimeInterval(30)
            checkWiFi(peer)
        }
        let wifiFresh = wifiCheckedAt.map { Date().timeIntervalSince($0) < 75 } == true
        let wifi = linked && (!viaUSB || (wifiReachable && wifiFresh))
        noteCableOnly(viaUSB && !wifi ? fingerprint : nil)
        if connectedViaUSB != viaUSB { connectedViaUSB = viaUSB }
        if usbRoute != (linked && usb) { usbRoute = linked && usb }
        if wifiRoute != wifi { wifiRoute = wifi }
        guard linked, let peerID = fileSendPeer?.id else {
            sentRoutes = nil
            return
        }
        let line = CableControl.routesLine(usb: usb, wifi: wifi)
        guard line != sentRoutes else { return }
        queue.async {
            guard self.greeted, self.transportPeer?.id == peerID else { return }
            self.send(line)
            DispatchQueue.main.async { self.sentRoutes = line }
        }
    }

    /// Tells Share whether the PC is reachable only over USB: on a change, and
    /// again each minute while it is.
    private func noteCableOnly(_ fingerprint: String?) {
        if let noted = cableOnlyNoted, noted.fingerprint == fingerprint,
           fingerprint == nil || Date().timeIntervalSince(noted.at) < 60 { return }
        cableOnlyNoted = (fingerprint, Date())
        CableOnlyHint.set(fingerprint)
    }

    /// Whether the PC answers over Wi-Fi: a pinned TLS handshake to it that
    /// ends before saying hello, so the PC keeps no trace of it.
    private func checkWiFi(_ peer: TrustedPeer) {
        let link = TrustedPeerTransport.connection(to: peer, port: 47731, wifiOnly: true)
        var finished = false
        let finish: (Bool) -> Void = { reached in
            guard !finished else { return }
            finished = true
            link.stateUpdateHandler = nil
            link.cancel()
            DispatchQueue.main.async {
                self.wifiReachable = reached
                self.wifiCheckedAt = Date()
            }
        }
        link.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .waiting, .failed, .cancelled: finish(false)
            default: break
            }
        }
        link.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { finish(false) }
    }

    /// Moves the connection to USB or to Wi-Fi, when both reach the PC. Main thread.
    func useRoute(usb: Bool) {
        guard let peer = requestedPeer, let fingerprint = TrustedPeer.normalizeFingerprint(peer.fingerprint) else { return }
        if usb {
            preferWiFi = false
            // Otherwise the PC's next link through the cable brings it over.
            if !cableTunnel.carries(fingerprint), cableTunnel.isWaiting(for: fingerprint) {
                cableLinkArrived(fingerprint)
            }
            return
        }
        guard wifiRoute else { return }
        preferWiFi = true
        guard cableTunnel.carries(fingerprint) else { return }
        DiagnosticLog.note("connection: moving to Wi-Fi")
        queue.async {
            guard !self.sendingOriginal, !self.matching, !self.exporting, !self.choicePending else { return }
            self.resetTransport()
            DispatchQueue.main.async { self.reconnectNow(peer) }
        }
    }

    /// Connects again at once, the way the route now says. Main thread.
    private func reconnectNow(_ peer: TrustedPeer) {
        guard requestedPeer?.id == peer.id else { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        setDisconnected()
        connecting = false
        reconnectAttempt = 0
        connectCurrentPeer()
    }

    /// The PC on the cable holds a link open: connect through it to the
    /// selected PC, unless the link over Wi-Fi is busy with a transfer (the
    /// link stays for later). Main thread.
    private func cableLinkArrived(_ fingerprint: String) {
        guard !preferWiFi, let peer = requestedPeer, TrustedPeer.normalizeFingerprint(peer.fingerprint) == fingerprint,
              foreground || backgroundAudio?.requested == true,
              !disconnectedByPC, !waitingForOtherIPhone, receiveProgress == nil,
              PairingCredential.load(peer.credentialProfile) != nil else { return }
        queue.async {
            guard !self.cableTunnel.carries(fingerprint), !self.sendingOriginal, !self.matching,
                  !self.exporting, !self.choicePending else { return }
            self.resetTransport()
            DispatchQueue.main.async { self.reconnectNow(peer) }
        }
    }

    // MARK: Saved PCs

    /// First launch after the update builds the list from the single saved PC, keeping
    /// its Keychain account, its selection and its pending files.
    private func loadSavedPCs() {
        let loaded = savedPCStore.load { (self.savedPeer(), TrustedPeerStore.fileShareAuthorization()) }
        savedPCRegistry = loaded.registry
        savedPCsPersisted = loaded.persisted
        if let saved = savedPeer() {
            var changed = false
            if savedPCRegistry.pc(matching: saved) == nil {
                let migrated = SavedPCRegistry.migrated(from: saved, fileShare: TrustedPeerStore.fileShareAuthorization())
                if let pc = migrated.pcs.first, savedPCRegistry.pcs.count < SavedPCRegistry.limit {
                    savedPCRegistry.pcs.append(pc)
                    changed = true
                }
            }
            if savedPCRegistry.selected == nil, let pc = savedPCRegistry.pc(matching: saved) {
                _ = savedPCRegistry.select(pc.id)
                changed = true
            }
            if changed || !savedPCsPersisted { savedPCsPersisted = savedPCStore.save(savedPCRegistry) }
        }
        publishSavedPCs()
    }

    private func publishSavedPCs() {
        savedPCs = savedPCRegistry.pcs
        selectedPCID = savedPCRegistry.selected
    }

    /// Main thread.
    private func changeSavedPCs(_ change: (inout SavedPCRegistry) -> Void) {
        change(&savedPCRegistry)
        savedPCsPersisted = savedPCStore.save(savedPCRegistry)
        publishSavedPCs()
    }

    func savedPCName(_ pc: SavedPC) -> String { savedPCRegistry.displayName(of: pc) }

    func openRemoteFileAlert(from fingerprint: String) {
        if (requestedPeer ?? savedPeer())?.fingerprint == fingerprint {
            if !linked { connectSavedPC() }
        } else if let pc = savedPCs.first(where: { $0.peer.fingerprint == fingerprint }) {
            selectPC(pc.id)
        }
    }

    /// Makes a saved PC the one for screen sharing, clipboard and Bluetooth
    /// verification, and connects to it. Files to other PCs are unaffected.
    func selectPC(_ id: String) {
        guard let pc = savedPCRegistry.pc(id) else { return }
        let identity = pc.peer
        if let current = requestedPeer ?? savedPeer(), current.samePairing(as: identity) {
            changeSavedPCs { _ = $0.select(id) }
            if !linked { connectSavedPC() }
            return
        }
        guard let data = try? JSONEncoder().encode(identity),
              PairingCredential.load(identity.credentialProfile) != nil,
              PairingCredential.save(String(decoding: data, as: UTF8.self), for: savedPeerKey) else {
            status = "Pair \(pc.name) again with its secure QR code."
            return
        }
        UserDefaults.standard.set(data, forKey: savedPeerKey)
        // The PC connected now loses this iPhone's screen, clipboard and controls.
        reconnectWork?.cancel()
        reconnectWork = nil
        connecting = false
        setDisconnected()
        TrustedPeerStore.clear()
        broadcastStatus = nil
        queue.async { self.resetTransport() }
        changeSavedPCs { _ = $0.select(id) }
        requestedPeer = identity
        address = identity.host
        reconnectAttempt = 0
        connectCurrentPeer()
    }

    func renamePC(_ id: String, to name: String) -> Bool {
        guard savedPCRegistry.pc(id) != nil else { return false }
        var renamed = false
        changeSavedPCs { renamed = $0.rename(id, to: name) }
        if renamed, id == savedPCRegistry.selected, linked, let pc = savedPCRegistry.pc(id) { deviceName = pc.name }
        return renamed
    }

    /// Forgets one saved PC: its pairing, Keychain credential, upload grant and
    /// pending files here. The PC is asked to forget this iPhone too.
    func forgetPC(_ id: String) {
        guard let pc = savedPCRegistry.pc(id) else { return }
        let identity = pc.peer
        if let destination = pc.uploadDestination ?? TrustedPeerStore.load().flatMap({ current in
            current.samePairing(as: identity) ? TrustedPeerStore.fileSharePeer(matching: current) : nil
        }) {
            PairingRevocation.send(to: destination)
        }
        let active = [requestedPeer, savedPeer()].compactMap { $0 }.contains { $0.samePairing(as: identity) }
        changeSavedPCs { _ = $0.forget(id) }
        ShareRecipientSuggestions.forget(identity)
        cableAllowance.forget(identity.fingerprint)
        if active {
            forgetActivePC()
        } else {
            fileQueue.async { Self.discardPendingSends(for: identity) }
            PairingCredential.remove(identity.credentialProfile)
            PendingPairing.clear(for: identity)
        }
    }

    /// Lock Screen and Dynamic Island progress, with iOS's stop button,
    /// for a file arriving from the PC. Main thread.
    private func showReceiveProgress(_ receive: ReceiveProgress) {
        guard readyToPresentReceive?.id == receive.transferID, receive.phase.inProgress,
              UIApplication.shared.applicationState == .active, !BackgroundSend.receiving.isRunning else { return }
        clearReceiveNotice()
        BackgroundSend.receiving.begin(title: "Receiving from \(receive.from)", name: receive.name,
                                       fraction: receive.fraction, amount: receive.phase == .saving ? "Saving" : receive.amount) { [weak self] byPerson in
            if byPerson { self?.cancelReceive() }
        }
    }

    private func updateReceiveNotice(_ receive: ReceiveProgress) {
        guard PhoneNotice.enabled, let ready = readyToPresentReceive, ready.id == receive.transferID,
              ready.since.duration(to: ContinuousClock.now) >= .seconds(2), receive.phase.inProgress,
              UIApplication.shared.applicationState != .active, !BackgroundSend.receiving.isRunning else { return }
        let now = Date()
        let percent = Int(receive.fraction * 100)
        if let last = lastReceiveNotice, last.phase == receive.phase {
            guard now.timeIntervalSince(last.time) >= 5, percent - last.percent >= 5 else { return }
        }
        let content = UNMutableNotificationContent()
        content.title = receive.message
        let status = receive.phase == .saving ? receive.amount : "\(receive.amount) · \(percent)%"
        content.body = "\(receive.name)\n\(status)"
        content.threadIdentifier = "porthole.receive"
        if lastReceiveNotice != nil { content.interruptionLevel = .passive }
        lastReceiveNotice = (now, percent, receive.phase)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: PhoneNotice.progressID, content: content, trigger: nil)) { [weak self] _ in
            DispatchQueue.main.async {
                if !PhoneNotice.enabled || self?.lastReceiveNotice == nil { PhoneNotice.remove([PhoneNotice.progressID]) }
            }
        }
    }

    private func clearReceiveNotice() {
        guard lastReceiveNotice != nil else { return }
        lastReceiveNotice = nil
        PhoneNotice.remove([PhoneNotice.progressID])
    }

    /// Stops the file arriving from the PC. Cancelled means gone: what
    /// arrived is deleted once the PC confirms, and nothing continues it.
    func cancelReceive() {
        queue.async {
            guard let transfer = self.pushTransfer, self.incomingOperation != nil, !self.pushStopping else { return }
            self.pushStopping = true
            self.pushCancellation?.cancel()
            self.send("STOP \(transfer.id)\n")
            BackgroundSend.receiving.finish(success: false)
            DispatchQueue.main.async {
                if self.receiveProgress?.transferID == transfer.id { self.setReceiveProgress(nil) }
            }
        }
    }

    var inputControlSummary: String {
        if !linked { return "Disconnected" }
        if !inputControlsEnabled { return "Disabled" }
        if !inputControlSupported || !inputVerificationSupported { return "PC update required" }
        if !inputSettingsApplied { return "Applying settings" }
        if inputVerificationStatus.inProgress { return "Verifying Bluetooth" }
        return inputVerificationStatus == .verified ? "Bluetooth verified" : "Waiting for Bluetooth"
    }

    var canVerifyInput: Bool {
        linked && inputControlsEnabled && inputSettingsApplied && inputVerificationSupported &&
            !inputVerificationStatus.inProgress && inputVerificationStatus != .verified
    }

    func beginInputVerification() {
        guard canVerifyInput, let peer = fileSendPeer else { return }
        let attempt = InputVerificationAttempt()
        let id = attempt.id
        inputVerification = attempt
        inputVerificationStatus = .waiting
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.inputVerification?.id == id else { return }
            self.cancelInputVerification(message: "Bluetooth verification timed out.")
        }
        inputVerificationTimer = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: timeout)
        queue.async {
            guard self.greeted, self.transportPeer?.id == peer.id else { return }
            guard !self.sendingOriginal else {
                DispatchQueue.main.async {
                    guard self.inputVerification?.id == id else { return }
                    self.endInputVerification(.failed("Try again after the Photos transfer finishes."))
                }
                return
            }
            self.send("IV BEGIN \(id)\n")
        }
    }

    func captureInputVerificationKey(_ usage: Int) {
        guard inputVerificationStatus == .waiting, let id = inputVerification?.id,
              let proof = inputVerification?.acceptKeypadUsage(usage), let peer = fileSendPeer else { return }
        inputVerificationStatus = .confirming
        queue.async {
            guard self.greeted, self.transportPeer?.id == peer.id else { return }
            self.send("IV PROOF \(id) \(proof)\n")
        }
    }

    func cancelInputVerification(message: String? = nil) {
        guard let id = inputVerification?.id else { return }
        if let peer = fileSendPeer {
            queue.async {
                guard self.greeted, self.transportPeer?.id == peer.id else { return }
                self.send("IV CANCEL \(id)\n")
            }
        }
        endInputVerification(message.map(InputVerificationStatus.failed) ?? .required)
    }

    private func endInputVerification(_ status: InputVerificationStatus) {
        inputVerificationTimer?.cancel()
        inputVerificationTimer = nil
        inputVerification = nil
        inputVerificationStatus = status
    }

    func setInputControlsEnabled(_ enabled: Bool) {
        if !enabled {
            cancelInputVerification()
            endInputVerification(.required)
        }
        inputControlsEnabled = enabled
        inputPreference.enabled = enabled
        inputPreference.save()
        sendInputPreferences(restricting: !enabled)
    }

    func setInputScreenSharingOnly(_ enabled: Bool) {
        inputScreenSharingOnly = enabled
        inputPreference.screenSharingOnly = enabled
        inputPreference.save()
        sendInputPreferences(restricting: enabled)
    }

    private func sendInputPreferences(restricting: Bool = false) {
        inputSettingsApplied = false
        guard let peer = fileSendPeer, inputControlSupported else { return }
        let update = inputPreference.update(verificationAvailable: inputVerificationSupported)
        requestedInputID = update.id
        queue.async {
            guard self.greeted, self.transportPeer?.id == peer.id else { return }
            if restricting, self.sendingOriginal {
                self.disconnect(peer, message: "Photos transfer stopped to apply mouse and keyboard settings. Reconnecting…")
                return
            }
            self.expectedInputReceipt = update.receipt
            self.inputReceiptTimer?.cancel()
            self.send(update.command) { [weak self] in
                guard let self, self.expectedInputReceipt == update.receipt else { return }
                self.inputReceiptTimer = self.receiptTimeout(for: peer, message: "The PC did not confirm mouse and keyboard preferences.")
            }
        }
    }

    private func receiptTimeout(for peer: TrustedPeer, message: String) -> DispatchWorkItem {
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.transportPeer?.id == peer.id else { return }
            self.disconnect(peer, message: message)
        }
        queue.asyncAfter(deadline: .now() + 5, execute: timeout)
        return timeout
    }

    var clipboardSummary: String {
        if !clipboardSyncEnabled { return "Disabled" }
        if !linked { return "Waiting for connection" }
        return clipboardLinkReady ? "Enabled · Bidirectional" : "Waiting for PC confirmation"
    }

    func setClipboardSyncEnabled(_ enabled: Bool) {
        guard clipboardSyncEnabled != enabled else { return }
        clipboardPreference.setEnabled(enabled)
        clipboardSyncEnabled = enabled
        clipboardLinkReady = false
        clipStatus = enabled ? "Waiting for PC confirmation." : "Clipboard sync disabled."
        let peerID = fileSendPeer?.id
        queue.async {
            guard let peer = self.transportPeer, peer.id == peerID else { return }
            if !enabled, self.sendingOriginal {
                self.disconnect(peer, message: "Photos transfer stopped to disable clipboard sync. Reconnecting…")
                return
            }
            self.pendingData = nil
            self.pendingClipboardGeneration = nil
            if self.syncReady { self.negotiateClipboard(peer) }
        }
    }

    private func negotiateClipboard(_ peer: TrustedPeer) {
        acceptedClipboardGeneration = nil
        let id = UUID().uuidString.lowercased()
        proposedClipboardGeneration = clipboardPreference.generation
        let value = proposedClipboardGeneration == nil ? 0 : 1
        expectedClipboardReceipt = "SYNC OK \(id) \(value)"
        clipboardReceiptTimer?.cancel()
        send("SYNC \(id) \(value)\n") { [weak self] in
            guard let self, self.expectedClipboardReceipt == "SYNC OK \(id) \(value)" else { return }
            self.clipboardReceiptTimer = self.receiptTimeout(for: peer, message: "The PC did not confirm the clipboard setting.")
        }
    }

    /// Tells the PC where the shared app's sound plays, so both devices show the same choice.
    func setSoundMode(_ mode: SoundMode) {
        queue.async {
            guard self.soundReady else { return }
            self.sendSoundMode(mode)
        }
    }

    // Called on queue.
    private func sendSoundMode(_ mode: SoundMode) {
        guard greeted else { return }
        let id = UUID().uuidString.lowercased()
        send("SOUND \(id) \(mode.rawValue)\n")
    }

    /// Why the volume buttons are the iPhone's own right now, or nil while
    /// they change the PC's volume. Called on main.
    private func volumeButtonsIdleReason() -> String? {
        guard volumeLinkReady else { return "PC did not offer volume" }
        guard linked else { return "not connected" }
        guard TrustedPeerStore.soundMode() == .pc else { return "sound mode \(TrustedPeerStore.soundMode().rawValue)" }
        guard let peer = requestedPeer, let snapshot = TrustedPeerStore.broadcastStatus(),
              snapshot.peerID == peer.stableID else { return "not sharing" }
        guard snapshot.phase == .live || snapshot.phase == .waitingForFrames else {
            return "sharing \(snapshot.phase.rawValue)"
        }
        guard Date().timeIntervalSince(snapshot.updatedAt) < 8 else { return "sharing status old" }
        return nil
    }

    private func sendVolume(_ word: String) {
        queue.async {
            guard self.volumeReady, self.greeted else { return }
            self.send("VOLUME \(word)\n")
        }
    }

    private func sendSystemPhoneName() {
        guard let peer = fileSendPeer,
              let name = Self.displayName(UIDevice.current.name, maxBytes: 63) else { return }
        let hasNameEntitlement = Bundle.main.object(forInfoDictionaryKey: "PortholeDeviceNameEntitlementsSuffix")
            as? String == "-DeviceName"
        guard hasNameEntitlement || name != "iPhone" else { return }
        let announcement = hasNameEntitlement ? "NAME  \(name)\n" : "NAME \(name)\n"
        queue.async {
            if self.transportPeer?.id == peer.id { self.send(announcement) }
        }
    }

    private static func displayName(_ raw: String, maxBytes: Int) -> String? {
        let clean = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }))
        // A name of only blank characters is still the PC's name.
        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? clean : trimmed
        var result = ""
        var remaining = maxBytes
        for character in name {
            let length = String(character).utf8.count
            guard length <= remaining else { break }
            result.append(character)
            remaining -= length
        }
        return result.isEmpty ? nil : result
    }

    private func canSendClipboard() -> Bool {
        guard clipboardPreference.generation != nil else {
            clipStatus = "Clipboard sync is disabled."
            return false
        }
        guard linked else {
            clipStatus = "Connect to a PC to transfer clipboard content."
            return false
        }
        guard clipboardLinkReady else { clipStatus = "Waiting for PC confirmation."; return false }
        return true
    }

    /// The user picked one of two similar photos, or neither.
    func pickChoice(_ id: String?) {
        queue.async {
            guard self.choicePending else { return }
            self.choiceTimer?.cancel()
            self.choicePending = false
            DispatchQueue.main.async {
                self.choiceIDs = []
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["porthole.drag.choose"])
            }
            guard let id,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
                self.send("MISS\n")
                DispatchQueue.main.async { self.status = "No file sent" }
                return
            }
            self.export(asset)
        }
    }

    var widgetReceiveAttention: ReceiveProgress.Phase? {
        guard let phase = widgetInbox.snapshot.transfer?.phase, !phase.inProgress else { return nil }
        return phase
    }

    func dismissReceiveStatus() {
        if widgetReceiveAttention != nil { setReceiveProgress(nil) }
    }

    private func setReceiveProgress(_ progress: ReceiveProgress?) {
        if progress?.phase.inProgress != true {
            readyToPresentReceive = nil
            clearReceiveNotice()
        }
        if let phase = progress?.phase {
            let now = Date()
            if widgetInbox.snapshot.transfer?.shouldRefresh(for: phase, at: now) ?? true {
                widgetInbox.update { $0.transfer = .init(phase: phase, reportedAt: now) }
            }
        } else if widgetInbox.snapshot.transfer != nil {
            widgetInbox.update { $0.transfer = nil }
        }
        receiveProgress = progress
        if let progress { updateReceiveNotice(progress) }
    }

    private func publishWidgetPairing() {
        let pairing: WidgetInboxSnapshot.Pairing = linked ? .paired : savedPeer() == nil ? .unpaired : .disconnected
        widgetInbox.update { $0.pairing = pairing }
    }

    func clearArrival() {
        arrival = nil
    }

    func bind(index: PhotoIndex) {
        queue.async { [weak index] in self.index = index }
    }

    func clearHistory() {
        historyQueue.async {
            do {
                if !self.historyLoaded { _ = try? self.historyStore.load() }
                for journal in Self.sendReceiptJournals {
                    for receipt in try journal.pending() { try journal.remove(receipt.id) }
                }
                try self.historyStore.clear()
                ActivityThumbs.remove(self.historyRecords.map(\.id))
                self.historyRecords = []
                self.historyLoaded = true
                self.publishHistory()
                self.reportHistory("History cleared. Received files are still in Files.")
            } catch { self.reportHistory("Unable to clear history. Try again.") }
        }
    }

    func removeActivity(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        historyQueue.async {
            guard self.historyLoaded else { return }
            do { try self.removeActivityRecords(ids) }
            catch { self.reportHistory("Unable to update activity history.") }
        }
    }

    private func removeActivityRecords(_ ids: Set<UUID>) throws {
        guard historyLoaded else { throw CocoaError(.fileWriteUnknown) }
        let kept = historyRecords.filter { !ids.contains($0.id) }
        historyRecords = try historyStore.save(kept)
        ActivityThumbs.remove(Array(ids))
        publishHistory()
    }

    func setClipboardHistoryEnabled(_ enabled: Bool) {
        clipboardHistoryEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "porthole.clipboardHistory")
        historyQueue.async {
            self.historyAllowsClipboard = enabled
            if !enabled { self.loadAndTrimHistory(force: true) }
        }
    }

    func sendActivity(_ item: ActivityItem) {
        guard canSendClipboard(), let peer = fileSendPeer, let revision = clipboardPreference.generation else { return }
        if let text = item.clipboardText { deliverText(text) }
        else if let url = clipboardPreviewURL(item) {
            clipboardImageQueue.async {
                guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 8 * 1024 * 1024 else { return }
                DispatchQueue.main.async {
                    guard self.fileSendPeer?.id == peer.id, self.clipboardPreference.allows(revision) else { return }
                    self.queueClip(kind: "P", data: data)
                    self.clipStatus = "Image queued for transfer."
                }
            }
        }
    }

    /// A notification or file preview can mark just its own receipt.
    func markReceivedRead(_ referenceID: UUID) {
        markReceivedRead { $0.fileReference?.id == referenceID }
    }

    func markReceivedRecordsRead(_ recordIDs: Set<UUID>) {
        markReceivedRead { recordIDs.contains($0.id) }
    }

    private func markReceivedRead(where matches: @escaping (ActivityItem) -> Bool) {
        historyQueue.async {
            var records = self.historyRecords
            let changed = records.indices.filter { records[$0].isUnreadReceivedFile && matches(records[$0]) }
            guard !changed.isEmpty else { return }
            for offset in changed { records[offset].isUnread = false }
            do {
                self.historyRecords = self.historyLoaded ? try self.historyStore.save(records) : records
                self.publishHistory()
            } catch { self.reportHistory("Unable to mark received files as read.") }
        }
    }

    private func publishHistory(notifyReceived: Bool = false) {
        let records = historyRecords
        let received = records.filter(\.isReceivedFile)
        let unread = received.filter(\.isUnreadReceivedFile)
        DispatchQueue.main.async {
            self.history = self.clipboardHistoryEnabled ? records : records.filter(\.isFile)
            self.unreadReceived = unread.count
            if !received.isEmpty { self.rememberReceivedFiles() }
            self.widgetInbox.update {
                $0.unreadCount = unread.count
                $0.hasReceivedFiles = self.hasReceivedFiles
            }
            PhoneNotice.syncReceived(unread.compactMap(\.fileReference), newReceipt: notifyReceived)
        }
    }

    private func rememberReceivedFiles() {
        guard !hasReceivedFiles else { return }
        hasReceivedFiles = true
        UserDefaults.standard.set(true, forKey: "porthole.hasReceivedFiles")
    }

    private func reportHistory(_ message: String) {
        DispatchQueue.main.async { self.activityMessage = message }
    }

    private func loadAndTrimHistory(force: Bool = false) {
        do {
            if !historyLoaded {
                historyRecords = try historyStore.load()
                historyLoaded = true
            }
            let kept = ActivityHistoryStore.retained(historyAllowsClipboard ? historyRecords : historyRecords.filter(\.isFile))
            historyRecords = force || kept != historyRecords ? try historyStore.save(kept) : kept
            ActivityThumbs.prune(keeping: Set(historyRecords.map(\.id)))
            publishHistory()
        } catch { reportHistory("Saved activity could not be updated. Existing received files are unchanged.") }
    }

    private func loadHistory() { historyQueue.async { self.loadAndTrimHistory() } }

    private static var sendReceiptJournals: [ShareReceiptJournal] {
        OutboundFileSender.storageContainers.map(ShareReceiptJournal.init(containerURL:))
    }

    func importSentReceipts() {
        historyQueue.async {
            guard self.historyLoaded else { return }
            for journal in Self.sendReceiptJournals {
                do {
                    journal.pruneImported()
                    let receipts = try journal.pending()
                    guard !receipts.isEmpty else { continue }
                    let existing = Set(self.historyRecords.map(\.id))
                    var merged = self.historyRecords
                    for receipt in receipts where !existing.contains(receipt.id) {
                        merged.append(ActivityItem(id: receipt.id, date: receipt.date, title: receipt.name,
                                                   detail: "Sent to \(receipt.peerName)", isFile: true, incoming: false, bytes: receipt.bytes,
                                                   pc: receipt.pc))
                    }
                    merged.sort { $0.date > $1.date }
                    self.historyRecords = try self.historyStore.save(merged)
                    self.publishHistory()
                    for receipt in receipts { try journal.markImported(receipt.id) }
                } catch { self.reportHistory("Couldn’t import sent activity. The import will retry automatically.") }
            }
        }
    }

    func chooseSaveFolder(_ url: URL) {
        fileQueue.async {
            do {
                try self.fileStorage.chooseFolder(url)
                self.reportSaveFolder("Save folder updated. Existing files stay in their original folders.")
            } catch {
                DispatchQueue.main.async { self.storageMessage = error.localizedDescription }
            }
        }
    }

    func resetSaveFolder() {
        fileQueue.async {
            self.fileStorage.resetFolder()
            self.reportSaveFolder("New received files will be saved in Porthole.")
        }
    }

    func clearCache(completion: @escaping () -> Void) {
        guard !clearingCache else { return }
        clearingCache = true
        cacheSuccessDismissal?.cancel()
        cacheSuccessDismissal = nil
        cacheMessage = ""
        let photoIndex = index
        fileQueue.async {
            var cleared = true
            do { try ActivityThumbs.clearImages() }
            catch { cleared = false }
            if let photoIndex, !photoIndex.clearDiskCache() { cleared = false }
            self.reclaimTemporaryFiles()
            for container in OutboundFileSender.storageContainers {
                OutboundTransferJournal(container: container).reclaimExpired()
            }
            let result = cleared
            self.queue.async {
                let receiving = self.incomingOperation != nil
                self.incomingQueue.async {
                    if !receiving { self.incomingStore.reclaimExpired() }
                    let unfinished = self.incomingStore.unfinishedBytes()
                    DispatchQueue.main.async {
                        self.clearingCache = false
                        self.unfinishedReceiveBytes = unfinished
                        let message = result ? "Cache cleared." : "Some cached files couldn’t be cleared. Try again."
                        self.cacheMessage = message
                        if result {
                            let dismiss = DispatchWorkItem { [weak self] in
                                self?.cacheSuccessDismissal = nil
                                if self?.cacheMessage == message { self?.cacheMessage = "" }
                            }
                            self.cacheSuccessDismissal = dismiss
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: dismiss)
                        }
                        completion()
                    }
                }
            }
        }
    }

    func refreshUnfinishedReceives() {
        queue.async {
            let receiving = self.incomingOperation != nil
            self.incomingQueue.async {
                if !receiving { self.incomingStore.reclaimExpired() }
                let bytes = self.incomingStore.unfinishedBytes()
                DispatchQueue.main.async { self.unfinishedReceiveBytes = bytes }
            }
        }
    }

    func discardUnfinishedReceives() {
        queue.async {
            guard self.incomingOperation == nil else {
                DispatchQueue.main.async { self.cacheMessage = "Wait for the current receive to finish." }
                return
            }
            self.pausedPush = nil
            self.incomingQueue.async {
                let message: String
                do {
                    try self.incomingStore.discardUnfinished()
                    message = "Unfinished receives cleared."
                } catch {
                    message = "Some unfinished receives couldn’t be cleared. Try again."
                }
                let bytes = self.incomingStore.unfinishedBytes()
                DispatchQueue.main.async {
                    self.unfinishedReceiveBytes = bytes
                    self.cacheMessage = message
                }
            }
        }
    }

    private func reclaimTemporaryFiles() {
        fileStorage.reclaimAbandonedPreviews(olderThan: sessionStartedAt)
        let temporary = FileManager.default.temporaryDirectory
        TransferStaging.removeExpiredDirectories(in: temporary, prefix: "Original-", olderThan: sessionStartedAt)
        for name in ["porthole-sent-preview", "porthole-zip-preview"] {
            TransferStaging.removeExpiredDirectories(in: temporary.appendingPathComponent(name, isDirectory: true),
                                                     prefix: "", olderThan: sessionStartedAt)
        }
    }

    private func reportSaveFolder(_ message: String) {
        let name = fileStorage.folderName
        let custom = fileStorage.usesCustomFolder
        DispatchQueue.main.async {
            self.saveFolderName = name
            self.usesCustomSaveFolder = custom
            self.storageMessage = message
        }
    }

    func openReceived(_ reference: ReceivedFileReference, completion: @escaping (Result<URL, Error>) -> Void) {
        fileQueue.async {
            let result = Result { try self.fileStorage.prepareForReading(reference) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func deleteReceived(_ items: [ActivityItem], completion: @escaping (String?) -> Void) {
        fileQueue.async {
            var deletedRecords = Set<UUID>()
            var deletedFiles = Set<UUID>()
            var firstError: Error?
            for item in items {
                guard let reference = item.receivedFileForDeletion else { continue }
                do {
                    try self.fileStorage.deleteReceivedFile(reference)
                    deletedRecords.insert(item.id)
                    deletedFiles.insert(reference.id)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }

            let result: String?
            if deletedRecords.count == items.count {
                result = nil
            } else if deletedRecords.isEmpty {
                result = firstError?.localizedDescription ?? "The selected files could not be verified for deletion."
            } else {
                result = "Deleted \(deletedRecords.count) of \(items.count) selected files. The remaining entries are still in Activity."
            }

            self.historyQueue.async { [deletedRecords, deletedFiles] in
                var message = result
                if !deletedRecords.isEmpty {
                    do { try self.removeActivityRecords(deletedRecords) }
                    catch { message = "Deleted \(deletedRecords.count) of \(items.count) selected files. Activity couldn’t be updated." }
                }
                let notice = message
                DispatchQueue.main.async {
                    if let id = self.arrival?.reference?.id, deletedFiles.contains(id) { self.clearArrival() }
                    completion(notice)
                }
            }
        }
    }

    func releaseReceivedPreview(_ url: URL) { fileQueue.async { self.fileStorage.releasePreview(url) } }

    func localReceivedThumbnail(_ reference: ReceivedFileReference) async -> UIImage? {
        guard reference.folderBookmark == nil else { return nil }
        let url: URL? = await withCheckedContinuation { continuation in
            openReceived(reference) { continuation.resume(returning: try? $0.get()) }
        }
        guard let url else { return nil }
        let thumbnail = await ActivityThumbs.thumbnail(of: url)
        if let thumbnail { ActivityThumbs.store(thumbnail, meta: nil, for: reference.id) }
        return thumbnail
    }

    func canCopy(_ item: ActivityItem) -> Bool {
        item.clipboardText != nil || item.clipboardImage.flatMap(historyStore.clipboardImageURL) != nil
    }

    func clipboardPreviewURL(_ item: ActivityItem) -> URL? {
        item.clipboardImage.flatMap(historyStore.clipboardImageURL)
    }

    func copyActivity(_ item: ActivityItem, completion: @escaping (Bool) -> Void) {
        guard clipboardHistoryEnabled else {
            activityMessage = "Clipboard history is disabled."
            completion(false)
            return
        }
        if let text = item.clipboardText {
            writeLocalClipboard(type: .utf8PlainText, value: text)
            activityMessage = "Copied to this iPhone. Ready to paste."
            completion(true)
            return
        }
        guard let name = item.clipboardImage, let url = historyStore.clipboardImageURL(name) else {
            activityMessage = "The full content of this clipboard item is unavailable."
            completion(false)
            return
        }
        clipboardImageQueue.async {
            let data = try? Data(contentsOf: url)
            DispatchQueue.main.async {
                guard self.clipboardHistoryEnabled, self.history.contains(where: { $0.id == item.id }),
                      let data, (1...8 * 1024 * 1024).contains(data.count) else {
                    self.activityMessage = "The clipboard image is unavailable."
                    completion(false)
                    return
                }
                self.writeLocalClipboard(type: .png, value: data)
                self.activityMessage = "Copied to this iPhone. Ready to paste."
                completion(true)
            }
        }
    }

    var canStartBroadcast: Bool { fileSendPeer != nil && sharedPairingReady }

    func matchesReviewedPairing(_ peer: TrustedPeer) -> Bool {
        requestedPeer?.samePairing(as: peer) == true
    }

    var savedPC: TrustedPeer? { widgetShortcutPairing }

    var widgetShortcutPairing: TrustedPeer? { fileSendPeer?.remembered ?? savedPeer() }

    func reconnectForWidgetShortcut(_ peer: TrustedPeer) -> Bool {
        guard !disconnectedByPC, savedPeer()?.samePairing(as: peer) == true else { return false }
        loadSaved()
        guard matchesReviewedPairing(peer) else { return false }
        if !linked && !connecting { connect() }
        return connecting
    }

    var sharedPairingIssue: String? {
        guard fileSendPeer != nil, !sharedPairingReady else { return nil }
        return "This install is missing the App Group for Broadcast and Share. Reinstall with the matching App Group enabled for all three targets."
    }

    private func publishSharedPeer(_ peer: TrustedPeer) {
        sharedPairingReady = TrustedPeerStore.save(peer) && TrustedPeerStore.load() == peer
    }

    func refreshNotificationPermission(promptIfNeeded: Bool = false) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                self.notificationAuthorization = settings.authorizationStatus
                self.publishRemotePushAddress()
                guard promptIfNeeded, self.foreground, self.fileNotificationsEnabled,
                      settings.authorizationStatus == .notDetermined else { return }
                self.requestNotificationPermission()
            }
        }
    }

    func setFileNotificationsEnabled(_ enabled: Bool) {
        fileNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PhoneNotice.enabledKey)
        if enabled {
            if notificationAuthorization == .notDetermined {
                requestNotificationPermission()
            } else {
                refreshNotificationPermission()
            }
        } else {
            lastReceiveNotice = nil
            PhoneNotice.removePreviousFileAlerts()
            publishRemotePushAddress()
        }
    }

    func publishRemotePushAddress() {
        guard let peer = fileSendPeer else { return }
        let allowed = fileNotificationsEnabled &&
            (notificationAuthorization == .authorized || notificationAuthorization == .provisional ||
             notificationAuthorization == .ephemeral)
        let address = RemoteFileAlerts.address
        queue.async {
            guard self.remoteAlertsReady, self.pairingCommitted, self.transportPeer?.id == peer.id else { return }
            if !allowed {
                self.send("APNS NONE\n")
            } else if let address, let bundleID = Bundle.main.bundleIdentifier {
                self.send("APNS \(bundleID) \(address)\n")
            } else {
                DispatchQueue.main.async { RemoteFileAlerts.requestAddress() }
            }
        }
    }

    private func requestNotificationPermission() {
        guard !requestingNotificationPermission else { return }
        requestingNotificationPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async {
                self.requestingNotificationPermission = false
                self.refreshNotificationPermission()
            }
        }
    }

    func refreshBroadcastStatus() {
        guard let snapshot = TrustedPeerStore.broadcastStatus(),
              snapshot.peerID == requestedPeer?.stableID,
              Date().timeIntervalSince(snapshot.updatedAt) < 8 else {
            if broadcastStatus != nil { broadcastStatus = nil }
            return
        }
        if broadcastStatus != snapshot { broadcastStatus = snapshot }
    }

    func requestBroadcastStop() -> Bool {
        guard let peer = requestedPeer,
              let snapshot = TrustedPeerStore.broadcastStatus(), snapshot.peerID == peer.stableID,
              Date().timeIntervalSince(snapshot.updatedAt) < 8 else { return false }
        switch snapshot.phase {
        case .connecting, .live, .waitingForFrames, .reconnecting: break
        default: return false
        }
        return TrustedPeerStore.requestBroadcastStop(peer: peer)
    }



    var computerName: String {
        let peer = fileSendPeer ?? savedPC
        return TrustedPeer.computerName(deviceName) ?? TrustedPeer.computerName(peer?.name) ?? "PC"
    }

    /// Callable from any queue; the list lives on the main thread.
    private func note(_ title: String, _ detail: String, file: Bool, incoming: Bool, id: UUID = UUID(),
                      path: String? = nil, receivedFile: ReceivedFileReference? = nil,
                      clipboardText: String? = nil, clipboardImage: Data? = nil, bytes: Int64? = nil, pc: String? = nil) {
        DispatchQueue.main.async {
            let shown = detail.replacingOccurrences(of: "the PC", with: self.computerName)
            self.historyQueue.async {
                guard file || self.historyAllowsClipboard else { return }
                let record = ActivityItem(id: id, title: title, detail: shown, isFile: file, incoming: incoming,
                                          path: path, receivedFile: receivedFile, clipboardText: clipboardText, bytes: bytes,
                                          pc: pc)
                if self.historyLoaded {
                    do {
                        if let clipboardImage {
                            self.historyRecords = try self.historyStore.saveClipboardImage(clipboardImage, record: record,
                                                                                           before: self.historyRecords)
                        } else {
                            self.historyRecords = try self.historyStore.save([record] + self.historyRecords)
                        }
                    } catch { self.reportHistory("Activity could not be saved on this iPhone.") }
                } else {
                    self.historyRecords = ActivityHistoryStore.retained([record] + self.historyRecords)
                    self.reportHistory("Saved activity is unavailable. New activity is shown for this session.")
                }
                self.publishHistory()
            }
        }
    }

    private static func preview(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > 60 ? String(flat.prefix(60)) + "…" : flat
    }

    func loadLocalState() {
        loadSaved()
        publishWidgetPairing()
        loadHistory()
        importSentReceipts()
        UserDefaults.standard.removeObject(forKey: "porthole.code")
        if !didReclaimStaging {
            didReclaimStaging = true
            PhoneNotice.remove([PhoneNotice.progressID])
            PhoneNotice.removePreviousFileAlerts()
            fileQueue.async {
                self.reclaimTemporaryFiles()
            }
        }
        recoverReceivedTransfers()
        fileQueue.async {
            for container in OutboundFileSender.storageContainers {
                OutboundTransferJournal(container: container).reclaimExpired()
            }
        }
    }

    private func recoverReceivedTransfers() {
        guard !receivingRecoveryScheduled else { return }
        receivingRecoveryScheduled = true
        incomingQueue.async {
            for (path, receipt) in self.incomingStore.unimportedReceipts() {
                self.importReceivedReceipt(receipt, at: path)
            }
            for intent in self.incomingStore.pendingStaging() {
                if (try? self.fileStorage.recoverStaging(intent)) != nil {
                    self.incomingStore.completeStaging(intent.id)
                }
            }
            self.incomingStore.reclaimExpired()
            DispatchQueue.main.async { self.receivingRecoveryScheduled = false }
        }
    }

    func cameForward() {
        foreground = true
        cableTunnel.start()
        backgroundAudio?.setRequested(false)
        volumeRelay.prepare()  // the system slider is built while Porthole is on screen
        volumeRelay.setForeground(true)
        if linked { volumeRelay.start() }
        loadLocalState()
        refreshNotificationPermission(promptIfNeeded: linked)
        refreshBroadcastStatus()
        if linked { sendSystemPhoneName() }
        considerCable(settled: true)
        if !disconnectedByPC, !linked, !connecting, requestedPeer != nil { connect() }
    }

    /// Answers the PC's cable notice (CableControl): at once for a PC allowed
    /// before, otherwise once a moment has passed and Porthole is on screen.
    /// Main thread.
    private func considerCable(settled: Bool) {
        guard let notice = cableNotice, let peer = fileSendPeer, peer.id == notice.peerID else { return }
        let decision = CableControl.decide(captured: UIScreen.main.isCaptured, broadcasting: portholeBroadcasting,
                                           allowedBefore: cableAllowance.allowed(peer.fingerprint),
                                           settled: settled, foreground: foreground)
        switch decision {
        case .yes:
            sendCableAnswer(mine: true, notice: notice)
        case .no:
            sendCableAnswer(mine: false, notice: notice)
        case .ask:
            if cableQuestion == nil {
                cableQuestion = CableControl.Question(serial: notice.serial, pcName: deviceName)
            }
        case .wait:
            guard !settled else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.cableNotice == notice else { return }
                self.considerCable(settled: true)
            }
        }
    }

    /// A Porthole broadcast also makes iOS report the screen as captured.
    private var portholeBroadcasting: Bool {
        guard let snapshot = TrustedPeerStore.broadcastStatus(),
              Date().timeIntervalSince(snapshot.updatedAt) < 8 else { return false }
        switch snapshot.phase {
        case .connecting, .live, .waitingForFrames, .reconnecting, .deliveryStopped: return true
        case .ended, .failed: return false
        }
    }

    /// Over Cable: ask the PC to show the iPhone on its cable. Whether it is
    /// this iPhone is settled by the cable question once it is shown.
    func startCableSharing() {
        guard cableReady, let peer = fileSendPeer else { return }
        cableReady = false
        queue.async {
            guard self.greeted, self.transportPeer?.id == peer.id else { return }
            self.send(CableControl.startLine)
        }
    }

    /// Stop sharing through the cable: the PC drops the cable picture, and
    /// offers it again.
    func stopCableSharing() {
        guard let sharing = cableSharing else { return }
        cableSharing = nil
        let line = CableControl.stopLine(serial: sharing.serial)
        queue.async {
            guard self.greeted, self.transportPeer?.id == sharing.peerID else { return }
            self.send(line)
        }
    }

    /// The person's answer to "Use Mouse and Keyboard Over Cable?".
    func answerCableQuestion(allow: Bool) {
        guard let question = cableQuestion else { return }
        cableQuestion = nil
        guard let notice = cableNotice, notice.serial == question.serial,
              let peer = fileSendPeer, peer.id == notice.peerID else { return }
        if allow { cableAllowance.allow(peer.fingerprint) }
        sendCableAnswer(mine: allow, notice: notice)
    }

    private func sendCableAnswer(mine: Bool, notice: CableControl.Notice) {
        cableNotice = nil
        cableQuestion = nil
        if mine, let peer = fileSendPeer, peer.id == notice.peerID {
            let since = cableStart.flatMap { $0.serial == notice.serial && $0.pairing == peer.stableID ? $0.since : nil }
                ?? Date()
            cableStart = (notice.serial, peer.stableID, since)
            cableSharing = CableControl.Sharing(serial: notice.serial, peerID: peer.id, since: since)
        } else {
            cableSharing = nil
        }
        let line = CableControl.answerLine(mine: mine, serial: notice.serial)
        queue.async {
            guard self.greeted, self.transportPeer?.id == notice.peerID else { return }
            self.send(line)
        }
    }

    /// Tells the PC how the phone is held while its cable picture is shown.
    /// Main thread.
    private func startHeldReports(peerID: UUID) {
        heldOrientation.start { [weak self] held in
            guard let self, self.fileSendPeer?.id == peerID else { return }
            let line = CableControl.heldLine(held)
            self.queue.async {
                guard self.greeted, self.transportPeer?.id == peerID else { return }
                self.send(line)
            }
        }
    }

    func enteredBackground() {
        foreground = false
        volumeRelay.setForeground(false)
        cancelInputVerification(message: "Bluetooth verification was interrupted.")
        updateBackgroundConnection()
        if backgroundAudio?.requested == true && !linked && !connecting && reconnectWork == nil {
            scheduleReconnect()
        }
    }

    private func updateBackgroundConnection() {
        if !foreground, !disconnectedByPC, !waitingForOtherIPhone, let requestedPeer,
           savedPeer()?.samePairing(as: requestedPeer) == true,
           PairingCredential.load(requestedPeer.credentialProfile) != nil {
            if backgroundAudio == nil { backgroundAudio = CompanionBackgroundAudio() }
            backgroundAudio?.setRequested(true)
            volumeRelay.start()  // keeps running in the foreground too, while linked
        } else {
            backgroundAudio?.setRequested(false)
            if linked { volumeRelay.start() } else { volumeRelay.stop() }
            if !foreground {
                reconnectWork?.cancel()
                reconnectWork = nil
            }
        }
    }

    func sendClipboardNow() {
        considerLocal()
    }

    private static func discardPendingSends(for peer: TrustedPeer) {
        for container in OutboundFileSender.storageContainers {
            OutboundTransferJournal(container: container).discard(for: peer)
        }
    }

    /// Forget PC for the selected PC.
    func forgetPC() {
        if let saved = requestedPeer ?? savedPeer(), let pc = savedPCRegistry.pc(matching: saved) {
            forgetPC(pc.id)
        } else {
            forgetActivePC()
        }
    }

    private func forgetActivePC() {
        var forgotten = Set<String>()
        for peer in [requestedPeer, savedPeer(), PendingPairing.load()?.peer].compactMap({ $0 })
            where forgotten.insert(peer.credentialProfile).inserted {
            fileQueue.async { Self.discardPendingSends(for: peer) }
            PairingCredential.remove(peer.credentialProfile)
            PendingPairing.clear(for: peer)
            cableAllowance.forget(peer.fingerprint)
        }
        PairingCredential.remove(savedPeerKey)
        requestedPeer = nil
        backgroundAudio?.setRequested(false)
        reconnectWork?.cancel()
        reconnectWork = nil
        connecting = false
        setDisconnected()
        TrustedPeerStore.clear()
        queue.async { self.resetTransport() }
        address = ""
        UserDefaults.standard.removeObject(forKey: savedPeerKey)
        UserDefaults.standard.removeObject(forKey: "porthole.host")
        UserDefaults.standard.removeObject(forKey: "porthole.code")
        UserDefaults.standard.removeObject(forKey: "porthole.device")
        publishWidgetPairing()
        status = ""
    }

    private func setDisconnected() {
        DiagnosticLog.setSink(nil)
        fileSendPeer = nil
        linked = false
        inputControlSupported = false
        inputSettingsApplied = false
        inputVerificationSupported = false
        endInputVerification(.required)
        choiceIDs = []
        deviceName = ""
        clipStatus = ""
        clipboardLinkReady = false
        requestedInputID = nil
        sharedPairingReady = false
        publishWidgetPairing()
    }

    private func resetTransport() {
        cableTunnel.setCarried(nil)
        savedPCSearch?.cancel()
        savedPCSearch = nil
        waitingForLocalNetwork = false
        connection?.cancel()
        connection = nil
        transportPeer = nil
        handshakeTimer?.cancel()
        frameTimer?.cancel()
        inputReceiptTimer?.cancel()
        clipboardReceiptTimer?.cancel()
        frameTimer = nil
        originalTimer?.cancel()
        originalReceipt = nil
        clearOriginalDownload()
        originalBodyQueued = false
        originalEarlyReceipt = nil
        choiceTimer?.cancel()
        matchCancellation?.cancel()
        matchCancellation = nil
        expectedClipboardReceipt = nil
        expectedInputReceipt = nil
        pairingKey = nil
        pairingCommitted = false
        enrolling = false
        pendingPairingCapabilities.removeAll()
        sendingOriginal = false
        deferredLines.removeAll()
        greeted = false
        remoteAlertsReady = false
        syncReady = false
        soundReady = false
        volumeReady = false
        DispatchQueue.main.async { self.volumeLinkReady = false }
        proposedClipboardGeneration = nil
        acceptedClipboardGeneration = nil
        pendingData = nil
        pendingClipboardGeneration = nil
        choicePending = false
        matching = false
        pullGrid = nil
        nextPull = nil
        exporting = false
        buffer.removeAll()
        body.removeAll()
        bodyLeft = 0
        bodyClipboardGeneration = nil
        lastRemoteClipboardAt = nil
        if let interrupted = pushTransfer, !pushStopping {
            reportReceive(interrupted, received: interrupted.bytes - pushLeft, phase: .interrupted)
        }
        abortPush(discard: pushStopping)
    }

    /// The UI uses local pairing drafts. Reconnects only use a previously verified identity.
    @discardableResult
    func connect(address rawAddress: String, code rawCode: String, fingerprint rawFingerprint: String? = nil) -> Bool {
        let token = rawCode.filter { !$0.isWhitespace }.uppercased()
        let fingerprint = rawFingerprint.flatMap(TrustedPeer.normalizeFingerprint)
        guard let host = TrustedPeer.pairingHost(rawAddress), token.utf8.count == 8,
              token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
              let fingerprint else {
            status = "Enter a PC address, eight-character code and its SHA-256 certificate fingerprint, or scan its secure QR code."
            return false
        }
        guard !host.contains(":") else {
            status = "Use the IPv4 address shown in Porthole on the PC."
            return false
        }
        let peer = TrustedPeer(host: host, name: host, fingerprint: fingerprint, id: UUID())
        guard PendingPairing.prepare(peer, code: token) else {
            status = "Couldn’t save this pending pairing in the iPhone Keychain."
            return false
        }
        let previous = requestedPeer ?? savedPeer()
        if previous != nil {
            // An explicit pairing replaces any active extension authorization.
            TrustedPeerStore.clear()
            broadcastStatus = nil
        }
        requestedPeer = peer
        reconnectAttempt = 0
        connecting = false
        address = host
        connectCurrentPeer()
        return true
    }

    func connectSavedPC() {
        guard !connecting, let saved = savedPeer() else { return }
        if let pending = PendingPairing.load(), !pending.peer.samePairing(as: saved) {
            PendingPairing.clear(for: pending.peer)
        }
        requestedPeer = saved
        address = saved.host
        reconnectAttempt = 0
        connectCurrentPeer()
    }

    func connect() {
        if reconnectAttempt >= 4, let requestedPeer,
           PendingPairing.load()?.peer.samePairing(as: requestedPeer) == true {
            reconnectAttempt = 1
        }
        connectCurrentPeer()
    }

    private func connectCurrentPeer() {
        guard !connecting, let requestedPeer else { return }
        let profile = requestedPeer.credentialProfile
        let savedKey = PairingCredential.load(profile)
        if !foreground && (backgroundAudio?.requested != true || savedKey == nil) {
            backgroundAudio?.setRequested(false)
            return
        }
        disconnectedByPC = false
        waitingForOtherIPhone = false
        let claims = CompanionSwitch.claims(userOpened: foreground)
        let pending = PendingPairing.load().flatMap { $0.peer.samePairing(as: requestedPeer) ? $0 : nil }
        let pendingKey = pending?.key ?? PairingCredential.load("pending/" + profile)
        let credentials: [String]
        if let savedKey {
            credentials = [savedKey]
        } else if let pending {
            // Retry the bound key after a lost acknowledgement, and the code
            // when the PC never committed the pairing.
            credentials = [pending.activeCode, pending.key].compactMap { $0 }
        } else {
            credentials = [pendingKey, PairingCredential.load("bootstrap/" + profile)].compactMap { $0 }
        }
        guard !credentials.isEmpty else {
            status = "Pair this PC again with its secure QR code."
            return
        }
        let token = credentials[reconnectAttempt % credentials.count]
        let recoverAddress = reconnectAttempt <= 1 || reconnectAttempt % 4 == 0
        let peer = requestedPeer.newSession(host: requestedPeer.host)
        let allowCable = !preferWiFi
        let otherHosts = savedPCRegistry.pc(matching: peer)?.addresses.filter { $0 != peer.host } ?? []
        self.requestedPeer = peer
        reconnectWork?.cancel()
        reconnectWork = nil
        connecting = true
        setDisconnected()
        if savedKey != nil {
            TrustedPeerStore.save(peer.remembered)
        }
        status = "Verifying the identity of \(peer.name)…"
        queue.async {
            self.resetTransport()
            self.claimsWhenOther = claims
            self.enrolling = token.utf8.count == 8
            self.pairingKey = token.utf8.count == 32 ? token : pendingKey ?? PairingCredential.getOrCreate("pending/" + profile)
            guard self.pairingKey != nil else {
                self.disconnect(peer, message: "Couldn’t prepare a pairing key. Check the iPhone Keychain and retry.")
                return
            }
            self.transportPeer = peer
            // Through the cable when the PC has just opened it: no Wi-Fi needed.
            if allowCable, savedKey != nil, let fingerprint = TrustedPeer.normalizeFingerprint(peer.fingerprint),
               self.cableTunnel.isWaiting(for: fingerprint), let relay = NWEndpoint.Port(rawValue: CableControl.relayPort) {
                self.cableTunnel.setCarried(fingerprint)
                DiagnosticLog.note("connection: through the cable")
                let link = TrustedPeerTransport.connection(to: peer, port: relay, host: "127.0.0.1")
                self.openTransport(link, to: peer, token: token, ready: false)
                return
            }
            if savedKey != nil {
                let search = SavedPCConnection(peer: peer, port: 47731, queue: self.queue,
                                               recoverAddress: recoverAddress, otherHosts: otherHosts)
                self.savedPCSearch = search
                search.start { [weak self] result in
                    guard let self else { return }
                    self.savedPCSearch = nil
                    switch result {
                    case .success(let destination):
                        self.openTransport(destination.link, to: destination.peer, token: token, ready: true)
                    case .failure(.localNetworkDenied):
                        self.disconnect(peer, message: "Allow Porthole in Settings › Privacy & Security › Local Network, then connect again.", retry: false)
                    case .failure(.unavailable):
                        self.disconnect(peer, message: "Could not reach the saved PC. Check that Porthole is running and both devices are on the same Wi-Fi network.")
                    }
                }
            } else {
                let link = TrustedPeerTransport.connection(to: peer, port: 47731)
                self.openTransport(link, to: peer, token: token, ready: false)
            }
        }
    }

    private func openTransport(_ link: NWConnection, to peer: TrustedPeer, token: String, ready: Bool) {
        transportPeer = peer
        connection = link
        link.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link, self.connection === link else { return }
            self.noteLink(state, token: token, peer: peer)
        }
        armHandshakeTimeout(for: link, peer: peer)
        if ready { noteLink(.ready, token: token, peer: peer) }
        else { link.start(queue: queue) }
    }

    private func savedPeer() -> TrustedPeer? {
        let stored = PairingCredential.load(savedPeerKey).map { Data($0.utf8) }
        guard let data = stored ?? UserDefaults.standard.data(forKey: savedPeerKey) else { return nil }
        guard let peer = try? JSONDecoder().decode(TrustedPeer.self, from: data) else { return nil }
        guard peer.pairingID == nil else { return peer }
        let upgraded = peer.remembered
        let oldProfile = "\(peer.host)/\(peer.fingerprint)"
        for prefix in ["", "pending/", "bootstrap/"] {
            if let value = PairingCredential.load(prefix + oldProfile) {
                guard PairingCredential.save(value, for: prefix + upgraded.credentialProfile) else { return peer }
                PairingCredential.remove(prefix + oldProfile)
            }
        }
        if let encoded = try? JSONEncoder().encode(upgraded) {
            UserDefaults.standard.set(encoded, forKey: savedPeerKey)
        }
        return upgraded
    }

    private func armHandshakeTimeout(for link: NWConnection, peer: TrustedPeer, seconds: Int? = nil) {
        handshakeTimer?.cancel()
        let waiting = waitingForLocalNetwork
        let timeout = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.connection === link, !self.pairingCommitted else { return }
            let message = waiting
                ? "Allow Porthole in Settings › Privacy & Security › Local Network, then connect again."
                : "The PC took too long to respond. Check that Porthole is running and both devices are on the same local network."
            self.disconnect(peer, message: message, retry: !waiting)
        }
        handshakeTimer = timeout
        queue.asyncAfter(deadline: .now() + .seconds(seconds ?? (waiting ? 60 : 12)), execute: timeout)
    }

    /// The PC is using another saved iPhone. This one keeps its pairing, so Share
    /// still sends files, and stops reconnecting on its own until the person
    /// opens Porthole or connects.
    private func waitForOtherIPhone(_ peer: TrustedPeer, reply: CompanionSwitch) {
        resetTransport()
        DiagnosticLog.note("connection: the PC is using another iPhone (\(reply))")
        DispatchQueue.main.async {
            guard self.requestedPeer?.id == peer.id else { return }
            self.waitingForOtherIPhone = reply.waitsForPerson
            self.backgroundAudio?.setRequested(false)
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.setDisconnected()
            self.connecting = false
            if let shared = TrustedPeerStore.load(), shared.samePairing(as: peer) {
                TrustedPeerStore.save(shared.remembered)
            }
            self.status = reply.status(pcName: peer.name)
        }
    }

    private func noteLink(_ state: NWConnection.State, token: String, peer: TrustedPeer) {
        guard let link = connection else { return }
        switch state {
        case .ready:
            if waitingForLocalNetwork {
                waitingForLocalNetwork = false
                armHandshakeTimeout(for: link, peer: peer)
                DispatchQueue.main.async {
                    guard self.requestedPeer?.id == peer.id, self.connecting else { return }
                    self.status = "Connecting to \(peer.name)…"
                }
            }
            send("HELLO \(token)\n")
            receive()
        case .waiting where link.currentPath?.unsatisfiedReason == .localNetworkDenied:
            if !waitingForLocalNetwork {
                waitingForLocalNetwork = true
                armHandshakeTimeout(for: link, peer: peer)
                DispatchQueue.main.async {
                    guard self.requestedPeer?.id == peer.id, self.connecting else { return }
                    self.status = "Allow Local Network access to connect to this PC."
                }
            }
        case .failed:
            disconnect(peer, message: "Unable to verify or reach this PC. Check that it supports secure pairing and that its certificate is unchanged.")
        default: break
        }
    }

    private func disconnect(_ peer: TrustedPeer, message: String, retry: Bool = true) {
        // The cable drops for a few seconds whenever the PC starts or ends its
        // picture: give it time to come back before trying Wi-Fi. A link
        // arriving through it meanwhile connects at once (cableLinkArrived).
        let wasCable = cableTunnel.carriesAny
        resetTransport()
        DispatchQueue.main.async {
            guard self.requestedPeer?.id == peer.id else { return }
            self.setDisconnected()
            if let shared = TrustedPeerStore.load(), shared.samePairing(as: peer) {
                TrustedPeerStore.save(shared.remembered)
            }
            self.connecting = false
            self.status = message
            // Wi-Fi chosen but lost: back to USB, if it's there.
            if !wasCable { self.preferWiFi = false }
            if retry { self.scheduleReconnect(after: wasCable ? 10 : 0) }
            else { self.backgroundAudio?.setRequested(false) }
        }
    }

    private func send(_ text: String, queued: (() -> Void)? = nil) {
        guard let link = connection, let peer = transportPeer else { return }
        if sendingOriginal {
            guard deferredLines.count < 64 else {
                disconnect(peer, message: "The PC sent too many messages during transfer.")
                return
            }
            deferredLines.append(DeferredLine(text: text, queued: queued))
            return
        }
        link.send(content: Data(text.utf8), completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, self.connection === link, error != nil else { return }
            self.disconnect(peer, message: "The secure connection was interrupted.")
        })
        queued?()
    }

    private func receive() {
        guard let link = connection, let peer = transportPeer else { return }
        link.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak link] data, _, complete, error in
            guard let self, let link, self.connection === link else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drain(peer: peer)
            }
            guard self.connection === link else { return }
            if complete || error != nil {
                self.disconnect(peer, message: self.greeted ? "Disconnected. Reconnecting…" : "The PC closed the connection before pairing finished.")
            } else {
                self.receive()
            }
        }
    }

    private func armFrameTimeout(peer: TrustedPeer) {
        guard frameTimer == nil else { return }
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.transportPeer?.id == peer.id else { return }
            self.disconnect(peer, message: "The PC did not finish sending a message.")
        }
        frameTimer = timer
        queue.asyncAfter(deadline: .now() + 30, execute: timer)
    }

    private func finishFrameTimer() { frameTimer?.cancel(); frameTimer = nil }

    private func drain(peer: TrustedPeer) {
        while connection != nil {
            if pushChunkLeft > 0 {
                let prior = pushChunkLeft
                guard writePushBody(peer: peer) else { return }
                if prior != pushChunkLeft { finishFrameTimer() }
                if pushChunkLeft > 0 { armFrameTimeout(peer: peer); return }
                if pushLeft == 0 { finishPush() }
            }
            if bodyLeft > 0 {
                let take = min(bodyLeft, buffer.count)
                if take > 0 {
                    if let revision = bodyClipboardGeneration, clipboardPreference.allows(revision) {
                        body.append(buffer.prefix(take))
                    } else {
                        bodyClipboardGeneration = nil
                        body.removeAll()
                    }
                    buffer.removeFirst(take)
                    bodyLeft -= take
                    finishFrameTimer()
                }
                if bodyLeft > 0 { armFrameTimeout(peer: peer); return }
                let payload = body
                let generation = bodyClipboardGeneration
                body.removeAll()
                bodyClipboardGeneration = nil
                applyRemote(kind: bodyKind, data: payload, generation: generation, peer: transportPeer ?? peer)
            }
            guard let newline = buffer.firstIndex(of: 10) else {
                if buffer.count > lineLimit { disconnect(peer, message: "The PC sent an oversized message header.") }
                else if !buffer.isEmpty || pushLeft > 0 { armFrameTimeout(peer: peer) }
                return
            }
            let line = buffer[..<newline]
            guard line.count <= lineLimit, let value = String(data: line, encoding: .utf8) else {
                disconnect(peer, message: "The PC sent an invalid message header.")
                return
            }
            buffer.removeSubrange(...newline)
            finishFrameTimer()
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !greeted, let reply = CompanionSwitch(line: text, greeted: false) {
                if reply == .otherIPhone, claimsWhenOther {
                    claimsWhenOther = false
                    send(CompanionSwitch.claimLine)
                } else if reply == .waitingForApproval, let link = connection {
                    armHandshakeTimeout(for: link, peer: peer, seconds: CompanionSwitch.approvalSeconds)
                    DispatchQueue.main.async {
                        guard self.requestedPeer?.id == peer.id, self.connecting else { return }
                        self.status = reply.status(pcName: peer.name)
                    }
                } else {
                    waitForOtherIPhone(peer, reply: reply)
                    return
                }
                continue
            }
            if greeted, CompanionSwitch(line: text, greeted: true) == .switched {
                waitForOtherIPhone(transportPeer ?? peer, reply: .switched)
                return
            }
            if !greeted {
                if rejectPairing(text, peer: peer) { return }
                if text == "DISCONNECTED" {
                    resetTransport()
                    DispatchQueue.main.async {
                        guard self.requestedPeer?.id == peer.id else { return }
                        self.disconnectedByPC = true
                        self.backgroundAudio?.setRequested(false)
                        self.reconnectWork?.cancel()
                        self.reconnectWork = nil
                        self.setDisconnected()
                        self.connecting = false
                        TrustedPeerStore.clear()
                        self.status = "Disconnected by PC. Select Connect to reconnect."
                    }
                    return
                }
                guard acceptGreeting(text, peer: peer) else {
                    disconnect(peer, message: "The PC must support secure pairing and accept your connection code.")
                    return
                }
                continue
            }
            if !pairingCommitted {
                handle(text)
                continue
            }
            if text.hasPrefix("CLIP ") {
                guard let (kind, length) = clipHeader(text) else {
                    disconnect(peer, message: "The PC sent an invalid clipboard header.")
                    return
                }
                bodyKind = kind
                bodyLeft = length
                bodyClipboardGeneration = acceptedClipboardGeneration
                body.removeAll()
            } else if text.hasPrefix("CHUNK ") {
                guard chunkedPush, pushStage != nil, let count = IncomingTransfer.chunkLength(text, remaining: pushLeft) else {
                    disconnect(peer, message: "The PC sent an invalid file segment.")
                    return
                }
                pushChunkLeft = count
            } else if text.hasPrefix("PUSH2 ") || text.hasPrefix("PUSH3 ") {
                guard let transfer = IncomingTransfer(header: text), incomingOperation == nil else {
                    disconnect(peer, message: "The PC sent an invalid or overlapping file request.")
                    return
                }
                beginPush(transfer, chunked: text.hasPrefix("PUSH3 "))
            } else if text.hasPrefix("PUSH ") {
                disconnect(peer, message: "Update Porthole on your PC to send files securely.")
                return
            } else if text.hasPrefix("PAUSEPUSH ") {
                // Paused for a drag; the PC sends the rest right after.
                if let transfer = pushTransfer, String(text.dropFirst(10)) == transfer.id, !pushStopping,
                   pushStage != nil {
                    pausedPush = (transfer.id, transfer.bytes - pushLeft, pushHasher)
                    abortPush(pausing: true)
                }
            } else if text.hasPrefix("ENDPUSH ") {
                // Cancelled here or on the PC: what arrived is deleted.
                if let transfer = pushTransfer, String(text.dropFirst(8)) == transfer.id {
                    let onPC = !pushStopping
                    abortPush(discard: true)
                    if onPC {
                        DispatchQueue.main.async {
                            if self.receiveProgress?.transferID == transfer.id { self.setReceiveProgress(nil) }
                            if self.fileSendPeer?.id == peer.id {
                                self.status = "\(self.computerName) canceled sending \(transfer.name)."
                            }
                        }
                    }
                }
            } else {
                handle(text)
            }
        }
    }

    private func rejectPairing(_ line: String, peer: TrustedPeer) -> Bool {
        let message: String
        switch line {
        case "PAIR CODE": message = "That code did not match. Use the current code or scan the QR on \(peer.name)."
        case "PAIR SAVED": message = "\(peer.name) has a saved pairing. Choose New code on the PC, then scan the QR."
        case "PAIR CLOSED": message = "Open a new pairing code in Porthole on \(peer.name)."
        case "PAIR LOCKED": message = "Too many attempts. Generate a fresh code on \(peer.name) or wait one minute."
        case "PAIR REVOKED": message = "This pairing was removed on the PC. Scan its current QR code."
        default: return false
        }
        let recover = line == "PAIR SAVED" && enrolling
        resetTransport()
        DispatchQueue.main.async {
            guard self.requestedPeer?.id == peer.id else { return }
            self.connecting = false
            self.setDisconnected()
            self.backgroundAudio?.setRequested(false)
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            if line == "PAIR REVOKED" {
                TrustedPeerStore.clear()
                self.disconnectedByPC = true
            }
            if recover, self.reconnectAttempt == 0,
               PendingPairing.load()?.peer.samePairing(as: peer) == true {
                // Recover a commit whose PAIRED acknowledgement was lost.
                self.reconnectAttempt = 1
                self.connectCurrentPeer()
            } else {
                self.status = message
            }
        }
        return true
    }

    private func acceptGreeting(_ line: String, peer: TrustedPeer) -> Bool {
        let fields = line.split(separator: " ")
        guard (2...3).contains(fields.count), fields[0] == "OK",
              TrustedPeer.isChannelTicket(String(fields[1])) else { return false }
        let advertisedName = fields.count == 3 ? Data(base64Encoded: String(fields[2]))
            .flatMap { String(data: $0, encoding: .utf8) }.flatMap { Self.displayName($0, maxBytes: 63) } : nil
        let name = TrustedPeer.computerName(advertisedName) ?? TrustedPeer.computerName(peer.name) ?? "PC"
        var verified = TrustedPeer(host: peer.host, name: name, fingerprint: peer.fingerprint,
                                   id: peer.id, pairingID: peer.stableID)
        verified.channelTicket = String(fields[1])
        transportPeer = verified
        greeted = true
        // The tag goes first, so a new pairing (PAIR follows RESUME 2) can replace
        // this iPhone's earlier one on the PC.
        send(DeviceTag.line(for: verified) + WiFiAddress.line() + "RESUME?\n")
        // Lines for the PC's log: what happened on this iPhone.
        DiagnosticLog.setSink { [weak self] line in
            self?.queue.async {
                guard let self, self.greeted, !self.sendingOriginal else { return }
                self.send("LOG \(line)\n")
            }
        }
        let kept = DiagnosticLog.takeKept()
        for line in kept.suffix(40) where !sendingOriginal { send("LOG \(line)\n") }
        DiagnosticLog.note("Porthole \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?")), bundle \(Bundle.main.bundleIdentifier ?? "?"), iOS \(UIDevice.current.systemVersion)")
        if !enrolling { completePairing(verified) }
        return true
    }

    private func completePairing(_ peer: TrustedPeer) {
        guard let key = pairingKey else { return }
        pairingKey = nil
        pairingCommitted = true
        handshakeTimer?.cancel()
        let remembered = peer.remembered
        DispatchQueue.main.async {
            guard self.requestedPeer?.id == peer.id else { return }
            let previous = self.savedPeer()
            guard let data = try? JSONEncoder().encode(remembered),
                  PairingCredential.save(key, for: peer.credentialProfile),
                  PairingCredential.save(String(decoding: data, as: UTF8.self), for: self.savedPeerKey) else {
                self.queue.async {
                    guard self.transportPeer?.id == peer.id else { return }
                    self.disconnect(peer, message: "Couldn’t save the verified pairing. Retrying…")
                }
                return
            }
            UserDefaults.standard.set(data, forKey: self.savedPeerKey)
            PendingPairing.clear(for: peer)
            // Saved PCs keep their pairing when this iPhone pairs with another PC;
            // only an unsaved earlier one is cleaned up.
            if let previous, !previous.samePairing(as: peer), self.savedPCRegistry.pc(matching: previous) == nil {
                self.fileQueue.async { Self.discardPendingSends(for: previous) }
                PairingCredential.remove(previous.credentialProfile)
                PendingPairing.clear(for: previous)
            }
            var saved = false
            let earlier = self.savedPCRegistry.earlierPairings(of: peer).map(\.peer)
            self.changeSavedPCs { registry in
                saved = registry.remember(peer)
                if saved { _ = registry.select(peer.credentialProfile) }
            }
            // Paired with a saved PC again: the new pairing took the earlier one's
            // place in Saved PCs, so its credential and queued files go.
            for old in earlier where saved && self.savedPCRegistry.pc(matching: old) == nil {
                self.fileQueue.async { Self.discardPendingSends(for: old) }
                PairingCredential.remove(old.credentialProfile)
                PendingPairing.clear(for: old)
                ShareRecipientSuggestions.forget(old)
            }
            self.reconnectAttempt = 0
            self.requestedPeer = peer
            self.connecting = false
            self.fileSendPeer = peer
            let shownName = self.savedPCRegistry.pc(matching: peer)?.name ?? peer.name
            self.deviceName = shownName
            self.address = peer.host
            self.linked = true
            self.status = "Connected securely to \(shownName)."
            if !saved { self.status += " Saved PCs is full: forget a PC to keep this one in the list." }
            self.updateBackgroundConnection()
            self.publishSharedPeer(peer)
            self.publishWidgetPairing()
            self.sendSystemPhoneName()
            self.refreshNotificationPermission(promptIfNeeded: true)
        }
        if peer.resumable { send("FILES 2\nFILES 3\nQUEUE 1\n") }
        send("INBOX?\nINBOX? 4\nSHARE?\nIV?\nSCREEN? 2\nSCREEN? 3\nSCREEN? 4\nCHECK 1\n"
             + CableControl.capabilityLine + "APNS?\nADDRESSES?\n")
        let capabilities = pendingPairingCapabilities
        pendingPairingCapabilities.removeAll()
        for capability in capabilities { handle(capability) }
    }

    private func handle(_ line: String) {
        guard let peer = transportPeer, greeted else { return }
        if line == "PAIRED", !pairingCommitted, peer.resumable {
            completePairing(peer)
            return
        }
        if line == "RESUME 2" {
            guard !peer.resumable else { return }
            var resumable = peer
            resumable.resumable = true
            transportPeer = resumable
            guard pairingCommitted else {
                if let pairingKey { send("PAIR \(pairingKey)\n") }
                return
            }
            send("FILES 2\nFILES 3\nQUEUE 1\n")
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == resumable.id else { return }
                self.fileSendPeer = resumable
                self.publishSharedPeer(resumable)
            }
            return
        }
        guard pairingCommitted else {
            if line == "SYNC READY" || line == "INPUT READY" || line == "SOUND READY" || line == "VOLUME READY",
               !pendingPairingCapabilities.contains(line) {
                pendingPairingCapabilities.append(line)
            }
            return
        }
        if line == "ADDRESSES" || line.hasPrefix("ADDRESSES ") {
            // The PC's other addresses (a VPN's too): this PC is found there later.
            let reported = line.split(separator: " ").dropFirst().map(String.init)
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                var preview = self.savedPCRegistry
                guard preview.learnAddresses(reported, for: peer) else { return }
                self.changeSavedPCs { _ = $0.learnAddresses(reported, for: peer) }
            }
            return
        }
        if line == "APNS READY" {
            remoteAlertsReady = true
            DispatchQueue.main.async { self.publishRemotePushAddress() }
            return
        }
        if line.hasPrefix("SHAREKEY ") {
            let ticket = String(line.dropFirst("SHAREKEY ".count))
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                TrustedPeerStore.saveFileShareTicket(ticket, for: peer)
                // This PC's upload grant: Share › Porthole can send here while
                // another PC is selected.
                if self.savedPCRegistry.pc(matching: peer)?.uploadGrant != ticket {
                    self.changeSavedPCs { _ = $0.setUploadGrant(ticket, for: peer) }
                }
            }
            return
        }
        if line.hasPrefix("SCREENKEY ") {
            let ticket = String(line.dropFirst("SCREENKEY ".count))
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                TrustedPeerStore.saveScreenTicket(ticket, for: peer)
            }
            return
        }
        if line == "INBOX 3" || line == "INBOX 4" {
            // An older PC never answers INBOX? 4.
            var capable = peer
            capable.inboxVersion = max(capable.inboxVersion ?? 0, line == "INBOX 4" ? 4 : 3)
            transportPeer = capable
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == capable.id else { return }
                self.fileSendPeer = capable
                self.publishSharedPeer(capable)
                if let version = capable.inboxVersion,
                   (self.savedPCRegistry.pc(matching: capable)?.inboxVersion ?? 0) < version {
                    self.changeSavedPCs { _ = $0.setInboxVersion(version, for: capable) }
                }
            }
            return
        }
        if line == "SCREEN 2" || line == "SCREEN 3" || line == "SCREEN 4" {
            // The PC answers SCREEN? 2, 3 and 4 in order, so the last answer is the
            // highest it supports. An older PC never answers 4 and gets version 3.
            var capable = peer
            capable.broadcastVersion = Int(line.dropFirst("SCREEN ".count)) ?? 2
            transportPeer = capable
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == capable.id else { return }
                self.fileSendPeer = capable
                self.publishSharedPeer(capable)
            }
            return
        }
        if line == "INPUT READY" {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id, !self.inputControlSupported else { return }
                self.inputControlSupported = true
                self.sendInputPreferences()
            }
            return
        }
        if line == "IV READY" {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id, !self.inputVerificationSupported else { return }
                self.inputVerificationSupported = true
                self.sendInputPreferences()
            }
            return
        }
        if line.hasPrefix("IV ") {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id, self.inputVerificationSupported else { return }
                if line == "IV RESET" {
                    let status: InputVerificationStatus = self.inputVerificationStatus.inProgress
                        ? .failed("The Bluetooth connection changed. Try again.")
                        : .required
                    self.endInputVerification(status)
                    return
                }
                if line == "IV VERIFIED", self.inputControlsEnabled {
                    self.endInputVerification(.verified)
                    return
                }
                guard let id = self.inputVerification?.id else { return }
                if line == "IV OK \(id)", self.inputVerificationStatus == .confirming, self.inputControlsEnabled {
                    self.endInputVerification(.verified)
                } else if line == "IV FAILED \(id)" {
                    self.endInputVerification(.failed("The selected PC could not verify its Bluetooth connection."))
                }
            }
            return
        }
        if line == expectedInputReceipt {
            expectedInputReceipt = nil
            inputReceiptTimer?.cancel()
            let id = line.split(separator: " ")[2]
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id, self.requestedInputID == String(id) else { return }
                self.inputSettingsApplied = true
            }
            return
        }
        if line == "VOLUME READY" {
            volumeReady = true
            DispatchQueue.main.async { self.volumeLinkReady = true }
            return
        }
        if line == "SOUND READY" {
            soundReady = true
            sendSoundMode(TrustedPeerStore.soundMode())
            return
        }
        // Chosen on the PC. The broadcast extension and Settings read the saved choice.
        if line.hasPrefix("SOUND SET "), let mode = SoundMode(rawValue: String(line.dropFirst("SOUND SET ".count))) {
            TrustedPeerStore.setSoundMode(mode)
            return
        }
        if line == "SYNC READY" {
            guard !syncReady else { return }
            syncReady = true
            negotiateClipboard(peer)
            return
        }
        if line == expectedClipboardReceipt {
            expectedClipboardReceipt = nil
            clipboardReceiptTimer?.cancel()
            let enabled = line.hasSuffix(" 1")
            acceptedClipboardGeneration = proposedClipboardGeneration
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id, self.clipboardSyncEnabled == enabled else { return }
                self.clipboardLinkReady = enabled
                self.clipStatus = enabled ? "Clipboard sync connected." : "Clipboard sync disabled."
            }
            flushClip()
            return
        }
        if line == "CLIP?" {
            guard let generation = acceptedClipboardGeneration, clipboardPreference.allows(generation) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.foreground, self.fileSendPeer?.id == peer.id else { return }
                self.answerClipAsk(tries: 6, peerID: peer.id, generation: generation)
            }
            return
        }
        if let receipt = originalReceipt, originalBodyQueued {
            let id = receipt.id.uuidString.lowercased()
            if line == "RECEIVED \(id)" || line == "REJECTED \(id)" {
                let saved = line.hasPrefix("RECEIVED ")
                if sendingOriginal { originalEarlyReceipt = saved }
                else { finishOriginal(peer, saved: saved) }
                return
            }
        }
        if line.hasPrefix("CHECK? ") {
            answerCheck(line, peer: peer)
            return
        }
        if let usb = CableControl.parseRoute(line) {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                self.useRoute(usb: usb)
            }
            return
        }
        if let ready = CableControl.parseReady(line) {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                self.cableReady = ready
            }
            return
        }
        if line == CableControl.heldQuestion {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                self.heldWanted = true
            }
            return
        }
        if let cable = CableControl.parse(line) {
            DispatchQueue.main.async {
                guard self.fileSendPeer?.id == peer.id else { return }
                if cable.shown {
                    self.cableNotice = CableControl.Notice(serial: cable.serial, peerID: peer.id)
                    self.cableQuestion = nil
                    self.considerCable(settled: false)
                    if self.heldWanted { self.startHeldReports(peerID: peer.id) }
                } else {
                    if self.cableNotice?.serial == cable.serial {
                        self.cableNotice = nil
                        self.cableQuestion = nil
                    }
                    if self.cableSharing?.serial == cable.serial { self.cableSharing = nil }
                    self.heldOrientation.stop()
                }
            }
            return
        }
        if line == "CANCEL PULL" {
            if nextPull != nil {
                nextPull = nil
                send("MISS cancelled\n")
                return
            }
            // The desktop drains and rejects any FILE2 body already in flight.
            guard !sendingOriginal, originalReceipt == nil, matching || choicePending || exporting else { return }
            matchCancellation?.cancel()
            matchCancellation = nil
            choiceTimer?.cancel()
            originalTimer?.cancel()
            clearOriginalDownload()
            matching = false
            choicePending = false
            exporting = false
            send("MISS cancelled\n")
            DispatchQueue.main.async {
                if self.fileSendPeer?.id == peer.id { self.choiceIDs = [] }
            }
            return
        }
        if line.hasPrefix("GRID ") {
            pullGrid = greeted ? GridMatch.Query(line: line) : nil
            return
        }
        guard greeted, line.hasPrefix("PULL ") else { return }
        let grid = pullGrid
        pullGrid = nil
        if exporting, originalReceipt != nil {
            nextPull = (line, grid)
            return
        }
        guard !matching, !exporting, !choicePending else { return }
        let parts = line.split(separator: " ")
        guard (3...6).contains(parts.count), let hash = UInt64(parts[1], radix: 16),
              let aspect = Double(parts[2]), aspect.isFinite, (0.05...20).contains(aspect) else {
            send("MISS\n")
            return
        }
        guard let index else {
            send("MISS\n")
            return
        }
        let thumb = parts.count >= 4 ? PictureHash.parseThumb(parts[3]) : nil
        // PCs since phone 2.5 add the same picture at 64 cells a side.
        let detail = parts.count >= 5 ? PictureHash.parseCells(parts[4], side: PictureHash.detailSide) : nil
        // From 2.6: S<aspect>:<32-cell hex>:<64-cell hex> of the whole phone screen.
        var screen: PhotoIndex.Screen?
        if parts.count == 6, parts[5].hasPrefix("S") {
            let fields = parts[5].dropFirst().split(separator: ":")
            if fields.count == 3, let shape = Double(fields[0]), shape > 0,
               let whole = PictureHash.parseThumb(fields[1]),
               let wholeDetail = PictureHash.parseCells(fields[2], side: PictureHash.detailSide) {
                screen = PhotoIndex.Screen(aspect: shape, thumb: whole, detail: wholeDetail)
            }
        }
        guard parts.count < 4 || thumb != nil, parts.count < 5 || detail != nil,
              parts.count < 6 || screen != nil else { send("MISS invalid-preview\n"); return }
        guard thumb != nil || screen != nil else { send("MISS preview-required\n"); return }
        matchOriginal(index: index, hash: hash, aspect: aspect, thumb: thumb,
                      detail: detail, screen: screen, grid: grid, peer: peer)
    }

    /// Connection check from the PC: "CHECK? <id> <R|S|RS>". R asks whether a file from
    /// the PC could be saved here, S whether this iPhone can reach the PC's inbox.
    /// Neither moves a file. Answers "CHECK <id> RECEIVE <word> SEND <word>".
    private func answerCheck(_ line: String, peer: TrustedPeer) {
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count == 3, parts[1].count == 16,
              parts[1].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              ["R", "S", "RS"].contains(parts[2]) else { return }
        let id = parts[1], receive = parts[2].contains("R"), sendCheck = parts[2].contains("S")
        fileQueue.async { [weak self] in
            guard let self else { return }
            let receiveWord = receive ? (self.fileStorage.checkReady() ? "ok" : "storage") : "skip"
            let reply: (String) -> Void = { sendWord in
                self.queue.async {
                    guard self.transportPeer?.samePairing(as: peer) == true, self.greeted else { return }
                    self.send("CHECK \(id) RECEIVE \(receiveWord) SEND \(sendWord)\n")
                }
            }
            guard sendCheck else { reply("skip"); return }
            InboxProbe.run(to: peer, id: id, completion: reply)
        }
    }

    private func matchOriginal(index: PhotoIndex, hash: UInt64, aspect: Double, thumb: [Double]?,
                               detail: [Double]?, screen: PhotoIndex.Screen?, grid: GridMatch.Query?, peer: TrustedPeer) {
        matching = true
        let cancellation = CancellationFlag()
        matchCancellation = cancellation
        DispatchQueue.main.async {
            guard !cancellation.cancelled else { return }
            switch index.prepareMatch() {
            case .ready:
                if self.fileSendPeer?.id == peer.id { self.status = "Identifying photo or video" }
                self.runPhotoMatch(index: index, hash: hash, aspect: aspect, thumb: thumb,
                                   detail: detail, screen: screen, grid: grid, peer: peer, cancellation: cancellation)
                return
            case .preparing:
                self.rejectUnreadyPhotoMatch(peer, cancellation: cancellation, reason: "photo-library-preparing",
                                            message: "Preparing your photo library for drag and drop. Try again shortly.")
            case .accessRequired:
                if index.authorizationStatus == .notDetermined, self.foreground,
                   UIApplication.shared.applicationState == .active {
                    index.requestAccessAndIndex()
                }
                self.rejectUnreadyPhotoMatch(peer, cancellation: cancellation, reason: "photo-access-required",
                                            message: "Allow Photo access on your iPhone before identifying an original.")
            }
        }
    }

    private func rejectUnreadyPhotoMatch(_ peer: TrustedPeer, cancellation: CancellationFlag, reason: String, message: String) {
        queue.async {
            guard self.transportPeer?.id == peer.id, self.matchCancellation === cancellation else { return }
            self.matching = false
            self.matchCancellation = nil
            self.send("MISS \(reason)\n")
            DispatchQueue.main.async { if self.fileSendPeer?.id == peer.id { self.status = message } }
        }
    }

    private func runPhotoMatch(index: PhotoIndex, hash: UInt64, aspect: Double, thumb: [Double]?,
                              detail: [Double]?, screen: PhotoIndex.Screen?, grid: GridMatch.Query?, peer: TrustedPeer,
                              cancellation: CancellationFlag) {
        matchQueue.async {
            let found = index.match(hash: hash, aspect: aspect, thumb: thumb, detail: detail, screen: screen, grid: grid,
                                    isCancelled: { cancellation.cancelled }) { [weak self] text in
                DispatchQueue.main.async { [weak self] in
                    if !cancellation.cancelled, self?.fileSendPeer?.id == peer.id { self?.status = text }
                }
            }
            self.queue.async {
                guard self.transportPeer?.id == peer.id, self.greeted,
                      self.matchCancellation === cancellation else { return }
                self.matching = false
                self.matchCancellation = nil
                DiagnosticLog.note("drag: " + (found.asset != nil ? "one sure match" : !found.choices.isEmpty
                    ? "\(found.choices.count) look alike" : found.failure.rawValue) + " (closest \(found.closest), \(found.note)" +
                    (found.video.isEmpty ? "" : ", video \(found.video)") + (found.videoUnavailable ? ", some videos unreadable" : "") + ")")
                if found.asset == nil, !found.choices.isEmpty {
                    self.askToSendOriginal(found.choices, to: peer)
                } else if let asset = found.asset {
                    // One sure match goes straight to the PC, as it used to:
                    // the person is in Photos and can't see a question here.
                    self.export(asset)
                } else {
                    self.send("MISS \(found.failure.rawValue)\n")
                    DispatchQueue.main.async {
                        guard self.fileSendPeer?.id == peer.id else { return }
                        self.status = found.failure.message
                    }
                }
            }
        }
    }

    private func askToSendOriginal(_ ids: [String], to peer: TrustedPeer) {
        choicePending = true
        DispatchQueue.main.async {
            guard self.fileSendPeer?.id == peer.id else { return }
            self.choiceRound += 1
            self.choiceIDs = ids
            self.status = "Select the item to transfer."
            // The person is dragging on the PC, likely in Photos: ask where
            // they'll see it. Opening Porthole shows the choice.
            guard UIApplication.shared.applicationState != .active, PhoneNotice.enabled else { return }
            let content = UNMutableNotificationContent()
            content.title = ids.count == 1 ? "Send this item to \(self.computerName)?" : "Choose the photo to send"
            content.body = "Tap to check the photo before sending it to \(self.computerName)."
            content.sound = .default
            content.threadIdentifier = "porthole.drag"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "porthole.drag.choose",
                                                                        content: content, trigger: nil))
        }
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.transportPeer?.id == peer.id, self.choicePending else { return }
            self.choicePending = false
            self.send("MISS confirmation-expired\n")
            DispatchQueue.main.async {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["porthole.drag.choose"])
                guard self.fileSendPeer?.id == peer.id else { return }
                self.choiceIDs = []
                self.status = "Original transfer confirmation expired."
            }
        }
        choiceTimer = timer
        // Long enough to see the notification, open Porthole and choose; the
        // PC waits up to five minutes.
        queue.asyncAfter(deadline: .now() + 120, execute: timer)
    }

    private func export(_ proposedAsset: PHAsset) {
        guard let peer = transportPeer, let link = connection, greeted, !exporting else { return }
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard permission == .authorized || permission == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [proposedAsset.localIdentifier], options: nil).firstObject else {
            send("MISS selected-item-unavailable\n")
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let type: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
        let editedType: PHAssetResourceType = asset.mediaType == .video ? .fullSizeVideo : .fullSizePhoto
        guard let original = resources.first(where: { $0.type == type }) else { send("MISS\n"); return }
        // An edited item goes as it looks in Photos. Some changes, such as a slow-motion
        // video's speed, have no file of their own: then the original is all there is.
        let edited = resources.first(where: { $0.type == editedType })
        let resource = edited ?? original
        var filename = original.originalFilename
        if let edited { filename = TransferFileName.edited(filename, savedAs: edited.originalFilename) }
        let name = TransferFileName.make(filename, index: 0)
        if edited != nil { DiagnosticLog.note("drag: sending the edited version") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Original-" + UUID().uuidString, isDirectory: true)
        let stage: PhotoExportStaging
        do { stage = try PhotoExportStaging(file: directory.appendingPathComponent(name), sourceIdentifier: asset.localIdentifier) }
        catch { send("MISS storage-unavailable\n"); return }
        originalDownload = stage
        exporting = true
        let monitor = DispatchSource.makeTimerSource(queue: queue)
        monitor.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        monitor.setEventHandler { [weak self, weak stage] in
            guard let self, let stage, self.originalDownload === stage,
                  !stage.canReadSource(verifyExistence: true) else { return }
            self.cancelRevokedOriginal(stage, peer: peer)
        }
        originalAccessMonitor = monitor
        monitor.resume()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        armOriginalDeadline(stage, peer: peer)
        DispatchQueue.main.async {
            if self.fileSendPeer?.id == peer.id { self.status = "Preparing \(name) for transfer" }
        }
        stage.start(resource: resource, options: options) { [weak self, weak stage] size in
            guard let self, let stage else { return }
            self.queue.async {
                guard self.connection === link, self.originalDownload === stage else { return }
                self.originalTimer?.cancel()
                guard stage.canReadSource(verifyExistence: true) else {
                    self.cancelRevokedOriginal(stage, peer: peer)
                    return
                }
                guard let size else {
                    self.failOriginalPreparation(stage, peer: peer, reason: "Unable to read the original from Photos.")
                    return
                }
                self.streamOriginal(stage, name: name, size: size, peer: peer, link: link)
            }
        }
    }

    /// A large original (often downloaded from iCloud first) takes as long
    /// as it takes; only a minute with no data from Photos gives up.
    private func armOriginalDeadline(_ stage: PhotoExportStaging, peer: TrustedPeer) {
        let deadline = DispatchWorkItem { [weak self, weak stage] in
            guard let self, let stage, self.originalDownload === stage else { return }
            if stage.idleSeconds < 60 {
                self.armOriginalDeadline(stage, peer: peer)
                return
            }
            self.failOriginalPreparation(stage, peer: peer, reason: "Original preparation stopped.")
        }
        originalTimer = deadline
        queue.asyncAfter(deadline: .now() + 60, execute: deadline)
    }

    private func clearOriginalDownload() {
        originalAccessMonitor?.cancel()
        originalAccessMonitor = nil
        originalDownload?.cancel()
        originalDownload = nil
    }

    private func cancelRevokedOriginal(_ stage: PhotoExportStaging, peer: TrustedPeer) {
        let reason = "This original is no longer available in your photo library. Transfer stopped."
        if sendingOriginal {
            // The PC is still reading the FILE2 body. Close the link so it discards a partial file.
            disconnect(peer, message: reason)
        } else {
            failOriginalPreparation(stage, peer: peer, reason: reason)
        }
    }

    private func failOriginalPreparation(_ stage: PhotoExportStaging, peer: TrustedPeer, reason: String) {
        guard originalDownload === stage else { return }
        originalTimer?.cancel()
        clearOriginalDownload()
        exporting = false
        send("MISS unavailable\n")
        DispatchQueue.main.async { if self.fileSendPeer?.id == peer.id { self.status = reason } }
    }

    private func streamOriginal(_ stage: PhotoExportStaging, name: String, size: Int64, peer: TrustedPeer, link: NWConnection) {
        guard let handle = try? FileHandle(forReadingFrom: stage.file) else {
            failOriginalPreparation(stage, peer: peer, reason: "Unable to open the original for transfer.")
            return
        }
        let id = UUID()
        originalReceipt = (id, name, size, .photo(asset: stage.sourceIdentifier, resource: name))
        originalBodyQueued = false
        originalEarlyReceipt = nil
        send("FILE2 \(id.uuidString.lowercased()) \(size) \(name)\n")
        sendingOriginal = true
        func next(remaining: Int64) {
            guard self.connection === link, self.originalDownload === stage else { try? handle.close(); return }
            if remaining == 0 {
                try? handle.close()
                self.clearOriginalDownload()
                self.sendingOriginal = false
                let commands = self.deferredLines
                self.deferredLines.removeAll()
                for command in commands { self.send(command.text, queued: command.queued) }
                self.flushClip()
                if let saved = self.originalEarlyReceipt { self.finishOriginal(peer, saved: saved); return }
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, self.transportPeer?.id == peer.id, self.originalReceipt?.id == id else { return }
                    self.finishOriginal(peer, saved: nil)
                }
                self.originalTimer = timer
                self.queue.asyncAfter(deadline: .now() + 30, execute: timer)
                return
            }
            guard stage.canReadSource() else {
                try? handle.close()
                self.cancelRevokedOriginal(stage, peer: peer)
                return
            }
            do {
                let chunk = try autoreleasepool { try handle.read(upToCount: Int(min(remaining, 1 << 19))) }
                guard let chunk, !chunk.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                self.originalBodyQueued = Int64(chunk.count) == remaining
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, self.connection === link, self.sendingOriginal else { return }
                    self.disconnect(peer, message: "Original transfer was interrupted.")
                }
                self.originalTimer?.cancel()
                self.originalTimer = timer
                self.queue.asyncAfter(deadline: .now() + 10, execute: timer)
                link.send(content: chunk, completion: .contentProcessed { error in
                    guard self.connection === link else { try? handle.close(); return }
                    self.originalTimer?.cancel()
                    if error == nil { next(remaining: remaining - Int64(chunk.count)) }
                    else {
                        try? handle.close()
                        self.disconnect(peer, message: "Original transfer was interrupted.")
                    }
                })
            } catch {
                try? handle.close()
                self.disconnect(peer, message: "Unable to finish reading the original.")
            }
        }
        next(remaining: size)
    }

    private func finishOriginal(_ peer: TrustedPeer, saved: Bool?) {
        guard let receipt = originalReceipt else { return }
        originalTimer?.cancel()
        originalReceipt = nil
        originalEarlyReceipt = nil
        originalBodyQueued = false
        exporting = false
        if saved == true {
            ActivityThumbs.rememberSource(receipt.source, for: receipt.id)
            note(receipt.name, "Saved on \(peer.name)", file: true, incoming: false,
                 id: receipt.id, bytes: receipt.bytes, pc: peer.fingerprint)
            Task { _ = await ActivityThumbs.sentThumbnail(for: receipt.id) }
        }
        DispatchQueue.main.async {
            guard self.fileSendPeer?.id == peer.id else { return }
            switch saved {
            case true?:
                self.status = "Saved \(receipt.name) on \(peer.name)."
                PhoneNotice.originalSent(receipt.name, to: self.computerName)
            case false?: self.status = "The PC could not save \(receipt.name)."
            case nil: self.status = "The PC has not confirmed saving \(receipt.name). Check the PC before retrying."
            }
        }
        if let next = nextPull {
            nextPull = nil
            pullGrid = next.grid
            handle(next.line)
        }
    }

    private func reportReceive(_ transfer: IncomingTransfer, received: Int, phase: ReceiveProgress.Phase,
                               failure: String? = nil) {
        let progress = ReceiveProgress(transferID: transfer.id, name: transfer.name, bytes: transfer.bytes,
                                       received: received, phase: phase, failure: failure)
        if phase.inProgress, transfer.bytes > 0 {
            BackgroundSend.receiving.update(fraction: progress.fraction, name: transfer.name,
                                            amount: phase == .saving ? "Saving" : progress.amount)
        }
        DispatchQueue.main.async {
            var named = progress
            named.from = self.computerName
            self.setReceiveProgress(named)
        }
    }

    private func beginPush(_ transfer: IncomingTransfer, chunked: Bool) {
        guard let peer = transportPeer else { return }
        let operation = UUID()
        let cancellation = CancellationFlag()
        pushCancellation = cancellation
        let deadline = DispatchTime.now() + .seconds(120)
        incomingOperation = operation
        pushTransfer = transfer
        chunkedPush = chunked
        pushLeft = transfer.bytes
        reportReceive(transfer, received: 0, phase: .receiving)
        beginReceiveBackgroundTask(operation, peer: peer)
        reportIncomingPending(transfer, operation: operation, peer: peer, deadline: deadline)
        let paused = pausedPush?.id == transfer.id ? pausedPush : nil
        pausedPush = nil
        incomingQueue.async {
            let profile = SHA256.hash(data: Data(peer.credentialProfile.utf8)).map { String(format: "%02x", $0) }.joined()
            let state = Result { try self.incomingStore.prepare(transfer, profile: profile) }
            if case .success(.saved(let receipt?, at: let path)) = state {
                self.importReceivedReceipt(receipt, at: path)
            }
            // Continuing: what was kept goes into the checksum first, read once.
            var hasher = SHA256()
            if case .success(.staged(let staged)) = state, let paused, paused.offset == staged.offset,
               let kept = paused.hasher {
                hasher = kept // paused for a drag: nothing to read again
            } else if case .success(.staged(let staged)) = state, staged.offset > 0,
               let kept = try? FileHandle(forReadingFrom: staged.data) {
                var left = staged.offset
                while left > 0, !cancellation.cancelled,
                      let chunk = autoreleasepool(invoking: { try? kept.read(upToCount: min(left, 1 << 20)) }),
                      !chunk.isEmpty {
                    hasher.update(data: chunk)
                    left -= chunk.count
                }
                try? kept.close()
            }
            self.queue.sync {
                if cancellation.cancelled {
                    if case .success(.staged(let staged)) = state {
                        try? staged.handle.close()
                        self.discardIncomingStage(staged)
                    }
                    if self.incomingOperation == operation {
                        if case .success(.saved) = state { self.send("SAVED \(transfer.id)\n") }
                        else { self.send("NO \(transfer.id)\n") }
                        self.abortPush(discard: true)
                    }
                    return
                }
                guard self.transportPeer?.id == peer.id, self.incomingOperation == operation else {
                    if case .success(.staged(let staged)) = state { try? staged.handle.close() }
                    return
                }
                self.incomingHeartbeat?.cancel()
                switch state {
                case .failure(let error):
                    self.rejectPush(transfer, peer: peer, error: error)
                case .success(.saved):
                    self.send("SAVED \(transfer.id)\n")
                    self.abortPush()
                    DispatchQueue.main.async { self.setReceiveProgress(nil) }
                case .success(.staged(let staged)):
                    self.pushStage = staged
                    self.pushHasher = hasher
                    self.pushLeft = transfer.bytes - staged.offset
                    self.pushChunkLeft = chunked ? 0 : self.pushLeft
                    self.reportReceive(transfer, received: staged.offset, phase: .receiving)
                    self.send("OFFSET \(transfer.id) \(staged.offset)\n")
                    DispatchQueue.main.async {
                        if let receive = self.receiveProgress, receive.transferID == transfer.id {
                            self.readyToPresentReceive = (transfer.id, ContinuousClock.now)
                            self.showReceiveProgress(receive)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                                guard let self, let current = self.receiveProgress, current.transferID == transfer.id else { return }
                                self.updateReceiveNotice(current)
                            }
                        }
                        if self.fileSendPeer?.id == peer.id { self.status = "Receiving \(transfer.name)" }
                    }
                    if self.pushLeft == 0 { self.finishPush() }
                    else { self.armFrameTimeout(peer: peer) }
                }
            }
        }
    }

    private func reportIncomingPending(_ transfer: IncomingTransfer, operation: UUID,
                                       peer: TrustedPeer, deadline: DispatchTime) {
        guard transportPeer?.id == peer.id, incomingOperation == operation else { return }
        guard DispatchTime.now() < deadline else {
            disconnect(peer, message: "The save folder is still processing the file. Check Files before retrying.")
            return
        }
        send("PENDING \(transfer.id)\n")
        let progress = DispatchWorkItem { [weak self] in
            self?.reportIncomingPending(transfer, operation: operation, peer: peer, deadline: deadline)
        }
        incomingHeartbeat = progress
        queue.asyncAfter(deadline: .now() + 4, execute: progress)
    }

    private static func digest(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private func writePushBody(peer: TrustedPeer) -> Bool {
        guard let stage = pushStage else { return false }
        let take = min(pushChunkLeft, buffer.count)
        guard take > 0 else { return true }
        if pushStopping {
            buffer.removeFirst(take)
            pushLeft -= take
            pushChunkLeft -= take
            return true
        }
        do {
            let piece = buffer.prefix(take)
            try stage.handle.write(contentsOf: piece)
            pushHasher?.update(data: piece)
            buffer.removeFirst(take)
            pushLeft -= take
            pushChunkLeft -= take
            let now = DispatchTime.now()
            if let transfer = pushTransfer, now.uptimeNanoseconds - lastReceiveProgressAt.uptimeNanoseconds >= 150_000_000 {
                lastReceiveProgressAt = now
                reportReceive(transfer, received: transfer.bytes - pushLeft, phase: .receiving)
            }
            return true
        } catch {
            disconnect(peer, message: "Unable to stage the incoming file. Check available storage and retry from the PC.")
            return false
        }
    }

    private func finishPush() {
        guard let stage = pushStage, let transfer = pushTransfer, let peer = transportPeer, let cancellation = pushCancellation,
              let operation = incomingOperation else { return }
        if pushStopping {
            // A PC that didn't know STOP sent it all: don't save it.
            send("NO \(transfer.id)\n")
            abortPush(discard: true)
            return
        }
        do { try stage.handle.synchronize(); try stage.handle.close() }
        catch {
            rejectPush(transfer, peer: peer, error: error)
            return
        }
        pushStage = nil
        let streamed = pushHasher.map { $0.finalize().map { String(format: "%02x", $0) }.joined() }
        pushHasher = nil
        reportReceive(transfer, received: transfer.bytes, phase: .saving)
        // Saving a large file into its folder takes a while; the PC hears
        // PENDING every few seconds meanwhile.
        let saving = Int(TransferStaging.receiptWait(Int64(transfer.bytes)))
        reportIncomingPending(transfer, operation: operation, peer: peer, deadline: .now() + .seconds(max(120, saving)))
        incomingQueue.async {
            let result = Result {
                if cancellation.cancelled { throw CancellationError() }
                let saved: ReceivedFileStorage.SavedFile
                let receipt: IncomingTransferStore.Receipt
                if let intent = self.incomingStore.intent(for: stage),
                   let recovered = self.fileStorage.recover(intent, validates: { (try? Self.digest(of: $0)) == transfer.digest }) {
                    if cancellation.cancelled { throw CancellationError() }
                    saved = recovered
                    receipt = try self.incomingStore.record(recovered.reference, from: peer.name, pc: peer.fingerprint, at: stage.receipt)
                    try? FileManager.default.removeItem(at: stage.data)
                } else {
                    let actual = try streamed ?? Self.digest(of: stage.data)
                    if actual != transfer.digest {
                        try FileManager.default.removeItem(at: stage.data)
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    var committed: IncomingTransferStore.Receipt?
                    saved = try self.fileStorage.save(stage.data, named: transfer.name,
                                                      planStage: self.incomingStore.planStaging,
                                                      clearStage: self.incomingStore.completeStaging, plan: { intent in
                        if cancellation.cancelled { throw CancellationError() }
                        try self.incomingStore.plan(intent, at: stage)
                    }) { file in
                        if cancellation.cancelled { throw CancellationError() }
                        committed = try self.incomingStore.record(file, from: peer.name, pc: peer.fingerprint, at: stage.receipt)
                    }
                    guard let committed else { throw CocoaError(.fileWriteUnknown) }
                    receipt = committed
                }
                self.importReceivedReceipt(receipt, at: stage.receipt)
                return saved
            }
            self.queue.sync {
                let sameSession = self.transportPeer?.id == peer.id && self.incomingOperation == operation
                switch result {
                case .success(let saved):
                    // A cancel that came after it was saved is too late: it's kept.
                    if sameSession {
                        BackgroundSend.receiving.finish(success: true)
                        self.send("SAVED \(transfer.id)\n")
                        self.abortPush()
                    }
                    DispatchQueue.main.async {
                        if self.receiveProgress?.transferID == transfer.id { self.setReceiveProgress(nil) }
                    }
                    self.announce(saved)
                case .failure where cancellation.cancelled:
                    // Cancelled while saving: nothing was kept.
                    self.discardIncomingStage(stage)
                    if sameSession {
                        self.send("NO \(transfer.id)\n")
                        self.abortPush()
                    }
                case .failure(let error):
                    if sameSession { self.rejectPush(transfer, peer: peer, error: error) }
                }
            }
        }
    }

    private func rejectPush(_ transfer: IncomingTransfer, peer: TrustedPeer, error: Error) {
        DiagnosticLog.note("receive: unable to save \(transfer.name) (\(error.localizedDescription))")
        send("NO \(transfer.id)\n")
        reportReceive(transfer, received: transfer.bytes - pushLeft, phase: .failed, failure: error.localizedDescription)
        abortPush()
        DispatchQueue.main.async {
            guard self.fileSendPeer?.id == peer.id else { return }
            self.status = "Unable to save \(transfer.name). \(error.localizedDescription)"
        }
    }

    private func discardIncomingStage(_ stage: IncomingTransferStore.Stage) {
        do { try FileManager.default.removeItem(at: stage.data.deletingLastPathComponent()) }
        catch { DiagnosticLog.note("receive: could not remove canceled transfer (\(error.localizedDescription))") }
    }

    /// `discard` deletes what arrived (a cancel); otherwise it's kept for
    /// the PC to continue (a failure).
    private func abortPush(discard: Bool = false, pausing: Bool = false) {
        let transferID = pushTransfer?.id
        if discard { pushCancellation?.cancel() }
        try? pushStage?.handle.close()
        if discard, let stage = pushStage { discardIncomingStage(stage) }
        pushCancellation = nil
        pushStage = nil
        pushHasher = nil
        pushTransfer = nil
        pushLeft = 0
        pushChunkLeft = 0
        chunkedPush = false
        pushStopping = false
        if !pausing {
            BackgroundSend.receiving.finish(success: false)
            DispatchQueue.main.async {
                if let transferID, self.readyToPresentReceive?.id == transferID {
                    self.readyToPresentReceive = nil
                    self.clearReceiveNotice()
                }
            }
        }
        if let operation = incomingOperation {
            DispatchQueue.main.async { self.endReceiveBackgroundTask(operation) }
        }
        incomingOperation = nil
        incomingHeartbeat?.cancel()
        incomingHeartbeat = nil
    }

    private func beginReceiveBackgroundTask(_ operation: UUID, peer: TrustedPeer) {
        DispatchQueue.main.async {
            guard self.fileSendPeer?.id == peer.id, UIApplication.shared.applicationState != .background else { return }
            let task = UIApplication.shared.beginBackgroundTask(withName: "Finish receiving a file") { [weak self] in
                guard let self else { return }
                self.endReceiveBackgroundTask(operation)
                // While paired, Porthole keeps running in the background
                // (silent audio), so the transfer goes on; only stop it when
                // iOS is really about to suspend the app.
                if self.backgroundAudio?.requested == true { return }
                self.queue.async {
                    guard self.transportPeer?.id == peer.id, self.incomingOperation == operation else { return }
                    self.disconnect(peer, message: "iOS paused the transfer. Reopen Porthole to resume from the PC.")
                }
            }
            if task != .invalid { self.receiveBackgroundTasks[operation] = task }
        }
    }

    private func endReceiveBackgroundTask(_ operation: UUID) {
        if let task = receiveBackgroundTasks.removeValue(forKey: operation) {
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private enum MediaKind { case photo, video, file }

    private static func mediaKind(_ name: String) -> MediaKind {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff":
            return .photo
        case "mov", "mp4", "m4v":
            return .video
        default:
            return .file
        }
    }

    /// Copies a received photo or video into Photos and leaves the file in the app.
    func saveToPhotos(_ url: URL, done: @escaping (Bool) -> Void) {
        let video = Self.mediaKind(url.lastPathComponent) == .video
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { done(false) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                if video {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
            }) { ok, _ in
                DispatchQueue.main.async { done(ok) }
            }
        }
    }

    static func isPhotoOrVideo(_ name: String) -> Bool {
        mediaKind(name) != .file
    }

    // The durable receipt owns the Activity identity. Replaying after a crash
    // is safe even if the Activity update committed just before termination.
    private func importReceivedReceipt(_ receipt: IncomingTransferStore.Receipt, at path: URL) {
        historyQueue.sync {
            do {
                if !historyLoaded {
                    historyRecords = try historyStore.load()
                    historyLoaded = true
                }
                let file = receipt.reference
                let record = ActivityItem(id: file.id, date: receipt.date, title: file.name,
                                          detail: "Received from \(receipt.device)", isFile: true, incoming: true,
                                          path: file.name, receivedFile: file, bytes: file.bytes, isUnread: true,
                                          pc: receipt.pc)
                let alreadyImported = historyRecords.contains { $0.id == file.id }
                historyRecords = try historyStore.importReceived(record, into: historyRecords)
                publishHistory(notifyReceived: !alreadyImported && historyRecords.contains { $0.id == file.id })
                try incomingStore.markImported(path)
                historyStore.completeIncomingImport(file.id)
            } catch {
                reportHistory("File saved. It will be added to Activity when the import succeeds.")
            }
        }
    }

    private func announce(_ saved: ReceivedFileStorage.SavedFile) {
        let reference = saved.reference
        DispatchQueue.main.async {
            self.arrival = Arrival(name: reference.name, file: saved.localURL, reference: reference, warning: saved.warning)
            if let local = saved.localURL {
                Task.detached(priority: .utility) { await ActivityThumbs.capture(id: reference.id, fileAt: local) }
            }
            self.rememberReceivedFiles()
            self.status = saved.warning ?? "\(reference.name) received"
            if let warning = saved.warning { self.storageMessage = warning }
            let arrivalID = self.arrival?.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if self.arrival?.id == arrivalID { self.arrival = nil }
            }
        }
    }

    private func clipHeader(_ line: String) -> (Character, Int)? {
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "CLIP", let kind = parts[1].first, parts[1].count == 1,
              kind == "T" || kind == "P", let n = Int(parts[2]), n > 0 else { return nil }
        let maxN = kind == "T" ? 256 * 1024 : 8 * 1024 * 1024
        guard n <= maxN else { return nil }
        return (kind, n)
    }

    private func answerClipAsk(tries: Int, peerID: UUID, generation: Int) {
        guard foreground, clipboardLinkReady, clipboardPreference.allows(generation),
              fileSendPeer?.id == peerID else { return }
        if UIPasteboard.general.changeCount != seenCount {
            considerLocal(announceEmpty: false)
            return
        }
        if tries <= 0 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.answerClipAsk(tries: tries - 1, peerID: peerID, generation: generation)
        }
    }

    private func considerLocal(announceEmpty: Bool = true) {
        guard canSendClipboard(), foreground, !writingRemote,
              let peer = fileSendPeer, let generation = clipboardPreference.generation else { return }
        let board = UIPasteboard.general
        if board.hasImages, let type = board.types.first(where: { UTType($0)?.conforms(to: .image) == true }),
           let data = board.data(forPasteboardType: type), data.count <= 32 * 1024 * 1024 {
            seenCount = board.changeCount
            clipboardImageQueue.async {
                let png = CGImageSourceCreateWithData(data as CFData, nil).flatMap(Self.boundedClipboardPNG)
                DispatchQueue.main.async { self.deliverPreparedClipboardImage(png, peer: peer, generation: generation) }
            }
            return
        }
        if let text = board.string, !text.isEmpty { deliverText(text); return }
        if let url = board.url { deliverText(url.absoluteString); return }
        if board.hasStrings || board.hasImages || board.hasURLs {
            clipStatus = "Send clipboard to \(peer.name)."
            return
        }
        seenCount = board.changeCount
        if announceEmpty { clipStatus = "Clipboard is empty. Copy text, a link, or an image first." }
    }

    private func deliverText(_ text: String) {
        guard canSendClipboard() else { return }
        seenCount = UIPasteboard.general.changeCount
        guard !text.isEmpty else { return }
        guard text.utf8.count <= 256 * 1024 else { clipStatus = "Clipboard text exceeds the 256 KB limit."; return }
        if isPairingText(text) { clipStatus = "Pairing details stay on this iPhone."; return }
        queueClip(kind: "T", data: Data(text.utf8))
        clipStatus = "Clipboard queued for \(computerName)."
    }

    private func deliverPreparedClipboardImage(_ data: Data?, peer: TrustedPeer, generation: Int) {
        guard foreground, fileSendPeer?.id == peer.id, clipboardPreference.allows(generation) else { return }
        guard let data else { clipStatus = "Unable to prepare this clipboard image within the transfer limits."; return }
        seenCount = UIPasteboard.general.changeCount
        queueClip(kind: "P", data: data)
        clipStatus = "Image queued for \(peer.name)."
    }

    private func isPairingText(_ text: String) -> Bool {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.range(of: "porthole://", options: .caseInsensitive) != nil { return true }
        let fields = raw.split(whereSeparator: \.isWhitespace)
        if fields.count == 2, fields[1].utf8.count == 8, fields[1].allSatisfy(\.isHexDigit),
           TrustedPeer.pairingHost(String(fields[0])) != nil { return true }
        guard fields.count == 1, let peer = fileSendPeer else { return false }
        return PairingCredential.load("bootstrap/" + peer.credentialProfile)?.caseInsensitiveCompare(raw) == .orderedSame
    }

    private func queueClip(kind: Character, data: Data) {
        guard let generation = clipboardPreference.generation, let peer = fileSendPeer else { return }
        queue.async {
            guard self.transportPeer?.id == peer.id, self.clipboardPreference.allows(generation) else { return }
            self.pendingKind = kind
            self.pendingData = data
            self.pendingClipboardGeneration = generation
            self.flushClip()
        }
    }

    private func flushClip() {
        // Clipboard packets may not interrupt an original file body.
        guard let generation = pendingClipboardGeneration,
              clipboardPreference.allows(generation) else {
            pendingData = nil
            pendingClipboardGeneration = nil
            return
        }
        guard acceptedClipboardGeneration == generation, syncReady, !sendingOriginal, let data = pendingData, let link = connection, let peer = transportPeer else { return }
        pendingData = nil
        pendingClipboardGeneration = nil
        let kind = pendingKind
        var packet = Data("CLIP \(kind) \(data.count)\n".utf8)
        packet.append(data)
        clipboardPreference.performIfAllowed(generation) {
            link.send(content: packet, completion: .contentProcessed { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.fileSendPeer?.id == peer.id, self.clipboardPreference.allows(generation) else { return }
                    guard error == nil else {
                        self.clipStatus = "Clipboard transfer failed. Try again."
                        return
                    }
                    self.clipStatus = "Clipboard sent to \(self.computerName)."
                    let title = kind == "P" ? "Image" : Self.preview(String(data: data, encoding: .utf8) ?? "Text")
                    self.note(title, "Sent to the PC", file: false, incoming: false,
                              clipboardText: kind == "T" ? String(data: data, encoding: .utf8) : nil,
                              clipboardImage: kind == "P" ? data : nil, pc: peer.fingerprint)
                }
            })
        }
    }

    private func applyRemote(kind: Character, data: Data, generation: Int?, peer: TrustedPeer) {
        guard let generation, clipboardPreference.allows(generation) else { return }
        let now = DispatchTime.now()
        if let lastRemoteClipboardAt, now < lastRemoteClipboardAt + .milliseconds(100) { return }
        lastRemoteClipboardAt = now
        if kind == "T", let text = String(data: data, encoding: .utf8), !text.isEmpty {
            DispatchQueue.main.async {
                guard self.foreground, self.fileSendPeer?.id == peer.id, self.clipboardPreference.allows(generation) else { return }
                self.writeLocalClipboard(type: .utf8PlainText, value: text)
                self.clipStatus = "Clipboard received from \(peer.name)."
                self.note(Self.preview(text), "Received from \(peer.name)", file: false, incoming: true, clipboardText: text,
                          pc: peer.fingerprint)
            }
        } else if kind == "P", !decodingRemoteClipboard {
            decodingRemoteClipboard = true
            clipboardImageQueue.async {
                let png = CGImageSourceCreateWithData(data as CFData, nil).flatMap(Self.boundedClipboardPNG)
                self.queue.async { self.decodingRemoteClipboard = false }
                DispatchQueue.main.async {
                    guard self.foreground, self.fileSendPeer?.id == peer.id,
                          self.clipboardPreference.allows(generation), let png else { return }
                    self.writeLocalClipboard(type: .png, value: png)
                    self.clipStatus = "Image received from \(peer.name)."
                    self.note("Image", "Received from \(peer.name)", file: false, incoming: true, clipboardImage: png,
                              pc: peer.fingerprint)
                }
            }
        }
    }

    private func writeLocalClipboard(type: UTType, value: Any) {
        let board = UIPasteboard.general
        writingRemote = true
        board.setItems([[type.identifier: value]], options: [.localOnly: true])
        seenCount = board.changeCount
        writingRemote = false
    }

    private static func boundedClipboardPNG(_ source: CGImageSource) -> Data? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 24_000_000 else { return nil }
        for side in [2048, 1440, 1024] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination), data.length <= 8 * 1024 * 1024 { return data as Data }
        }
        return nil
    }

    private func loadSaved() {
        guard requestedPeer == nil else { return }
        if let pending = PendingPairing.load() {
            requestedPeer = pending.peer
            address = pending.peer.host
            // Use the current code first; PAIR SAVED recovers a lost PAIRED acknowledgement.
            reconnectAttempt = pending.activeCode != nil ? 0 : 1
        } else if let saved = savedPeer() {
            requestedPeer = saved
            address = saved.host
        }
    }

    private func scheduleReconnect(after minimum: Int = 0) {
        guard (foreground || backgroundAudio?.requested == true), !disconnectedByPC, !waitingForOtherIPhone,
              let peer = requestedPeer else { return }
        reconnectWork?.cancel()
        if reconnectAttempt >= 4, PendingPairing.load()?.peer.samePairing(as: peer) == true {
            status = "Pairing could not finish. Tap Connect to retry, or use the current code shown on your PC."
            return
        }
        let delay = max(min(2 << min(reconnectAttempt, 3), 15), minimum)
        reconnectAttempt += 1
        if reconnectAttempt <= 3 || reconnectAttempt % 20 == 0 {
            let state = foreground ? "open" : backgroundAudio?.running == true
                ? "in background, audio session running" : "in background, audio session unavailable"
            DiagnosticLog.note("reconnect: try \(reconnectAttempt) in \(delay) s (\(state))")
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.requestedPeer?.id == peer.id else { return }
            self.reconnectWork = nil
            guard (self.foreground || self.backgroundAudio?.requested == true), !self.disconnectedByPC,
                  !self.waitingForOtherIPhone, !self.linked, !self.connecting else { return }
            self.connectCurrentPeer()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: work)
    }
}

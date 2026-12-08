import Accessibility
import AVFoundation
import ImageIO
import Photos
import PhotosUI
import QuickLook
import ReplayKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private final class BroadcastPickerTrigger: ObservableObject {
    static let extensionIdentifier: String? = {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("PortholeBroadcast.appex"),
              let bundle = Bundle(url: url),
              let info = bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
              info["NSExtensionPointIdentifier"] as? String == "com.apple.broadcast-services-upload" else { return nil }
        return bundle.bundleIdentifier
    }()

    weak var picker: RPSystemBroadcastPickerView?

    func present() -> Bool {
        guard let picker, picker.window != nil,
              let button = picker.subviews.compactMap({ $0 as? UIButton }).first,
              button.isEnabled else { return false }
        button.sendActions(for: .touchUpInside)
        return true
    }
}

private struct BroadcastPicker: UIViewRepresentable {
    let trigger: BroadcastPickerTrigger

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = BroadcastPickerTrigger.extensionIdentifier
        picker.showsMicrophoneButton = false
        trigger.picker = picker
        return picker
    }

    func updateUIView(_ picker: RPSystemBroadcastPickerView, context: Context) { }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var broadcastPicker = BroadcastPickerTrigger()
    @StateObject private var index = PhotoIndex()
    @StateObject private var client = PullClient()
    @StateObject private var input = InputDeviceMonitor()
    @StateObject private var fileSender = OutboundFileSender()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(PhoneAppearance.preferenceKey) private var appearance: PhoneAppearance = .system
    @State private var activeSheet: PhoneSheet?
    @State private var lastSheet: PhoneSheet?
    @State private var offeredChoiceIDs: [String]?
    @State private var confirmedPhotoChoice = false
    @State private var pendingFiles: [(reference: ReceivedFileReference, action: ReceivedFileAction)] = []
    @State private var openingFile: ReceivedFileReference?
    @State private var pendingSend: SendSelection?
    @State private var confirmingReceiveCancel = false
    @State private var pendingSendSource: (SendChoiceSheet.SendSource, TrustedPeer)?
    @State private var sendBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    @State private var pendingWidgetDestination: WidgetOpenRequest?
    @State private var pendingWidgetShortcut: WidgetOpenRequest?
    @State private var connectionJump: ConnectionJump?
    @State private var manualDraft = PairingDraft()
    @State private var manualError: String?
    @State private var manualAfterScan = false
    @State private var scanError: String?
    @State private var cameraUnavailable = false
    @State private var captured = false
    @State private var hideSharing = false
    @State private var shareStarted: Date?
    @State private var broadcastStopRequestedAt: Date?
    @State private var confirmingStopBroadcast = false
    @State private var choosingShareRoute = false
    @State private var activityFilter = 0
    /// The fingerprint of the PC Activity shows; nil shows every PC.
    @State private var activityPC: String?
    @State private var visibleReceivedRows = Set<UUID>()
    @State private var selectingHistory = false
    @State private var selectedHistory = Set<UUID>()
    @State private var confirmingClearHistory = false
    @State private var removingActivity: [ActivityRecord]?
    @State private var copiedItemID: UUID?
    @State private var actionError: String?
    @State private var selectedTab = 0
    @State private var soundMode = TrustedPeerStore.soundMode()
    @State private var renamingPC: SavedPC?
    @State private var renameDraft = ""
    @State private var forgettingPC: SavedPC?
    @State private var discardingSend: OutboundTransferManifest?
    @State private var confirmingUnlistedSendCleanup = false
    @State private var clearingUnlistedSends = false
    @State private var unlistedSendMessage = ""
    @State private var confirmingClearCache = false
    @State private var confirmingDiscardReceives = false

    private var visibleUnreadRecordIDs: Set<UUID> {
        guard selectedTab == 1, activityFilter == 0, scenePhase == .active,
              activeSheet == nil, lastSheet == nil, openingFile == nil, pendingFiles.isEmpty,
              actionError == nil, !confirmingClearHistory, removingActivity == nil else { return [] }
        return Set(client.history.lazy.filter {
            $0.isUnreadReceivedFile && visibleReceivedRows.contains($0.id)
        }.map(\.id))
    }

    private var activityRemovalTitle: String {
        guard let items = removingActivity, let first = items.first else { return "Remove from Activity?" }
        if first.isReceivedFile {
            return items.count == 1 ? "Remove received file?" : "Remove \(items.count) received files?"
        }
        return "Remove from Activity?"
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                Group {
                    if (isPortholeBroadcasting || cableSharing) && !hideSharing {
                        sharingScreen
                    } else if client.linked {
                        connected
                    } else {
                        findPC
                    }
                }
                .background(phoneBackground)
            }
            .tabItem {
                Label {
                    Text("Connect")
                } icon: {
                    Image("PortholeLogo").renderingMode(.original)
                }
            }
            .tag(0)

            NavigationStack { activity }
                .tabItem { Label("Activity", systemImage: "clock") }
                .badge(client.unreadReceived)
                .tag(1)

            NavigationStack { settings }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(2)
        }
    }

    private var activeTabs: some View {
        let visibleRecords = visibleUnreadRecordIDs
        return tabs
        .task(id: visibleRecords) { @MainActor in
            guard !visibleRecords.isEmpty else { return }
            // A notification response can arrive just after the scene becomes active.
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, visibleRecords == visibleUnreadRecordIDs else { return }
            client.markReceivedRecordsRead(visibleRecords)
        }
        .onChange(of: client.arrival) { _, arrival in
            if let arrival, scenePhase == .active {
                UIAccessibility.post(notification: .announcement, argument: "\(arrival.name) received")
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                index.requestAccessAndIndex()
            } else {
                index.refreshIfNeeded()
            }
        }
        .onAppear {
            client.bind(index: index)
            client.cameForward()
            fileSender.refreshPending(for: client.fileSendPeer)
            updateCapture()
            refreshBroadcast()
            openPendingNotice()
            handleSendNotice()
            openRemoteFileAlert()
            takeShareHandoff()
            presentNextSheet()
        }
        .onOpenURL { url in
            guard let destination = WidgetDestination(url: url) else { return }
            pendingWidgetShortcut = nil
            let peer = (destination == .share || destination == .send) ? client.widgetShortcutPairing : nil
            pendingWidgetDestination = WidgetOpenRequest(destination: destination, peer: peer)
            presentNextSheet()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            updateCapture()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                client.cameForward()
                openPendingNotice()
                openRemoteFileAlert()
                fileSender.refreshPending(for: client.fileSendPeer)
                input.refresh()
                updateCapture()
                refreshBroadcast()
                takeShareHandoff()
                presentNextSheet()
            }
            if phase == .background { client.enteredBackground() }
        }
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            if scenePhase != .background {
                // The PC can change the sound choice too.
                let mode = TrustedPeerStore.soundMode()
                if mode != soundMode { soundMode = mode }
                refreshBroadcast()
                if pendingWidgetShortcut != nil { presentNextSheet() }
            }
        }
    }

    private var workflowTabs: some View {
        activeTabs
        .background(alignment: .topLeading) {
            BroadcastPicker(trigger: broadcastPicker)
                .frame(width: 44, height: 44)
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background {
            BluetoothAutoVerification(client: client, available: activeSheet == nil && lastSheet == nil && actionError == nil)
        }
        .sheet(item: $activeSheet, onDismiss: sheetDidDismiss) { sheet in
            sheetContent(sheet)
        }
        .onChange(of: fileSender.phase) { _, phase in
            if phase == .sending {
                guard sendBackgroundTask == .invalid else { return }
                sendBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish sending files") {
                    // On iOS 26 the background task keeps sending; earlier,
                    // pause here so it can continue later.
                    if !BackgroundSend.shared.isRunning { fileSender.pause() }
                    endSendBackgroundTask()
                }
            } else {
                endSendBackgroundTask()
            }
        }
        .onChange(of: client.cableSharing) { old, new in
            if old == nil, new != nil { hideSharing = false }
        }
        .onChange(of: client.fileSendPeer) { _, peer in
            fileSender.refreshPending(for: peer)
            handleSendNotice()
            if peer != nil { takeShareHandoff() }
            if pendingWidgetShortcut != nil { presentNextSheet() }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab != 0 { pendingWidgetShortcut = nil }
        }
        .onChange(of: client.choiceIDs) { _, choices in
            if choices.isEmpty { offeredChoiceIDs = nil }
            if case .photoChoice(_, let ids) = activeSheet, choices != ids { activeSheet = nil }
            presentNextSheet()
        }
        .onChange(of: actionError) { _, error in
            if error == nil { presentNextSheet() }
        }
        .onChange(of: confirmingClearHistory) { _, confirming in
            if !confirming { presentNextSheet() }
        }
        .onChange(of: removingActivity != nil) { _, confirming in
            if !confirming { presentNextSheet() }
        }
    }

    var body: some View {
        workflowTabs
        .confirmationDialog(activityFilter == 2 ? "Clear clipboard history?" : "Clear transfer history for this view?", isPresented: $confirmingClearHistory, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { client.removeActivity(Set(filteredHistory.map(\.id))); selectedHistory.removeAll() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(activityFilter == 2
                 ? "Removes the items saved in Clipboard history on this iPhone."
                 : "This removes activity records. You can still find received files in their saved folders.")
        }
        .confirmationDialog(activityRemovalTitle, isPresented: Binding(get: { removingActivity != nil },
                             set: { if !$0 { removingActivity = nil } }), titleVisibility: .visible,
                            presenting: removingActivity) { items in
            Button("Remove from Activity") {
                client.removeActivity(Set(items.map(\.id)))
                finishActivitySelection()
            }
            if items.contains(where: { $0.receivedFileForDeletion != nil }) {
                Button(items.count == 1 ? "Delete File" : "Delete Files", role: .destructive) {
                    client.deleteReceived(items) { message in
                        if let message { actionError = message }
                    }
                    finishActivitySelection()
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { items in
            Text(activityRemovalMessage(items))
        }
        .confirmationDialog("Stop screen sharing?", isPresented: $confirmingStopBroadcast, titleVisibility: .visible) {
            Button("Stop sharing", role: .destructive, action: stopBroadcast)
            Button("Cancel", role: .cancel) { }
        }
        // An iPhone is on the PC's cable: share through it, or broadcast over Wi-Fi.
        .confirmationDialog("Share Screen", isPresented: $choosingShareRoute, titleVisibility: .hidden) {
            Button("Over Wi-Fi") {
                // The broadcast picker opens once this sheet has gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { startBroadcast() }
            }
            Button("Over USB") { client.startCableSharing() }
            Button("Cancel", role: .cancel) { }
        }
        .alert("Notice", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: { Text(actionError ?? "") }
        // The buttons answer; dismissing alone never does.
        .alert("Use Mouse and Keyboard Over USB?", isPresented: Binding(get: { client.cableQuestion != nil },
                                                                           set: { _ in })) {
            Button("Don’t Allow", role: .cancel) { client.answerCableQuestion(allow: false) }
            Button("Allow") { client.answerCableQuestion(allow: true) }
        } message: {
            Text("“\(client.cableQuestion?.pcName ?? "")” is showing this iPhone’s screen over USB.")
        }
        .alert("Rename PC", isPresented: Binding(get: { renamingPC != nil }, set: { if !$0 { renamingPC = nil } })) {
            TextField("Name", text: $renameDraft)
            Button("Save") {
                if let pc = renamingPC, !client.renamePC(pc.id, to: renameDraft) {
                    actionError = "Use a name of up to \(SavedPCRegistry.nameLimit) characters."
                }
                renamingPC = nil
            }
            Button("Cancel", role: .cancel) { renamingPC = nil }
        } message: {
            Text("Leave it empty to use the PC’s own name, \(renamingPC?.computerName ?? "").")
        }
        .confirmationDialog(forgettingPC.map { "Forget \(client.savedPCName($0))?" } ?? "Forget PC?",
                            isPresented: Binding(get: { forgettingPC != nil }, set: { if !$0 { forgettingPC = nil } }),
                            titleVisibility: .visible) {
            Button("Forget PC", role: .destructive) {
                if let pc = forgettingPC { client.forgetPC(pc.id) }
                forgettingPC = nil
            }
            Button("Cancel", role: .cancel) { forgettingPC = nil }
        } message: {
            Text("This iPhone stops sending files and sharing its screen with this PC. Files waiting to go there are removed. The PC is asked to forget this iPhone too.")
        }
        .overlay {
            if openingFile != nil {
                ProgressView("Opening file…")
                    .padding(24)
                    .glassPanel(RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .portholeOpenReceived)) { _ in
            openPendingNotice()
        }
        .onReceive(NotificationCenter.default.publisher(for: .portholeSendNotice)) { _ in
            handleSendNotice()
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFileAlerts.addressChanged)) { _ in
            client.publishRemotePushAddress()
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteFileAlerts.opened)) { _ in
            if scenePhase == .active { openRemoteFileAlert() }
        }
        .safeAreaInset(edge: .top) {
            if let arrival = client.arrival {
                arrivalBanner(arrival)
            }
        }
        .tint(PortholeColors.accent)
        .toggleStyle(SwitchToggleStyle(tint: PortholeColors.enabledSwitch))
    }

    private func endSendBackgroundTask() {
        guard sendBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(sendBackgroundTask)
        sendBackgroundTask = .invalid
    }

    @ViewBuilder
    private func sheetContent(_ sheet: PhoneSheet) -> some View {
        switch sheet {
        case .manualPairing:
            if pairingScreenIsCaptured { pairingBlockedSheet } else { manualEntry }
        case .feature(let feature):
            NavigationStack {
                ConnectionSettings(feature: feature, client: client, index: index, input: input, verifiesBluetooth: feature == .input)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { activeSheet = nil } }
                    }
            }
            .presentationDetents([.large])
        case .sendChoice(let peer):
            SendChoiceSheet(peerName: peer.name.isEmpty ? peer.host : peer.name) { source in
                pendingSendSource = (source, peer)
                activeSheet = nil
            }
        case .sendPicker(let peer):
            SendFilePicker { urls in
                if !urls.isEmpty { pendingSend = SendSelection(picks: urls.map(SendPick.file), peer: peer) }
                closePicker()
            }
        case .sendPhotoPicker(let peer):
            SendPhotoPicker { picks in
                if !picks.isEmpty { pendingSend = SendSelection(picks: picks, peer: peer) }
                closePicker()
            }
        case .sendReview(let peer):
            SendFilesSheet(sender: fileSender, client: client, peer: peer)
        case .qrScanner:
            if pairingScreenIsCaptured { pairingBlockedSheet } else { scanSheet }
        case .photoChoice(let peer, let ids):
            choiceSheet(peer: peer, ids: ids)
        case .received(let item):
            FilePreviewSheet(name: item.name, url: item.url, incoming: true,
                             activityID: item.referenceID, keep: item)
        case .shareReceived(let item):
            ActivitySheet(url: item.url, keep: item) { activeSheet = nil }
        case .exportReceived(let item):
            ExportPicker(url: item.url, keep: item) { activeSheet = nil }
        case .sent(let record, let original, let error):
            if let original, let player = original.player {
                SentVideoPreview(original: original, player: player)
            } else {
                FilePreviewSheet(name: record.title, url: original?.url, incoming: false,
                                 activityID: record.id, keep: original, unavailable: error)
            }
        case .saveFolder:
            SaveFolderPicker { url in
                if let url { client.chooseSaveFolder(url) }
                activeSheet = nil
            }
        case .clipboard(let item):
            ClipboardHistorySheet(item: item, client: client)
        }
    }

    /// The pickers close themselves, and iOS doesn't always tell SwiftUI, so
    /// the review sheet would wait for some other tap. Carry on regardless.
    private func closePicker() {
        activeSheet = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard activeSheet == nil else { return }
            if case .sendPicker? = lastSheet { lastSheet = nil }
            if case .sendPhotoPicker? = lastSheet { lastSheet = nil }
            presentNextSheet()
        }
    }

    private func showSheet(_ sheet: PhoneSheet) {
        guard activeSheet == nil, lastSheet == nil, openingFile == nil, actionError == nil else { return }
        lastSheet = sheet
        activeSheet = sheet
    }

    private func sheetDidDismiss() {
        let previous = lastSheet
        lastSheet = nil
        if case .sendReview = previous, fileSender.phase != .sending {
            // Closing while sending keeps sending; Porthole's home shows it.
            fileSender.reset()
            fileSender.refreshPending(for: client.fileSendPeer)
        }
        if case .photoChoice(let peer, let ids) = previous {
            if !confirmedPhotoChoice, client.fileSendPeer?.id == peer.id, client.choiceIDs == ids {
                client.pickChoice(nil)
            }
            confirmedPhotoChoice = false
        }
        presentNextSheet()
    }

    private func presentNextSheet() {
        guard scenePhase == .active, activeSheet == nil, lastSheet == nil,
              openingFile == nil, actionError == nil, !confirmingClearHistory, removingActivity == nil else { return }
        if manualAfterScan {
            manualAfterScan = false
            prepareManualEntry(host: client.address)
            return
        }
        if let choice = pendingSendSource {
            pendingSendSource = nil
            showSheet(choice.0 == .files ? .sendPicker(choice.1) : .sendPhotoPicker(choice.1))
            return
        }
        if let selection = pendingSend {
            pendingSend = nil
            guard client.matchesReviewedPairing(selection.peer) else {
                actionError = "The connected PC changed. Choose the items again after reconnecting."
                return
            }
            fileSender.prepare(selection.picks, for: selection.peer)
            showSheet(.sendReview(selection.peer))
            return
        }
        if let peer = client.fileSendPeer, !client.choiceIDs.isEmpty, offeredChoiceIDs != client.choiceIDs {
            let ids = client.choiceIDs
            offeredChoiceIDs = ids
            showSheet(.photoChoice(peer, ids))
            return
        }
        if !pendingFiles.isEmpty {
            let (reference, action) = pendingFiles.removeFirst()
            openingFile = reference
            client.openReceived(reference) { result in
                openingFile = nil
                switch result {
                case .success(let url):
                    client.markReceivedRead(reference.id)
                    if client.arrival?.reference?.id == reference.id { client.clearArrival() }
                    let file = ReceivedFile(url: url, name: reference.name,
                                            referenceID: reference.id, release: client.releaseReceivedPreview)
                    switch action {
                    case .preview: showSheet(.received(file))
                    case .share: showSheet(.shareReceived(file))
                    case .export: showSheet(.exportReceived(file))
                    case .photos:
                        client.saveToPhotos(url) { [file] saved in
                            withExtendedLifetime(file) {
                                if saved { client.activityMessage = "Saved to Photos." }
                                else { actionError = "Unable to save this file to Photos." }
                            }
                        }
                        presentNextSheet()
                    }
                case .failure(let error): actionError = error.localizedDescription
                }
            }
            return
        }
        if let request = pendingWidgetDestination {
            pendingWidgetDestination = nil
            openWidgetDestination(request)
        } else {
            resumeWidgetShortcut()
        }
    }

    private func openWidgetDestination(_ request: WidgetOpenRequest) {
        let destination = request.destination
        switch destination {
        case .received, .clipboard:
            selectingHistory = false
            selectedHistory.removeAll()
            activityFilter = destination == .received ? 0 : 2
            activityPC = nil
            selectedTab = 1
        case .connect:
            selectedTab = 0
            hideSharing = true
            connectionJump = ConnectionJump(target: .connect)
        case .share, .send:
            selectedTab = 0
            if let peer = request.peer, client.fileSendPeer?.samePairing(as: peer) == true {
                openConnectedShortcut(destination)
            } else {
                hideSharing = true
                connectionJump = ConnectionJump(target: .connect)
                if let peer = request.peer, client.reconnectForWidgetShortcut(peer) {
                    pendingWidgetShortcut = WidgetOpenRequest(destination: destination, peer: peer,
                        reconnectDeadline: ContinuousClock.now.advanced(by: .seconds(15)))
                }
            }
        case .transfer:
            selectedTab = 0
            hideSharing = true
            connectionJump = ConnectionJump(target: .transfer)
        }
    }

    private struct WidgetOpenRequest {
        let destination: WidgetDestination
        let peer: TrustedPeer?
        var reconnectDeadline: ContinuousClock.Instant?
    }

    private func resumeWidgetShortcut() {
        guard let shortcut = pendingWidgetShortcut else { return }
        guard let peer = shortcut.peer, let deadline = shortcut.reconnectDeadline,
              ContinuousClock.now < deadline, client.matchesReviewedPairing(peer) else {
            pendingWidgetShortcut = nil
            return
        }
        guard client.fileSendPeer?.samePairing(as: peer) == true else { return }
        pendingWidgetShortcut = nil
        openConnectedShortcut(shortcut.destination)
    }

    private func openConnectedShortcut(_ destination: WidgetDestination) {
        if destination == .send {
            openSendPicker()
        } else {
            hideSharing = false
            connectionJump = ConnectionJump(target: .share)
        }
    }

    private struct ConnectionJump: Equatable {
        enum Target: Hashable { case connect, share, transfer }
        let target: Target
        private let id = UUID()
    }

    private func scrollConnection(_ proxy: ScrollViewProxy, jump: ConnectionJump?, canShare: Bool) {
        guard let jump else { return }
        let target = jump.target == .share && !canShare ? .connect : jump.target
        proxy.scrollTo(target, anchor: .top)
    }

    private func openPendingNotice() {
        let destination = NoticeDelegate.takeReceiveDestination()
        if let destination {
            pendingWidgetDestination = WidgetOpenRequest(destination: destination, peer: nil)
        }
        for reference in NoticeDelegate.takePendingFiles() { openReceived(reference) }
        if destination != nil { presentNextSheet() }
    }

    private func openRemoteFileAlert() {
        if let fingerprint = RemoteFileAlerts.takeOpenedPC() {
            client.openRemoteFileAlert(from: fingerprint)
        }
    }

    private func openReceived(_ reference: ReceivedFileReference, action: ReceivedFileAction = .preview) {
        guard openingFile?.id != reference.id,
              !pendingFiles.contains(where: { $0.reference.id == reference.id }) else { return }
        if case .received(let item) = activeSheet, item.referenceID == reference.id { return }
        pendingFiles.append((reference, action))
        presentNextSheet()
    }

    private func openArrival() {
        guard let reference = client.arrival?.reference else { return }
        openReceived(reference)
    }

    private func prepareManualEntry(host: String = "") {
        guard canOpenPairing() else { return }
        manualDraft = PairingDraft(address: host)
        manualError = nil
        showSheet(.manualPairing)
    }

    private func openScanner() {
        guard canOpenPairing() else { return }
        scanError = nil
        cameraUnavailable = false
        showSheet(.qrScanner)
    }

    private var pairingScreenIsCaptured: Bool {
        captured || UIScreen.main.isCaptured || (isPortholeBroadcasting && !deliveryStopped)
    }

    private let pairingCaptureMessage = "Stop screen sharing or recording before opening pairing details."

    private func canOpenPairing() -> Bool {
        guard !pairingScreenIsCaptured else {
            actionError = pairingCaptureMessage
            return false
        }
        return true
    }

    private var pairingBlockedSheet: some View {
        NavigationStack {
            ContentUnavailableView("Pairing paused", systemImage: "lock.shield", description: Text(pairingCaptureMessage))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { activeSheet = nil } }
                }
        }
    }

    private func openSendPicker() {
        guard let peer = client.fileSendPeer else { return }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
        }
        showSheet(.sendChoice(peer))
    }

    /// Items the Share Sheet passed on (too large for a copy there): found
    /// in the Photo Library and opened, ready to send.
    private func takeShareHandoff() {
        guard let container = PortholeAppGroup.containerURL, let handoff = ShareHandoff.load(in: container),
              let peer = client.fileSendPeer else { return }
        ShareHandoff.clear(in: container)
        let lookup = {
            DispatchQueue.global(qos: .userInitiated).async {
                let ids = handoff.items.compactMap { PhotoLibraryLookup.identifier(named: $0.name, bytes: $0.bytes) }
                DispatchQueue.main.async {
                    guard !ids.isEmpty else {
                        actionError = "Couldn’t find \(handoff.items.count == 1 ? handoff.items[0].name : "these items") in your Photo Library. Choose with Send › Photo Library."
                        return
                    }
                    pendingSend = SendSelection(picks: ids.map { SendPick.photo(identifier: $0, provider: nil) }, peer: peer)
                    presentNextSheet()
                }
            }
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in lookup() }
        } else {
            lookup()
        }
    }

    /// A tapped notification about sending.
    private func handleSendNotice() {
        guard let notice = NoticeDelegate.takeSendAction(canResume: client.fileSendPeer != nil) else { return }
        switch notice.action {
        case .handoff:
            takeShareHandoff()
        case .resume:
            guard let peer = client.fileSendPeer else { return }
            // Continue where it stopped; the sheet shows the progress.
            fileSender.restorePending(for: peer, id: notice.batchID)
            fileSender.send(to: peer) { client.importSentReceipts() }
            showSheet(.sendReview(peer))
        case .open:
            break
        }
    }

    private var phoneBackground: some View {
        LinearGradient(
            colors: colorScheme == .dark ? [Color(white: 0.075), .black, Color(white: 0.065)]
                : [.white, Color(uiColor: .systemGroupedBackground), Color(uiColor: .secondarySystemGroupedBackground)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }

    private var findPC: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 13) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(PortholeColors.accent)
                            .frame(width: 72, height: 72)
                            .background(PortholeColors.badge, in: RoundedRectangle(cornerRadius: 22))
                            .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(PortholeColors.badgeBorder) }
                            .accessibilityHidden(true)
                            .padding(.bottom, 8)
                        Text("Connect to your PC").font(.largeTitle.bold())
                        Text("Open Porthole on your PC. Connect both devices to the same local network.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .id(ConnectionJump.Target.connect)

                    if !client.savedPCs.isEmpty { savedPCList }
                    else if let saved = client.savedPC { savedPCRow(saved) }
                    receiveStatus.id(ConnectionJump.Target.transfer)
                    VStack(spacing: 12) {
                        GlassCapsuleButton(title: "Scan QR code", systemImage: "qrcode.viewfinder",
                                           prominent: true) { openScanner() }
                        GlassCapsuleButton(title: "Connect manually") { prepareManualEntry(host: client.address) }
                    }
                    if !client.status.isEmpty {
                        Text(client.status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .onChange(of: connectionJump, initial: true) { _, jump in
                scrollConnection(proxy, jump: jump, canShare: false)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    /// Saved PCs on the Connect screen: choose one to connect to it.
    private var savedPCList: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Saved PCs")
                .font(.caption.weight(.medium))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            VStack(spacing: 0) {
                ForEach(client.savedPCs) { pc in
                    if pc.id != client.savedPCs.first?.id { Divider().padding(.leading, 53) }
                    pcRow(client.savedPCName(pc), detail: pc.host, selected: pc.id == client.selectedPCID) {
                        client.selectPC(pc.id)
                    }
                    .contextMenu { savedPCActions(pc) }
                }
            }
            .background(cardFill, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    @ViewBuilder
    private func savedPCActions(_ pc: SavedPC) -> some View {
        Button("Rename", systemImage: "pencil") {
            renameDraft = pc.alias ?? ""
            renamingPC = pc
        }
        Button("Forget PC", systemImage: "trash", role: .destructive) { forgettingPC = pc }
    }

    private func savedPCRow(_ saved: TrustedPeer) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Saved PC")
                .font(.caption.weight(.medium))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            pcRow(TrustedPeer.computerName(saved.name) ?? "Saved computer", detail: saved.host) {
                client.connectSavedPC()
            }
            .background(cardFill, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private func pcRow(_ title: String, detail: String?, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 13) {
                Image(systemName: "desktopcomputer")
                    .foregroundStyle(PortholeColors.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(PortholeColors.accent)
                        .accessibilityHidden(true)
                }
                Text("Connect").font(.footnote).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var deviceTitle: String {
        client.computerName
    }

    /// How the app reaches the selected PC now.
    private var connectionLabel: String {
        client.usbRoute && client.wifiRoute ? "Connected via USB and Wi-Fi"
            : client.connectedViaUSB ? "Connected via USB" : "Connected via Wi-Fi"
    }

    /// USB | Wi-Fi: which one the connection uses, when both reach the PC.
    @ViewBuilder private var routePicker: some View {
        if client.usbRoute && client.wifiRoute {
            VStack(alignment: .leading, spacing: 8) {
                Text("Connection")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                OliveSegmentedPicker(label: "Connection",
                                     selection: Binding(get: { client.connectedViaUSB },
                                                        set: { client.useRoute(usb: $0) }),
                                     options: [true, false], title: { $0 ? "USB" : "Wi-Fi" })
            }
        }
    }

    private func savedPCDetail(_ pc: SavedPC) -> String {
        let state = pc.id == client.selectedPCID && client.linked ? "Connected"
            : pc.uploadGrant != nil ? "Ready for Share › Porthole" : "Connect once to send files from Share"
        return "\(pc.host) · \(state)"
    }

    private var connected: some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 650
            let stageHeight = min(340, max(180, geometry.size.height - (compact ? 324 : 340)))
            ScrollViewReader { proxy in
                ViewThatFits(in: .vertical) {
                    connectedContent(stageHeight: stageHeight, compact: compact)
                    connectedContent(stageHeight: max(162, stageHeight - 44), compact: true)
                    ScrollView { connectedContent(stageHeight: stageHeight, compact: compact) }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .onChange(of: connectionJump, initial: true) { _, jump in
                    scrollConnection(proxy, jump: jump, canShare: true)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func connectedContent(stageHeight: CGFloat, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            VStack(alignment: .leading, spacing: 2) {
                Label(connectionLabel, systemImage: "circle.fill")
                    .labelStyle(ConnectionStatusLabel())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PortholeColors.accent)
                Text(deviceTitle).font(.title.bold()).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(ConnectionJump.Target.connect)
            routePicker

            if client.receiveProgress != nil || client.widgetReceiveAttention != nil {
                receiveStatus.id(ConnectionJump.Target.transfer)
            }
            if fileSender.phase == .sending, let peer = client.fileSendPeer {
                linkRow("Sending to \(client.computerName)", "\(Int((fileSender.progress * 100).rounded()))% · \(ByteCountFormatter.string(fromByteCount: fileSender.sentBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: fileSender.totalBytes, countStyle: .file))",
                        icon: "arrow.up.circle", last: true) {
                    showSheet(.sendReview(peer))
                }
                .background(cardFill, in: RoundedRectangle(cornerRadius: 18))
            } else if fileSender.pendingCount > 0, let peer = client.fileSendPeer {
                linkRow("Not finished sending", "\(fileSender.pendingCount) \(fileSender.pendingCount == 1 ? "item" : "items")", icon: "arrow.clockwise", last: true) {
                    fileSender.restorePending(for: peer)
                    showSheet(.sendReview(peer))
                }
                .background(cardFill, in: RoundedRectangle(cornerRadius: 18))
            }
            shareStage(height: stageHeight).id(ConnectionJump.Target.share)

            VStack(spacing: 0) {
                linkRow("Mouse and keyboard", client.inputControlSummary, icon: "computermouse") {
                    showSheet(.feature(.input))
                }
                linkRow("Photo access", index.accessLabel, icon: "photo") { showSheet(.feature(.photos)) }
                linkRow("Clipboard sync", client.clipboardSummary, icon: "clipboard", last: true) {
                    showSheet(.feature(.clipboard))
                }
            }
            .background(cardFill, in: RoundedRectangle(cornerRadius: 22))

            let actions = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            actions {
                actionCard("Send files", systemImage: "doc") { openSendPicker() }
                ClipboardSendButton(client: client)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, compact ? 10 : 13)
    }

    private struct ConnectionStatusLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 5) {
                configuration.icon.font(.system(size: 6)).accessibilityHidden(true)
                configuration.title
            }
        }
    }

    @ViewBuilder
    private var receiveStatus: some View {
        if let receive = client.receiveProgress {
            VStack(alignment: .leading, spacing: 8) {
                Text(receive.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(receive.message).font(.subheadline).foregroundStyle(.secondary)
                if receive.phase == .receiving {
                    ProgressView(value: Double(receive.received), total: Double(receive.bytes)) {
                        Text("File transfer progress").accessibilityHidden(true)
                    } currentValueLabel: {
                        Text("\(receive.amount) · \(Int(receive.fraction * 100))%")
                    }
                    .accessibilityLabel("Receiving \(receive.name)")
                    Button("Cancel", role: .destructive) { confirmingReceiveCancel = true }
                        .font(.subheadline.weight(.semibold))
                } else if receive.phase == .saving {
                    ProgressView("Saving file")
                    Button("Cancel", role: .destructive) { confirmingReceiveCancel = true }
                        .font(.subheadline.weight(.semibold))
                } else {
                    Button("Dismiss") { client.dismissReceiveStatus() }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardFill, in: RoundedRectangle(cornerRadius: 18))
            .confirmationDialog("Stop receiving \(receive.name)?", isPresented: $confirmingReceiveCancel,
                                titleVisibility: .visible) {
                Button("Stop Receiving", role: .destructive) { client.cancelReceive() }
                Button("Keep Receiving", role: .cancel) { }
            } message: {
                Text("What has arrived so far is deleted.")
            }
        } else if let phase = client.widgetReceiveAttention {
            VStack(alignment: .leading, spacing: 8) {
                Text(phase == .failed ? "File could not be saved" : "Transfer interrupted").font(.headline)
                Text(phase == .failed
                     ? "Check space or choose another save folder, then retry from the PC."
                     : "Retry from your PC to resume the transfer.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Dismiss") { client.dismissReceiveStatus() }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardFill, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private var cardFill: Color {
        Color(.secondarySystemGroupedBackground)
    }

    private var isPortholeBroadcasting: Bool {
        switch client.broadcastStatus?.phase {
        case .connecting, .live, .waitingForFrames, .reconnecting, .deliveryStopped: true
        default: false
        }
    }

    /// Shared through the cable (not a broadcast): iOS can't be stopped from here,
    /// the PC drops the cable picture instead.
    private var cableSharing: Bool { client.cableSharing != nil && !isPortholeBroadcasting }

    private var sharingStarted: Date? {
        cableSharing ? client.cableSharing?.since : isLive ? shareStarted : nil
    }

    private var deliveryStopped: Bool { client.broadcastStatus?.phase == .deliveryStopped }

    private var isLive: Bool { client.broadcastStatus?.phase == .live }

    private var stoppingBroadcast: Bool { broadcastStopRequestedAt != nil }

    private func refreshBroadcast() {
        let wasBroadcasting = isPortholeBroadcasting
        client.refreshBroadcastStatus()
        if isLive, shareStarted == nil { shareStarted = Date() }
        if isPortholeBroadcasting, !wasBroadcasting { hideSharing = false }
        if !isPortholeBroadcasting || deliveryStopped {
            shareStarted = nil
            broadcastStopRequestedAt = nil
        } else if let requestedAt = broadcastStopRequestedAt, Date().timeIntervalSince(requestedAt) >= 5 {
            broadcastStopRequestedAt = nil
            actionError = "Open Control Center, then tap the active Screen Recording control to stop the broadcast."
        }
    }

    private func updateCapture() {
        // AirPlay and local recording also use the system capture indicator.
        captured = UIScreen.main.isCaptured
        if captured {
            manualDraft.code = ""
            manualAfterScan = false
        }
        refreshBroadcast()
    }

    private func stopBroadcast() {
        if cableSharing {
            client.stopCableSharing()
            return
        }
        if client.requestBroadcastStop() { broadcastStopRequestedAt = Date() }
        else { actionError = "Open Control Center, then tap the active Screen Recording control to stop the broadcast." }
    }

    private func shareStage(height: CGFloat) -> some View {
        let diameter = min(218, max(122, height - 82))
        return VStack(spacing: 10) {
            Button(action: activateShareScreen) {
                PortholeLens(diameter: diameter) {
                    shareLensLabel(active: isPortholeBroadcasting || cableSharing)
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(broadcastHelp)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            Text(broadcastHelp)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.76))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: height)
        .background {
            RoundedRectangle(cornerRadius: 28)
                .fill(LinearGradient(
                    colors: [Color(white: 0.225), Color(white: 0.085)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.14)) }
        }
    }

    private func shareLensLabel(active: Bool) -> some View {
        VStack(spacing: 5) {
            Image(systemName: active ? "rectangle.on.rectangle" : "record.circle")
                .font(.system(size: 29, weight: .medium))
                .foregroundStyle(PortholeColors.onDark)
                .accessibilityHidden(true)
            Text(active ? (cableSharing ? "Show sharing" : "Show broadcast") : "Share screen")
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func activateShareScreen() {
        if isPortholeBroadcasting || cableSharing {
            hideSharing = false
        } else if client.cableReady && !captured {
            // Connected over USB with no Wi-Fi to the PC: Over Wi-Fi can't work.
            if client.connectedViaUSB && !client.wifiRoute { client.startCableSharing() }
            else { choosingShareRoute = true }
        } else {
            startBroadcast()
        }
    }

    private func startBroadcast() {
        if captured || BroadcastPickerTrigger.extensionIdentifier == nil || !client.canStartBroadcast {
            actionError = client.sharedPairingIssue ?? broadcastHelp
        } else if !broadcastPicker.present() {
            actionError = "In Control Center, touch and hold Screen Recording, then choose Porthole."
        }
    }

    private var broadcastHelp: String {
        if cableSharing { return "Sharing over USB." }
        if deliveryStopped { return "Finish in Control Center." }
        if isPortholeBroadcasting { return "View or stop screen sharing." }
        if let status = client.broadcastStatus, status.phase == .failed, let message = status.message { return message }
        if BroadcastPickerTrigger.extensionIdentifier == nil { return "This install is missing the Broadcast extension." }
        if client.sharedPairingIssue != nil { return "Screen sharing unavailable in this install." }
        if captured { return "Stop the current recording in Control Center first." }
        if !client.canStartBroadcast { return "Connect to your PC first." }
        return "Select Start Broadcast."
    }

    private var broadcastLabel: String {
        if stoppingBroadcast { return "Stopping" }
        switch client.broadcastStatus?.phase {
        case .live: return "Live"
        case .waitingForFrames: return "Waiting for frames"
        case .reconnecting: return "Reconnecting"
        case .deliveryStopped: return "Delivery stopped"
        default: return "Connecting"
        }
    }

    /// Saves a sound choice made here and tells the PC.
    private var soundModeBinding: Binding<SoundMode> {
        Binding(
            get: { soundMode },
            set: { mode in
                guard TrustedPeerStore.setSoundMode(mode) else {
                    actionError = "Couldn’t save your sound setting. Try again."
                    return
                }
                soundMode = mode
                client.setSoundMode(mode)
            }
        )
    }

    /// Over the cable iOS plays the sound on the iPhone or sends all of it to
    /// the PC, so Both plays on the PC.
    private var cableSoundBinding: Binding<SoundMode> {
        Binding(get: { soundMode == .iPhone ? .iPhone : .pc },
                set: { soundModeBinding.wrappedValue = $0 })
    }

    private var shownSoundMode: SoundMode {
        cableSharing && soundMode == .both ? .pc : soundMode
    }

    private var soundPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Play sound on")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if cableSharing {
                OliveSegmentedPicker(label: "Play sound on", selection: cableSoundBinding,
                                     options: [SoundMode.pc, .iPhone], title: { $0.label })
            } else {
                OliveSegmentedPicker(label: "Play sound on", selection: soundModeBinding,
                                     options: SoundMode.allCases, title: { $0.label })
                Text(soundMode.help)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sharingScreen: some View {
        ViewThatFits(in: .vertical) {
            sharingDetails(diameter: 248)
                .fixedSize(horizontal: false, vertical: true)
            sharingDetails(diameter: 216)
                .fixedSize(horizontal: false, vertical: true)
            sharingDetails(diameter: 184)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView { sharingDetails(diameter: 184) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .safeAreaInset(edge: .bottom) { sharingStopButton }
    }

    private func sharingDetails(diameter: CGFloat) -> some View {
        VStack(spacing: 12) {
            HStack {
                GlassIconButton(systemImage: "chevron.backward", label: "Back") { hideSharing = true }
                Spacer()
                Label(cableSharing ? "USB" : broadcastLabel,
                      systemImage: cableSharing ? "cable.connector"
                          : isLive && !stoppingBroadcast ? "dot.radiowaves.left.and.right" : "clock")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
            }
            VStack(spacing: 4) {
                Text(isLive || cableSharing ? "Sharing to" : "Connecting to")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(deviceTitle)
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
            }
            if let started = sharingStarted {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(started)))
                    PortholeLens(diameter: diameter) {
                        VStack(spacing: 4) {
                            // Every character the same width (colon included), as in the
                            // design: the time doesn't shift as it counts.
                            let long = elapsed >= 3600
                            let pattern: Duration.TimeFormatStyle.Pattern = long ? .hourMinuteSecond : .minuteSecond
                            let size: CGFloat = diameter * (long ? 0.16 : 0.21)
                            Text(Duration.seconds(elapsed).formatted(.time(pattern: pattern)))
                                .font(.system(size: size, weight: .medium, design: .monospaced))
                                .kerning(-0.5)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .contentTransition(.numericText(countsDown: false))
                            Text("Elapsed time")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                ProgressView(broadcastLabel)
                    .frame(minHeight: 44)
            }
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                statCard("Video", cableSharing ? "USB" : "Up to 30 fps")
                statCard("Sound", shownSoundMode.label)
                statCard("Input", input.mouseConnected && input.keyboardConnected ? "Detected" : "Setup required")
            }
            soundPicker
            receiveStatus
            if !cableSharing, let message = client.broadcastStatus?.message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var sharingStopButton: some View {
        Button(role: .destructive, action: {
            if deliveryStopped {
                actionError = "Open Control Center, then tap the active Screen Recording control to finish the broadcast."
            } else {
                confirmingStopBroadcast = true
            }
        }) {
            Text(deliveryStopped ? "End in Control Center" : stoppingBroadcast ? "Stopping…" : "Stop sharing")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(.red)
        .disabled(stoppingBroadcast)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private func statCard(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func linkRow(_ title: String, _ detail: String, icon: String, last: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: icon)
                        .foregroundStyle(PortholeColors.accent)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
                if !last { Divider().padding(.leading, 52) }
            }
        }
        .buttonStyle(.plain)
    }

    private func actionCard(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        GlassCapsuleButton(title: title, systemImage: systemImage, compact: true, action: action)
    }

    private var filteredHistory: [PullClient.ActivityItem] {
        let pc = activityFilterPC
        return client.history.filter { item in
            if let pc, !item.involves(fingerprint: pc.fingerprint, names: [pc.computerName, pc.alias ?? ""]) {
                return false
            }
            switch activityFilter {
            case 0: return item.isFile && item.incoming
            case 1: return item.isFile && !item.incoming
            default: return !item.isFile
            }
        }
    }

    /// The PCs Activity can be filtered by: each saved PC once, and only when
    /// there are two or more.
    private var activityPCs: [SavedPC] {
        var seen = Set<String>()
        let pcs = client.savedPCs.filter { seen.insert($0.fingerprint.lowercased()).inserted }
        return pcs.count > 1 ? pcs : []
    }

    private var activityFilterPC: SavedPC? {
        guard let activityPC else { return nil }
        return activityPCs.first { $0.fingerprint.lowercased() == activityPC }
    }

    private var activityPCMenu: some View {
        Menu {
            Picker("Filter by PC", selection: $activityPC) {
                Text("All PCs").tag(String?.none)
                ForEach(activityPCs) { pc in
                    Text(pc.name).tag(String?.some(pc.fingerprint.lowercased()))
                }
            }
        } label: {
            Image(systemName: activityFilterPC == nil ? "line.3.horizontal.decrease"
                                                      : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Filter by PC")
        .accessibilityValue(activityFilterPC?.name ?? "All PCs")
    }

    private var emptyHistoryMessage: String {
        if let pc = activityFilterPC {
            switch activityFilter {
            case 0: return "No received files from \(pc.name)."
            case 1: return "No sent files to \(pc.name)."
            default: return client.clipboardHistoryEnabled ? "No clipboard activity with \(pc.name)." : "Clipboard history is off."
            }
        }
        return switch activityFilter {
        case 0: "No received files yet."
        case 1: "No sent files yet."
        default: client.clipboardHistoryEnabled ? "No clipboard activity yet." : "Clipboard history is off."
        }
    }

    private var activityPicker: some View {
        let titles = ["Received", "Sent", "Clipboard"]
        return OliveSegmentedPicker(label: "Show", selection: $activityFilter,
                                    options: Array(titles.indices), title: { titles[$0] })
            .listRowBackground(dynamicTypeSize.isAccessibilitySize ? nil : Color.clear)
            .listRowInsets(dynamicTypeSize.isAccessibilitySize ? nil : EdgeInsets())
    }

    private func activitySelection(_ items: [ActivityRecord]) -> some View {
        let selected = items.filter { selectedHistory.contains($0.id) }
        return Section {
            HStack {
                Button("Select all") { selectedHistory = Set(items.map(\.id)) }
                    .disabled(items.isEmpty || selected.count == items.count)
                Spacer()
                Button("Delete (\(selected.count))", role: .destructive) {
                    removingActivity = selected
                }
                .foregroundStyle(.red)
                .disabled(selected.isEmpty)
            }
            .buttonStyle(.borderless)
        }
    }

    private func finishActivitySelection() {
        selectedHistory.removeAll()
        selectingHistory = false
    }

    private func activityRemovalMessage(_ items: [ActivityRecord]) -> String {
        let fileCount = items.lazy.filter { $0.receivedFileForDeletion != nil }.count
        if items.count == 1, let item = items.first {
            return fileCount == 1 ? "“\(item.title)”\nDeleting the file also removes it from Activity." : item.title
        }
        if fileCount == 0 { return "Removes the \(items.count) selected entries from Activity." }
        if fileCount == items.count { return "Delete Files removes the \(fileCount) selected files from Files and Activity." }
        return "Delete Files removes \(fileCount) of the \(items.count) selected files and their Activity entries."
    }

    @ViewBuilder
    private func historyRow(_ item: ActivityRecord) -> some View {
        if selectingHistory {
            let isSelected = selectedHistory.contains(item.id)
            Button {
                if !selectedHistory.insert(item.id).inserted { selectedHistory.remove(item.id) }
            } label: {
                HStack {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? PortholeColors.accent : Color.secondary)
                        .accessibilityHidden(true)
                    ActivityRow(item: item, canOpen: false)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else if let reference = item.fileReference {
            Button { openReceived(reference) } label: {
                ActivityRow(item: item, canOpen: true, client: client)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { openReceived(reference, action: .share) } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button { openReceived(reference, action: .export) } label: {
                    Label("Save a Copy to Files", systemImage: "folder")
                }
                if PullClient.isPhotoOrVideo(reference.name) {
                    Button { openReceived(reference, action: .photos) } label: {
                        Label("Save to Photos", systemImage: "photo")
                    }
                }
                Button(role: .destructive) { removingActivity = [item] } label: {
                    Label("Remove…", systemImage: "trash")
                }
            }
        } else if !item.isFile {
            HStack(spacing: 8) {
                Button { showSheet(.clipboard(item)) } label: {
                    ActivityRow(item: item, file: client.clipboardPreviewURL(item), canOpen: false)
                }
                .buttonStyle(.plain)
                if client.canCopy(item) { clipboardCopyButton(for: item) }
            }
        } else if !item.incoming {
            Button { openSent(item) } label: {
                ActivityRow(item: item, canOpen: true)
            }
            .buttonStyle(.plain)
        } else {
            ActivityRow(item: item, canOpen: false)
                .contextMenu {
                    Button(role: .destructive) { removingActivity = [item] } label: {
                        Label("Remove…", systemImage: "trash")
                    }
                }
        }
    }

    /// A sent item opens from where it was sent: Files or the Photo Library.
    private func openSent(_ item: ActivityRecord) {
        guard let source = ActivityThumbs.meta(for: item.id)?.source else {
            showSheet(.sent(item, nil, "Original unavailable"))
            return
        }
        SentOriginal.open(source, name: item.title) { result in
            switch result {
            case .success(let original): showSheet(.sent(item, original, nil))
            case .failure: showSheet(.sent(item, nil, "Original unavailable"))
            }
        }
    }

    private func recentActivity(_ items: [ActivityRecord]) -> some View {
        Section {
            if items.isEmpty {
                Text(emptyHistoryMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                historyRow(item)
                    .onAppear { if item.isReceivedFile { visibleReceivedRows.insert(item.id) } }
                    .onDisappear { if item.isReceivedFile { visibleReceivedRows.remove(item.id) } }
                    .swipeActions {
                        if !selectingHistory {
                            Button {
                                if item.isReceivedFile {
                                    removingActivity = [item]
                                } else {
                                    client.removeActivity([item.id])
                                }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel(item.isReceivedFile ? "Remove file" : "Remove from Activity")
                            .tint(.red)
                            if item.isReceivedFile, let reference = item.fileReference {
                                Button { openReceived(reference, action: .share) } label: {
                                    Image(systemName: "square.and.arrow.up")
                                }
                                .accessibilityLabel("Share")
                                .tint(PortholeColors.enabledSwitch)
                            }
                        }
                    }
            }
        } header: {
            HStack {
                Text("Recent")
                Spacer()
                if !items.isEmpty {
                    Button("Clear history") { confirmingClearHistory = true }
                        .font(.footnote)
                        .textCase(nil)
                }
            }
        }
    }

    private var activity: some View {
        let items = filteredHistory
        return List {
            activityPicker
            if selectingHistory { activitySelection(items) }
            recentActivity(items)
            if activityFilter == 2, !selectingHistory {
                Section {
                    ClipboardActions(client: client)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            if !client.activityMessage.isEmpty {
                Section { Text(client.activityMessage).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(phoneBackground)
        .navigationTitle("Activity")
        .modifier(NavigationSubtitle(text: activityFilterPC?.name))
        .onChange(of: activityFilter) { _, _ in selectedHistory.removeAll(); selectingHistory = false }
        .onChange(of: activityPC) { _, _ in selectedHistory.removeAll(); selectingHistory = false }
        .onChange(of: client.clipboardHistoryEnabled) { _, enabled in
            if !enabled, activityFilter == 2 {
                selectedHistory.removeAll()
                selectingHistory = false
            }
        }
        .toolbar {
            if !activityPCs.isEmpty {
                ToolbarItem(placement: .topBarLeading) { activityPCMenu }
            }
            if !items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selectingHistory ? "Cancel" : "Select") {
                        selectingHistory.toggle(); selectedHistory.removeAll()
                    }
                }
            }

        }
    }

    private func clipboardCopyButton(for item: ActivityRecord) -> some View {
        let copied = copiedItemID == item.id
        return Button {
            client.copyActivity(item) { success in
                if success {
                    copiedItemID = item.id
                    client.activityMessage = ""
                    AccessibilityNotification.Announcement("Copied").post()
                } else {
                    actionError = client.activityMessage
                }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(PortholeColors.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : "Copy clipboard item")
    }

    private var settings: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(PortholeColors.accent)
                        .frame(width: 46, height: 46)
                        .background(PortholeColors.badge, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(client.linked || client.savedPC != nil ? deviceTitle : "No PC connected")
                            .font(.headline)
                        Text(client.linked ? connectionLabel : "Disconnected")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section {
                Picker(selection: $appearance) {
                    ForEach(PhoneAppearance.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                } label: {
                    Label("Appearance", systemImage: "circle.lefthalf.filled")
                        .labelStyle(PortholeIconLabelStyle())
                }
            }

            Section {
                // Over the cable iOS plays the sound in one place only.
                Picker(selection: cableSharing ? cableSoundBinding : soundModeBinding) {
                    ForEach(cableSharing ? [SoundMode.pc, .iPhone] : SoundMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    Label("Play sound on", systemImage: "speaker.wave.2")
                        .labelStyle(PortholeIconLabelStyle())
                }
            } header: {
                Text("Screen and audio")
            } footer: {
                if client.linked && (client.fileSendPeer?.screenProtocolVersion ?? 1) < 2 {
                    Text("Update Porthole on your PC to play sound there.")
                } else {
                    Text("\(shownSoundMode.help) Synced with PC.")
                }
            }

            Section("Connection features") {
                NavigationLink {
                    ConnectionSettings(feature: .input, client: client, index: index, input: input)
                } label: {
                    Label("Mouse and keyboard", systemImage: "computermouse")
                        .labelStyle(PortholeIconLabelStyle())
                }
                NavigationLink {
                    ConnectionSettings(feature: .photos, client: client, index: index, input: input)
                } label: {
                    LabeledContent {
                        Text(index.accessLabel)
                    } label: {
                        Label("Photo access", systemImage: "photo").labelStyle(PortholeIconLabelStyle())
                    }
                }
                NavigationLink {
                    ConnectionSettings(feature: .clipboard, client: client, index: index, input: input)
                } label: {
                    LabeledContent {
                        Text(client.clipboardSyncEnabled ? "On" : "Off")
                    } label: {
                        Label("Clipboard sync", systemImage: "clipboard").labelStyle(PortholeIconLabelStyle())
                    }
                }
            }

            Section("File storage") {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Save received files to")
                        Text(client.saveFolderName).font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: { Image(systemName: "folder") }
                .labelStyle(PortholeIconLabelStyle())
                Button {
                    showSheet(.saveFolder)
                } label: {
                    Label("Choose another folder", systemImage: "folder.badge.plus")
                        .labelStyle(PortholeIconLabelStyle())
                }
                if client.usesCustomSaveFolder {
                    Button("Use default folder") { client.resetSaveFolder() }
                }
                NavigationLink {
                    transferStorage
                } label: {
                    Label("Manage storage", systemImage: "internaldrive")
                        .labelStyle(PortholeIconLabelStyle())
                }
                if !client.storageMessage.isEmpty {
                    Text(client.storageMessage).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: {
                        client.fileNotificationsEnabled &&
                            client.notificationAuthorization != .denied &&
                            client.notificationAuthorization != .notDetermined
                    },
                    set: client.setFileNotificationsEnabled
                )) {
                    Label("File notifications", systemImage: "bell")
                        .labelStyle(PortholeIconLabelStyle())
                }
                .disabled(client.notificationAuthorization == .denied)
            } footer: {
                if client.notificationAuthorization == .denied { Text("Notifications are turned off in iOS Settings.") }
            }

            Section {
                ForEach(client.savedPCs) { pc in
                    Button {
                        client.selectPC(pc.id)
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(client.savedPCName(pc)).foregroundStyle(.primary)
                                    Text(savedPCDetail(pc)).font(.footnote).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "desktopcomputer") }
                            .labelStyle(PortholeIconLabelStyle())
                            Spacer()
                            if pc.id == client.selectedPCID {
                                Image(systemName: "checkmark").foregroundStyle(PortholeColors.accent)
                                    .accessibilityLabel("Selected")
                            }
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        Button {
                            forgettingPC = pc
                        } label: {
                            Label("Forget PC", systemImage: "trash")
                        }
                        .tint(.red)
                        Button {
                            renameDraft = pc.alias ?? ""
                            renamingPC = pc
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(PortholeColors.accent)
                    }
                    .contextMenu { savedPCActions(pc) }
                }
                Button {
                    openScanner()
                } label: {
                    Label("Add PC", systemImage: "plus")
                        .labelStyle(PortholeIconLabelStyle())
                }
            } header: {
                Text("Saved PCs")
            } footer: {
                Text("The selected PC gets screen sharing, the clipboard and Bluetooth controls. Share › Porthole can send files to any saved PC.")
            }

            Section {
                Button {
                    actionError = "Open Porthole on your PC and connect both devices to the same Wi-Fi."
                } label: {
                    Label("Help and connection tips", systemImage: "questionmark.circle")
                        .labelStyle(PortholeIconLabelStyle())
                }
                if client.savedPCs.isEmpty, client.savedPC != nil {
                    Button("Forget \(deviceTitle)", role: .destructive) { client.forgetPC() }
                }
            } footer: {
                Text("Version \(version)")
            }
        }
        .scrollContentBackground(.hidden)
        .background(phoneBackground)
        .navigationTitle("Settings")
    }

    private var transferStorage: some View {
        let showsSends = !fileSender.pendingBatches.isEmpty || fileSender.unlistedSends.count > 0
        let resumeNote = Text("Interrupted transfers can resume for up to 6 hours.")
        return List {
            Section {
                Button {
                    confirmingClearCache = true
                } label: {
                    Label("Clear cache", systemImage: "trash")
                        .labelStyle(PortholeIconLabelStyle())
                }
                .disabled(client.clearingCache)
                .confirmationDialog("Clear cache?", isPresented: $confirmingClearCache, titleVisibility: .visible) {
                    Button("Clear cache", role: .destructive) {
                        client.clearCache {
                            fileSender.refreshPending(for: client.fileSendPeer)
                        }
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Removes cached previews and the local photo library index.")
                }
                if client.unfinishedReceiveBytes > 0 {
                    Button {
                        confirmingDiscardReceives = true
                    } label: {
                        LabeledContent {
                            Text(ByteCountFormatter.string(fromByteCount: client.unfinishedReceiveBytes, countStyle: .file))
                        } label: {
                            Label("Unfinished receives", systemImage: "arrow.down.circle")
                                .labelStyle(PortholeIconLabelStyle())
                        }
                    }
                }
                if !client.cacheMessage.isEmpty {
                    Text(client.cacheMessage).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Cache")
            } footer: {
                if !showsSends, client.unfinishedReceiveBytes > 0 {
                    resumeNote
                }
            }

            if showsSends {
                Section {
                    NavigationLink {
                        pendingSends
                    } label: {
                        LabeledContent {
                            if !fileSender.pendingBatches.isEmpty { Text("\(fileSender.pendingBatches.count)") }
                        } label: {
                            Label("Pending sends", systemImage: "arrow.up.circle")
                        }
                    }
                } footer: {
                    resumeNote
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(phoneBackground)
        .navigationTitle("Manage storage")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            client.refreshUnfinishedReceives()
            fileSender.refreshPending(for: client.fileSendPeer)
        }
        .confirmationDialog("Discard unfinished receives?", isPresented: $confirmingDiscardReceives,
                            titleVisibility: .visible) {
            Button("Discard unfinished receives", role: .destructive) { client.discardUnfinishedReceives() }
        } message: {
            Text("You’ll need to resend these files from the PC.")
        }
    }

    private var pendingSends: some View {
        List {
            if fileSender.pendingBatches.isEmpty, fileSender.unlistedSends.count == 0 {
                ContentUnavailableView("No pending sends", systemImage: "arrow.up.circle")
            }
            ForEach(fileSender.pendingBatches, id: \.id) { batch in
                VStack(alignment: .leading, spacing: 8) {
                    Text(batch.pendingCount == 1 ? batch.files.first(where: { !$0.sent })?.name ?? "1 file"
                                                 : "\(batch.pendingCount) files")
                        .font(.headline)
                    Text("To \(batch.destination.name)").font(.footnote).foregroundStyle(.secondary)
                    if batch.pendingStagedBytes > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: batch.pendingStagedBytes, countStyle: .file)) stored on this iPhone")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 20) {
                        if let peer = client.fileSendPeer, peer.samePairing(as: batch.destination) {
                            Button("Resume") {
                                fileSender.restorePending(for: peer, id: batch.id)
                                showSheet(.sendReview(peer))
                            }
                            .disabled(fileSender.phase == .sending)
                        }
                        Button("Discard", role: .destructive) { discardingSend = batch }
                            .disabled(fileSender.phase == .sending)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if fileSender.unlistedSends.count > 0 || !unlistedSendMessage.isEmpty {
                Section {
                    if fileSender.unlistedSends.count > 0 {
                        Button(role: .destructive) {
                            confirmingUnlistedSendCleanup = true
                        } label: {
                            Label("Clear unlisted sends", systemImage: "trash")
                        }
                        .disabled(clearingUnlistedSends || fileSender.phase == .sending || fileSender.phase == .preparing)
                        .confirmationDialog("Clear unlisted sends?", isPresented: $confirmingUnlistedSendCleanup,
                                            titleVisibility: .visible) {
                            Button("Clear unlisted sends", role: .destructive) {
                                clearingUnlistedSends = true
                                fileSender.discardUnlistedSends { message in
                                    clearingUnlistedSends = false
                                    unlistedSendMessage = message
                                }
                            }
                        } message: {
                            Text("Removes temporary copies from transfers that can’t resume.")
                        }
                    }
                } footer: {
                    if !unlistedSendMessage.isEmpty {
                        Text(unlistedSendMessage)
                    } else {
                        let size = ByteCountFormatter.string(fromByteCount: fileSender.unlistedSends.bytes, countStyle: .file)
                        Text("\(size) used by transfers that can’t resume.")
                    }
                }
            }
        }
        .navigationTitle("Pending sends")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            unlistedSendMessage = ""
            fileSender.refreshPending(for: client.fileSendPeer)
        }
        .confirmationDialog("Discard this transfer?", isPresented: Binding(
            get: { discardingSend != nil }, set: { if !$0 { discardingSend = nil } }
        ), titleVisibility: .visible, presenting: discardingSend) { batch in
            Button("Discard transfer", role: .destructive) {
                fileSender.discardPendingBatch(batch) { removed in
                    if !removed { actionError = "This transfer is unavailable or still open in Share." }
                }
            }
        } message: { _ in
            Text("Files already saved on the PC stay there.")
        }
    }

    private var manualEntry: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("PC address", text: $manualDraft.address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Connection code", text: $manualDraft.code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    TextField("PC certificate fingerprint", text: $manualDraft.fingerprint, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.footnote, design: .monospaced))
                        .lineLimit(2...4)
                } footer: {
                    Text("On your PC, click Connect manually to see the address, code and certificate fingerprint.")
                }
                if let manualError {
                    Section { Text(manualError).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Connect to PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { activeSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        guard !pairingScreenIsCaptured else { return }
                        if client.connect(address: manualDraft.address, code: manualDraft.code,
                                          fingerprint: manualDraft.fingerprint.isEmpty ? nil : manualDraft.fingerprint) {
                            activeSheet = nil
                        } else {
                            manualError = client.status
                            AccessibilityNotification.Announcement(client.status).post()
                        }
                    }
                    .disabled(manualDraft.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var scanSheet: some View {
        NavigationStack {
            QRScanner(onCode: applyScan, onCameraError: { error in
                scanError = error
                cameraUnavailable = true
                AccessibilityNotification.Announcement(error).post()
            })
            .ignoresSafeArea(edges: .bottom)
            .overlay {
                if !cameraUnavailable {
                    GeometryReader { geometry in
                        let side = min(geometry.size.width, geometry.size.height) * 0.64
                        RoundedRectangle(cornerRadius: 22)
                            .strokeBorder(PortholeColors.onDark, lineWidth: 2)
                            .shadow(color: .black.opacity(0.65), radius: 2)
                            .frame(width: side, height: side)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    Text(scanError ?? "Point your camera at the connection QR code in Porthole on your PC.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    if cameraUnavailable {
                        Button("Open app settings", action: openAppSettings)
                    }
                    Button("Enter details manually") {
                        manualAfterScan = true
                        activeSheet = nil
                    }
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { activeSheet = nil } }
            }
        }
    }

    private func choiceSheet(peer: TrustedPeer, ids: [String]) -> some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Text(ids.count == 1 ? "Review matching item" : "Select a matching item")
                        .font(.title2.bold())
                    Text("The selected photo or video will send its unedited original to \(peer.name), including any metadata saved in the original file.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        ForEach(Array(ids.enumerated()), id: \.element) { offset, id in
                            Button {
                                guard client.fileSendPeer?.id == peer.id, client.choiceIDs == ids else { return }
                                confirmedPhotoChoice = true
                                client.pickChoice(id)
                            } label: {
                                VStack(spacing: 8) {
                                    ChoiceThumb(id: id, number: ids.count == 1 ? nil : offset + 1)
                                    Text("Send original").font(.footnote.weight(.semibold))
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Send the unedited original to \(peer.name)")
                        }
                    }
                    .disabled(confirmedPhotoChoice || client.fileSendPeer?.id != peer.id || client.choiceIDs != ids)
                }
                .padding(20)
            }
            .navigationTitle("Confirm photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel transfer") { activeSheet = nil }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func arrivalBanner(_ arrival: PullClient.Arrival) -> some View {
        HStack(spacing: 12) {
            Group {
                if let reference = arrival.reference {
                    ActivityFileThumb(id: reference.id, name: arrival.name) { nil }
                } else {
                    FileMark(name: arrival.name, file: arrival.file)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "arrow.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(PortholeColors.accent)
                    .frame(width: 20, height: 20)
                    .background(PortholeColors.badge, in: Circle())
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("\(arrival.name) received")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(arrival.warning ?? "Saved in \(arrival.reference?.folderName ?? "Porthole")")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if arrival.reference != nil {
                Button("Open", action: openArrival)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button {
                client.clearArrival()
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassPanel(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .shadow(color: .black.opacity(0.12), radius: 16, y: 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func applyScan(_ text: String) -> Bool {
        guard !pairingScreenIsCaptured else { return false }
        guard let url = URLComponents(string: text), url.scheme == "porthole",
              let host = url.host, !host.isEmpty, url.port == 47731,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.path.first == "/", !url.path.dropFirst().contains("/") else {
            showScanError("This is not a Porthole connection code. Try the QR code shown on your PC.")
            return false
        }
        let token = String(url.path.dropFirst())
        guard token.utf8.count == 8, token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            showScanError("The QR code does not contain a valid connection code.")
            return false
        }
        let pins = (url.queryItems ?? []).filter { $0.name == "pin" }
        guard pins.count == 1, let fingerprint = pins.first?.value else {
            showScanError("Use the current QR code on your PC, including its verification fingerprint.")
            return false
        }
        guard client.connect(address: host, code: token, fingerprint: fingerprint) else {
            showScanError(client.status)
            return false
        }
        activeSheet = nil
        return true
    }

    private func showScanError(_ message: String) {
        if scanError != message { AccessibilityNotification.Announcement(message).post() }
        scanError = message
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }


}

private struct PairingDraft {
    var address = ""
    var code = ""
    var fingerprint = ""
}

private struct SendSelection {
    let picks: [SendPick]
    let peer: TrustedPeer
}

private enum PhoneSheet: Identifiable {
    case manualPairing, feature(ConnectionFeature), sendChoice(TrustedPeer), sendPicker(TrustedPeer)
    case sendPhotoPicker(TrustedPeer), sendReview(TrustedPeer)
    case qrScanner, photoChoice(TrustedPeer, [String]), received(ReceivedFile)
    case shareReceived(ReceivedFile), exportReceived(ReceivedFile)
    case sent(ActivityRecord, SentOriginal?, String?), saveFolder
    case clipboard(ActivityRecord)

    var id: String {
        switch self {
        case .manualPairing: "manual-pairing"
        case .feature(let feature): "feature-\(feature.id)"
        case .sendChoice: "send-choice"
        case .sendPicker: "send-picker"
        case .sendPhotoPicker: "send-photo-picker"
        case .sendReview: "send-review"
        case .qrScanner: "qr-scanner"
        case .photoChoice: "photo-choice"
        case .received(let file): "received-\(file.id)"
        case .shareReceived(let file): "share-received-\(file.id)"
        case .exportReceived(let file): "export-received-\(file.id)"
        case .sent(let record, _, _): "sent-\(record.id)"
        case .saveFolder: "save-folder"
        case .clipboard(let item): "clipboard-\(item.id)"
        }
    }
}

private enum ReceivedFileAction {
    case preview, share, export, photos
}

private final class ReceivedFile: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let referenceID: UUID
    private let release: (URL) -> Void

    init(url: URL, name: String, referenceID: UUID, release: @escaping (URL) -> Void) {
        self.url = url
        self.name = name
        self.referenceID = referenceID
        self.release = release
    }

    // SwiftUI and any nested exporter retain the preview until presentation ends.
    deinit { release(url) }
}

private struct FilePreviewSheet: View {
    let name: String
    let url: URL?
    let incoming: Bool
    let activityID: UUID
    let keep: AnyObject?
    var unavailable: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var preview: UIImage?
    @State private var action: FileAction?
    @State private var archivePreviewURL: URL?
    @State private var zipContents: ZIPContents?
    @State private var checkingZIP = true

    private enum FileAction: Identifiable {
        case share, export
        var id: Self { self }
    }

    private var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    private var isZIP: Bool { fileExtension == "zip" }
    private var isArchive: Bool { ["zip", "7z", "rar", "tar", "gz", "bz2", "xz"].contains(fileExtension) }

    private static let unpreviewableExtensions: Set<String> = ["exe", "msi", "dll", "apk", "ipa"]

    private func fileType(for fileExtension: String) -> String {
        switch fileExtension {
        case "zip": return "ZIP archive"
        case "exe": return "Windows executable"
        case "msi": return "Windows installer"
        case "dll": return "Windows library"
        case "": return "File"
        default: return UTType(filenameExtension: fileExtension)?.localizedDescription ?? "\(fileExtension.uppercased()) file"
        }
    }

    private var previewURL: URL? {
        guard let url, !isArchive, !Self.unpreviewableExtensions.contains(fileExtension),
              QLPreviewController.canPreview(url as NSURL) else { return nil }
        return url
    }

    private var zipEntriesForDetails: [ZIPContents.Entry]? {
        guard let zipContents, zipContents.containsOnlyFiles(withExtensions: Self.unpreviewableExtensions) else { return nil }
        return zipContents.entries.filter { !$0.isFolder }
    }

    /// The folder in Files, when the file is in Porthole's own folder.
    private var filesFolder: URL? {
        guard let url, let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let folder = url.deletingLastPathComponent().standardizedFileURL
        let root = documents.standardizedFileURL.path
        guard folder.path == root || folder.path.hasPrefix(root + "/") else { return nil }
        var components = URLComponents()
        components.scheme = "shareddocuments"
        components.path = folder.path
        return components.url
    }

    var body: some View {
        Group {
            if let previewURL {
                // What iOS can show opens straight in Quick Look, as in Files.
                QuickLookFile(url: previewURL, keep: keep)
                    .ignoresSafeArea()
            } else {
                details
            }
        }
        .presentationDetents(detents)
    }

    private var detents: Set<PresentationDetent> { previewURL != nil ? [.large] : [.medium, .large] }

    private var details: some View {
        let zipEntries = zipEntriesForDetails
        return NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Group {
                        if let preview {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFit()
                        } else {
                            Image(systemName: isArchive ? "doc.zipper" : "doc")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityHidden(true)
                    VStack(spacing: 4) {
                        Text(name)
                            .font(.headline)
                            .textSelection(.enabled)
                        Text(fileType(for: fileExtension))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    if let unavailable {
                        Text(unavailable)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let zipEntries {
                        zipEntryDetails(zipEntries)
                    }
                    if let url {
                        if isZIP, zipEntries == nil {
                            GlassCapsuleButton(title: "Preview", systemImage: "eye", prominent: true) {
                                archivePreviewURL = url
                            }
                            .disabled(checkingZIP)
                        }
                        GlassCapsuleButton(title: "Open In…", systemImage: "arrow.up.forward.app", prominent: !isZIP || zipEntries != nil) {
                            action = .share
                        }
                    }
                    if let filesFolder {
                        GlassCapsuleButton(title: "Show in Files", systemImage: "folder") { openURL(filesFolder) }
                    }
                    if url != nil {
                        GlassCapsuleButton(title: "Save a Copy to Files", systemImage: "square.and.arrow.down") { action = .export }
                    }
                }
                .padding(20)
            }
            .navigationTitle(incoming ? "Received file" : "Sent file")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .quickLookPreview($archivePreviewURL)
        .sheet(item: $action) { action in
            switch action {
            case .share:
                if let url { ActivitySheet(url: url, keep: keep) }
            case .export:
                if let url { ExportPicker(url: url, keep: keep) }
            }
        }
        .task(id: activityID) {
            if isZIP, let url {
                let contents = await Task.detached { [keep] in
                    withExtendedLifetime(keep) { try? ZIPContents.read(url) }
                }.value
                guard !Task.isCancelled else { return }
                zipContents = contents
                checkingZIP = false
                return
            }
            var thumbnail = await ActivityThumbs.image(for: activityID)
            if thumbnail == nil, let url { thumbnail = await ActivityThumbs.thumbnail(of: url) }
            if !Task.isCancelled { preview = thumbnail }
        }
    }

    private func zipEntryDetails(_ entries: [ZIPContents.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Contents").font(.subheadline.weight(.semibold))
            if entries.isEmpty {
                Text("Empty archive").font(.footnote).foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.path).font(.subheadline).textSelection(.enabled)
                            Text(entryDescription(entry)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func entryDescription(_ entry: ZIPContents.Entry) -> String {
        let type = fileType(for: entry.fileExtension)
        guard let bytes = entry.bytes, let byteCount = Int64(exactly: bytes) else { return type }
        return "\(type) · \(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))"
    }
}

private struct ExportPicker: UIViewControllerRepresentable {
    let url: URL
    let keep: AnyObject?
    var onDismiss: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(keep: keep, onDismiss: onDismiss) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) { }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let keep: AnyObject?
        private let onDismiss: (() -> Void)?

        init(keep: AnyObject?, onDismiss: (() -> Void)?) {
            self.keep = keep
            self.onDismiss = onDismiss
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onDismiss?()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onDismiss?()
        }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    let keep: AnyObject?
    var onDismiss: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { [keep, onDismiss] _, _, _, _ in
            withExtendedLifetime(keep) { onDismiss?() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}

private struct ChoiceThumb: View {
    let id: String
    let number: Int?
    @State private var image: UIImage?
    @State private var details: String?
    @State private var unavailable = false
    @State private var request: PHImageRequestID?

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.15))
                        .overlay {
                            if unavailable { Image(systemName: "photo").foregroundStyle(.secondary) }
                            else { ProgressView() }
                        }
                }
            }
            .frame(width: 132, height: 132)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityHidden(true)
            if let number { Text("Option \(number)").font(.subheadline.weight(.semibold)) }
            if let details { Text(details).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if unavailable { Text("Preview unavailable").font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .onAppear(perform: load)
        .onDisappear {
            if let request { PHImageManager.default().cancelImageRequest(request) }
            request = nil
        }
    }

    private func load() {
        guard request == nil else { return }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            unavailable = true
            return
        }
        let kind = asset.mediaType == .video ? "Video" : "Photo"
        details = asset.creationDate.map { kind + " · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? kind
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 280, height: 280),
                                                        contentMode: .aspectFill, options: options) { image, info in
            let degraded = info?[PHImageResultIsDegradedKey] as? Bool ?? false
            let cancelled = info?[PHImageCancelledKey] as? Bool ?? false
            DispatchQueue.main.async {
                guard !cancelled else { return }
                if let image { self.image = image }
                else if !degraded { unavailable = true }
            }
        }
    }
}

/// A picture when the file is one, otherwise the type (PDF, ZIP) on a page.
private struct FileMark: View {
    let name: String
    var file: URL?
    var glyph: String?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if let glyph {
                Text(glyph)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.06))
            } else {
                TypeChip(name: name)
            }
        }
        .frame(width: 36, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .task(id: file?.path) {
            image = nil
            guard let file else { return }
            let thumbnail = await FileThumb.image(url: file, maxPixelSize: 160)
            if !Task.isCancelled { image = thumbnail }
        }
    }
}

private struct TypeChip: View {
    let name: String

    private var tag: String {
        let ext = (name as NSString).pathExtension
        if ext.isEmpty { return "FILE" }
        return String(ext.prefix(4)).uppercased()
    }

    private var ink: Color {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": return Color(red: 0.70, green: 0.14, blue: 0.09)
        case "zip", "7z", "rar": return Color(red: 0.48, green: 0.35, blue: 0.07)
        case "m4a", "mp3", "wav", "aac": return Color(red: 0.36, green: 0.24, blue: 0.54)
        case "doc", "docx": return Color(red: 0.18, green: 0.37, blue: 0.54)
        default: return Color(red: 0.29, green: 0.31, blue: 0.33)
        }
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.white)
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                }
            Text(tag)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(ink, in: RoundedRectangle(cornerRadius: 2, style: .continuous))
                .padding(.leading, 2)
                .padding(.bottom, 5)
        }
    }
}

enum FileThumb {
    private static let imageQueue = DispatchQueue(label: "porthole.thumbnails", qos: .utility)

    static func image(url: URL, maxPixelSize: Int) async -> UIImage? {
        let ext = url.pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp"].contains(ext) {
            return await withCheckedContinuation { continuation in
                imageQueue.async {
                    let options: [CFString: Any] = [
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    let image = CGImageSourceCreateWithURL(url as CFURL, nil)
                        .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
                        .map { UIImage(cgImage: $0) }
                    continuation.resume(returning: image)
                }
            }
        }
        guard ["mov", "mp4", "m4v"].contains(ext) else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 0.2, preferredTimescale: 600)
        return await withTaskCancellationHandler {
            guard let result = try? await generator.image(at: time) else { return nil }
            return UIImage(cgImage: result.image)
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }
}

/// One line of Activity: which way it went, what, and when.
private struct ActivityRow: View {
    let item: PullClient.ActivityItem
    var file: URL?
    var canOpen = false
    var client: PullClient?

    private var subtitle: String {
        guard let bytes = item.bytes else { return item.detail }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " · " + item.detail
    }

    private var glyph: String? {
        guard !item.isFile else { return nil }
        let title = item.title
        if title == "Picture" { return "IMG" }
        if title.hasPrefix("http://") || title.hasPrefix("https://") { return "↗" }
        return "Aa"
    }

    var body: some View {
        HStack(spacing: 12) {
            if item.isFile {
                ActivityFileThumb(id: item.id, name: item.title) {
                    if !item.incoming { return await ActivityThumbs.sentThumbnail(for: item.id) }
                    guard let client, let reference = item.fileReference else { return nil }
                    return await client.localReceivedThumbnail(reference)
                }
            } else {
                FileMark(name: item.title, file: file, glyph: glyph)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if canOpen {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            Text(item.date, style: .time)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A file's picture in Activity: what iOS drew when it was sent or received,
/// with a video's length. The type badge only when iOS had no picture.
private struct ActivityFileThumb: View {
    let id: UUID
    let name: String
    var fallback: () async -> UIImage?
    @State private var image: UIImage?
    @State private var duration: TimeInterval?
    @State private var visible = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
            } else {
                TypeChip(name: name)
                    .frame(width: 40, height: 48)
                    .frame(width: 48, height: 48)
            }
            if let duration {
                Text(ActivityThumbs.format(duration))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(3)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            if image != nil {
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08))
            }
        }
        .accessibilityHidden(true)
        .task(id: id) {
            visible = true
            await load()
        }
        .onDisappear {
            visible = false
            image = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .portholeActivityThumb)) { note in
            guard visible, (note.object as? UUID) == id else { return }
            Task { await load() }
        }
    }

    @MainActor
    private func load() async {
        duration = ActivityThumbs.meta(for: id)?.duration
        var loaded = await ActivityThumbs.image(for: id)
        if loaded == nil { loaded = await fallback() }
        if visible, !Task.isCancelled { image = loaded }
    }
}

/// The line under a navigation title, on iOS 26 and later; nil shows none.
private struct NavigationSubtitle: ViewModifier {
    let text: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let text { content.navigationSubtitle(text) } else { content }
        } else {
            content
        }
    }
}

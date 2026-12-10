import CryptoKit
import Intents
import Network
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// A document page with its file type on a colored tag, as in the design.
private final class FileTile: UIView {
    private let badge = UILabel()

    init(fileExtension: String) {
        super.init(frame: .zero)
        let kind = fileExtension.uppercased()
        backgroundColor = .white
        layer.cornerRadius = 5
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        isAccessibilityElement = false
        badge.text = String(kind.prefix(4))
        badge.font = .systemFont(ofSize: 8, weight: .bold)
        badge.textColor = .white
        badge.textAlignment = .center
        badge.backgroundColor = Self.color(for: kind)
        badge.layer.cornerRadius = 3
        badge.layer.masksToBounds = true
        badge.isHidden = kind.isEmpty
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 40),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -3),
            badge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            badge.heightAnchor.constraint(equalToConstant: 13),
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
        ])
        updateBorder()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (tile: FileTile, _: UITraitCollection) in
            tile.updateBorder()
        }
    }

    required init?(coder: NSCoder) { nil }

    private func updateBorder() {
        layer.borderColor = (traitCollection.userInterfaceStyle == .dark
            ? UIColor(red: 0x3A / 255, green: 0x3A / 255, blue: 0x3C / 255, alpha: 1)
            : UIColor(red: 0xD5 / 255, green: 0xD8 / 255, blue: 0xDD / 255, alpha: 1)).cgColor
    }

    private static func color(for kind: String) -> UIColor {
        func rgb(_ value: Int) -> UIColor {
            UIColor(red: CGFloat(value >> 16 & 0xff) / 255, green: CGFloat(value >> 8 & 0xff) / 255,
                    blue: CGFloat(value & 0xff) / 255, alpha: 1)
        }
        switch kind {
        case "PDF": return rgb(0xB42318)
        case "ZIP", "RAR", "7Z", "TAR", "GZ": return rgb(0x7A5A12)
        case "M4A", "MP3", "WAV", "AAC", "FLAC": return rgb(0x5B3E8A)
        case "HEIC", "JPG", "JPEG", "PNG", "GIF", "MOV", "MP4", "WEBP": return rgb(0x2F5F8A)
        default: return rgb(0x4A4E55)
        }
    }
}

/// Sends the files chosen in the system share sheet to the reviewed, paired PC.
final class ShareViewController: UIViewController {
    private let titleLabel = UILabel()
    private let destinationLabel = UILabel()
    private let status = UILabel()
    private let statusDot = UIView()
    private let bar = UIProgressView(progressViewStyle: .bar)
    private let button = UIButton(type: .system)
    private let fileStack = UIStackView()
    private var marks: [UIImageView] = []
    private var transfer: ShareTransfer?
    private var readyToSend = false
    private var handingOff = false
    /// Sending now: the main button stops it.
    private var sendingNow = false
    private var leftWhileSending = false
    private var hostObservers: [NSObjectProtocol] = []
    private lazy var notice: UIStackView = Self.card()
    private let noticeTitle = UILabel()
    private let noticeBody = UILabel()
    private var finished = false
    private var closing = false
    private var started = false
    /// Saved PCs this sheet can send to, and the one chosen. Changing it starts a
    /// new review for that PC; a batch stays bound to the PC it was reviewed for.
    private var destinations: [SavedPC] = []
    private var chosen: SavedPC?
    private let destinationButton = UIButton(type: .system)
    private var reviewedCount = 0
    /// The review whose callbacks count; one for an earlier PC is ignored.
    private var reviewToken = UUID()
    /// Once a send starts, its files stay bound to that PC (retry goes there too).
    private var sendAttempted = false

    // Porthole's own card over the sharing app, with half- and full-height positions.
    private let dim = UIView()
    private let card = UIView()
    private var cardTop: NSLayoutConstraint?
    private var expanded = false
    private var dragging = false
    private var dragStart: CGFloat = 0

    override init(nibName: String?, bundle: Bundle?) {
        super.init(nibName: nibName, bundle: bundle)
        modalPresentationStyle = .overFullScreen
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        modalPresentationStyle = .overFullScreen
    }

    private var halfTop: CGFloat { max(view.safeAreaInsets.top + 8, view.bounds.height * 0.45) }
    private var fullTop: CGFloat { view.safeAreaInsets.top + 8 }

    private func placeCard(expanded: Bool, animated: Bool) {
        self.expanded = expanded
        cardTop?.constant = expanded ? fullTop : halfTop
        guard animated else { view.layoutIfNeeded(); return }
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                       options: [.allowUserInteraction]) { self.view.layoutIfNeeded() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Keep the card at its height as the screen size or safe area settles.
        guard !closing, !dragging, view.bounds.height > 0, let top = cardTop else { return }
        let wanted = expanded ? fullTop : halfTop
        if top.constant != wanted { top.constant = wanted }
    }

    @objc private func dragCard(_ pan: UIPanGestureRecognizer) {
        guard let top = cardTop, !closing else { return }
        switch pan.state {
        case .began:
            dragging = true
            dragStart = top.constant
        case .changed:
            top.constant = max(fullTop, dragStart + pan.translation(in: view).y)
        case .ended:
            dragging = false
            let velocity = pan.velocity(in: view).y
            if top.constant > halfTop + 90 || (velocity > 900 && !expanded) {
                if sendingNow { placeCard(expanded: expanded, animated: true) }
                close()
            } else if velocity < -500 || top.constant < (halfTop + fullTop) / 2 {
                placeCard(expanded: true, animated: true)
            } else {
                placeCard(expanded: false, animated: true)
            }
        case .cancelled:
            dragging = false
            placeCard(expanded: expanded, animated: true)
        default:
            break
        }
    }

    @objc private func toggleCard() {
        placeCard(expanded: !expanded, animated: true)
    }

    private static func card() -> UIStackView {
        let card = UIStackView()
        card.axis = .vertical
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        return card
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Leaving for another app mid-send keeps sending while iOS allows;
        // coming back continues by itself if it stopped meanwhile.
        hostObservers = [
            NotificationCenter.default.addObserver(forName: .NSExtensionHostDidEnterBackground, object: nil,
                                                   queue: .main) { [weak self] _ in
                guard let self, self.sendingNow else { return }
                self.leftWhileSending = true
                self.transfer?.hostLeft()
            },
            NotificationCenter.default.addObserver(forName: .NSExtensionHostWillEnterForeground, object: nil,
                                                   queue: .main) { [weak self] _ in
                guard let self else { return }
                self.transfer?.hostReturned()
                guard self.leftWhileSending else { return }
                self.leftWhileSending = false
                if self.readyToSend, !self.finished, !self.closing {
                    DiagnosticLog.note("share sheet: back from another app; continuing the send")
                    self.beginSending()
                }
            }
        ]
        view.backgroundColor = .clear
        preferredContentSize = CGSize(width: 420, height: 600)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        dim.alpha = 0
        dim.isAccessibilityElement = true
        dim.accessibilityLabel = "Close Porthole"
        dim.accessibilityTraits = .button
        dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)
        card.backgroundColor = .systemGroupedBackground
        card.layer.cornerRadius = 28
        card.layer.cornerCurve = .continuous
        card.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.2
        card.layer.shadowRadius = 18
        card.accessibilityViewIsModal = true
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)
        let grabber = UIButton(type: .custom)
        grabber.isAccessibilityElement = true
        grabber.accessibilityLabel = "Resize"
        grabber.accessibilityTraits = .button
        grabber.accessibilityHint = "Shows the sheet at full or half height."
        grabber.addTarget(self, action: #selector(toggleCard), for: .touchUpInside)
        grabber.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(grabber)
        let handle = UIView()
        handle.backgroundColor = .tertiaryLabel
        handle.layer.cornerRadius = 2.5
        handle.isUserInteractionEnabled = false
        handle.translatesAutoresizingMaskIntoConstraints = false
        grabber.addSubview(handle)
        titleLabel.text = "Send to PC"
        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits.insert(.header)

        let closeButton = UIButton(type: .close)
        closeButton.accessibilityLabel = "Close Porthole"
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            var glass = UIButton.Configuration.glass()
            glass.image = UIImage(systemName: "xmark")
            closeButton.configuration = glass
        }
        #endif
        let balance = UIView()
        let header = UIStackView(arrangedSubviews: [closeButton, titleLabel, balance])
        header.alignment = .center
        header.spacing = 8
        NSLayoutConstraint.activate([
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),
            balance.widthAnchor.constraint(equalToConstant: 44),
        ])

        // Files, one row each.
        fileStack.axis = .vertical
        let files = Self.card()
        files.addArrangedSubview(fileStack)

        // The paired PC and what is happening with it.
        let icon = UIImageView(image: UIImage(systemName: "desktopcomputer",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)))
        icon.tintColor = PortholeColors.accentUIColor
        icon.contentMode = .center
        icon.backgroundColor = PortholeColors.badgeUIColor
        icon.layer.cornerRadius = 9
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        destinationLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
        destinationLabel.adjustsFontForContentSizeCategory = true
        destinationLabel.numberOfLines = 0
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        statusDot.backgroundColor = PortholeColors.accentUIColor
        statusDot.layer.cornerRadius = 3.5
        statusDot.isHidden = true
        let statusLine = UIStackView(arrangedSubviews: [statusDot, status])
        statusLine.alignment = .center
        statusLine.spacing = 6
        let names = UIStackView(arrangedSubviews: [destinationLabel, statusLine])
        names.axis = .vertical
        names.spacing = 2
        var chooser = UIButton.Configuration.plain()
        chooser.image = UIImage(systemName: "chevron.up.chevron.down",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        chooser.baseForegroundColor = .secondaryLabel
        destinationButton.configuration = chooser
        destinationButton.showsMenuAsPrimaryAction = true
        destinationButton.accessibilityLabel = "Choose PC"
        destinationButton.isHidden = true
        destinationButton.setContentHuggingPriority(.required, for: .horizontal)
        let pcRow = UIStackView(arrangedSubviews: [icon, names, destinationButton])
        pcRow.alignment = .center
        pcRow.spacing = 12
        pcRow.layoutMargins = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        pcRow.isLayoutMarginsRelativeArrangement = true
        let destination = Self.card()
        destination.addArrangedSubview(pcRow)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalToConstant: 32),
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),
            pcRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 58),
        ])

        // Shown when photos or videos are too large to send from here.
        noticeTitle.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
        noticeTitle.adjustsFontForContentSizeCategory = true
        noticeTitle.numberOfLines = 0
        noticeBody.font = .preferredFont(forTextStyle: .subheadline)
        noticeBody.adjustsFontForContentSizeCategory = true
        noticeBody.textColor = .secondaryLabel
        noticeBody.numberOfLines = 0
        let noticeText = UIStackView(arrangedSubviews: [noticeTitle, noticeBody])
        noticeText.axis = .vertical
        noticeText.spacing = 4
        noticeText.layoutMargins = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        noticeText.isLayoutMarginsRelativeArrangement = true
        notice.addArrangedSubview(noticeText)
        notice.isHidden = true

        let details = UIStackView(arrangedSubviews: [files, notice, destination])
        details.axis = .vertical
        details.spacing = 16
        details.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.addSubview(details)

        bar.progressTintColor = PortholeColors.accentUIColor
        bar.trackTintColor = .tertiarySystemFill
        bar.accessibilityLabel = "Transfer progress"
        bar.isHidden = true
        configureButton("Send", enabled: false)
        button.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        let body = UIStackView(arrangedSubviews: [header, scroll, bar, button])
        body.axis = .vertical
        body.spacing = 16
        body.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(body)
        // The grab handle and the header row move the card.
        for handle in [grabber, header] as [UIView] {
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragCard(_:))))
        }
        let top = card.topAnchor.constraint(equalTo: view.topAnchor)
        cardTop = top
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            top,
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            grabber.topAnchor.constraint(equalTo: card.topAnchor),
            grabber.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            grabber.widthAnchor.constraint(equalToConstant: 60),
            grabber.heightAnchor.constraint(equalToConstant: 44),
            handle.centerXAnchor.constraint(equalTo: grabber.centerXAnchor),
            handle.centerYAnchor.constraint(equalTo: grabber.centerYAnchor),
            handle.widthAnchor.constraint(equalToConstant: 36),
            handle.heightAnchor.constraint(equalToConstant: 5),
            body.topAnchor.constraint(equalTo: grabber.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            body.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
            details.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            details.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            details.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            details.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 54),
        ])
    }

    /// iOS hosts the extension in its own sheet, and since iOS 26 the views
    /// above ours paint that sheet opaque. Clearing every one of them lets the
    /// sharing app show above the card.
    private func clearHostBackground() {
        var host: UIView? = view
        while let current = host {
            current.backgroundColor = .clear
            current.isOpaque = false
            host = current.superview
        }
        view.window?.backgroundColor = .clear
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        clearHostBackground()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        clearHostBackground()
        guard !started else { return }
        started = true
        UIView.animate(withDuration: 0.25) { self.dim.alpha = 1 }
        guard TrustedPeerStore.available else {
            status.text = "This installation can’t access shared transfer storage."
            finished = true
            configureButton("Done", enabled: true)
            return
        }
        destinations = TrustedPeerStore.shareDestinations()
        guard let first = destinations.first else {
            status.text = TrustedPeerStore.load() == nil ? "Pair a PC in Porthole first."
                : "Open Porthole once to finish setting up Share for this PC."
            finished = true
            configureButton("Done", enabled: true)
            return
        }
        if let intent = extensionContext?.intent as? INSendMessageIntent {
            guard let pc = destinations.first(where: {
                ShareRecipientSuggestions.identifier(for: $0.peer) == intent.conversationIdentifier
            }) else {
                destinationLabel.text = "Choose a PC"
                status.text = "Choose a saved PC to continue."
                configureButton("Send", enabled: false)
                updateDestinationMenu()
                return
            }
            review(for: pc)
        } else {
            review(for: first)
        }
    }

    private func destinationName(_ pc: SavedPC) -> String {
        SavedPCRegistry(pcs: destinations).displayName(of: pc)
    }

    /// Show the chooser for a stale suggestion even when only one PC is saved.
    private func updateDestinationMenu() {
        destinationButton.isHidden = destinations.count < 2 && chosen != nil
        destinationButton.isEnabled = !sendAttempted && !sendingNow && !finished && !handingOff
        destinationButton.menu = UIMenu(title: "Send to", children: destinations.map { pc in
            UIAction(title: destinationName(pc), subtitle: pc.host,
                     state: pc.id == chosen?.id ? .on : .off) { [weak self] _ in self?.changeDestination(to: pc) }
        })
    }

    /// Another PC: the files are reviewed again, as a new send to that PC.
    private func changeDestination(to pc: SavedPC) {
        guard pc.id != chosen?.id, !sendAttempted, !sendingNow, !finished, !handingOff, !closing else { return }
        transfer?.discard()
        transfer = nil
        fileStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        marks = []
        readyToSend = false
        notice.isHidden = true
        bar.isHidden = true
        statusDot.isHidden = true
        configureButton("Send", enabled: false)
        review(for: pc)
    }

    private func review(for pc: SavedPC) {
        chosen = pc
        let name = destinationName(pc)
        destinationLabel.text = name
        titleLabel.text = "Send to \(name)"
        updateDestinationMenu()
        status.text = "Preparing selected files for \(name)…"
        let token = UUID()
        reviewToken = token
        let transfer = ShareTransfer(peer: pc.peer, onFiles: { [weak self] files in
                                         guard let self, self.reviewToken == token else { return }
                                         self.presentFiles(files)
                                     },
                                     onStatus: { [weak self] text, progress, announce in
                                         guard let self, self.reviewToken == token else { return }
                                         self.updateStatus(text, progress: progress, announce: announce)
                                     },
                                     onSaved: { [weak self] index in
                                         guard let self, self.reviewToken == token, !self.closing,
                                               self.marks.indices.contains(index) else { return }
                                         self.marks[index].isHidden = false
                                     }, onAction: { [weak self] title, retry in
                                         guard let self, self.reviewToken == token, !self.closing else { return }
                                         self.sendingNow = false
                                         self.isModalInPresentation = false
                                         self.readyToSend = retry
                                         self.finished = !retry
                                         self.statusDot.isHidden = title != "Done"
                                         self.configureButton(title, enabled: true)
                                         self.updateDestinationMenu()
                                     })
        transfer.onHandoff = { [weak self] handoffs, prepared in
            guard let self, self.reviewToken == token else { return }
            self.presentHandoff(handoffs, prepared: prepared)
        }
        self.transfer = transfer
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        transfer.prepare(providers)
    }

    private func configureButton(_ title: String, enabled: Bool, secondary: Bool = false) {
        // The prominent system glass style is available on iOS 26. A filled
        // capsule provides the same hierarchy on the deployment target.
        var configuration = secondary ? UIButton.Configuration.gray() : UIButton.Configuration.filled()
        #if compiler(>=6.2)
        if #available(iOS 26, *) { configuration = secondary ? .glass() : .prominentGlass() }
        #endif
        configuration.cornerStyle = .capsule
        configuration.buttonSize = .large
        configuration.title = title
        if !secondary {
            configuration.baseBackgroundColor = PortholeColors.primaryUIColor
            configuration.baseForegroundColor = PortholeColors.onPrimaryUIColor
        } else {
            configuration.baseForegroundColor = .systemRed
        }
        configuration.titleTextAttributesTransformer = .init { attributes in
            var output = attributes
            output.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
            return output
        }
        button.configuration = configuration
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.isEnabled = enabled
    }

    @objc private func sendTapped() {
        if finished { close(); return }
        if sendingNow {
            confirmCancelSending()
            return
        }
        if handingOff {
            button.isEnabled = false
            transfer?.handOff { [weak self] in self?.close() }
            return
        }
        guard readyToSend else { return }
        beginSending()
    }

    private func beginSending() {
        readyToSend = false
        sendingNow = true
        sendAttempted = true
        isModalInPresentation = true
        configureButton("Cancel sending", enabled: true, secondary: true)
        updateDestinationMenu()
        transfer?.send()
    }

    private func confirmCancelSending() {
        guard button.isEnabled, presentedViewController == nil else { return }
        let sheet = UIAlertController(title: "Cancel sending?",
                                      message: "Files already saved on the PC stay there. Unfinished copies are deleted.",
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Cancel Sending", style: .destructive) { [weak self] _ in
            guard let self, self.sendingNow else { return }
            self.button.isEnabled = false
            self.transfer?.stopSending()
        })
        sheet.addAction(UIAlertAction(title: "Keep Sending", style: .cancel))
        sheet.popoverPresentationController?.sourceView = button
        sheet.popoverPresentationController?.sourceRect = button.bounds
        present(sheet, animated: true)
    }

    @objc private func close() {
        guard !closing else { return }
        if sendingNow {
            confirmCancelSending()
            return
        }
        closing = true
        transfer?.cancel()
        cardTop?.constant = view.bounds.height
        UIView.animate(withDuration: 0.25, animations: {
            self.dim.alpha = 0
            self.view.layoutIfNeeded()
        }, completion: { _ in
            self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        })
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    private func presentFiles(_ items: [ShareTransfer.Item]) {
        guard !closing else { return }
        for (index, item) in items.enumerated() {
            let tile = thumbnail(for: item.name, url: item.url, activityID: item.id)
            let name = UILabel()
            name.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium))
            name.adjustsFontForContentSizeCategory = true
            name.lineBreakMode = .byTruncatingMiddle
            name.text = item.name
            let size = UILabel()
            size.font = .preferredFont(forTextStyle: .footnote)
            size.adjustsFontForContentSizeCategory = true
            size.textColor = .secondaryLabel
            size.text = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
            let labels = UIStackView(arrangedSubviews: [name, size])
            labels.axis = .vertical
            labels.spacing = 1
            let mark = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
            mark.tintColor = PortholeColors.accentUIColor
            mark.isHidden = true
            mark.isAccessibilityElement = true
            mark.accessibilityLabel = "Saved on PC"
            marks.append(mark)
            let row = UIStackView(arrangedSubviews: [tile, labels, mark])
            row.alignment = .center
            row.spacing = 12
            row.layoutMargins = UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
            row.isLayoutMarginsRelativeArrangement = true
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true
            mark.setContentHuggingPriority(.required, for: .horizontal)
            labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            fileStack.addArrangedSubview(row)
            if index < items.count - 1 {
                let rule = UIView()
                rule.backgroundColor = .separator
                rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
                let inset = UIStackView(arrangedSubviews: [rule])
                inset.layoutMargins = UIEdgeInsets(top: 0, left: 14, bottom: 0, right: 0)
                inset.isLayoutMarginsRelativeArrangement = true
                fileStack.addArrangedSubview(inset)
            }
        }
        let total = ByteCountFormatter.string(fromByteCount: items.reduce(0) { $0 + $1.bytes }, countStyle: .file)
        status.text = items.count == 1 ? "1 file · \(total)" : "\(items.count) files · \(total)"
        readyToSend = true
        reviewedCount = items.count
        configureButton("Send to \(chosen.map { destinationName($0) } ?? "PC")", enabled: true)
        updateDestinationMenu()
    }

    /// iOS's thumbnail for the item, over Porthole's file-type tile until
    /// (and unless) iOS has one.
    private func thumbnail(for name: String, url: URL?, image known: UIImage? = nil, activityID: UUID? = nil) -> UIView {
        let tile = FileTile(fileExtension: (name as NSString).pathExtension)
        let holder = UIView()
        holder.isAccessibilityElement = false
        holder.translatesAutoresizingMaskIntoConstraints = false
        let image = UIImageView()
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.layer.cornerRadius = 8
        image.layer.cornerCurve = .continuous
        image.isHidden = true
        image.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(tile)
        holder.addSubview(image)
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: 44),
            holder.heightAnchor.constraint(equalToConstant: 44),
            tile.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            tile.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            image.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            image.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            image.topAnchor.constraint(equalTo: holder.topAnchor),
            image.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
        ])
        if let known {
            image.image = known
            image.isHidden = false
            tile.isHidden = true
        } else if let url {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 44, height: 44),
                                                       scale: UIScreen.main.scale, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                guard let picture = representation?.uiImage else { return }
                if let activityID { ActivityThumbs.store(picture, meta: nil, for: activityID) }
                DispatchQueue.main.async {
                    image.image = picture
                    image.isHidden = false
                    tile.isHidden = true
                }
            }
        }
        return holder
    }

    private func presentHandoff(_ items: [ShareTransfer.Handoff], prepared: Int) {
        guard !closing else { return }
        for (index, item) in items.enumerated() {
            let name = UILabel()
            name.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium))
            name.adjustsFontForContentSizeCategory = true
            name.lineBreakMode = .byTruncatingMiddle
            name.text = item.name
            let size = UILabel()
            size.font = .preferredFont(forTextStyle: .footnote)
            size.adjustsFontForContentSizeCategory = true
            size.textColor = .secondaryLabel
            size.text = item.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            size.isHidden = item.bytes == nil
            let labels = UIStackView(arrangedSubviews: [name, size])
            labels.axis = .vertical
            labels.spacing = 1
            let row = UIStackView(arrangedSubviews: [thumbnail(for: item.name, url: nil, image: item.thumbnail), labels])
            row.alignment = .center
            row.spacing = 12
            row.layoutMargins = UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
            row.isLayoutMarginsRelativeArrangement = true
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 62).isActive = true
            fileStack.addArrangedSubview(row)
            if index < items.count - 1 {
                let rule = UIView()
                rule.backgroundColor = .separator
                rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
                let inset = UIStackView(arrangedSubviews: [rule])
                inset.layoutMargins = UIEdgeInsets(top: 0, left: 14, bottom: 0, right: 0)
                inset.isLayoutMarginsRelativeArrangement = true
                fileStack.addArrangedSubview(inset)
            }
        }
        noticeTitle.text = items.count == 1 ? "Select this item again in Porthole" : "Select these items again in Porthole"
        noticeBody.text = prepared > 0
            ? "Porthole will keep the \(prepared) prepared items for \(chosen?.name ?? "this PC") so you can review them there."
            : "Open Porthole and use Send to choose these items again."
        notice.isHidden = false
        status.text = "Paired PC"
        handingOff = true
        configureButton("Save for Porthole", enabled: true)
        UIAccessibility.post(notification: .announcement, argument: noticeTitle.text)
    }

    private func updateStatus(_ text: String, progress: Double?, announce: Bool) {
        guard !closing else { return }
        status.text = text
        if let progress {
            bar.isHidden = false
            bar.setProgress(Float(progress), animated: true)
            bar.accessibilityValue = "\(Int(progress * 100)) percent"
        }
        if announce { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}

/// Serial ownership keeps file-provider and socket work independent of UIKit's main actor.
private final class ShareTransfer {
    struct Item {
        let url: URL
        let name: String
        let bytes: Int64
        let digest: String
        var id = UUID()
        var generatedName = false
        var source: TransferSource = .staged
        var sourceIdentity: TransferFileIdentity? = nil
        var ticket: String { id.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    }

    /// An item its provider could not prepare in the Share extension.
    struct Handoff {
        let name: String
        let bytes: Int64?
        var thumbnail: UIImage? = nil
    }

    /// iOS's thumbnail for a file that is about to go away (waits briefly).
    fileprivate static func quickThumbnail(_ url: URL) -> UIImage? {
        let done = DispatchSemaphore(value: 0)
        var picture: UIImage?
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 120, height: 120), scale: 2,
                                                   representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            picture = representation?.uiImage
            done.signal()
        }
        _ = done.wait(timeout: .now() + 3)
        return picture
    }

    private enum Outcome { case item(Item), handoff(Handoff) }

    private enum ShareError: LocalizedError {
        case noSpace
        var errorDescription: String? { "There isn’t enough space on this iPhone to send this file from here." }
    }

    private let peer: TrustedPeer
    private let onFiles: @MainActor ([Item]) -> Void
    private let onStatus: @MainActor (String, Double?, Bool) -> Void
    private let onSaved: @MainActor (Int) -> Void
    private let onAction: @MainActor (String, Bool) -> Void
    var onHandoff: (@MainActor ([Handoff], Int) -> Void)?
    private var handoffs: [Handoff] = []
    /// Files app originals read in place, kept open while the sheet is.
    private var scopedURLs: [URL] = []
    private let queue = DispatchQueue(label: "porthole.share")
    private let preparation = Preparation()
    private var connection: NWConnection?
    private var savedPCSearch: SavedPCConnection?
    private var deadline: DispatchWorkItem?
    private var activeHandle: FileHandle?
    private var openedFileIdentity: TransferFileIdentity?
    /// Version 4: the checksum of the file being sent, taken as it goes.
    private var bodyHash: SHA256?
    private var files: [Item] = []
    private var acknowledged = Set<Int>()
    private var batch: [Int] = []
    private var journalBatch: OutboundTransferJournal.Batch?
    private var manifest: OutboundTransferManifest?
    private var buffer = Data()
    private var stopped = false
    private var sendStarted = false
    private var awaitingReceipt = false
    private var protocolVersion: Int?
    private var lastProgressAt = DispatchTime.now()
    private var awayWait: DispatchSemaphore?

    init(peer: TrustedPeer, onFiles: @escaping @MainActor ([Item]) -> Void,
         onStatus: @escaping @MainActor (String, Double?, Bool) -> Void,
         onSaved: @escaping @MainActor (Int) -> Void, onAction: @escaping @MainActor (String, Bool) -> Void) {
        self.peer = peer
        self.onFiles = onFiles
        self.onStatus = onStatus
        self.onSaved = onSaved
        self.onAction = onAction
    }

    func prepare(_ providers: [NSItemProvider]) {
        queue.async { self.collect(providers) }
    }

    func send() {
        queue.async {
            guard !self.stopped, self.connection == nil, self.savedPCSearch == nil else { return }
            guard !self.files.contains(where: { $0.bytes > TransferStaging.desktopFileBytes }) else {
                self.fail(TransferStaging.Failure.desktopFileLimit.localizedDescription, retry: false)
                return
            }
            // The PC these files were reviewed for, with the same pinned certificate.
            guard let destination = TrustedPeerStore.uploadDestination(matching: self.peer) else {
                self.fail("\(self.peer.name) is no longer a saved PC on this iPhone. Close Share and choose another PC.",
                          retry: false)
                return
            }
            let version = self.protocolVersion ?? destination.receiveVersion
            guard destination.receiveVersion >= version else {
                self.fail("Update Porthole on the PC to resume this transfer.")
                return
            }
            guard let batch = self.journalBatch, var manifest = self.manifest else {
                self.fail("Couldn’t locate the prepared files.", retry: false)
                return
            }
            self.sendStarted = true
            manifest.version = version
            if manifest.authorizedAt == nil { manifest.authorizedAt = Date() }
            do { try batch.save(manifest) }
            catch { self.fail("Unable to save the transfer state on this iPhone."); return }
            self.manifest = manifest
            self.protocolVersion = version
            self.connect(to: destination, version: version)
        }
    }

    /// Another PC was chosen before sending: this review and its prepared copies go.
    func discard() {
        preparation.cancel()
        queue.async {
            try? self.journalBatch?.discard()
            self.journalBatch = nil
            self.stop()
        }
    }

    /// Closing mid-send keeps what's left for Porthole: iOS gives a Share
    /// Sheet no time once it closes, so Porthole continues it (with its
    /// progress on the Lock Screen) when the person taps the notice.
    func cancel() {
        preparation.cancel()
        queue.async {
            let sending = self.connection != nil && !self.stopped && (self.manifest?.pendingCount ?? 0) > 0
            let reference = self.noticeReference
            if !self.sendStarted {
                try? self.journalBatch?.discard()
                self.journalBatch = nil
            }
            self.stop()
            if sending, let reference { Self.postPaused(reference) }
        }
    }

    private var noticeReference: OutboundTransferReference? {
        guard let manifest, manifest.authorizedAt != nil, manifest.pendingCount > 0 else { return nil }
        return OutboundTransferReference(batchID: manifest.id, destination: manifest.destination)
    }

    private static func postPaused(_ reference: OutboundTransferReference) {
        guard FileNotificationPreference.allowsShareNotification() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Sending paused"
        content.body = "Open Porthole to review the remaining files."
        content.sound = .default
        content.userInfo = reference.notification.merging(["porthole.send": "resume"]) { _, action in action }
        content.threadIdentifier = "porthole.send"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "porthole.send.resume",
                                                                    content: content, trigger: nil))
    }

    /// Open while the person is in another app: it keeps sending for as long
    /// as iOS lets it. If iOS stops it, the notice says how to continue in
    /// Porthole, from where it stopped.
    func hostLeft() {
        queue.async {
            guard self.connection != nil || self.savedPCSearch != nil,
                  !self.stopped, self.awayWait == nil else { return }
            let wait = DispatchSemaphore(value: 0)
            self.awayWait = wait
            DiagnosticLog.note("share sheet: the person left mid-send; asking iOS for time")
            ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending files to the PC") { expired in
                if expired {
                    self.queue.sync {
                        guard self.awayWait === wait, !self.stopped, let reference = self.noticeReference else { return }
                        DiagnosticLog.note("share sheet: iOS ended background time; pausing the send")
                        // Release Share's batch lock before Porthole can open the notice.
                        self.fail("Sending paused. Open Porthole to continue.", retry: false)
                        Self.postPaused(reference)
                    }
                    return
                }
                _ = wait.wait(timeout: .now() + 600)
            }
        }
    }

    /// Back in the Share Sheet: the background wait ends.
    func hostReturned() {
        queue.async { self.endAway() }
    }

    private func endAway() {
        awayWait?.signal()
        awayWait = nil
    }

    private func updateStatus(_ text: String, progress: Double? = nil, announce: Bool = false) {
        DispatchQueue.main.async { self.onStatus(text, progress, announce) }
    }

    private func collect(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty, providers.count <= TransferStaging.maxItems else {
            fail("Choose between 1 and 500 files to share.", retry: false); return
        }
        guard let journal = OutboundTransferJournal.shared() else {
            fail("Couldn’t open shared transfer storage.", retry: false); return
        }
        do {
            let batch = try journal.makeBatch(for: peer)
            journalBatch = batch
            collect(providers, at: 0, in: batch.folder, remaining: TransferStaging.maxBatchBytes)
        } catch {
            fail("Unable to prepare file storage: \(error.localizedDescription)", retry: false)
        }
    }

    private func collect(_ providers: [NSItemProvider], at index: Int, in directory: URL, remaining: Int64) {
        guard !stopped, !preparation.cancelled else { return }
        guard let batch = journalBatch else {
            fail("Couldn’t keep the prepared files.", retry: false); return
        }
        guard index < providers.count else {
            if files.isEmpty {
                let unavailable = handoffs
                DispatchQueue.main.async { self.onHandoff?(unavailable, 0) }
                return
            }
            let originals = files
            let manifest = OutboundTransferManifest(id: batch.id, destination: peer.remembered,
                                                    files: files.map { item in
                .init(id: item.id, name: item.name, bytes: item.bytes, digest: item.digest,
                      sent: false, generatedName: item.generatedName,
                      source: item.source.isStaged ? nil : item.source, sourceIdentity: item.sourceIdentity)
            })
            do {
                let reviewed = try batch.saveSelection(manifest, version: peer.receiveVersion)
                files = reviewed.files.enumerated().map { index, file in
                    // An original is read from where it is; a copy from this batch.
                    let url = file.isStaged ? batch.itemURL(named: file.name, index: index) : originals[index].url
                    return Item(url: url, name: file.name, bytes: file.bytes, digest: file.digest, id: file.id,
                                generatedName: file.generatedName == true, source: file.source ?? .staged,
                                sourceIdentity: file.sourceIdentity)
                }
                self.manifest = reviewed
                protocolVersion = reviewed.version
            }
            catch { fail("Couldn’t save the transfer for retry.", retry: false); return }
            let staged = files
            let unavailable = handoffs
            DispatchQueue.main.async {
                if unavailable.isEmpty { self.onFiles(staged) }
                else { self.onHandoff?(unavailable, staged.count) }
            }
            return
        }
        let provider = providers[index]
        guard let type = Self.originalType(of: provider) else {
            handoffs.append(Handoff(name: provider.suggestedName ?? "Item \(index + 1)", bytes: nil))
            collect(providers, at: index + 1, in: directory, remaining: remaining)
            return
        }
        let itemDirectory = directory.appendingPathComponent(String(files.count), isDirectory: true)
        do { try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: true) }
        catch { fail(error.localizedDescription, retry: false); return }
        let token = preparation.beginItem()
        let activity = ActivityClock()
        updateStatus("Preparing file \(index + 1) of \(providers.count)…")
        // Prepared inside the provider callback: a temporary item expires
        // when the callback returns.
        let finish: (Result<Outcome, Error>) -> Void = { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped, !self.preparation.isCancelled(token) else { return }
                self.preparation.finishItem(token)
                switch result {
                case .success(.item(let item)):
                    self.files.append(item)
                    self.collect(providers, at: index + 1, in: directory,
                                 remaining: remaining - (item.source.isStaged ? item.bytes : 0))
                case .success(.handoff(let handoff)):
                    self.handoffs.append(handoff)
                    self.collect(providers, at: index + 1, in: directory, remaining: remaining)
                case .failure(let error):
                    DiagnosticLog.note("share: unable to prepare one selected item (\(error.localizedDescription))")
                    self.handoffs.append(Handoff(name: provider.suggestedName ?? "Item \(index + 1)", bytes: nil))
                    self.collect(providers, at: index + 1, in: directory, remaining: remaining)
                }
            }
        }
        let progress: Progress
        if provider.hasRepresentationConforming(toTypeIdentifier: type.identifier, fileOptions: [.openInPlace]) {
            progress = provider.loadInPlaceFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, inPlace, error in
                guard let self, !self.preparation.isCancelled(token) else { return }
                finish(self.load(url, inPlace: inPlace, error: error, provider: provider, type: type, index: index,
                                 directory: itemDirectory, remaining: remaining, batch: batch, token: token,
                                 activity: activity))
            }
        } else {
            progress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
                guard let self, !self.preparation.isCancelled(token) else { return }
                finish(self.load(url, inPlace: false, error: error, provider: provider, type: type, index: index,
                                 directory: itemDirectory, remaining: remaining, batch: batch, token: token,
                                 activity: activity))
            }
        }
        preparation.install(progress, for: token)
        watchPreparation(token, progress: progress, activity: activity, seen: progress.completedUnitCount)
    }

    /// One item, as the provider handed it over:
    /// - a Files original is sent from where it is, nothing copied;
    /// - anything else is copied, if the copy leaves room on the iPhone;
    /// - a photo or video that doesn't fit (or that iOS couldn't hand over)
    ///   goes to Porthole, which sends it from the Photo Library.
    private func load(_ url: URL?, inPlace: Bool, error providerError: Error?, provider: NSItemProvider, type: UTType,
                      index: Int, directory: URL, remaining: Int64, batch: OutboundTransferJournal.Batch,
                      token: UUID, activity: ActivityClock) -> Result<Outcome, Error> {
        let media = type.conforms(to: .movie) || type.conforms(to: .image)
        guard let url else {
            guard media else { return .failure(providerError ?? CocoaError(.fileReadNoSuchFile)) }
            let base = provider.suggestedName ?? "Item \(index + 1)"
            let ext = type.preferredFilenameExtension.map { ".\($0)" } ?? ""
            let name = (base as NSString).pathExtension.isEmpty ? base + ext : base
            return .success(.handoff(Handoff(name: name, bytes: nil)))
        }
        return Result {
            let (name, generated) = Self.wireName(provider.suggestedName, url: url, type: type, index: index)
            let cancelled = { () -> Bool in
                activity.touch() // called for each chunk read
                return self.preparation.isCancelled(token) || batch.isRevoked
            }
            if inPlace {
                let scoped = url.startAccessingSecurityScopedResource()
                if let bookmark = try? url.bookmarkData() {
                    if scoped {
                        queue.async {
                            if self.stopped || self.preparation.isCancelled(token) { url.stopAccessingSecurityScopedResource() }
                            else { self.scopedURLs.append(url) }
                        }
                    }
                    let reader = try FileBodyReader(url: url)
                    defer { reader.close() }
                    let identity = try reader.identity()
                    // A PC that takes the checksum after the file needs only
                    // the size now: sending starts at once.
                    if peer.receiveVersion >= 4, let bytes = Self.localSize(of: url), bytes > 0, identity.bytes == bytes {
                        return .item(Item(url: url, name: name, bytes: bytes, digest: "", generatedName: generated,
                                          source: .file(bookmark: bookmark), sourceIdentity: identity))
                    }
                    let measured = try TransferMeasure.measure(reader, cancelled: cancelled)
                    guard try reader.identity().matches(expectedBytes: measured.bytes, reviewed: identity) else {
                        throw TransferStaging.Failure.changed
                    }
                    return .item(Item(url: url, name: name, bytes: measured.bytes, digest: measured.digest,
                                      generatedName: generated, source: .file(bookmark: bookmark), sourceIdentity: identity))
                }
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            // A PC that takes the checksum after the file: iOS's copy is taken
            // over as it is (no second copy, no reading through first).
            if !inPlace, peer.receiveVersion >= 4,
               let bytes = try? TransferMeasure.takeOver(url, to: directory.appendingPathComponent(name)) {
                // Counted as Porthole's own copy, as a copy made here would be.
                do { try batch.reserve(bytes) }
                catch {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                    throw error
                }
                return .item(Item(url: directory.appendingPathComponent(name), name: name, bytes: bytes, digest: "",
                                  generatedName: generated))
            }
            let scopedCopy = inPlace && url.startAccessingSecurityScopedResource()
            defer { if scopedCopy { url.stopAccessingSecurityScopedResource() } }
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            if let free = TransferMeasure.freeSpace(at: directory), free - size < TransferMeasure.keepFree {
                if media { return .handoff(Handoff(name: name, bytes: size, thumbnail: Self.quickThumbnail(url))) }
                throw ShareError.noSpace
            }
            let target = directory.appendingPathComponent(name)
            let snapshot = try TransferStaging.snapshot(url, to: target, remaining: remaining, reserve: batch.reserve,
                                                        cancelled: cancelled)
            return .item(Item(url: target, name: name, bytes: snapshot.bytes, digest: snapshot.digest,
                              generatedName: generated))
        }
    }

    /// The size of a file already on this iPhone (not one still in iCloud).
    private static func localSize(of url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { return nil }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current { return nil }
        return Int64(size)
    }

    /// Keep the exact prepared batch and name any items that need re-selection.
    func handOff(then done: @escaping @MainActor () -> Void) {
        queue.async {
            let items = self.handoffs
            guard let container = PortholeAppGroup.containerURL, !items.isEmpty,
                  TrustedPeerStore.uploadDestination(matching: self.peer) != nil else {
                self.fail("Couldn’t prepare these items. Open Porthole to send them.", retry: false)
                return
            }
            let record = ShareHandoff(id: UUID(), date: Date(),
                                      destination: self.peer.remembered, batchID: self.manifest?.id,
                                      items: items.map { ShareHandoff.Item(name: $0.name, bytes: $0.bytes) })
            do { try ShareHandoff.save(record, in: container) }
            catch {
                self.fail("Couldn’t prepare these items. Open Porthole to send them.", retry: false)
                return
            }
            if FileNotificationPreference.allowsShareNotification(in: container) {
                let content = UNMutableNotificationContent()
                content.title = "Review shared selection"
                content.body = "Open Porthole to review what was prepared."
                content.sound = .default
                content.userInfo = ["porthole.send": "handoff", "porthole.send.handoffID": record.id.uuidString]
                content.threadIdentifier = "porthole.send"
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "porthole.send.handoff",
                                                                            content: content, trigger: nil))
            }
            self.stop()
            DispatchQueue.main.async { done() }
        }
    }

    /// Gives up on an item only when nothing has moved for two minutes: a
    /// large file takes as long as it takes to copy or download.
    private func watchPreparation(_ token: UUID, progress: Progress, activity: ActivityClock, seen: Int64) {
        queue.asyncAfter(deadline: .now() + 120) { [weak self] in
            guard let self, !self.stopped, !self.preparation.isCancelled(token) else { return }
            let now = progress.completedUnitCount
            if now != seen || activity.idleSeconds < 120 {
                self.watchPreparation(token, progress: progress, activity: activity, seen: now)
                return
            }
            self.fail("A selected file stopped preparing. Open the file in its app and try sharing again.", retry: false)
        }
    }

    private final class ActivityClock {
        private let lock = NSLock()
        private var last = Date()
        func touch() { lock.lock(); last = Date(); lock.unlock() }
        var idleSeconds: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return Date().timeIntervalSince(last)
        }
    }

    private static func originalType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        return types.first { $0.conforms(to: .movie) || $0.conforms(to: .image) }
            ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
    }

    private static func wireName(_ suggested: String?, url: URL, type: UTType, index: Int) -> (String, Bool) {
        let ext = url.pathExtension.isEmpty ? type.preferredFilenameExtension ?? "dat" : url.pathExtension
        var base = suggested ?? url.deletingPathExtension().lastPathComponent
        if (base as NSString).pathExtension.lowercased() == ext.lowercased() {
            base = (base as NSString).deletingPathExtension
        }
        let generated = UUID(uuidString: base) != nil
        if generated {
            let stamp = DateFormatter()
            stamp.locale = Locale(identifier: "en_US_POSIX")
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            base = "File-\(stamp.string(from: Date()))-\(index + 1)"
        }
        return (TransferFileName.make("\(base).\(ext)", index: index), generated)
    }

    private func connect(to peer: TrustedPeer, version: Int) {
        batch = files.indices.filter { !acknowledged.contains($0) }
        if batch.isEmpty { sent(sessionClosed: true); return }
        let search = SavedPCConnection(peer: peer, port: 47733, queue: queue,
                                       otherHosts: SavedPCConnection.otherHosts(for: peer))
        savedPCSearch = search
        updateStatus("Finding \(peer.name) on Wi-Fi…")
        search.start { [weak self] result in
            guard let self, !self.stopped else { return }
            self.savedPCSearch = nil
            switch result {
            case .success(let destination):
                self.sendBatch(to: destination.peer, on: destination.link, version: version)
            case .failure(.localNetworkDenied):
                self.fail("Allow Porthole in Settings › Privacy & Security › Local Network.")
            case .failure(.unavailable):
                self.fail("Could not reach \(peer.name). Keep Porthole running on the PC and connect both devices to the same Wi-Fi network.")
            }
        }
    }

    private func sendBatch(to peer: TrustedPeer, on link: NWConnection, version: Int) {
        connection = link
        buffer = Data()
        armTimeout(link)
        link.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link, self.connection === link else { return }
            switch state {
            case .failed, .cancelled:
                self.fail("The secure connection to \(peer.name) ended.")
            default:
                break
            }
        }
        TrustedPeerTransport.authenticate(connection: link, peer: peer) { authorized in
            self.queue.async {
                guard self.connection === link else { return }
                guard authorized else {
                    self.fail("\(peer.name) didn’t accept this iPhone. Open Porthole on both devices and try again.")
                    return
                }
                guard TrustedPeerStore.uploadDestination(matching: peer) != nil else {
                    self.fail("\(peer.name) was forgotten on this iPhone before the transfer started.", retry: false)
                    return
                }
                self.write(Data("PSHR \(version) \(self.batch.count)\n".utf8), on: link) {
                    self.sendFile(at: 0, on: link)
                }
            }
        }
    }

    private func sendFile(at cursor: Int, on link: NWConnection) {
        guard connection === link else { return }
        guard TrustedPeerStore.uploadDestination(matching: peer) != nil else {
            fail("\(peer.name) was forgotten on this iPhone. Choose another PC to send the rest.", retry: false)
            return
        }
        guard cursor < batch.count else {
            write(Data("DONE\n".utf8), on: link) {
                self.readLine(on: link) { response in
                    if response == "BYE" { self.sent(sessionClosed: true) }
                    else { self.fail("The PC did not confirm the transfer session.") }
                }
            }
            return
        }
        let item = files[batch[cursor]]
        do {
            let handle = try FileHandle(forReadingFrom: item.url)
            let identity = try TransferFileIdentity(handle)
            guard identity.matches(expectedBytes: item.bytes, reviewed: item.sourceIdentity) else {
                throw TransferStaging.Failure.changed
            }
            activeHandle = handle
            openedFileIdentity = identity
        } catch { fail("\(item.name): \(error.localizedDescription)"); return }
        bodyHash = protocolVersion == 4 ? SHA256() : nil
        let header: String
        switch protocolVersion {
        case 4: header = "ITEM \(item.ticket) FILE \(item.bytes) \(item.name)\n"
        case 3: header = "ITEM \(item.ticket) \(item.digest) \(item.bytes) \(item.name)\n"
        case 2: header = "ITEM \(item.ticket) FILE \(item.bytes) \(item.name)\n"
        default: header = "FILE \(item.bytes) \(item.name)\n"
        }
        write(Data(header.utf8), on: link) {
            if (self.protocolVersion ?? 1) < 2 { self.pump(at: cursor, left: item.bytes, on: link); return }
            // Continuing a large file, the PC first checks what it kept.
            self.readLine(on: link, wait: TransferStaging.receiptWait(item.bytes)) { response in
                if response == "SAVED" { self.accept(cursor, on: link); return }
                if response == "CANCELLED" {
                    // Cancelled on the PC: it deleted what arrived; nothing continues it.
                    try? self.journalBatch?.discard()
                    self.fail("Canceled on \(self.peer.name). Items already sent stay there.", retry: false)
                    return
                }
                guard response.hasPrefix("OFFSET "), let offset = Int64(response.dropFirst(7)),
                      (0...item.bytes).contains(offset) else { self.fail("The PC could not resume \(item.name)."); return }
                if self.bodyHash != nil {
                    // The checksum covers the whole file: read again what the
                    // PC kept, without sending it.
                    self.hashKept(at: cursor, left: offset, on: link)
                    return
                }
                do { try self.activeHandle?.seek(toOffset: UInt64(offset)) }
                catch { self.fail("Unable to read \(item.name)."); return }
                self.pump(at: cursor, left: item.bytes - offset, on: link)
            }
        }
    }

    /// Reads what the PC already has into the checksum, a piece per turn.
    private func hashKept(at cursor: Int, left: Int64, on link: NWConnection, read: Int64 = 0) {
        guard connection === link else { return }
        let item = files[batch[cursor]]
        if left == 0 { pump(at: cursor, left: item.bytes - read, on: link); return }
        armTimeout(link, seconds: 60)
        do {
            let chunk = try autoreleasepool { try activeHandle?.read(upToCount: Int(min(left, 8 << 20))) }
            guard let chunk, !chunk.isEmpty else { fail("Unable to finish reading \(item.name)."); return }
            bodyHash?.update(data: chunk)
            queue.async {
                self.hashKept(at: cursor, left: left - Int64(chunk.count), on: link, read: read + Int64(chunk.count))
            }
        } catch { fail("Unable to read \(item.name).") }
    }

    private func pump(at cursor: Int, left: Int64, on link: NWConnection) {
        guard connection === link else { return }
        let item = files[batch[cursor]]
        if left == 0, let hash = bodyHash {
            // Version 4: the checksum follows the last byte.
            do {
                guard let handle = activeHandle, try handle.read(upToCount: 1)?.isEmpty ?? true,
                      try TransferFileIdentity(handle).matches(expectedBytes: item.bytes, reviewed: openedFileIdentity) else {
                    throw TransferStaging.Failure.changed
                }
            } catch {
                fail("\(item.name): \(error.localizedDescription)")
                return
            }
            bodyHash = nil
            try? activeHandle?.close(); activeHandle = nil
            awaitingReceipt = true
            let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
            write(Data("SUM \(hex)\n".utf8), on: link) { self.pump(at: cursor, left: 0, on: link) }
            return
        }
        if left == 0 {
            try? activeHandle?.close(); activeHandle = nil
            awaitingReceipt = true
            // The PC checks and saves the whole file before it answers.
            readLine(on: link, wait: TransferStaging.receiptWait(item.bytes)) { response in
                if response == "OK" { self.accept(cursor, on: link) }
                else { self.fail("The PC did not confirm saving \(item.name).") }
            }
            return
        }
        do {
            let chunk = try autoreleasepool { try activeHandle?.read(upToCount: Int(min(left, 1 << 20))) }
            guard let chunk, !chunk.isEmpty else {
                fail("Unable to finish reading \(item.name)."); return
            }
            if Int64(chunk.count) == left, bodyHash == nil { awaitingReceipt = true }
            bodyHash?.update(data: chunk)
            write(chunk, on: link) {
                let remaining = left - Int64(chunk.count)
                let now = DispatchTime.now()
                if now.uptimeNanoseconds - self.lastProgressAt.uptimeNanoseconds >= 150_000_000 {
                    self.lastProgressAt = now
                    // How far, in bytes: "54 MB of 4.2 GB · 1%".
                    let total = self.totalBytes
                    let done = self.savedBytes + item.bytes - remaining
                    let fraction = self.sendingFraction(bytes: done)
                    let sent = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                    let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    self.updateStatus("Sending · \(sent) of \(all) · \(Int(fraction * 100))%", progress: fraction)
                }
                self.pump(at: cursor, left: remaining, on: link)
            }
        } catch { fail("Unable to read \(item.name).") }
    }

    private var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    private var savedBytes: Int64 { acknowledged.reduce(0) { $0 + files[$1].bytes } }

    private func sendingFraction(bytes: Int64) -> Double {
        let total = totalBytes
        return total > 0 ? min(0.99, Double(bytes) / Double(total)) : 0
    }

    private func accept(_ cursor: Int, on link: NWConnection) {
        awaitingReceipt = false
        try? activeHandle?.close(); activeHandle = nil
        let index = batch[cursor]
        let item = files[index]
        guard let journal = ShareReceiptJournal.shared(), let batch = journalBatch, var manifest else {
            fail("The PC saved this file. The receipt couldn’t be recorded on this iPhone. Retry to confirm the transfer.")
            return
        }
        do {
            try journal.record(ShareReceipt(id: item.id, date: Date(), peerName: manifest.destination.name,
                                            name: item.name, bytes: item.bytes,
                                            pairingID: manifest.destination.stableID,
                                            pc: manifest.destination.fingerprint))
            ActivityThumbs.rememberSource(item.source, for: item.id)
            manifest.files[index].sent = true
            try batch.save(manifest)
        } catch {
            fail("The PC saved this file. The receipt couldn’t be recorded on this iPhone. Retry to confirm the transfer.")
            return
        }
        self.manifest = manifest
        acknowledged.insert(index)
        DispatchQueue.main.async { self.onSaved(index) }
        updateStatus("Saved \(item.name) on your PC.", progress: sendingFraction(bytes: savedBytes))
        let sent = manifest.files[index]
        if sent.isStaged {
            ActivityThumbs.captureStaged(id: item.id, at: item.url) { [weak self, weak link] in
                guard let self, let link else { return }
                self.queue.async {
                    guard self.connection === link else { return }
                    batch.discardSentCopy(sent, index: index)
                    self.sendFile(at: cursor + 1, on: link)
                }
            }
        } else {
            // The main app can regenerate an in-place thumbnail from its bookmark.
            sendFile(at: cursor + 1, on: link)
        }
    }

    private func write(_ data: Data, on link: NWConnection, then completion: @escaping () -> Void) {
        guard connection === link else { return }
        if TrustedPeerStore.isRevoked(peer) || journalBatch?.isRevoked == true {
            fail("This transfer was removed when its PC was forgotten.", retry: false)
            return
        }
        armTimeout(link)
        link.send(content: data, completion: .contentProcessed { [weak self, weak link] error in
            guard let self, let link, self.connection === link else { return }
            if error != nil { self.fail("The connection was interrupted during the transfer.") }
            else { completion() }
        })
    }

    private func readLine(on link: NWConnection, wait seconds: Double = 30, then completion: @escaping (String) -> Void) {
        armTimeout(link, seconds: seconds)
        readLineFragment(on: link, then: completion)
    }

    private func readLineFragment(on link: NWConnection, then completion: @escaping (String) -> Void) {
        guard connection === link else { return }
        if let newline = buffer.firstIndex(of: 10) {
            guard buffer.distance(from: buffer.startIndex, to: newline) <= 128,
                  let text = String(data: buffer.prefix(upTo: newline), encoding: .ascii) else { fail("Invalid PC response."); return }
            buffer.removeSubrange(buffer.startIndex...newline)
            completion(text)
            return
        }
        guard buffer.count <= 128 else { fail("Invalid PC response."); return }
        link.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self, weak link] data, _, complete, error in
            guard let self, let link, self.connection === link else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if (complete || error != nil) && !self.buffer.contains(10) { self.fail("The PC connection closed before confirmation.") }
            else { self.readLineFragment(on: link, then: completion) }
        }
    }

    private func armTimeout(_ link: NWConnection, seconds: Double = 30) {
        deadline?.cancel()
        let timer = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.connection === link else { return }
            self.fail("The PC stopped responding.")
        }
        deadline = timer
        queue.asyncAfter(deadline: .now() + seconds, execute: timer)
    }

    private func disconnect() {
        if connection != nil, (manifest?.pendingCount ?? 0) > 0 { journalBatch?.markInterrupted() }
        savedPCSearch?.cancel()
        savedPCSearch = nil
        deadline?.cancel(); deadline = nil
        let link = connection
        connection = nil
        link?.cancel()
        try? activeHandle?.close(); activeHandle = nil
        bodyHash = nil
        openedFileIdentity = nil
        buffer = Data()
    }

    /// The person cancelled. What the PC already saved stays sent; what
    /// arrived of the rest is deleted there, and nothing continues it.
    func stopSending() {
        queue.async {
            guard !self.stopped else { return }
            let unsent = self.files.indices.filter { !self.acknowledged.contains($0) }.map { self.files[$0].id }
            if let destination = TrustedPeerStore.uploadDestination(matching: self.peer),
               (self.protocolVersion ?? destination.receiveVersion) >= 4 {
                TransferDrop.send(unsent, to: destination)
            }
            try? self.journalBatch?.discard()
            self.fail("Sending canceled. Items already sent stay on \(self.peer.name).", retry: false)
        }
    }

    private func fail(_ text: String, retry: Bool = true) {
        guard !stopped else { return }
        endAway()
        if !files.isEmpty, acknowledged.count == files.count { sent(sessionClosed: false); return }
        let canRetry = retry && !files.isEmpty
        let uncertain = awaitingReceipt && (protocolVersion ?? 1) < 2
        awaitingReceipt = false
        disconnect()
        if !canRetry { stop() }
        let message = uncertain ? "\(text) The last file may have been saved. Check the PC before retrying." : text
        updateStatus(message, announce: true)
        DispatchQueue.main.async { self.onAction(canRetry ? "Retry remaining files" : "Close", canRetry) }
    }

    private func sent(sessionClosed: Bool) {
        ShareRecipientSuggestions.donate(to: peer)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["porthole.send.resume"])
        let destination = peer.name
        let count = files.count
        let result = sessionClosed ? "Saved \(count) \(count == 1 ? "file" : "files") on \(destination)."
            : "All files were saved on \(destination). The connection closed before the session confirmation."
        stop()
        updateStatus(result, progress: 1, announce: true)
        DispatchQueue.main.async { self.onAction("Done", false) }
    }

    private func stop() {
        stopped = true
        endAway()
        preparation.cancel()
        disconnect()
        scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        scopedURLs = []
        if (manifest?.pendingCount ?? 0) == 0 { try? journalBatch?.discard() }
        journalBatch = nil
        manifest = nil
    }

    private final class Preparation {
        private let lock = NSLock()
        private var token: UUID?
        private var progress: Progress?
        private var stopped = false

        var cancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped
        }

        func beginItem() -> UUID {
            lock.lock(); defer { lock.unlock() }
            let item = UUID()
            token = item
            return item
        }

        func install(_ task: Progress, for item: UUID) {
            lock.lock()
            let shouldCancel = stopped || token != item
            if !shouldCancel { progress = task }
            lock.unlock()
            if shouldCancel { task.cancel() }
        }

        func isCancelled(_ item: UUID) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped || token != item
        }

        func finishItem(_ item: UUID) {
            lock.lock(); defer { lock.unlock() }
            if token == item { token = nil; progress = nil }
        }

        func cancel() {
            lock.lock()
            stopped = true
            let task = progress
            progress = nil
            token = nil
            lock.unlock()
            task?.cancel()
        }
    }
}

//
//  ReaderViewController.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import AidokuRunner
import Nuke
import SafariServices
import SwiftUI
import UIKit

class ReaderViewController: BaseObservingViewController {
    enum Reader {
        case paged
        case scroll
        case text
    }

    let source: AidokuRunner.Source?
    let manga: AidokuRunner.Manga
    var chapter: AidokuRunner.Chapter
    private let darkensIncognitoBanner: Bool
    let isIncognitoSession: Bool
    private var incognitoHistorySessionRegistered = false
    var pages: [Page] = []
    var readingMode: ReadingMode = .rtl
    var defaultReadingMode: ReadingMode?
    private var tapZone: TapZone?
    private let temporaryPageStore = ReaderTemporaryPageStore()

    private var chapterList: [AidokuRunner.Chapter]
    private var chaptersToMark: [AidokuRunner.Chapter] = []
    private var chaptersToRemoveDownload: [AidokuRunner.Chapter] = [] {
        didSet {
            // ensure chapters queued for deletion are persistent, in case of app termination
            if chaptersToRemoveDownload.isEmpty {
                UserDefaults.standard.removeObject(forKey: "Data.chaptersToBeDeleted")
            } else {
                let data = try? JSONEncoder().encode(chaptersToRemoveDownload.map {
                    ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0.key)
                })
                UserDefaults.standard.set(data, forKey: "Data.chaptersToBeDeleted")
            }
        }
    }
    private var forceStartPage: Int?
    private var currentPage = 1
    private var currentPosition: Double?
    private var sessionReadPages: Set<Int> = []
    private var sessionStartDate: Date?
    private var sessionLastInteraction: Date?
    private weak var contentSwipeDismissGesture: UIGestureRecognizer?
    private weak var observedContentSwipeDismissGesture: UIGestureRecognizer?
    private weak var observedParallaxSwipeDismissGesture: UIGestureRecognizer?
    weak var openingTransitionSourceViewController: UIViewController?
    private weak var openingTransitionCornerMask: UIView?
    private var openingTransitionCornerMaskDisplayLink: CADisplayLink?
    private var openingTransitionCornerMaskFramesRemaining = 0
    private var openingTransitionCornerMaskGeneration = 0
    private var hasCompletedInitialAppearance = false
    private struct ScrubberThumbnailLoad {
        let id: UUID
        let task: Task<UIImage?, Never>
    }
    private var scrubberThumbnailLoads: [String: ScrubberThumbnailLoad] = [:]

    weak var reader: ReaderReaderDelegate?

    // Dictionary popup state
    private lazy var dictionaryCoordinator = ReaderDictionaryCoordinator(owner: self)
    private var _dictionaryLongPressSelection: Any?
    @available(iOS 18.0, *)
    private var dictionaryLongPressSelection: TextRecognizer.Result? {
        get { _dictionaryLongPressSelection as? TextRecognizer.Result }
        set { _dictionaryLongPressSelection = newValue }
    }
    private var isDictionaryOCRActiveForCurrentChapter: Bool {
        AppSettings.dictionary.isOCREnabled(language: chapter.language ?? source?.languages.first)
    }
    private var isDictionarySingleTapLookupActiveForCurrentChapter: Bool {
        AppSettings.dictionary.lookupGesture.get() == .singleTap && isDictionaryOCRActiveForCurrentChapter
    }
    private var isDictionaryLongPressLookupActiveForCurrentChapter: Bool {
        AppSettings.dictionary.lookupGesture.get() == .longPress && isDictionaryOCRActiveForCurrentChapter
    }

    private lazy var activityIndicator = UIActivityIndicatorView(style: .medium)
    private lazy var toolbarView = ReaderToolbarView()
    private lazy var openInSafariButton = UIBarButtonItem(
        image: UIImage(systemName: "safari"),
        style: .plain,
        target: self,
        action: #selector(openWebView)
    )
    private var toolbarViewWidthConstraint: NSLayoutConstraint?
    private lazy var readerToolbar = UIView()
    private var readerToolbarLeadingConstraint: NSLayoutConstraint?
    private var readerToolbarTrailingConstraint: NSLayoutConstraint?
    private var readerToolbarMinimumLeadingConstraint: NSLayoutConstraint?
    private var readerToolbarMaximumTrailingConstraint: NSLayoutConstraint?
    private var readerToolbarCenterConstraint: NSLayoutConstraint?
    private var readerToolbarWidthConstraint: NSLayoutConstraint?
    private var readerToolbarUsesCenteredLayout: Bool?
    private var readerToolbarHeightConstraint: NSLayoutConstraint?
    private var readerToolbarBottomConstraint: NSLayoutConstraint?
    private weak var readerToolbarHost: UIView?
    private var readerProgressContrastUpdateWorkItem: DispatchWorkItem?
    private var readerProgressUsesDarkAppearance: Bool?
    @available(iOS 26.0, *)
    private lazy var readerToolbarEffectView = UIVisualEffectView(effect: UIGlassContainerEffect())
    @available(iOS 26.0, *)
    private lazy var readerToolbarBackgroundEffectView: UIVisualEffectView = {
        let effect = UIGlassEffect(style: .regular)
        effect.isInteractive = true
        return UIVisualEffectView(effect: effect)
    }()

    private var squeezeTimer: Timer?
    private var longSqueezeTimer: Timer?
    private var squeezeStartTime: Date?
    private let doubleSqueezeInterval: TimeInterval = 0.3
    private let longSqueezeThreshold: TimeInterval = 0.5

    private lazy var autoScrollButton: UIButton = {
        var configuration = UIButton.Configuration.filled()
        if #available(iOS 26.0, *) {
            configuration = .glass()
        } else {
            configuration = .filled()
            configuration.baseBackgroundColor = .secondarySystemBackground
            configuration.baseForegroundColor = .label
        }
        configuration.cornerStyle = .capsule
        configuration.image = UIImage(systemName: "play.fill")
        configuration.contentInsets = .init(top: 10, leading: 10, bottom: 10, trailing: 10)

        let button = UIButton(configuration: configuration)
        button.addTarget(self, action: #selector(toggleAutoScroll), for: .touchUpInside)
        button.addTarget(self, action: #selector(autoScrollButtonTouchDown), for: .touchDown)
        button.addTarget(
            self,
            action: #selector(autoScrollButtonTouchEnded),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isHidden = true
        return button
    }()
    private var isInteractingWithAutoScrollButton = false
    private lazy var autoScrollButtonLeadingConstraint =
        autoScrollButton.leadingAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.leadingAnchor,
            constant: 16
        )
    private lazy var autoScrollButtonTrailingConstraint =
        autoScrollButton.trailingAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.trailingAnchor,
            constant: -16
        )

    private lazy var descriptionButtonController: UIHostingController<ReaderPageDescriptionButtonView> = {
        let buttonView = ReaderPageDescriptionButtonView(source: source, pages: [])
        let hostingController = UIHostingController(rootView: buttonView)
        hostingController.view.backgroundColor = .clear
        hostingController.view.alpha = 0
        hostingController.view.isHidden = true
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        return hostingController
    }()
    private lazy var descriptionTrailingConstraint =
        descriptionButtonController.view.trailingAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.trailingAnchor,
            constant: -16
        )
    private lazy var descriptionTrailingToAutoScrollConstraint =
        descriptionButtonController.view.trailingAnchor.constraint(
            equalTo: autoScrollButton.leadingAnchor,
            constant: -16
        )

    private var barToggleTapGesture: UITapGestureRecognizer?
    private var barToggleSecondaryTapGesture: UITapGestureRecognizer?
    private var barDismissNavigationBarTapGesture: UITapGestureRecognizer?
    private var dictionaryLongPressGesture: UILongPressGestureRecognizer?

    var statusBarHidden = false

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        UIStatusBarAnimation.fade
    }
    override var prefersStatusBarHidden: Bool {
        statusBarHidden
    }
    override var prefersHomeIndicatorAutoHidden: Bool {
        statusBarHidden
    }

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        chapter: AidokuRunner.Chapter,
        startPage: Int? = nil,
        darkensIncognitoBanner: Bool = false,
        isIncognitoSession: Bool = false
    ) {
        self.source = source
        self.manga = manga
        self.chapter = chapter
        self.darkensIncognitoBanner = darkensIncognitoBanner
        self.isIncognitoSession = isIncognitoSession
        self.chapterList = manga.chapters ?? []
        self.chaptersToMark = [chapter]
        self.defaultReadingMode = switch manga.viewer {
            case .rightToLeft: .rtl
            case .leftToRight: .ltr
            case .vertical: .vertical
            case .webtoon: .webtoon
            case .unknown: .none
        }
        self.forceStartPage = startPage
        super.init()
        if isIncognitoSession {
            HistoryManager.shared.beginIncognitoSession(mangaId: manga.identifier)
            incognitoHistorySessionRegistered = true
        }
    }

    deinit {
        if incognitoHistorySessionRegistered {
            HistoryManager.shared.endIncognitoSession(mangaId: manga.identifier)
        }
        readerProgressContrastUpdateWorkItem?.cancel()
        openingTransitionCornerMaskDisplayLink?.invalidate()
        openingTransitionCornerMask?.removeFromSuperview()
        scrubberThumbnailLoads.values.forEach { $0.task.cancel() }
        toolbarView.thumbnailPageCounterView.removeFromSuperview()
        readerToolbar.removeFromSuperview()
        Task { [temporaryPageStore] in
            await temporaryPageStore.removeAll()
        }
    }

    override func configure() {
        node.backgroundColor = .systemBackground
        navigationController?.navigationBar.prefersLargeTitles = false

        // navbar buttons
        navigationItem.leftBarButtonItems = [
            UIBarButtonItem(
                barButtonSystemItem: .close,
                target: self,
                action: #selector(close)
            ),
            UIBarButtonItem(
                image: UIImage(systemName: "list.bullet"),
                style: .plain,
                target: self,
                action: #selector(openChapterList)
            )
        ]
        openInSafariButton.isEnabled = chapter.url != nil
        navigationItem.rightBarButtonItems = [
            openInSafariButton,
            UIBarButtonItem(
                image: UIImage(systemName: "textformat.size"),
                style: .plain,
                target: self,
                action: #selector(openReaderSettings)
            )
        ]

        // fix navbar being clear
        let navigationBarAppearance = UINavigationBarAppearance()
        let toolbarAppearance = UIToolbarAppearance()
        navigationBarAppearance.configureWithDefaultBackground()
        toolbarAppearance.configureWithDefaultBackground()
        navigationController?.navigationBar.standardAppearance = navigationBarAppearance
        navigationController?.navigationBar.compactAppearance = navigationBarAppearance
        navigationController?.navigationBar.scrollEdgeAppearance = navigationBarAppearance
        navigationController?.toolbar.standardAppearance = toolbarAppearance
        navigationController?.toolbar.compactAppearance = toolbarAppearance
        navigationController?.toolbar.scrollEdgeAppearance = toolbarAppearance

        // toolbar view
        toolbarView.thumbnailScrubberView.addTarget(
            self,
            action: #selector(thumbnailScrubberMoved(_:)),
            for: .valueChanged
        )
        toolbarView.thumbnailScrubberView.addTarget(
            self,
            action: #selector(thumbnailScrubberStopped(_:)),
            for: .editingDidEnd
        )
        toolbarView.sliderView.addTarget(
            self,
            action: #selector(legacyScrubberMoved(_:)),
            for: .valueChanged
        )
        toolbarView.sliderView.addTarget(
            self,
            action: #selector(legacyScrubberStopped(_:)),
            for: .editingDidEnd
        )
        toolbarView.sliderView.addTarget(self, action: #selector(legacyScrubberTouchBegan), for: .touchDown)
        toolbarView.sliderView.addTarget(self, action: #selector(legacyScrubberTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        toolbarView.thumbnailScrubberView.onInteractionStateChange = { [weak self] isInteracting in
            self?.setScrubberGestureBlocking(isInteracting)
        }
        toolbarView.onScrubberStyleChange = { [weak self] usesThumbnailScrubber in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.viewIfLoaded?.window != nil else { return }
                self.updateReaderToolbarMetrics(usesThumbnailScrubber: usesThumbnailScrubber)
            }
        }
        toolbarView.onThumbnailScrubberPreferredWidthChange = { [weak self] preferredWidth in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.viewIfLoaded?.window != nil else { return }
                self.updateReaderToolbarMetrics(usesThumbnailScrubber: self.toolbarView.usesThumbnailScrubber)
                self.updateReaderToolbarWidth(preferredWidth)
            }
        }
        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        let toolbarButtonItemView = UIBarButtonItem(customView: toolbarView)
        if #available(iOS 26.0, *) {
            guard let overlayHost = navigationController?.view ?? view else { return }
            readerToolbarHost = overlayHost
            readerToolbar.translatesAutoresizingMaskIntoConstraints = false
            readerToolbar.layer.cornerRadius = 22
            readerToolbar.layer.cornerCurve = .continuous
            readerToolbar.clipsToBounds = false
            overlayHost.addSubview(readerToolbar)

            readerToolbarEffectView.translatesAutoresizingMaskIntoConstraints = false
            readerToolbarEffectView.isUserInteractionEnabled = true
            readerToolbarEffectView.clipsToBounds = false
            readerToolbarEffectView.contentView.clipsToBounds = false
            readerToolbar.addSubview(readerToolbarEffectView)

            readerToolbarBackgroundEffectView.translatesAutoresizingMaskIntoConstraints = false
            readerToolbarBackgroundEffectView.isUserInteractionEnabled = true
            readerToolbarBackgroundEffectView.layer.cornerRadius = 22
            readerToolbarBackgroundEffectView.layer.cornerCurve = .continuous
            readerToolbarBackgroundEffectView.clipsToBounds = false
            readerToolbarBackgroundEffectView.contentView.clipsToBounds = false
            readerToolbarEffectView.contentView.addSubview(readerToolbarBackgroundEffectView)
            readerToolbarBackgroundEffectView.contentView.addSubview(toolbarView)
            toolbarView.moveThumbnailPageCounter(
                to: overlayHost,
                centeredOn: readerToolbar.centerXAnchor,
                above: readerToolbar.topAnchor,
                spacing: 10
            )

            let leadingConstraint = readerToolbar.leadingAnchor.constraint(
                equalTo: overlayHost.leadingAnchor,
                constant: 21
            )
            let trailingConstraint = readerToolbar.trailingAnchor.constraint(
                equalTo: overlayHost.trailingAnchor,
                constant: -21
            )
            let heightConstraint = readerToolbar.heightAnchor.constraint(equalToConstant: 44)
            let bottomConstraint = readerToolbar.bottomAnchor.constraint(
                equalTo: overlayHost.safeAreaLayoutGuide.bottomAnchor
            )
            readerToolbarLeadingConstraint = leadingConstraint
            readerToolbarTrailingConstraint = trailingConstraint
            readerToolbarMinimumLeadingConstraint = readerToolbar.leadingAnchor.constraint(
                greaterThanOrEqualTo: overlayHost.leadingAnchor,
                constant: 28
            )
            readerToolbarMaximumTrailingConstraint = readerToolbar.trailingAnchor.constraint(
                lessThanOrEqualTo: overlayHost.trailingAnchor,
                constant: -28
            )
            readerToolbarCenterConstraint = readerToolbar.centerXAnchor.constraint(equalTo: overlayHost.centerXAnchor)
            readerToolbarWidthConstraint = readerToolbar.widthAnchor.constraint(equalToConstant: 0)
            readerToolbarHeightConstraint = heightConstraint
            readerToolbarBottomConstraint = bottomConstraint

            NSLayoutConstraint.activate([
                leadingConstraint,
                trailingConstraint,
                heightConstraint,
                bottomConstraint,
                readerToolbarEffectView.leadingAnchor.constraint(equalTo: readerToolbar.leadingAnchor),
                readerToolbarEffectView.trailingAnchor.constraint(equalTo: readerToolbar.trailingAnchor),
                readerToolbarEffectView.topAnchor.constraint(equalTo: readerToolbar.topAnchor, constant: -44),
                readerToolbarEffectView.bottomAnchor.constraint(equalTo: readerToolbar.bottomAnchor),
                readerToolbarBackgroundEffectView.leadingAnchor.constraint(equalTo: readerToolbar.leadingAnchor),
                readerToolbarBackgroundEffectView.trailingAnchor.constraint(equalTo: readerToolbar.trailingAnchor),
                readerToolbarBackgroundEffectView.topAnchor.constraint(equalTo: readerToolbar.topAnchor),
                readerToolbarBackgroundEffectView.bottomAnchor.constraint(equalTo: readerToolbar.bottomAnchor),
                toolbarView.leadingAnchor.constraint(equalTo: readerToolbar.leadingAnchor),
                toolbarView.trailingAnchor.constraint(equalTo: readerToolbar.trailingAnchor),
                toolbarView.topAnchor.constraint(equalTo: readerToolbar.topAnchor),
                toolbarView.bottomAnchor.constraint(equalTo: readerToolbar.bottomAnchor)
            ])
            updateReaderToolbarMetrics(usesThumbnailScrubber: toolbarView.usesThumbnailScrubber)
        } else {
            toolbarButtonItemView.customView?.heightAnchor.constraint(equalToConstant: 40).isActive = true
            toolbarViewWidthConstraint = toolbarButtonItemView.customView?.widthAnchor.constraint(equalToConstant: view.bounds.width)
            toolbarButtonItemView.customView?.transform = CGAffineTransform(translationX: 0, y: -10)
        }

        add(child: descriptionButtonController)
        view.addSubview(autoScrollButton)

        if #available(iOS 26.0, *) {
            navigationController?.isToolbarHidden = true
        } else {
            toolbarItems = [toolbarButtonItemView]
            navigationController?.isToolbarHidden = false
            navigationController?.toolbar.fitContentViewToToolbar()
        }

        // loading indicator
        activityIndicator.startAnimating()
        activityIndicator.hidesWhenStopped = true
        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activityIndicator)

        // initialize dictionary engine
        if
            #available(iOS 18.0, *),
            AppSettings.dictionary.enable.get()
                {
            DictionaryManager.shared.rebuildLookupQuery()
        }
        configureDictionaryLookupGesture()
        configureDictionaryOverlayInteractionMode()

        // bar toggle tap gesture
        configureBarToggleTapGestures()

        // page offset tap gesture
        let pageOffsetGesture = UITapGestureRecognizer(target: self, action: #selector(toggleOffset))
        pageOffsetGesture.numberOfTouchesRequired = 2
        pageOffsetGesture.numberOfTapsRequired = 2
        view.addGestureRecognizer(pageOffsetGesture)

        // set reader
        let readingModeKey = "Reader.readingMode.\(manga.identifier)"
        UserDefaults.standard.register(defaults: [readingModeKey: "default"])
        setReadingMode(UserDefaults.standard.string(forKey: readingModeKey))

        // set up apple pencil squeeze handler
        if #available(iOS 17.5, *) {
            let pencilInteraction = UIPencilInteraction(delegate: self)
            view.addInteraction(pencilInteraction)
        }

        // load current tap zone
        updateTapZone()

        // load chapter list
        loadCurrentChapter()
    }

    override func constrain() {
        toolbarViewWidthConstraint?.isActive = true

        NSLayoutConstraint.activate([
            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            descriptionButtonController.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            autoScrollButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])

        updateAutoScrollButton()
    }

    override func observe() {
        addObserver(forName: "Reader.readingMode.\(manga.identifier)") { [weak self] _ in
            guard let self else { return }
            self.setReadingMode(UserDefaults.standard.string(forKey: "Reader.readingMode.\(self.manga.identifier)"))
            self.reader?.setChapter(self.chapter, startPage: self.currentPage)
            // if the tap zone is auto, it will changed based on the current reader
            self.updateTapZone()
        }
        addObserver(forName: "Reader.disableDoubleTap") { [weak self] _ in
            self?.configureBarToggleTapGestures()
        }
        addObserver(forName: "Reader.autoScroll") { [weak self] _ in
            self?.updateAutoScrollButton()
        }
        addObserver(forName: AppSettings.reader.showWebtoonScrollPercentage.key) { [weak self] _ in
            self?.updateWebtoonProgressMode()
        }
        addObserver(forName: AppSettings.reader.scrubberDataSaver.key) { [weak self] _ in
            guard let self, !self.pages.isEmpty else { return }
            self.configureThumbnailScrubber(with: self.pages)
        }
        addObserver(forName: AppSettings.reader.useLegacyScrubber.key) { [weak self] _ in
            guard let self else { return }
            self.toolbarView.setUsesLegacyScrubber(AppSettings.reader.useLegacyScrubber.get())
            self.updateReaderToolbarMetrics(usesThumbnailScrubber: self.toolbarView.usesThumbnailScrubber)
        }
        addObserver(forName: .readerTapZones) { [weak self] _ in
            self?.updateTapZone()
        }
        let reloadBlock: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            self.reader?.setChapter(self.chapter, startPage: self.currentPage)
        }
        // reload pages when processors change
        addObserver(forName: "Reader.downsampleImages", using: reloadBlock)
        addObserver(forName: "Reader.upscaleImages", using: reloadBlock)
        addObserver(forName: AppSettings.reader.upscaleQuality.key, using: reloadBlock)
        addObserver(forName: "Reader.cropBorders", using: reloadBlock)
        addObserver(forName: "Reader.liveText", using: reloadBlock)
        addObserver(forName: AppSettings.dictionary.overlayPadding.key, using: reloadBlock)
        addObserver(forName: AppSettings.dictionary.overlayTextScaleMultiplier.key, using: reloadBlock)
        let dictionaryReloadBlock: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            self.configureBarToggleTapGestures()
            self.configureDictionaryLookupGesture()
            self.configureDictionaryOverlayInteractionMode()
            self.reader?.setChapter(self.chapter, startPage: self.currentPage)
        }
        for key in [
            AppSettings.dictionary.enable.key,
            AppSettings.dictionary.lookupGesture.key,
            AppSettings.dictionary.textOverlayMode.key,
            AppSettings.dictionary.restrictOCRLanguages.key,
            AppSettings.dictionary.restrictedOCRLanguages.key
        ] {
            addObserver(forName: key, using: dictionaryReloadBlock)
        }
        addObserver(forName: .dictionaryDictionariesChanged, using: dictionaryReloadBlock)
        // Switch text reader style (paged <-> scroll) without restart
        addObserver(forName: "Reader.textReaderStyle") { [weak self] _ in
            guard let self else { return }
            // Only switch if we're currently in a text reader
            if self.reader is ReaderTextViewController || self.reader is ReaderPagedTextViewController {
                // Save current position before switching so the new reader can restore it
                Task {
                    await self.updateReadPosition()
                    await MainActor.run {
                        self.setReader(.text)
                        self.reader?.setChapter(self.chapter, startPage: self.currentPage)
                        self.updateTapZone()
                    }
                }
            }
        }
        addObserver(forName: ReaderTextTheme.changeNotification) { [weak self] _ in
            self?.updateTextThemeOverride()
        }
        addObserver(forName: UIScene.willDeactivateNotification) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.updateReadPosition()
            }

            if #available(iOS 26.0, *) {
                statusBarHidden = false
            }
        }
        addObserver(forName: UIScene.didActivateNotification) { [weak self] _ in
            guard let self else { return }
            if self.sessionStartDate == nil {
                self.sessionReadPages = [self.currentPage]
                self.sessionStartDate = Date.now
                self.sessionLastInteraction = nil
            }
        }
        if #available(iOS 26.0, *) {
            addObserver(forName: UIScene.willEnterForegroundNotification) { [weak self] _ in
                if self?.navigationController?.toolbar.alpha == 0 {
                    self?.hideBars()
                }
            }
        }
        addObserver(forName: "Reader.autoScroll") { [weak self] _ in
            self?.updateAutoScrollButton()
        }
        addObserver(forName: AppSettings.reader.autoScrollPosition.key) { [weak self] _ in
            guard let self else { return }
            let visible = self.reader is ReaderWebtoonViewController && UserDefaults.standard.bool(forKey: "Reader.autoScroll")
            self.updateAutoScrollButtonPosition(visible: visible, animated: true)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        if AppSettings.reader.automaticallyHideControls.get() {
            hideBarsImmediately(notifyBanner: false)
            scheduleBlackOpeningCornerMaskIfNeeded(animated: animated)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasCompletedInitialAppearance = true

        sessionReadPages = [self.currentPage]
        sessionStartDate = Date.now
        sessionLastInteraction = nil

        disableSwipeGestures()
        configureNavigationBarDismissTapGesture(enabled: isDictionarySingleTapLookupActiveForCurrentChapter)

        // resume auto scroll if it was paused when presenting a sheet
        if let reader = reader as? ReaderWebtoonViewController {
            reader.resumeAutoScroll()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        cancelReaderProgressContrastUpdate()
        removeOpeningTransitionCornerMaskImmediately()
        (reader as? ReaderWebtoonViewController)?.stopAutoScroll()

        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            endIncognitoHistorySession()
            // The incognito banner must restore its normal color immediately
            // as the reader is dismissed. A regular reader bar reveal still
            // uses the animated color transition.
            NotificationCenter.default.post(
                name: .readerShowingBars,
                object: nil,
                userInfo: ["readerIsBeingDismissed": true]
            )
        }

        if !chaptersToRemoveDownload.isEmpty {
            Task {
                await DownloadManager.shared.delete(chapters: chaptersToRemoveDownload.map {
                    .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0.key)
                })
                chaptersToRemoveDownload = []
            }
        }

        guard currentPage >= 1 else { return }
        Task {
            await updateReadPosition()
        }
    }

    private func endIncognitoHistorySession() {
        guard incognitoHistorySessionRegistered else { return }
        incognitoHistorySessionRegistered = false
        HistoryManager.shared.endIncognitoSession(mangaId: manga.identifier)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        coordinator.animate(alongsideTransition: nil) { _ in
            if #unavailable(iOS 26.0) {
                self.toolbarViewWidthConstraint?.constant = size.width
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if #available(iOS 26.0, *) {
            readerToolbar.superview?.bringSubviewToFront(readerToolbar)
            updateReaderToolbarMetrics(usesThumbnailScrubber: toolbarView.usesThumbnailScrubber)
        }
    }

}

extension ReaderViewController {
    private func notifyReaderBarsHidden(immediately: Bool) {
        NotificationCenter.default.post(
            name: .readerHidingBars,
            object: immediately ? true : nil,
            userInfo: ["darkenIncognitoBanner": darkensIncognitoBanner]
        )
    }

    private func setScrubberGestureBlocking(_ blocked: Bool) {
        let isVerticalReader = reader is ReaderWebtoonViewController || readingMode == .vertical
        let gestureRecognizers = (parent?.view.gestureRecognizers ?? [])
            + (parent?.view.superview?.superview?.gestureRecognizers ?? [])

        for recognizer in gestureRecognizers {
            switch String(describing: type(of: recognizer)) {
                case "_UIParallaxTransitionPanGestureRecognizer":
                    recognizer.isEnabled = blocked ? false : isVerticalReader
                case "_UIContentSwipeDismissGestureRecognizer":
                    recognizer.isEnabled = blocked ? false : !isVerticalReader
                default:
                    break
            }
        }
    }

    func disableSwipeGestures() {
        let isVerticalReader = reader is ReaderWebtoonViewController || readingMode == .vertical

        // the view with the target gesture recognizers changes based on if it was presented from uikit or swiftui
        let gestureRecognizers = (parent?.view.gestureRecognizers ?? []) + (parent?.view.superview?.superview?.gestureRecognizers ?? [])

        for recognizer in gestureRecognizers {
            switch String(describing: type(of: recognizer)) {
                case "_UIParallaxTransitionPanGestureRecognizer": // swipe edge gesture
                    recognizer.isEnabled = isVerticalReader
                    if isVerticalReader {
                        observeParallaxSwipeDismissGesture(recognizer)
                    }

                case "_UIContentSwipeDismissGestureRecognizer": // swipe down gesture
                    recognizer.isEnabled = !isVerticalReader
                    recognizer.delegate = self // ensure gesture only activates on swipe down, not swipe right
                    contentSwipeDismissGesture = recognizer
                    observeContentSwipeDismissGesture(recognizer)

//                case "_UITransformGestureRecognizer": // pinch gesture
//                    recognizer.isEnabled = true

                default:
                    break
            }
        }
    }

    private func observeContentSwipeDismissGesture(_ gestureRecognizer: UIGestureRecognizer) {
        guard observedContentSwipeDismissGesture !== gestureRecognizer else { return }

        observedContentSwipeDismissGesture?.removeTarget(
            self,
            action: #selector(handleContentSwipeDismissGesture(_:))
        )
        gestureRecognizer.addTarget(self, action: #selector(handleContentSwipeDismissGesture(_:)))
        observedContentSwipeDismissGesture = gestureRecognizer
    }

    private func observeParallaxSwipeDismissGesture(_ gestureRecognizer: UIGestureRecognizer) {
        guard observedParallaxSwipeDismissGesture !== gestureRecognizer else { return }

        observedParallaxSwipeDismissGesture?.removeTarget(
            self,
            action: #selector(handleContentSwipeDismissGesture(_:))
        )
        gestureRecognizer.addTarget(self, action: #selector(handleContentSwipeDismissGesture(_:)))
        observedParallaxSwipeDismissGesture = gestureRecognizer
    }

    private func touchIsInScrubber(_ touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current === toolbarView.thumbnailScrubberView || current === toolbarView.sliderView {
                return true
            }
            view = current.superview
        }
        return false
    }

    @objc private func handleContentSwipeDismissGesture(_ gestureRecognizer: UIGestureRecognizer) {
        if gestureRecognizer.state == .began {
            removeOpeningTransitionCornerMaskImmediately()
        }
    }

    func updateReadPosition(
        currentPage: Int? = nil,
        totalPages: Int? = nil,
        chapter: AidokuRunner.Chapter? = nil,
        scrollPosition: Double? = nil
    ) async {
        let effectiveTotalPages = totalPages ?? toolbarView.totalPages ?? 0
        let effectiveCurrentPage = currentPage ?? self.currentPage

        guard
            !isIncognitoSession,
            !AppSettings.general.incognitoMode.get(),
            effectiveTotalPages > 0 // ensure chapter pages are loaded
        else {
            return
        }

        let currentPage = effectiveCurrentPage
        let chapter = chapter ?? self.chapter

        let chapterId = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
        let (completed, progress) = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.getProgress(
                chapterId: chapterId,
                context: context
            )
        }
        let hasHistory = completed || progress != nil
        let effectiveScrollPosition = scrollPosition ?? currentPosition

        // don't add history if there is none and we're at the first page
        if currentPage == 1 && !hasHistory && (effectiveScrollPosition ?? 0) <= 0 {
            return
        }

        await HistoryManager.shared.setProgress(
            chapterId: chapterId,
            chapter: chapter,
            progress: currentPage,
            totalPages: effectiveTotalPages,
            scrollPosition: effectiveScrollPosition,
            completed: completed
        )
        await saveReadingSession(chapter: chapter)
    }

    private func saveReadingSession(chapter: AidokuRunner.Chapter? = nil) async {
        guard !isIncognitoSession else { return }
        guard let sessionStartDate else { return }
        let pagesRead = sessionReadPages.count
        if pagesRead > 0 && sessionLastInteraction != nil {
            let chapter = chapter ?? self.chapter
            await HistoryManager.shared.addSession(
                chapterId: .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key),
                data: .init(startDate: sessionStartDate, endDate: .now, pagesRead: pagesRead)
            )
        }
        self.sessionStartDate = nil
    }

    func loadChapterList() async {
        let updatedManga = try? await source?.getMangaUpdate(
            manga: manga,
            needsDetails: false,
            needsChapters: true
        )
        chapterList = updatedManga?.chapters ?? []
    }

    func loadCurrentChapter() {
        if chapterList.isEmpty {
            Task {
                await loadChapterList()
            }
        }

        if let forceStartPage {
            currentPage = forceStartPage
            self.forceStartPage = nil
        } else {
            let (completed, startPage) = CoreDataManager.shared.getProgress(
                chapterId: .init(
                    sourceKey: manga.sourceKey,
                    mangaKey: manga.key,
                    chapterKey: chapter.key
                )
            )
            if !completed, let startPage {
                currentPage = startPage
            } else {
                currentPage = -1
            }
        }
        reader?.setChapter(chapter, startPage: currentPage)
    }

    func showLoadFailAlert() {
        let alert = UIAlertController(
            title: NSLocalizedString("FAILED_CHAPTER_LOAD"),
            message: NSLocalizedString("FAILED_CHAPTER_LOAD_INFO"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK"), style: .cancel))
        present(alert, animated: true)
    }

    @objc func openReaderSettings() {
        (reader as? ReaderWebtoonViewController)?.stopAutoScroll()

        let currentReader: Reader
        switch reader {
            case is ReaderTextViewController, is ReaderPagedTextViewController:
                currentReader = .text
            case is ReaderPagedViewController:
                currentReader = .paged
            case is ReaderWebtoonViewController:
                currentReader = .scroll
            default:
                currentReader = .paged
        }
        let vc = UIHostingController(
            rootView: ReaderSettingsView(
                mangaId: manga.identifier,
                reader: currentReader,
                chapterLanguage: chapter.language ?? source?.languages.first
            )
        )
        if currentReader == .text {
            vc.overrideUserInterfaceStyle = ReaderTextTheme.getInterfaceStyleOverride()
        }
        present(vc, animated: true)
    }

    @objc func openWebView() {
        guard let url = chapter.url, url.scheme == "http" || url.scheme == "https" else { return }
        (reader as? ReaderWebtoonViewController)?.stopAutoScroll()
        present(SFSafariViewController(url: url), animated: true)
    }

    @objc func openChapterList() {
        (reader as? ReaderWebtoonViewController)?.stopAutoScroll()

        var view = ReaderChapterListView(
            source: source,
            manga: manga,
            chapterList: chapterList,
            chapter: chapter,
            pageCounts: [chapter.key: pages.count],
            currentPage: currentPage,
            listPreferences: ChapterListPreferences.load(for: manga.identifier)
        )
        view.chapterSet = { [weak self] chapter in
            guard let self else { return }
            self.presentedViewController?.dismiss(animated: true)
            if chapter != self.chapter {
                self.setChapter(chapter)
                self.loadCurrentChapter()
            }
        }
        present(UIHostingController(rootView: view), animated: true)
    }

    @objc func close() {
        removeOpeningTransitionCornerMaskImmediately()
        Task {
            await temporaryPageStore.removeAll()
        }
        dismiss(animated: true)
    }

    @objc func thumbnailScrubberMoved(_ sender: ReaderThumbnailScrubberView) {
        reader?.sliderMoved(value: sender.currentValue)
    }
    @objc func thumbnailScrubberStopped(_ sender: ReaderThumbnailScrubberView) {
        reader?.sliderStopped(value: sender.currentValue)
    }

    @objc private func legacyScrubberMoved(_ sender: ReaderSliderView) {
        reader?.sliderMoved(value: sender.currentValue)
    }

    @objc private func legacyScrubberStopped(_ sender: ReaderSliderView) {
        reader?.sliderStopped(value: sender.currentValue)
    }

    @objc private func legacyScrubberTouchBegan() {
        setScrubberGestureBlocking(true)
    }

    @objc private func legacyScrubberTouchEnded() {
        setScrubberGestureBlocking(false)
    }
}

// MARK: - Reading Mode
extension ReaderViewController {
    func setReadingMode(_ mode: String?) {
        switch mode {
            case "rtl": readingMode = .rtl
            case "ltr": readingMode = .ltr
            case "vertical": readingMode = .vertical
            case "scroll", "webtoon": readingMode = .webtoon
            case "continuous": readingMode = .continuous
            case "default":
                let defaultMode = UserDefaults.standard.string(forKey: "Reader.readingMode")
                if defaultMode == "default" {
                    setReadingMode("auto")
                } else {
                    setReadingMode(defaultMode)
                }
                return
            default: // auto
                // use given default reading mode
                if let defaultReadingMode {
                    readingMode = defaultReadingMode
                } else if CoreDataManager.shared.hasManga(mangaId: manga.identifier) {
                    // fall back to stored manga viewer
                    let sourceMode = CoreDataManager.shared.getMangaSourceReadingMode(mangaId: manga.identifier)
                    if let mode = ReadingMode(rawValue: sourceMode) {
                        readingMode = mode
                    } else {
                        readingMode = .rtl
                    }
                } else {
                    // fall back to rtl reading mode
                    readingMode = .rtl
                }
        }

        if !(reader is ReaderTextViewController) {
            switch readingMode {
                case .ltr, .rtl, .vertical:
                    setReader(.paged)
                case .webtoon, .continuous:
                    setReader(.scroll)
            }
        }
    }

    func setReader(_ type: Reader) {
        let pageController: ReaderReaderDelegate?
        switch type {
            case .paged:
                if readingMode == .rtl {
                    toolbarView.setSliderDirection(.backward)
                } else {
                    toolbarView.setSliderDirection(.forward)
                }
                if !(reader is ReaderPagedViewController) {
                    pageController = ReaderPagedViewController(
                        source: source,
                        manga: manga,
                        temporaryPageStore: temporaryPageStore
                    )
                } else {
                    pageController = nil
                }
            case .scroll:
                toolbarView.setSliderDirection(.forward)
                if !(reader is ReaderWebtoonViewController) {
                    pageController = ReaderWebtoonViewController(source: source, manga: manga, temporaryPageStore: temporaryPageStore)
                } else {
                    pageController = nil
                }
            case .text:
                // Text always reads left-to-right, regardless of manga setting
                toolbarView.setSliderDirection(.forward)

                // Check user preference for text reader style
                let textReaderStyle = UserDefaults.standard.string(forKey: "Reader.textReaderStyle") ?? "paged"
                if textReaderStyle == "paged" {
                    // Kindle-like paginated experience
                    if !(reader is ReaderPagedTextViewController) {
                        pageController = ReaderPagedTextViewController(source: source, manga: manga)
                    } else {
                        pageController = nil
                    }
                } else {
                    // Original scroll-based text reader
                    if !(reader is ReaderTextViewController) {
                        pageController = ReaderTextViewController(source: source, manga: manga)
                    } else {
                        pageController = nil
                    }
                }
        }
        if let pageController {
            if let webtoonReader = reader as? ReaderWebtoonViewController {
                webtoonReader.stopAutoScroll()
            }
            reader?.remove()
            pageController.delegate = self
            reader = pageController
            // the reader's view isn't guaranteed to start at this view's size (e.g. on iPhone Duo, or when
            // switching reading modes in split view), and autoresizing would keep any difference
            pageController.view.frame = view.bounds
            pageController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            add(child: pageController, below: descriptionButtonController.view)
        }
        reader?.readingMode = readingMode
        updateWebtoonProgressMode()
        configureDictionaryOverlayInteractionMode()
        configureDictionaryOverlayTapHandler()
        updateAutoScrollButton()
        disableSwipeGestures()
        updateTextThemeOverride()
    }

    func updateTextThemeOverride() {
        let theme = ReaderTextTheme.getCurrent()
        let isTextReader = reader is ReaderTextViewController || reader is ReaderPagedTextViewController
        let styleOverride: UIUserInterfaceStyle = isTextReader ? ReaderTextTheme.getInterfaceStyleOverride() : .unspecified
        navigationController?.overrideUserInterfaceStyle = styleOverride
        // presented sheets don't inherit the override
        presentedViewController?.overrideUserInterfaceStyle = styleOverride
        let themed = isTextReader && (theme != .default || styleOverride != .unspecified)

        // the bar appearance objects don't follow the trait override,
        // so the theme colors are written into them directly
        let backgroundColor = ReaderTextTheme.getCurrentBackground()
        let textColor = ReaderTextTheme.getCurrentText()
        if let navigationBar = navigationController?.navigationBar {
            func applyTheme(_ appearance: UINavigationBarAppearance) {
                if themed {
                    if #available(iOS 26.0, *), reader is ReaderTextViewController {
                        // text scrolls under the bar, so keep it transparent
                        appearance.configureWithTransparentBackground()
                    } else {
                        // nothing extends under the bar, so match the page color
                        appearance.backgroundEffect = nil
                        appearance.backgroundColor = backgroundColor
                        appearance.shadowColor = .clear
                    }
                    appearance.titleTextAttributes[.foregroundColor] = textColor
                } else {
                    appearance.configureWithDefaultBackground()
                    appearance.titleTextAttributes.removeValue(forKey: .foregroundColor)
                }
            }
            let standard = navigationBar.standardAppearance
            applyTheme(standard)
            navigationBar.standardAppearance = standard
            if let compact = navigationBar.compactAppearance {
                applyTheme(compact)
                navigationBar.compactAppearance = compact
            }
            if let scrollEdge = navigationBar.scrollEdgeAppearance {
                applyTheme(scrollEdge)
                navigationBar.scrollEdgeAppearance = scrollEdge
            }
        }
    }
}

// MARK: - Auto Scroll
extension ReaderViewController {
    @objc private func toggleAutoScroll() {
        guard let webtoonReader = reader as? ReaderWebtoonViewController else { return }
        webtoonReader.toggleAutoScroll()
    }

    private func updateAutoScrollButton() {
        let webtoonReader = reader as? ReaderWebtoonViewController
        let visible = webtoonReader != nil && UserDefaults.standard.bool(forKey: "Reader.autoScroll")

        if !visible {
            webtoonReader?.stopAutoScroll()
        }

        webtoonReader?.onAutoScrollStateChange = { [weak self] _ in
            self?.updateAutoScrollButtonIcon()
        }
        webtoonReader?.onContentScrollingChange = { [weak self] isScrolling in
            self?.setAutoScrollButtonDimmed(isScrolling)
        }

        autoScrollButton.isHidden = !visible
        updateAutoScrollButtonPosition(visible: visible)
        updateAutoScrollButtonIcon()
    }

    private func updateAutoScrollButtonPosition(
        visible: Bool,
        animated: Bool = false
    ) {
        let position = AppSettings.reader.autoScrollPosition.get()
        let isRightAligned = position == .right

        let applyPosition = {
            self.autoScrollButtonLeadingConstraint.isActive = !isRightAligned
            self.autoScrollButtonTrailingConstraint.isActive = isRightAligned

            // when auto scroll button is on the right, the description button needs to be shifted to the left of it
            self.descriptionTrailingConstraint.isActive = !visible || !isRightAligned
            self.descriptionTrailingToAutoScrollConstraint.isActive = visible && isRightAligned
        }

        guard animated else {
            applyPosition()
            return
        }

        view.layoutIfNeeded()
        applyPosition()

        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseInOut]
        ) {
            self.view.layoutIfNeeded()
        }
    }

    private func updateAutoScrollButtonIcon() {
        let isAutoScrolling = (reader as? ReaderWebtoonViewController)?.isAutoScrolling == true
        autoScrollButton.configuration?.image = UIImage(systemName: isAutoScrolling ? "pause.fill" : "play.fill")
    }

    @objc private func autoScrollButtonTouchDown() {
        isInteractingWithAutoScrollButton = true
        setAutoScrollButtonDimmed(false)
    }

    @objc private func autoScrollButtonTouchEnded() {
        isInteractingWithAutoScrollButton = false
        let isScrolling = (reader as? ReaderWebtoonViewController)?.isContentScrolling ?? false
        setAutoScrollButtonDimmed(isScrolling)
    }

    private func setAutoScrollButtonDimmed(_ dimmed: Bool) {
        let alpha: CGFloat = dimmed && !isInteractingWithAutoScrollButton ? 0.5 : 1

        guard autoScrollButton.alpha != alpha else { return }

        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]
        ) {
            self.autoScrollButton.alpha = alpha
        }
    }
}

// MARK: - Reader Holding Delegate
extension ReaderViewController: @MainActor ReaderHoldingDelegate {
    var barsHidden: Bool { statusBarHidden }

    var readerCanvasUsesDarkAppearance: Bool {
        guard barsHidden else { return readerControlsUseDarkAppearance }

        return switch UserDefaults.standard.string(forKey: "Reader.backgroundColor") {
            case "system":
                readerControlsUseDarkAppearance
            case "white":
                false
            default:
                true
        }
    }

    private func areDuplicates(_ a: AidokuRunner.Chapter, _ b: AidokuRunner.Chapter) -> Bool {
        a.chapterNumber == b.chapterNumber
            && a.volumeNumber == b.volumeNumber
            && (!(a.chapterNumber == nil && a.volumeNumber == nil) || a.title == b.title)
    }

    private func isValidScanlatorMatch(for next: AidokuRunner.Chapter, current: Set<String>) -> Bool {
        let nextScanlators = Set(next.scanlators ?? [])
        return current.isEmpty ? nextScanlators.isEmpty : !current.isDisjoint(with: nextScanlators)
    }

    private func findBestChapterMatch(from index: Int, step: Int) -> AidokuRunner.Chapter {
        let firstCandidate = chapterList[index]
        let currentScanlators = Set(chapter.scanlators ?? [])

        var i = index
        while i >= 0 && i < chapterList.count {
            let next = chapterList[i]
            guard areDuplicates(next, firstCandidate) else { break }

            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: next.key)
            let isReadable = !next.locked || DownloadManager.shared.getDownloadStatus(for: identifier) == .finished

            if isReadable && isValidScanlatorMatch(for: next, current: currentScanlators) {
                return next
            }
            i += step
        }

        return firstCandidate
    }

    func getNextChapter() -> AidokuRunner.Chapter? {
        guard
            var index = chapterList.firstIndex(of: chapter)
        else {
            return nil
        }

        let skipDuplicates = UserDefaults.standard.bool(forKey: "Reader.skipDuplicateChapters")
        let markDuplicates = UserDefaults.standard.bool(forKey: "Reader.markDuplicateChapters")

        index -= 1
        var nextChapterInList: AidokuRunner.Chapter?

        while index >= 0 {
            let new = chapterList[index]
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: new.key)

            let readable = !new.locked
                || DownloadManager.shared.getDownloadStatus(for: identifier) == .finished

            if readable {
                let isDuplicate = areDuplicates(new, chapter)

                if nextChapterInList == nil {
                    nextChapterInList = new
                }
                if markDuplicates && isDuplicate {
                    chaptersToMark.append(new)
                }
                if !isDuplicate {
                    return skipDuplicates ? findBestChapterMatch(from: index, step: -1) : nextChapterInList
                } else if !skipDuplicates && !markDuplicates {
                    return new
                }
            }
            index -= 1
        }
        return nil
    }

    func getPreviousChapter() -> AidokuRunner.Chapter? {
        guard
            var index = chapterList.firstIndex(of: chapter)
        else {
            return nil
        }
        // find previous non-duplicate chapter
        let markDuplicates = UserDefaults.standard.bool(forKey: "Reader.markDuplicateChapters")

        index += 1
        while index < chapterList.count {
            let new = chapterList[index]
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: new.key)

            let readable = !new.locked
                || DownloadManager.shared.getDownloadStatus(for: identifier) == .finished

            if readable {
                let isDuplicate = areDuplicates(new, chapter)
                if !isDuplicate {
                    return findBestChapterMatch(from: index, step: 1)
                }
                if markDuplicates {
                    chaptersToMark.append(new)
                }
            }
            index += 1
        }
        return nil
    }

    func setChapter(_ chapter: AidokuRunner.Chapter) {
        guard chapter != self.chapter else { return }

        scrubberThumbnailLoads.values.forEach { $0.task.cancel() }
        scrubberThumbnailLoads.removeAll()

        // store current history data since it will change when new chapter loads
        let currentPage = currentPage
        let totalPages = toolbarView.totalPages
        let oldChapter = self.chapter
        let oldScrollPosition = currentPosition
        Task {
            await updateReadPosition(
                currentPage: currentPage,
                totalPages: totalPages,
                chapter: oldChapter,
                scrollPosition: oldScrollPosition
            )
            sessionReadPages = [self.currentPage]
            sessionStartDate = Date.now
            sessionLastInteraction = nil
        }

        self.chapter = chapter
        openInSafariButton.isEnabled = chapter.url != nil
        currentPosition = nil
        self.chaptersToMark = [chapter]
        configureBarToggleTapGestures()
        configureDictionaryLookupGesture()
        configureDictionaryOverlayInteractionMode()
    }

    func setCurrentPage(_ page: Int, position: Double? = nil) {
        setCurrentPages(page...page, position: position)
    }

    func setCurrentPages(_ pages: ClosedRange<Int>) {
        setCurrentPages(pages, position: nil)
    }

    private func setCurrentPages(_ pages: ClosedRange<Int>, position: Double? = nil) {
        guard let totalPages = toolbarView.totalPages else { return }

        updateDescriptionButton(pages: pages)
        updateAutoScrollButton()

        sessionLastInteraction = Date.now
        for page in pages {
            guard page >= 1 && page <= totalPages else { continue }
            sessionReadPages.insert(page)
        }

        let page = max(1, min(pages.lowerBound, totalPages))
        currentPage = page
        currentPosition = position
        toolbarView.currentPage = page
        toolbarView.updateSliderPosition()
        scheduleReaderProgressContrastUpdate()
        // Mark as completed when reaching the last page
        // Exception: Don't mark for the pre-pagination placeholder (single text page before
        // ReaderPagedTextViewController has paginated it). Once paginated, even single-page
        // chapters should be marked as read.
        let isPrePaginationPlaceholder = totalPages == 1
            && self.pages.first?.isTextPage == true
            && !(reader is ReaderPagedTextViewController && (reader as? ReaderPagedTextViewController)?.hasPaginated == true)
        let reachedWebtoonEnd = readingMode != .webtoon || (position ?? currentPosition ?? 0) >= 0.999
        if pages.upperBound >= totalPages && !isPrePaginationPlaceholder && reachedWebtoonEnd {
            setCompleted()
        }
    }

    func setWebtoonProgress(_ progress: CGFloat, page: Int) {
        guard readingMode == .webtoon, let totalPages = toolbarView.totalPages else { return }
        let boundedProgress = min(max(progress, 0), 1)
        let boundedPage = min(max(page, 1), totalPages)

        if currentPage != boundedPage {
            setCurrentPages(boundedPage...boundedPage, position: Double(boundedProgress))
        } else {
            currentPosition = Double(boundedProgress)
            sessionLastInteraction = Date.now
        }
        toolbarView.setWebtoonProgress(boundedProgress, page: boundedPage)
        scheduleReaderProgressContrastUpdate()
        if boundedPage >= totalPages && boundedProgress >= 0.999 {
            setCompleted()
        }
    }

    private func updateDescriptionButton(pages: ClosedRange<Int>) {
        let pageItems = pages.compactMap { self.pages[safe: $0 - 1]?.toNew() }
        if pageItems.contains(where: { $0.hasDescription }) {
            descriptionButtonController.rootView = ReaderPageDescriptionButtonView(
                source: source,
                pages: pageItems
            )
            descriptionButtonController.view.isHidden = false
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                self.descriptionButtonController.view.alpha = 1
            }
        } else {
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                self.descriptionButtonController.view.alpha = 0
            } completion: { _ in
                self.descriptionButtonController.view.isHidden = true
            }
        }
    }

    func setPages(_ pages: [Page]) {
        // If already in a text reader with text pages, just update toolbar - don't trigger any switches
        if
            reader is ReaderPagedTextViewController || reader is ReaderTextViewController,
            pages.allSatisfy({ $0.isTextPage }),
            pages.count > 1
        {
            self.pages = pages
            toolbarView.totalPages = pages.count
            configureThumbnailScrubber(with: pages)
            activityIndicator.stopAnimating()
            return
        }
        self.pages = pages
        toolbarView.totalPages = pages.count
        configureThumbnailScrubber(with: pages)
        activityIndicator.stopAnimating()
        if pages.isEmpty {
            // no pages, show error
            showLoadFailAlert()
        } else if pages.count == 1 && pages[0].isTextPage {
            // single text page, should switch to text reader
            if !(reader is ReaderPagedTextViewController) && !(reader is ReaderTextViewController) {
                setReader(.text)
                setChapter(chapter)
                loadCurrentChapter()
            } else {
            }
        } else if reader is ReaderPagedTextViewController && pages.allSatisfy({ $0.isTextPage }) {
            // Already in paginated text reader with multiple text pages (from pagination)
            // Don't switch away - this is our internal page count update
            // Just update the toolbar, don't reload
        } else {
            // otherwise, make sure we're not in the text reader
            if reader is ReaderTextViewController || reader is ReaderPagedTextViewController {
                switch readingMode {
                    case .ltr, .rtl, .vertical:
                        setReader(.paged)
                    case .webtoon, .continuous:
                        setReader(.scroll)
                }
                setChapter(chapter)
                loadCurrentChapter()
            }
        }
    }

    func displayPage(_ page: Int) {
        toolbarView.displayPage(page)
        scheduleReaderProgressContrastUpdate()
    }

    func setSliderOffset(_ offset: CGFloat) {
        toolbarView.moveSlider(to: offset)
    }

    private func updateWebtoonProgressMode() {
        toolbarView.setWebtoonProgressMode(
            enabled: readingMode == .webtoon,
            showsPercentage: AppSettings.reader.showWebtoonScrollPercentage.get()
        )
    }

    private func configureThumbnailScrubber(with pages: [Page]) {
        let supportsThumbnails = !pages.isEmpty && pages.allSatisfy { !$0.isTextPage }
        toolbarView.configureThumbnails(
            contentIdentifier: "\(manga.identifier.description)|\(chapter.key)",
            pageCount: pages.count,
            supportsThumbnails: supportsThumbnails,
            usesAdaptivePrivateServerConcurrency: manga.sourceKey.hasPrefix(
                KomgaSourceRunner.sourceKeyPrefix
            ),
            cachedProvider: { [weak self] index in
                guard let self, let page = pages[safe: index] else { return nil }
                return await LibraryPagePreviewCache.shared.cachedReaderThumbnail(
                    for: page,
                    pageIndex: index,
                    mangaId: self.manga.identifier
                )
            }
        ) { [weak self] index, kind, publishIntermediate in
            guard let self, let page = pages[safe: index] else { return nil }
            let image = await self.thumbnailImage(
                for: page,
                pageIndex: index,
                kind: kind,
                allowsNetwork: !self.shouldRestrictScrubberNetwork,
                publishIntermediate: publishIntermediate
            )
            if kind == .strip, let image {
                let mangaId = self.manga.identifier
                Task(priority: .utility) {
                    await LibraryPagePreviewCache.shared.storeReaderThumbnail(
                        image,
                        for: page,
                        pageIndex: index,
                        mangaId: mangaId
                    )
                }
            }
            return image
        }
    }

    private func thumbnailImage(
        for page: Page,
        pageIndex: Int,
        kind: ReaderThumbnailScrubberView.ImageKind,
        allowsNetwork: Bool,
        publishIntermediate: @escaping @MainActor (UIImage) -> Void,
        includeIntermediate: Bool = true
    ) async -> UIImage? {
        // Preview requests follow the selection while scrubbing. Keep them
        // inside the caller's task so cancelling an obsolete preview also
        // cancels its image request instead of leaving a high-priority load
        // running behind the newly selected page.
        if kind == .preview {
            return await loadThumbnailImage(
                for: page,
                kind: kind,
                allowsNetwork: allowsNetwork,
                publishIntermediate: publishIntermediate,
                includeIntermediate: includeIntermediate
            )
        }
        let targetWidth = scrubberThumbnailTargetWidth(for: kind)
        let qualityKey = switch kind {
            case .strip: "strip"
            case .preview: "preview"
        }
        let networkKey = allowsNetwork ? "network" : "cache-only"
        let sizeKey = "w\(Int(targetWidth))"
        let key = "\(chapter.key)|\(page.chapterId)|\(pageIndex)|\(qualityKey)|\(sizeKey)|\(networkKey)"
        if let load = scrubberThumbnailLoads[key] {
            return await load.task.value
        }

        let id = UUID()
        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.loadThumbnailImage(
                for: page,
                kind: kind,
                allowsNetwork: allowsNetwork,
                publishIntermediate: publishIntermediate,
                includeIntermediate: includeIntermediate
            )
        }
        scrubberThumbnailLoads[key] = ScrubberThumbnailLoad(id: id, task: task)
        let image = await task.value
        if scrubberThumbnailLoads[key]?.id == id {
            scrubberThumbnailLoads[key] = nil
        }
        return image
    }

    /// Performs the actual load for a coalesced scrubber request. Keeping this
    /// separate ensures repeated toolbar refreshes and overlapping callers
    /// share one decode for each page and requested quality.
    private func loadThumbnailImage(
        for page: Page,
        kind: ReaderThumbnailScrubberView.ImageKind,
        allowsNetwork: Bool,
        publishIntermediate: @escaping @MainActor (UIImage) -> Void,
        includeIntermediate: Bool
    ) async -> UIImage? {
        let targetWidth = scrubberThumbnailTargetWidth(for: kind)
        let options = await scrubberThumbnailOptions(for: kind, page: page, targetWidth: targetWidth)
        guard !Task.isCancelled else { return nil }
        if let image = page.image {
            return await makeScrubberThumbnail(from: image, kind: kind)
        }

        if let zipURLString = page.zipURL,
           let zipURL = URL(string: zipURLString),
           let filePath = page.imageURL,
           let extractedURL = await temporaryPageStore.storeArchiveEntry(from: zipURL, path: filePath),
           let data = try? Data(contentsOf: extractedURL) {
            guard let image = options.makeThumbnail(with: data) else { return nil }
            return await makeScrubberThumbnail(from: image, kind: kind)
        }

        let fullPageURL = page.imageURL.flatMap(URL.init(string:))
        let requiresCacheOnlyLookup = !allowsNetwork && !(fullPageURL?.isFileURL ?? false)
        let isKomgaPage = manga.sourceKey.hasPrefix(KomgaSourceRunner.sourceKeyPrefix)
        let useFullPageForJXLThumbnail = kind == .strip
            && isKomgaPage
            && page.isJXL
            && UserDefaults.standard.bool(forKey: "General.fullPageJXLThumbnails")
        let serverThumbnailURL = page.thumbnailURL.flatMap { value -> String? in
            guard var components = URLComponents(string: value) else { return value }
            components.fragment = nil
            return components.string
        }
        let preferredRemoteURLString = if kind == .strip {
            useFullPageForJXLThumbnail ? page.imageURL : (serverThumbnailURL ?? page.imageURL)
        } else {
            // Active thumbnails and popup previews always begin with the full
            // page. This preserves the previous behavior for non-Komga sources
            // and avoids stretching Komga's 300px server thumbnail.
            page.imageURL
        }

        // Downloaded pages always win. Archive and embedded pages returned
        // above; file URLs arrive here and must never trigger a source request.
        let requestedURLString = if fullPageURL?.isFileURL == true {
            page.imageURL
        } else {
            preferredRemoteURLString
        }

        if requiresCacheOnlyLookup {
            // Data Saver may use either the small source thumbnail or a full
            // page the reader has already cached, but it never starts a request.
            var seenCandidates = Set<String>()
            let candidates = isKomgaPage
                ? [preferredRemoteURLString, page.imageURL]
                : [page.imageURL]
            let cachedCandidates = candidates
                .compactMap { $0 }
                .filter { seenCandidates.insert($0).inserted }
            for candidate in cachedCandidates {
                guard let url = URL(string: candidate) else { continue }
                let request = await ReaderPageView.imageRequest(
                    url: url,
                    context: page.context,
                    source: source,
                    appliesUpscaling: false
                )
                if let image = await cachedScrubberThumbnail(
                    for: request,
                    options: options,
                    kind: kind
                ) {
                    return image
                }
            }
            return nil
        }

        if let requestedURLString, let url = URL(string: requestedURLString) {
            var request = await ReaderPageView.imageRequest(
                url: url,
                context: page.context,
                source: source,
                appliesUpscaling: false
            )
            request.thumbnail = options
            guard !Task.isCancelled else { return nil }
            // Keep active page previews ahead of strip thumbnails while
            // allowing strip requests to run at their normal priority.
            request.priority = kind == .preview ? .high : .low
            guard let image = try? await ImagePipeline.shared.image(for: request) else { return nil }
            return await makeScrubberThumbnail(from: image, kind: kind)
        }

        if let base64 = page.base64, let data = Data(base64Encoded: base64) {
            guard let image = options.makeThumbnail(with: data) else { return nil }
            return await makeScrubberThumbnail(from: image, kind: kind)
        }

        return nil
    }

    private var shouldRestrictScrubberNetwork: Bool {
        AppSettings.reader.scrubberDataSaver.get()
            && Reachability.getConnectionType() == .cellular
    }

    /// Builds a scrubber image only from a full page the reader has already
    /// put in Nuke's memory or original-data cache. This method never starts a
    /// network request.
    private func cachedScrubberThumbnail(
        for request: ImageRequest,
        options: ImageRequest.ThumbnailOptions,
        kind: ReaderThumbnailScrubberView.ImageKind
    ) async -> UIImage? {
        let image: UIImage? = await Task.detached(priority: .utility) { () -> UIImage? in
            let cache = ImagePipeline.shared.cache
            if let image = cache.cachedImage(for: request, caches: .memory)?.image {
                return image
            }
            guard let data = cache.cachedData(for: request) else { return nil }
            return options.makeThumbnail(with: data)
        }.value
        guard let image else { return nil }
        return await makeScrubberThumbnail(from: image, kind: kind)
    }

    private func scrubberThumbnailTargetWidth(
        for kind: ReaderThumbnailScrubberView.ImageKind
    ) -> CGFloat {
        ReaderThumbnailScrubberView.maximumImagePixelWidth(
            for: kind,
            displayScale: traitCollection.displayScale,
            usesPopupPreview: readingMode != .webtoon
        )
    }

    private func scrubberThumbnailOptions(
        for kind: ReaderThumbnailScrubberView.ImageKind,
        page: Page,
        targetWidth: CGFloat
    ) async -> ImageRequest.ThumbnailOptions {
        // Unknown very-tall pages still need enough source pixels to retain
        // horizontal detail. Preview fallback matches the previous behavior.
        let fallback: Float = switch kind {
            case .strip: Float(targetWidth * 12)
            case .preview: 512
        }
        guard let ratio = await knownPageRatio(for: page) else {
            return .init(maxPixelSize: fallback)
        }

        // ImageIO's thumbnail limit is a longest-dimension limit. Convert the
        // desired width into that limit so tall pages still retain enough
        // horizontal pixels. The final width-constrained render below retains
        // the source aspect ratio in the scrubber cache.
        let requiredLongestSide = targetWidth * max(1, ratio)
        return .init(maxPixelSize: Float(ceil(requiredLongestSide)))
    }

    private func knownPageRatio(for page: Page) async -> CGFloat? {
        let key = WebtoonPageDimensionCache.key(
            sourceKey: manga.sourceKey,
            mangaKey: manga.key,
            chapterKey: page.chapterId,
            pageIndex: page.index
        )
        return await WebtoonPageDimensionCache.shared.ratio(for: key)
    }

    private func makeScrubberThumbnail(
        from image: UIImage,
        kind: ReaderThumbnailScrubberView.ImageKind
    ) async -> UIImage? {
        await makeWidthConstrainedScrubberThumbnail(
            from: image,
            width: scrubberThumbnailTargetWidth(for: kind)
        )
    }

    private func makeWidthConstrainedScrubberThumbnail(
        from image: UIImage,
        width: CGFloat
    ) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard image.size.width > 0, image.size.height > 0, width > 0 else { return nil }
            let targetSize = CGSize(
                width: width,
                height: width * image.size.height / image.size.width
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        }.value
    }

    private func updateReaderToolbarMetrics(usesThumbnailScrubber: Bool) {
        guard #available(iOS 26.0, *), readerToolbar.superview != nil else { return }
        let hostWidth = readerToolbarHost?.bounds.width ?? 0
        let usesCenteredLayout = usesThumbnailScrubber || hostWidth > 500
        let height: CGFloat = usesThumbnailScrubber ? 48 : 44
        readerToolbarLeadingConstraint?.constant = usesThumbnailScrubber ? 28 : 21
        readerToolbarTrailingConstraint?.constant = usesThumbnailScrubber ? -28 : -21
        readerToolbarHeightConstraint?.constant = height
        // Preserve the existing full-screen thumbnail placement. In windowed
        // layouts and on devices without a gesture area, move the bar 6pt above
        // the safe-area edge (a negative constant moves it inward).
        readerToolbarBottomConstraint?.constant = needsAdditionalReaderToolbarBottomMargin
            ? -6
            : (usesThumbnailScrubber ? 6 : 0)
        readerToolbar.layer.cornerRadius = height / 2
        readerToolbarBackgroundEffectView.layer.cornerRadius = height / 2

        let edgeConstraints = [
            readerToolbarLeadingConstraint,
            readerToolbarTrailingConstraint
        ].compactMap { $0 }
        let compactConstraints = [
            readerToolbarMinimumLeadingConstraint,
            readerToolbarMaximumTrailingConstraint,
            readerToolbarCenterConstraint,
            readerToolbarWidthConstraint
        ].compactMap { $0 }

        // Swap the two mutually exclusive layouts as constraint groups. Setting
        // each constraint's isActive independently briefly left both layouts
        // installed when the scrubber setting changed, which can abort inside
        // NSLayoutConstraint before Auto Layout gets a chance to resolve them.
        if readerToolbarUsesCenteredLayout != usesCenteredLayout {
            readerToolbarUsesCenteredLayout = usesCenteredLayout
            if usesCenteredLayout {
                NSLayoutConstraint.deactivate(edgeConstraints)
                NSLayoutConstraint.activate(compactConstraints)
            } else {
                NSLayoutConstraint.deactivate(compactConstraints)
                NSLayoutConstraint.activate(edgeConstraints)
            }
        }

        if usesCenteredLayout {
            updateReaderToolbarWidth(usesThumbnailScrubber
                ? toolbarView.thumbnailScrubberView.preferredWidth
                : nil)
        }
    }

    private func updateReaderToolbarWidth(_ preferredWidth: CGFloat?) {
        guard #available(iOS 26.0, *),
              readerToolbarUsesCenteredLayout == true,
              let readerToolbarHost else {
            return
        }
        let minimumSideMargin: CGFloat = 28
        let availableWidth = max(0, readerToolbarHost.bounds.width - minimumSideMargin * 2)
        let maximumWidth = readerToolbarHost.bounds.width > 500
            ? min(560, availableWidth)
            : availableWidth
        let targetWidth = preferredWidth ?? maximumWidth
        readerToolbarWidthConstraint?.constant = min(targetWidth, maximumWidth)
    }

    private var needsAdditionalReaderToolbarBottomMargin: Bool {
        guard let window = readerToolbarHost?.window else { return false }
        let safeArea = window.safeAreaInsets
        let hasGestureIndicator = max(safeArea.bottom, max(safeArea.left, safeArea.right)) >= 24

        let isWindowedIPad: Bool
        if window.traitCollection.userInterfaceIdiom == .pad,
           let screen = window.windowScene?.screen {
            let screenBounds = screen.coordinateSpace.bounds
            let windowBounds = window.convert(window.bounds, to: screen.coordinateSpace)
            let tolerance: CGFloat = 1
            isWindowedIPad = abs(windowBounds.minX - screenBounds.minX) > tolerance
                || abs(windowBounds.minY - screenBounds.minY) > tolerance
                || abs(windowBounds.maxX - screenBounds.maxX) > tolerance
                || abs(windowBounds.maxY - screenBounds.maxY) > tolerance
        } else {
            isWindowedIPad = false
        }

        return !hasGestureIndicator || isWindowedIPad
    }

    private func scheduleReaderProgressContrastUpdate() {
        guard #available(iOS 26.0, *),
              readerToolbar.window != nil,
              !readerToolbar.isHidden,
              readerToolbar.alpha > 0.95 else { return }
        readerProgressContrastUpdateWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.updateReaderProgressContrastFromOverlay()
        }
        readerProgressContrastUpdateWorkItem = workItem
        // Sampling redraws the window, so wait until paging/scrolling has settled
        // and perform it once instead of continuously competing with rendering.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    private func cancelReaderProgressContrastUpdate() {
        readerProgressContrastUpdateWorkItem?.cancel()
        readerProgressContrastUpdateWorkItem = nil
    }

    /// Samples the rendered glass pill itself so its contents follow the
    /// appearance chosen by the adaptive material, independent of app theme.
    private func updateReaderProgressContrastFromOverlay() {
        guard #available(iOS 26.0, *),
              let window = readerToolbar.window,
              readerToolbar.bounds.width > 0,
              readerToolbar.bounds.height > 0 else { return }

        // Stay inside the rounded ends. The empty strips above and below the
        // progress content expose the finished glass surface without allowing
        // the foreground itself to influence the result.
        let toolbarFrame = readerToolbar.convert(readerToolbar.bounds, to: window)
        let sampleFrame = toolbarFrame.insetBy(dx: 12, dy: 2)
        guard sampleFrame.width > 0, sampleFrame.height > 0 else { return }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: sampleFrame.size, format: format).image { context in
            context.cgContext.translateBy(x: -sampleFrame.minX, y: -sampleFrame.minY)
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let luminance = glassSurfaceLuminance(of: image) else { return }

        // Use separate transition thresholds so grayscale artwork near the
        // midpoint cannot make the foreground rapidly alternate.
        let usesDarkAppearance: Bool
        if luminance >= 0.58 {
            usesDarkAppearance = false
        } else if luminance <= 0.42 {
            usesDarkAppearance = true
        } else if let readerProgressUsesDarkAppearance {
            usesDarkAppearance = readerProgressUsesDarkAppearance
        } else {
            usesDarkAppearance = luminance < 0.5
        }
        guard usesDarkAppearance != readerProgressUsesDarkAppearance else { return }
        readerProgressUsesDarkAppearance = usesDarkAppearance
        let color = ReaderProgressAppearance.contrastColor(forDarkBackdrop: usesDarkAppearance)
        toolbarView.setProgressOverlayAppearance(isDark: usesDarkAppearance)
        toolbarView.setProgressContrastColor(color)
    }

    private func glassSurfaceLuminance(of image: UIImage) -> CGFloat? {
        guard let image = image.cgImage else { return nil }
        let width = 5
        let height = 2
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        // Compress the upper and lower empty bands independently, avoiding the
        // centered slider/thumbnails while averaging across the pill's width.
        let sourceWidth = CGFloat(image.width)
        let sourceHeight = CGFloat(image.height)
        let bandHeight = max(1, floor(sourceHeight * 0.18))
        guard let upperBand = image.cropping(to: CGRect(
            x: 0,
            y: 0,
            width: sourceWidth,
            height: bandHeight
        )), let lowerBand = image.cropping(to: CGRect(
            x: 0,
            y: sourceHeight - bandHeight,
            width: sourceWidth,
            height: bandHeight
        )) else { return nil }
        context.draw(upperBand, in: CGRect(x: 0, y: 1, width: width, height: 1))
        context.draw(lowerBand, in: CGRect(x: 0, y: 0, width: width, height: 1))

        let luminances = stride(from: 0, to: pixels.count, by: 4).compactMap { offset -> CGFloat? in
            let alpha = CGFloat(pixels[offset + 3]) / 255
            guard alpha > 0.5 else { return nil }
            let red = CGFloat(pixels[offset]) / 255 / alpha
            let green = CGFloat(pixels[offset + 1]) / 255 / alpha
            let blue = CGFloat(pixels[offset + 2]) / 255 / alpha
            return min(1, red) * 0.2126 + min(1, green) * 0.7152 + min(1, blue) * 0.0722
        }
        guard !luminances.isEmpty else { return nil }
        return luminances.reduce(0, +) / CGFloat(luminances.count)
    }

    func setCompleted() {
        guard !isIncognitoSession, !AppSettings.general.incognitoMode.get() else { return }

        Task { [chaptersToMark] in
            await HistoryManager.shared.addHistory(
                mangaId: manga.identifier,
                chapters: chaptersToMark
            )
        }

        if AppSettings.downloads.deleteDownloadAfterReading.get() {
            chaptersToRemoveDownload.append(chapter)
        }
    }

    private func configureBarToggleTapGestures() {
        if let barToggleTapGesture {
            view.removeGestureRecognizer(barToggleTapGesture)
        }
        if let barToggleSecondaryTapGesture {
            view.removeGestureRecognizer(barToggleSecondaryTapGesture)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.delegate = self
        let singleTapLookupEnabled = isDictionarySingleTapLookupActiveForCurrentChapter
        configureNavigationBarDismissTapGesture(enabled: singleTapLookupEnabled)

        if !singleTapLookupEnabled, !UserDefaults.standard.bool(forKey: "Reader.disableDoubleTap") {
            let doubleTap = UITapGestureRecognizer(
                target: self,
                action: nil
            )
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self
            view.addGestureRecognizer(doubleTap)
            tap.require(toFail: doubleTap)
            barToggleSecondaryTapGesture = doubleTap
        } else {
            barToggleSecondaryTapGesture = nil
        }

        view.addGestureRecognizer(tap)
        barToggleTapGesture = tap
    }

    private func configureNavigationBarDismissTapGesture(enabled: Bool) {
        guard let navigationBar = navigationController?.navigationBar else { return }

        if barDismissNavigationBarTapGesture == nil {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleNavigationBarTapToDismissBars(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            navigationBar.addGestureRecognizer(tap)
            barDismissNavigationBarTapGesture = tap
        }
        barDismissNavigationBarTapGesture?.isEnabled = enabled
    }

    @objc private func handleNavigationBarTapToDismissBars(_ gestureRecognizer: UITapGestureRecognizer) {
        guard gestureRecognizer.state == .ended else { return }
        guard isDictionarySingleTapLookupActiveForCurrentChapter else { return }
        hideBars()
    }

    private func configureDictionaryLookupGesture() {
        if let gesture = dictionaryLongPressGesture {
            view.removeGestureRecognizer(gesture)
            dictionaryLongPressGesture = nil
        }
        clearDictionarySelectionHighlight()
        if #available(iOS 18.0, *) {
            dictionaryLongPressSelection = nil
        }

        guard
            isDictionaryLongPressLookupActiveForCurrentChapter,
            !AppSettings.dictionary.textOverlayMode.get()
        else {
            return
        }

        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleDictionaryLongPress(_:)))
        gesture.minimumPressDuration = 0.25
        gesture.allowableMovement = 60
        gesture.cancelsTouchesInView = false
        view.addGestureRecognizer(gesture)
        dictionaryLongPressGesture = gesture
    }

    @objc private func handleDictionaryLongPress(_ gestureRecognizer: UILongPressGestureRecognizer) {
        guard
            #available(iOS 18.0, *),
            isDictionaryLongPressLookupActiveForCurrentChapter,
            !AppSettings.dictionary.textOverlayMode.get(),
            !dictionaryCoordinator.isPopupVisible,
            LookupEngine.shared.isReady
        else {
            return
        }

        let point = gestureRecognizer.location(in: view)
        switch gestureRecognizer.state {
            case .began, .changed:
                guard
                    let reader = reader as? ReaderDictionaryReader,
                    let result = reader.recognizedText(at: point)
                else {
                    dictionaryLongPressSelection = nil
                    clearDictionarySelectionHighlight()
                    return
                }
                dictionaryLongPressSelection = result
                updateDictionarySelectionHighlight(text: result.text, charRects: result.charRects)

            case .ended:
                defer {
                    dictionaryLongPressSelection = nil
                    clearDictionarySelectionHighlight()
                }
                var selection = dictionaryLongPressSelection
                if selection == nil, let reader = reader as? ReaderDictionaryReader {
                    selection = reader.recognizedText(at: point)
                }
                if let selection {
                    _ = dictionaryCoordinator.performLookup(
                        text: selection.text,
                        contextText: selection.fullText,
                        anchorRect: selection.charRect,
                        charRects: selection.charRects,
                        page: currentPage
                    )
                }

            default:
                dictionaryLongPressSelection = nil
                clearDictionarySelectionHighlight()
        }
    }

    @available(iOS 18.0, *)
    private func updateDictionarySelectionHighlight(text: String, charRects: [CGRect]) {
        dictionaryCoordinator.updateSelectionHighlight(text: text, charRects: charRects)
    }

    private func clearDictionarySelectionHighlight() {
        if #available(iOS 18.0, *) {
            dictionaryCoordinator.clearSelectionHighlight()
        }
    }
}

// MARK: - Tap Zones
extension ReaderViewController {
    private enum ReaderControlTapZoneConstants {
        static let minimumTapZoneHeight: CGFloat = 44
    }

    func updateTapZone() {
        let enabledTapZone = UserDefaults.standard.string(forKey: "Reader.tapZones")
        let tapZone: TapZone? = switch enabledTapZone {
            case "auto": switch reader {
                case is ReaderPagedViewController: .leftRight
                case is ReaderWebtoonViewController: .lShaped
                case is ReaderTextViewController: .lShaped
                case is ReaderPagedTextViewController: .leftRight  // Kindle-style tap zones
                default: .leftRight
            }
            case "left-right": .leftRight
            case "l-shaped": .lShaped
            case "kindle": .kindle
            case "edge": .edge
            default: nil
        }
        self.tapZone = tapZone
    }

    @objc func handleTap(_ gestureRecognizer: UITapGestureRecognizer) {
        let point = gestureRecognizer.location(in: view)
        let overlayModeEnabled = AppSettings.dictionary.textOverlayMode.get()
        let singleTapLookupEnabled = isDictionarySingleTapLookupActiveForCurrentChapter
        let singleTapOCRLookupEnabled = singleTapLookupEnabled && !overlayModeEnabled

        // dismiss dictionary popup if visible
        if #available(iOS 18.0, *), dictionaryCoordinator.isPopupVisible {
            dictionaryCoordinator.dismissAllPopups()
            return
        }

        // dismiss text overlay box if visible
        if
            #available(iOS 18.0, *),
            overlayModeEnabled,
            let reader = reader as? ReaderDictionaryReader,
            reader.dismissActiveDictionaryOverlay()
        {
            return
        }

        // toggle bars when tapping safe areas
        if singleTapLookupEnabled, isReaderControlToggleTapZone(point) {
            toggleBarVisibility()
            return
        }

        // check for dictionary lookup
        if
            #available(iOS 18.0, *),
            singleTapOCRLookupEnabled,
            let reader = reader as? ReaderDictionaryReader,
            LookupEngine.shared.isReady
        {
            if let result = reader.recognizedText(at: point) {
                if dictionaryCoordinator.performLookup(
                    text: result.text,
                    contextText: result.fullText,
                    anchorRect: result.charRect,
                    charRects: result.charRects,
                    page: currentPage
                ).openedPopup {
                    return
                }
            }
        }

        guard let reader, let tapZone else {
            toggleBarVisibility()
            return
        }

        let relativePoint = CGPoint(
            x: point.x / view.bounds.width,
            y: point.y / view.bounds.height
        )

        let type = tapZone.regions
            .first { $0.bounds.contains(relativePoint) }
            .map(\.type)

        if let type {
            // hide the bars when tapping regardless
            if let navigationController, navigationController.navigationBar.alpha > 0 {
                hideBars()
            }
            // handle page moving
            if UserDefaults.standard.bool(forKey: "Reader.invertTapZones") {
                switch type {
                    case .left: reader.moveRight()
                    case .right: reader.moveLeft()
                }
            } else {
                switch type {
                    case .left: reader.moveLeft()
                    case .right: reader.moveRight()
                }
            }
        } else {
            toggleBarVisibility()
        }
    }

    private func isReaderControlToggleTapZone(_ point: CGPoint) -> Bool {
        let topZoneHeight = readerControlTopTapZoneHeight
        if point.y <= topZoneHeight {
            return true
        }
        let bottomZoneMinY = view.bounds.height - readerControlBottomTapZoneHeight
        return point.y >= bottomZoneMinY
    }

    private var readerControlTopTapZoneHeight: CGFloat {
        view.safeAreaInsets.top + ReaderControlTapZoneConstants.minimumTapZoneHeight
    }

    private var readerControlBottomTapZoneHeight: CGFloat {
        view.safeAreaInsets.bottom + ReaderControlTapZoneConstants.minimumTapZoneHeight
    }
}

// MARK: - Apple Pencil Squeeze
extension ReaderViewController: UIPencilInteractionDelegate {
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        // if pencil squeezing is disabled globally, ignore interaction (hig)
        guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }

        switch squeeze.phase {
            case .began:
                squeezeStartTime = Date()
                longSqueezeTimer = Timer.scheduledTimer(
                    withTimeInterval: longSqueezeThreshold,
                    repeats: false
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.longSqueezeTimer = nil
                        self?.openChapterList()
                    }
                }
            case .ended:
                guard let startTime = squeezeStartTime else { return }
                let duration = Date().timeIntervalSince(startTime)
                squeezeStartTime = nil
                longSqueezeTimer?.invalidate()
                longSqueezeTimer = nil

                if duration >= longSqueezeThreshold {
                    // long squeeze: chapter selector
                    squeezeTimer?.invalidate()
                    squeezeTimer = nil
                    return
                } else {
                    if let timer = squeezeTimer {
                        // double squeeze: previous page
                        timer.invalidate()
                        squeezeTimer = nil
                        previousPage()
                    } else {
                        // single squeeze: next page
                        squeezeTimer = Timer.scheduledTimer(
                            withTimeInterval: doubleSqueezeInterval,
                            repeats: false
                        ) { [weak self] _ in
                            Task { @MainActor in
                                self?.squeezeTimer = nil
                                self?.nextPage()
                            }
                        }
                    }
                }
            default:
                break
        }

    }

    private func nextPage() {
        switch readingMode {
            case .rtl: reader?.moveLeft()
            default: reader?.moveRight()
        }
    }

    private func previousPage() {
        switch readingMode {
            case .rtl: reader?.moveRight()
            default: reader?.moveLeft()
        }
    }
}

extension ReaderViewController {
    private func configureDictionaryOverlayInteractionMode() {
        guard #available(iOS 18.0, *), let reader = reader as? ReaderDictionaryReader else { return }

        let mode: DictionaryOverlayInteractionMode
        if !AppSettings.dictionary.textOverlayMode.get() {
            mode = .none
        } else if isDictionarySingleTapLookupActiveForCurrentChapter {
            mode = .singleTap
        } else if isDictionaryLongPressLookupActiveForCurrentChapter {
            mode = .longPress
        } else {
            mode = .none
        }

        reader.setDictionaryOverlayInteractionMode(mode)
    }

    private func configureDictionaryOverlayTapHandler() {
        guard #available(iOS 18.0, *), let reader = reader as? ReaderDictionaryReader else { return }
        reader.setDictionaryOverlayTapHandler { [weak self] text, contextText, rect, charRects in
            guard let self, AppSettings.dictionary.textOverlayMode.get() else { return }
            _ = dictionaryCoordinator.performLookup(
                text: text,
                contextText: contextText,
                anchorRect: rect,
                charRects: charRects,
                page: currentPage
            )
        }
    }
}

// MARK: - Bar Visibility
extension ReaderViewController {
    /// The zoom snapshot can retain rounded corners briefly after filling the
    /// screen. Add a solid backdrop only after that snapshot was captured.
    private func scheduleBlackOpeningCornerMaskIfNeeded(animated: Bool) {
        guard let coordinator = openingTransitionCoordinator,
              animated || (openingTransitionSourceViewController != nil && coordinator.isAnimated) else {
            notifyReaderBarsHidden(immediately: true)
            return
        }

        let transitionPhase = 1.50
        let revealDelay = coordinator.transitionDuration * transitionPhase
        let generation = openingTransitionCornerMaskGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + revealDelay) { [weak self] in
            guard
                let self,
                !self.isBeingDismissed,
                self.openingTransitionCornerMaskGeneration == generation
            else { return }
            self.notifyReaderBarsHidden(immediately: true)
            self.showOpeningCornerMask(afterDisplayFrames: 0)
        }
    }

    private var openingTransitionCoordinator: UIViewControllerTransitionCoordinator? {
        if isBeingPresented || navigationController?.isBeingPresented == true {
            return transitionCoordinator
        }

        guard !hasCompletedInitialAppearance,
              let source = openingTransitionSourceViewController else { return nil }
        let sourceCoordinator = source.transitionCoordinator
            ?? source.navigationController?.transitionCoordinator
        if let coordinator = transitionCoordinator
            ?? navigationController?.transitionCoordinator
            ?? sourceCoordinator {
            return coordinator
        }

        var ancestor = navigationController?.parent
        while let controller = ancestor {
            if let coordinator = controller.transitionCoordinator { return coordinator }
            ancestor = controller.parent
        }
        return nil
    }

    func removeOpeningTransitionCornerMaskImmediately() {
        openingTransitionCornerMaskGeneration += 1
        openingTransitionCornerMaskDisplayLink?.invalidate()
        openingTransitionCornerMaskDisplayLink = nil
        openingTransitionCornerMask?.removeFromSuperview()
        openingTransitionCornerMask = nil
    }

    private func showOpeningCornerMask(afterDisplayFrames frameCount: Int) {
        openingTransitionCornerMaskDisplayLink?.invalidate()
        openingTransitionCornerMaskFramesRemaining = frameCount

        let displayLink = CADisplayLink(
            target: self,
            selector: #selector(handleOpeningCornerMaskDisplayLink)
        )
        openingTransitionCornerMaskDisplayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func handleOpeningCornerMaskDisplayLink() {
        openingTransitionCornerMaskFramesRemaining -= 1
        guard openingTransitionCornerMaskFramesRemaining <= 0 else { return }

        openingTransitionCornerMaskDisplayLink?.invalidate()
        openingTransitionCornerMaskDisplayLink = nil

        let fillColor = (node.backgroundColor ?? hiddenControlsBackgroundColor)
            .resolvedColor(with: traitCollection)
        openingTransitionCornerMask?.removeFromSuperview()

        if let sourceView = openingTransitionSourceViewController?.view,
           let readerView = navigationController?.view,
           let placement = infoOpeningBackdropPlacement(
                sourceView: sourceView,
                readerView: readerView
           ) {
            let mask = ReaderOpeningTransitionCornerMask(
                frame: placement.container.bounds,
                fillColor: fillColor,
                fillsBounds: true
            )
            mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if let sourceBranch = placement.sourceBranch {
                placement.container.insertSubview(mask, aboveSubview: sourceBranch)
            } else {
                placement.container.insertSubview(mask, belowSubview: placement.readerBranch)
            }
            openingTransitionCornerMask = mask
        } else if openingTransitionSourceViewController == nil,
                  let libraryView = navigationController?.presentingViewController?.view {
            // Preserve the library's existing placement below its reader zoom.
            let mask = ReaderOpeningTransitionCornerMask(
                frame: libraryView.bounds,
                fillColor: fillColor,
                fillsBounds: true
            )
            mask.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            libraryView.addSubview(mask)
            openingTransitionCornerMask = mask
        } else {
            return
        }

        let generation = openingTransitionCornerMaskGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self, weak mask = openingTransitionCornerMask] in
            guard self?.openingTransitionCornerMaskGeneration == generation else { return }
            mask?.removeFromSuperview()
            self?.openingTransitionCornerMask = nil
        }
    }

    /// Keep the backdrop above the live info screen but below the reader and
    /// any zoom snapshot, rather than inside the content being captured.
    private func infoOpeningBackdropPlacement(
        sourceView: UIView,
        readerView: UIView
    ) -> (container: UIView, sourceBranch: UIView?, readerBranch: UIView)? {
        guard let readerWindow = readerView.window else { return nil }

        if sourceView.window !== readerWindow {
            var readerBranch = readerView
            while let parent = readerBranch.superview, parent !== readerWindow {
                readerBranch = parent
            }
            guard readerBranch.superview === readerWindow else { return nil }
            return (readerWindow, nil, readerBranch)
        }

        var readerBranch = readerView
        while let parent = readerBranch.superview, parent !== sourceView {
            readerBranch = parent
        }
        if readerBranch.superview === sourceView {
            return (sourceView, nil, readerBranch)
        }

        var sourceBranch = sourceView
        while let container = sourceBranch.superview {
            var readerBranch = readerView
            while let parent = readerBranch.superview, parent !== container {
                readerBranch = parent
            }
            if readerBranch.superview === container, readerBranch !== sourceBranch,
               let sourceIndex = container.subviews.firstIndex(of: sourceBranch),
               let readerIndex = container.subviews.firstIndex(of: readerBranch),
               sourceIndex < readerIndex {
                return (container, sourceBranch, readerBranch)
            }
            sourceBranch = container
        }
        return nil
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)

        guard previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle else {
            return
        }

        // UIKit updates the navigation controls in the same trait pass. Update
        // our custom counter here as well, rather than waiting for the
        // thumbnail contrast sampler to run on its debounce timer.
        toolbarView.setPageCounterAppearance(isDark: readerControlsUseDarkAppearance)
    }

    private func updateOpeningTransitionCornerMaskColor() {
        guard let mask = openingTransitionCornerMask as? ReaderOpeningTransitionCornerMask else { return }
        mask.fillColor = (node.backgroundColor ?? hiddenControlsBackgroundColor)
            .resolvedColor(with: traitCollection)
    }

    private var hiddenControlsBackgroundColor: UIColor {
        switch UserDefaults.standard.string(forKey: "Reader.backgroundColor") {
            case "system":
                .systemBackground
            case "white":
                .white
            default:
                // Automatic and Black use a black canvas once the overlays
                // are gone.
                .black
        }
    }

    private var readerControlsUseDarkAppearance: Bool {
        if AppSettings.appearance.useSystemAppearance.get() {
            return traitCollection.userInterfaceStyle == .dark
        }
        return AppSettings.appearance.appearance.get() != 0
    }

    private func hideBarsImmediately(notifyBanner: Bool = true) {
        guard let navigationController else { return }
        cancelReaderProgressContrastUpdate()

        if notifyBanner {
            notifyReaderBarsHidden(immediately: true)
        }
        UIView.performWithoutAnimation {
            statusBarHidden = true
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()

            navigationController.navigationBar.alpha = 0
            self.toolbarView.thumbnailPageCounterView.alpha = 0
            self.toolbarView.finishHidingPageCounter()
            if #available(iOS 27.0, *) {
                navigationController.isNavigationBarHidden = true
            } else {
                navigationController.navigationBar.isHidden = true
            }

            if #available(iOS 26.0, *) {
                readerToolbar.alpha = 0
                readerToolbar.isHidden = true
            } else {
                navigationController.toolbar.alpha = 0
                navigationController.toolbar.isHidden = true
            }

            node.backgroundColor = hiddenControlsBackgroundColor
            node.layoutIfNeeded()
        }
    }

    @objc func toggleBarVisibility() {
        guard let navigationController else { return }
        if !navigationController.navigationBar.isHidden {
            hideBars()
        } else {
            showBars()
        }
    }

    func showBars() {
        guard let navigationController else { return }

        if #available(iOS 27.0, *) {
            navigationController.navigationBar.isHidden = true
            navigationController.isNavigationBarHidden = false
        }

        UIView.animate(withDuration: CATransaction.animationDuration()) {
            self.statusBarHidden = false
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        } completion: { _ in
            NotificationCenter.default.post(name: .readerShowingBars, object: nil)

            UIView.setAnimationsEnabled(false)
            if #available(iOS 26.0, *) {
                self.readerToolbar.alpha = 0
                self.readerToolbar.isHidden = false
                self.readerToolbar.superview?.bringSubviewToFront(self.readerToolbar)
            } else {
                if navigationController.toolbar.isHidden {
                    navigationController.toolbar.alpha = 0
                    navigationController.toolbar.isHidden = false
                }
            }
            navigationController.navigationBar.isHidden = false
            self.toolbarView.setPageCounterAppearance(isDark: self.readerControlsUseDarkAppearance)
            self.toolbarView.preparePageCounterForShowing()
            self.toolbarView.thumbnailPageCounterView.alpha = 0
            UIView.setAnimationsEnabled(true)
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                navigationController.navigationBar.alpha = 1
                self.toolbarView.thumbnailPageCounterView.alpha = 1
                if #available(iOS 26.0, *) {
                    self.readerToolbar.alpha = 1
                } else {
                    navigationController.toolbar.alpha = 1
                }
                self.node.backgroundColor = if AppSettings.appearance.useSystemAppearance.get() {
                    .systemBackground
                } else {
                    if AppSettings.appearance.appearance.get() == 0 {
                        .white
                    } else {
                        .black
                    }
                }
                self.updateOpeningTransitionCornerMaskColor()
                self.node.layoutIfNeeded()
            } completion: { _ in
                self.scheduleReaderProgressContrastUpdate()
            }
        }
    }

    func hideBars() {
        guard let navigationController else { return }
        cancelReaderProgressContrastUpdate()

        UIView.animate(withDuration: CATransaction.animationDuration()) {
            self.statusBarHidden = true
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        } completion: { _ in
            self.notifyReaderBarsHidden(immediately: false)

            UIView.animate(withDuration: CATransaction.animationDuration()) {
                navigationController.navigationBar.alpha = 0
                self.toolbarView.thumbnailPageCounterView.alpha = 0

                if #available(iOS 26.0, *) {
                    self.readerToolbar.alpha = 0
                } else {
                    navigationController.toolbar.alpha = 0
                }

                self.node.backgroundColor = self.hiddenControlsBackgroundColor
                self.updateOpeningTransitionCornerMaskColor()
                self.node.layoutIfNeeded()
            } completion: { _ in
                if #available(iOS 27.0, *) {
                    navigationController.isNavigationBarHidden = true
                } else {
                    navigationController.navigationBar.isHidden = true
                }
                if #available(iOS 26.0, *) {
                    self.readerToolbar.isHidden = true
                } else {
                    navigationController.toolbar.isHidden = true
                }
                self.toolbarView.finishHidingPageCounter()
            }
        }
    }
}

private final class ReaderOpeningTransitionCornerMask: UIView {
    private let maskLayer = CAShapeLayer()
    private let fillsBounds: Bool
    var fillColor: UIColor {
        didSet {
            maskLayer.fillColor = fillColor.cgColor
        }
    }

    init(frame: CGRect, fillColor: UIColor, fillsBounds: Bool = false) {
        self.fillColor = fillColor
        self.fillsBounds = fillsBounds
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.addSublayer(maskLayer)
        maskLayer.fillColor = fillColor.cgColor
        maskLayer.fillRule = .evenOdd
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        maskLayer.frame = bounds

        if fillsBounds {
            maskLayer.path = UIBezierPath(rect: bounds).cgPath
            return
        }

        let path = UIBezierPath(rect: bounds)
        let cornerRadius: CGFloat = traitCollection.userInterfaceIdiom == .phone ? 44 : 0
        path.append(UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius))
        maskLayer.path = path.cgPath
    }
}

// MARK: - UIGestureRecognizerDelegate
extension ReaderViewController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: pan.view)
        return velocity.y > velocity.x && (abs(velocity.x) < 40 || abs(velocity.y) > abs(velocity.x) * 3)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let gestureType = String(describing: type(of: gestureRecognizer))
        if
            (gestureRecognizer === contentSwipeDismissGesture
                || gestureType == "_UIParallaxTransitionPanGestureRecognizer"
                || gestureType == "_UIContentSwipeDismissGestureRecognizer"),
            touchIsInScrubber(touch)
        {
            return false
        }

        guard
            gestureRecognizer === barDismissNavigationBarTapGesture
                || gestureRecognizer === barToggleTapGesture
                || gestureRecognizer === barToggleSecondaryTapGesture
        else {
            return true
        }

        var view: UIView? = touch.view
        while let currentView = view {
            // The page counter handles this touch itself; do not also let the
            // reader's background tap gesture hide the controls.
            if currentView === toolbarView.thumbnailPageCounterView {
                return false
            }
            if currentView is UIControl {
                return false
            }
            view = currentView.superview
        }
        return true
    }

}

// MARK: - Keyboard Shortcuts
extension ReaderViewController {
    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let commands = [
            UIKeyCommand(
                title: NSLocalizedString("TURN_PAGE_LEFT"),
                action: #selector(moveLeft),
                input: UIKeyCommand.inputLeftArrow
            ),
            UIKeyCommand(
                title: NSLocalizedString("TURN_PAGE_RIGHT"),
                action: #selector(moveRight),
                input: UIKeyCommand.inputRightArrow
            ),
            UIKeyCommand(
                title: NSLocalizedString("TOGGLE_PAGE_OFFSET"),
                action: #selector(toggleOffset),
                input: "o"
            ),
            UIKeyCommand(
                title: NSLocalizedString("CHAPTER_FORWARD"),
                action: #selector(nextChapter),
                input: ","
            ),
            UIKeyCommand(
                title: NSLocalizedString("CHAPTER_BACKWARD"),
                action: #selector(previousChapter),
                input: "."
            ),
            UIKeyCommand(
                title: NSLocalizedString("OPEN_CHAPTER_LIST"),
                action: #selector(openChapterList),
                input: "\t"
            ),
            UIKeyCommand(
                title: NSLocalizedString("TOGGLE_BARS"),
                action: #selector(toggleBarVisibility),
                input: " "
            ),
            UIKeyCommand(
                title: NSLocalizedString("CLOSE_READER"),
                action: #selector(close),
                input: UIKeyCommand.inputEscape
            )
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc func moveLeft() {
        reader?.moveLeft()
    }

    @objc func moveRight() {
        reader?.moveRight()
    }

    @objc func toggleOffset() {
        reader?.toggleOffset()
    }

    @objc func nextChapter() {
        if let nextChapter = getNextChapter() {
            reader?.setChapter(nextChapter, startPage: 1)
            setChapter(nextChapter)
        }
    }

    @objc func previousChapter() {
        if let previousChaoter = getPreviousChapter() {
            reader?.setChapter(previousChaoter, startPage: 1)
            setChapter(previousChaoter)
        }
    }
}

//
//  MangaManager.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import AidokuRunner
import BackgroundTasks
import CoreData
import Nuke
import UIKit

private struct LibraryRefreshResult: Sendable {
    let index: Int
    let manga: AidokuRunner.Manga?
    let error: String?
}

actor MangaManager {
    static let shared = MangaManager()

    private static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh"
    private static let manualTaskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".manualLibraryRefresh.active"

    private var libraryRefreshTask: Task<(), Never>?
    private var libraryRefreshProgressTask: Task<(), Never>?
    private var onLibraryRefreshProgress: (@MainActor (Progress) -> Void)?

    private var targetCategory: String?
    private var skipReachabilityCheck: Bool = false
    private var manualRefreshJob: Task<Void, Never>?
    private var manualRefreshPending = false
    private var manualRefreshStarted = false
    private var manualRefreshExpired = false
    private var manualRefreshResult: Bool?
    private var manualRefreshCompletion: CheckedContinuation<Bool, Never>?

    private static let maxConcurrentLibraryUpdateTasks = 10

    nonisolated func getNextChapter(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        readingHistory: [String: (page: Int, date: Int)],
        sortAscending: Bool
    ) -> AidokuRunner.Chapter? {
        let resumeLastOpened = AppSettings.library.resumeLastOpenedChapter.get()

        // 1. Resume Reading: Find the most recently read chapter that isn't
        // completed, unless the "resume last opened" option is enabled.
        var selectedChapter: AidokuRunner.Chapter?
        var selectedDate: Int = -1

        for chapter in chapters {
            guard
                let history = readingHistory[chapter.id],
                resumeLastOpened || history.page != -1,
                history.date > selectedDate
            else { continue }

            if chapter.locked {
                let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
                let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
                guard isDownloaded else { continue }
            }

            selectedDate = history.date
            selectedChapter = chapter
        }

        if let selectedChapter {
            return selectedChapter
        }

        // 2. Fallback: Find first uncompleted chapter in sort order (Start Reading)
        let sorted = sortAscending ? chapters : chapters.reversed()

        return sorted.first(where: { chapter in
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
            let isUnlocked = !chapter.locked || isDownloaded
            let history = readingHistory[chapter.id]
            let isCompleted = history?.page ?? 0 == -1

            return isUnlocked && !isCompleted
        })
    }

    /// Fetches stored chapters in canonical source order, along with the next chapter to read.
    /// Display ordering is applied by chapter-list views and must not affect reading progression.
    nonisolated func getNextChapter(
        mangaId: MangaIdentifier,
        fallbackChapters: [AidokuRunner.Chapter]? = nil,
        fetchIfNeeded: Bool = false
    ) async -> (chapters: [AidokuRunner.Chapter], nextChapter: AidokuRunner.Chapter?) {
        let readingHistory = await CoreDataManager.shared.getReadingHistory(mangaId: mangaId)
        var chapters = await CoreDataManager.shared.getChapters(mangaId: mangaId)
            .map { $0.toNew() }

        // chapters are only stored for manga in the library, so fall back to the ones we have loaded
        if chapters.isEmpty {
            if let fallbackChapters, !fallbackChapters.isEmpty {
                chapters = fallbackChapters
            } else if fetchIfNeeded, let source = await SourceManager.shared.source(for: mangaId.sourceKey) {
                let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
                let updatedManga = try? await source.getMangaUpdate(
                    manga: manga,
                    needsDetails: false,
                    needsChapters: true
                )
                chapters = updatedManga?.chapters ?? []
            }
        }

        let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let nextChapter = getNextChapter(
            manga: manga,
            chapters: Array(chapters.reversed()),
            readingHistory: readingHistory,
            sortAscending: true
        )

        return (chapters, nextChapter)
    }
}

// MARK: - Library Managing
extension MangaManager {
    func addToLibrary(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter] = [],
        fetchMangaDetails: Bool = false
    ) async {
        var manga = manga
        var chapters = chapters
        // update manga or chapters
        if fetchMangaDetails || chapters.isEmpty || manga.sourceKey.hasPrefix("komga") {
            if let source = await SourceManager.shared.source(for: manga.sourceKey) {
                manga = (try? await source.getMangaUpdate(
                    manga: manga,
                    needsDetails: fetchMangaDetails || manga.sourceKey.hasPrefix("komga"),
                    needsChapters: chapters.isEmpty
                )) ?? manga
                chapters = manga.chapters ?? chapters
            }
        }
        await CoreDataManager.shared.container.performBackgroundTask { [manga, chapters] context in
            CoreDataManager.shared.addToLibrary(
                manga: manga,
                chapters: chapters,
                context: context
            )
            // add to default category
            let defaultCategory = AppSettings.library.defaultCategory.get()
            if let defaultCategory {
                let hasCategory = CoreDataManager.shared.hasCategory(title: defaultCategory, context: context)
                if hasCategory {
                    CoreDataManager.shared.addCategoriesToManga(
                        mangaId: manga.identifier,
                        categories: [defaultCategory],
                        context: context
                    )
                }
            }
            do {
                try context.save()
            } catch {
                LogManager.logger.error("MangaManager.addToLibrary: \(error.localizedDescription)")
            }
        }
        // add enhanced trackers
        await TrackerManager.shared.bindEnhancedTrackers(manga: manga)

        await LibraryPagePreviewCache.shared.invalidate(mangaId: manga.identifier)
        await CoverPalette.persistIfEligible(manga.identifier)

        let mangaId = manga.identifier
        await MainActor.run {
            NotificationCenter.default.post(name: .addToLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
        }
    }

    func removeFromLibrary(mangaId: MangaIdentifier) async {
        if LibraryBundleFeature.isEnabled {
            await LibraryStackStore.shared.remove(mangaId)
        }
        await LibraryPagePreviewCache.shared.remove(mangaId: mangaId)
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeManga(mangaId: mangaId, context: context)
            CoreDataManager.shared.removeChapters(mangaId: mangaId, context: context)
            CoreDataManager.shared.removeTracks(mangaId: mangaId, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove manga: \(error)")
            }
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .removeFromLibrary, object: mangaId)
        }
        await CoverPalette.reconcile(mangaId)
        await MainActor.run {
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
    }

    func removeFromLibrary(mangaIds: [MangaIdentifier]) async {
        if LibraryBundleFeature.isEnabled {
            for mangaId in mangaIds {
                await LibraryStackStore.shared.remove(mangaId)
            }
        }
        for mangaId in mangaIds {
            await LibraryPagePreviewCache.shared.remove(mangaId: mangaId)
        }
        if mangaIds.count > 100 {
            await UIApplication.shared.appDelegate?.showLoadingIndicator()
        }
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeFromLibrary(ids: mangaIds, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove multiple manga: \(error)")
            }
        }
        await MainActor.run {
            for id in mangaIds {
                NotificationCenter.default.post(name: .removeFromLibrary, object: id)
            }
        }
        await CoverPalette.reconcileAll()
        await MainActor.run {
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
        await UIApplication.shared.appDelegate?.hideLoadingIndicator()
    }

    func restoreToLibrary(
        manga: Manga,
        chapters: [Chapter],
        trackItems: [TrackItem],
        categories: [String]
    ) async {
        let newManga = manga.toNew()
        let newChapters = chapters.map { $0.toNew() }
        let lastOpened = manga.lastOpened
        let lastUpdated = manga.lastUpdated
        let lastUpdatedChapters = manga.lastUpdatedChapters
        let lastChapter = manga.lastChapter
        let lastRead = manga.lastRead
        let dateAdded = manga.dateAdded

        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.addToLibrary(
                manga: newManga,
                chapters: newChapters,
                context: context
            )

            if let libraryObject = CoreDataManager.shared.getLibraryManga(
                mangaId: newManga.identifier,
                context: context
            ) {
                if
                    let lastOpened,
                    let lastUpdated,
                    let lastUpdatedChapters,
                    let dateAdded
                {
                    libraryObject.lastOpened = lastOpened
                    libraryObject.lastUpdated = lastUpdated
                    libraryObject.lastUpdatedChapters = lastUpdatedChapters
                    libraryObject.lastChapter = lastChapter
                    libraryObject.lastRead = lastRead
                    libraryObject.dateAdded = dateAdded
                }
            }

            for item in trackItems {
                CoreDataManager.shared.createTrack(
                    id: item.id,
                    trackerId: item.trackerId,
                    mangaId: item.mangaId,
                    title: item.title,
                    context: context
                )
            }

            for category in categories {
                let hasCategory = CoreDataManager.shared.hasCategory(title: category, context: context)
                if !hasCategory {
                    CoreDataManager.shared.createCategory(title: category, context: context)
                }
            }
            CoreDataManager.shared.addCategoriesToManga(
                mangaId: newManga.identifier,
                categories: categories,
                context: context
            )

            do {
                try context.save()
            } catch {
                LogManager.logger.error(
                    "MangaManager.restoreToLibrary: \(error.localizedDescription)")
            }
        }
        await LibraryPagePreviewCache.shared.invalidate(mangaId: newManga.identifier)
    }

    static func shouldAskForCategories() async -> Bool {
        let categories = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getCategoryTitles(sorted: false, context: context)
        }
        guard !categories.isEmpty else { return false }
        if
            let defaultCategory = AppSettings.library.defaultCategory.get(),
            defaultCategory == "none" || categories.contains(defaultCategory)
        {
            return false
        }
        return true
    }
}

// MARK: - Category Managing
extension MangaManager {
    func setCategories(mangaId: MangaIdentifier, categories: [String]) async {
        await CoreDataManager.shared.setMangaCategories(
            mangaId: mangaId,
            categories: categories
        )
        NotificationCenter.default.post(name: .updateMangaCategories, object: MangaInfo(id: mangaId))
    }
}

// MARK: - Library Updating
extension MangaManager {
    nonisolated func register() {
#if !targetEnvironment(simulator)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { @Sendable [weak self] task in
            guard let self else { return }

            task.expirationHandler = {
                Task {
                    await self.libraryRefreshTask?.cancel()
                }
                task.setTaskCompleted(success: false)
            }

            Task { @Sendable in
                await self.refreshLibrary(category: self.targetCategory, task: task as? ProgressReporting)

                task.setTaskCompleted(success: true)
            }
        }
        if #available(iOS 26.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.manualTaskIdentifier, using: nil) { @Sendable [weak self] task in
                guard let self, let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Task { await self.handleManualRefresh(task) }
            }
        }
#endif
    }

    func scheduleLibraryRefresh(allowImmediateRefresh: Bool = true) {
        let lastUpdated = AppSettings.library.lastUpdated.get()
        let interval: Double = switch AppSettings.library.updateInterval.get() {
            case "12hours": 43200
            case "daily": 86400
            case "2days": 172800
            case "weekly": 604800
            default: 0
        }
        guard interval > 0 else {
#if !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
#endif
            return
        }
        let nextUpdateTime = lastUpdated + interval

        if nextUpdateTime < Date.now {
            // A refresh can finish without updating `lastUpdated` (for
            // example, when it is blocked by the Wi-Fi-only setting). Do not
            // immediately start the same overdue refresh again from its own
            // completion path.
            guard allowImmediateRefresh else { return }
            guard !AppSettings.flags.libraryRefreshInProgress.get() else { return }
            // interval time has passed, refresh now
            Task {
                await refreshLibrary()
            }
        } else {
#if !targetEnvironment(simulator)
            // schedule task for the future
            let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
            request.earliestBeginDate = nextUpdateTime
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = true

            Task {
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                } catch {
                    LogManager.logger.error("Could not schedule library refresh: \(error)")
                }
            }
#endif
        }
    }

    func backgroundRefreshLibrary(category: String? = nil, skipReachabilityCheck: Bool = false) async {
        if let manualRefreshJob {
            await manualRefreshJob.value
            return
        }

        let job = Task {
            await performManualRefresh(category: category, skipReachabilityCheck: skipReachabilityCheck)
        }
        manualRefreshJob = job
        await job.value
        manualRefreshJob = nil
    }

    private func performManualRefresh(category: String?, skipReachabilityCheck: Bool) async {
        targetCategory = category
        self.skipReachabilityCheck = skipReachabilityCheck

#if !targetEnvironment(simulator)
        if #available(iOS 26.0, *), AppSettings.library.backgroundRefresh.get(), !ProcessInfo.processInfo.isMacCatalystApp {
            let request = BGContinuedProcessingTaskRequest(
                identifier: Self.manualTaskIdentifier,
                title: NSLocalizedString("REFRESHING_LIBRARY"),
                subtitle: NSLocalizedString("PROCESSING_ENTRIES")
            )
            request.strategy = .fail
            manualRefreshPending = true
            manualRefreshStarted = false
            manualRefreshExpired = false
            manualRefreshResult = nil
            do {
                try await BGTaskScheduler.shared.submit(request: request)
                let startupTimeout = Task {
                    try? await Task.sleep(for: .seconds(10))
                    manualRefreshStartTimedOut()
                }
                let handled = await withCheckedContinuation { continuation in
                    if let result = manualRefreshResult {
                        continuation.resume(returning: result)
                    } else {
                        manualRefreshCompletion = continuation
                    }
                }
                startupTimeout.cancel()
                if handled { return }
            } catch {
                LogManager.logger.error("Failed to start background library refresh: \(error)")
            }
            manualRefreshPending = false
            manualRefreshResult = nil
        }
#endif

        await refreshLibrary(category: category, isManual: true)
    }

#if !targetEnvironment(simulator)
    @available(iOS 26.0, *)
    private func handleManualRefresh(_ task: BGContinuedProcessingTask) async {
        guard manualRefreshPending else {
            task.setTaskCompleted(success: false)
            return
        }
        manualRefreshStarted = true
        task.expirationHandler = { [weak self] in
            Task { await self?.expireManualRefresh() }
        }
        await refreshLibrary(category: targetCategory, task: task, isManual: true)
        task.setTaskCompleted(success: !manualRefreshExpired)
        finishManualRefresh(handled: true)
    }

    private func expireManualRefresh() {
        manualRefreshExpired = true
        libraryRefreshTask?.cancel()
    }

    private func finishManualRefresh(handled: Bool) {
        manualRefreshPending = false
        manualRefreshResult = handled
        manualRefreshCompletion?.resume(returning: handled)
        manualRefreshCompletion = nil
    }

    private func manualRefreshStartTimedOut() {
        guard manualRefreshPending, !manualRefreshStarted else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.manualTaskIdentifier)
        LogManager.logger.warn("Manual background library refresh did not start; refreshing in app")
        finishManualRefresh(handled: false)
    }
#endif

    /// Refresh manga objects in library.
    func refreshLibrary(
        category: String? = nil,
        forceAll: Bool = false,
        task: (ProgressReporting & Sendable)? = nil,
        isManual: Bool = false
    ) async {
        let tabController = await UIApplication.shared.firstKeyWindow?.rootViewController as? TabBarController
        if let libraryRefreshTask {
            // wait for already running library refresh
            await libraryRefreshTask.value
            return
        }

        // spawn new library refresh
        AppSettings.flags.libraryRefreshInProgress.set(true)
        libraryRefreshTask = Task {
            await doLibraryRefresh(
                category: category,
                skipReachabilityCheck: skipReachabilityCheck,
                forceAll: forceAll,
                task: task,
                refreshStarted: {
                    await tabController?.showLibraryRefreshView(isManual: isManual)
                    self.onLibraryRefreshProgress = { progress in
                        tabController?.setLibraryRefreshProgress(Float(progress.fractionCompleted))
                        task?.progress.totalUnitCount = progress.totalUnitCount
                        task?.progress.completedUnitCount = progress.completedUnitCount
                        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
                            task.updateTitle(
                                NSLocalizedString("REFRESHING_LIBRARY"),
                                subtitle: String(format: NSLocalizedString("%i_OF_%i"), progress.completedUnitCount, progress.totalUnitCount)
                            )
                        }
                    }
                }
            )
            libraryRefreshTask = nil
            AppSettings.flags.libraryRefreshInProgress.reset()
        }
        await libraryRefreshTask?.value
        await tabController?.finishLibraryRefreshView()

        // A completed library refresh is an explicit Komga sync trigger. Run
        // it in the background so refreshing the library does not block the
        // library UI from updating while remote progress is fetched.
        Task(priority: .utility) {
            await KomgaLibraryProgressSyncCoordinator.shared.syncIfNeeded(trigger: .libraryRefresh)
        }

        onLibraryRefreshProgress = nil

        self.targetCategory = nil
        self.skipReachabilityCheck = false

        NotificationCenter.default.post(name: .updateLibrary, object: nil)

        scheduleLibraryRefresh(allowImmediateRefresh: false)
    }

    /// Check if a manga should skip updating based on skip options.
    private nonisolated func shouldSkip(
        manga: Manga,
        options: [String],
        excludedCategories: [String] = [],
        loadedSourceKeys: Set<String>,
        context: NSManagedObjectContext
    ) -> Bool {
        // update strategy is never
        if manga.updateStrategy == .never {
            return true
        }
        // next update time hasn't been reached
        if let nextUpdateTime = manga.nextUpdateTime {
            if nextUpdateTime > Date() {
                return true
            }
        }
        // source is missing
        if !loadedSourceKeys.contains(manga.sourceId) {
            return true
        }
        // completed
        if options.contains("completed") && manga.status == .completed {
            return true
        }
        // has unread chapters
        if options.contains("hasUnread") && CoreDataManager.shared.unreadCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) > 0 {
            return true
        }
        // has no read chapters
        if options.contains("notStarted") && CoreDataManager.shared.readCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) == 0 {
            return true
        }

        if !excludedCategories.isEmpty {
            // check if excluded via category
            let categories = CoreDataManager.shared.getCategories(
                mangaId: manga.identifier,
                context: context
            ).compactMap { $0.title }

            if !categories.isEmpty {
                if excludedCategories.contains(where: categories.contains) {
                    return true
                }
            }
        }

        return false
    }

    private nonisolated static func fetchLibraryUpdate(
        index: Int,
        sourceId: String,
        manga: AidokuRunner.Manga,
        updateMetadata: Bool
    ) async -> LibraryRefreshResult {
        guard let source = await SourceManager.shared.source(for: sourceId) else {
            return .init(index: index, manga: nil, error: "source unavailable")
        }
        do {
            let updated = try await source.getMangaUpdate(
                manga: manga, needsDetails: updateMetadata, needsChapters: true
            )
            return .init(index: index, manga: updated, error: nil)
        } catch {
            return .init(index: index, manga: nil, error: String(describing: error))
        }
    }

    private func applyLibraryUpdate(
        _ newManga: AidokuRunner.Manga,
        to manga: Manga,
        updateMetadata: Bool
    ) async -> NotificationManager.NewChaptersSummary? {
        let mangaId = manga.identifier
        let mangaTitle = manga.title
        return await CoreDataManager.shared.container.performBackgroundTask { context in
            guard
                let libraryObject = CoreDataManager.shared.getLibraryManga(mangaId: mangaId, context: context),
                let mangaObject = libraryObject.manga
            else {
                return nil
            }

            if updateMetadata {
                mangaObject.load(from: newManga)
            }

            guard let chapters = newManga.chapters, !chapters.isEmpty else { return nil }

            let newChapters = CoreDataManager.shared.setChapters(chapters, mangaId: mangaId, context: context)
            var notifiableCount = 0
            if !newChapters.isEmpty {
                let scanlatorFilter = mangaObject.scanlatorFilter ?? []
                for chapter in newChapters
                where
                    mangaObject.langFilter != nil ? chapter.lang == mangaObject.langFilter : true
                    && !scanlatorFilter.isEmpty ? scanlatorFilter.contains(chapter.scanlator ?? "") : true
                {
                    CoreDataManager.shared.createMangaUpdate(
                        mangaId: mangaId,
                        chapterObject: chapter,
                        context: context
                    )
                    notifiableCount += 1
                }
                libraryObject.lastChapter = chapters.compactMap { $0.dateUploaded }.max()
                libraryObject.lastUpdatedChapters = Date.now
            }

            if updateMetadata || !newChapters.isEmpty {
                libraryObject.lastUpdated = Date.now
            }

            if context.hasChanges {
                try? context.save()
            }

            guard notifiableCount > 0 else { return nil }
            let title = mangaObject.title.isEmpty ? (mangaTitle ?? "") : mangaObject.title
            return NotificationManager.NewChaptersSummary(
                mangaIdentifier: mangaId,
                mangaTitle: title,
                chapterCount: notifiableCount
            )
        }
    }

    private func doLibraryRefresh(
        category: String?,
        skipReachabilityCheck: Bool,
        forceAll: Bool,
        task: ProgressReporting? = nil,
        refreshStarted: (() async -> Void)? = nil
    ) async {
        // make sure user agent and sources have loaded before doing library refresh
        _ = await UserAgentProvider.shared.getUserAgent()
        await SourceManager.shared.waitForSourcesLoad()

        // process failed tracker updates first
        await TrackerManager.shared.processPendingUpdates()

        // fetch all library items from db
        let allManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(category: category, context: context).compactMap { $0.manga?.toManga() }
        }

        // ensure there are manga to update
        guard !allManga.isEmpty else {
            // An empty library is still a completed refresh. Advancing this
            // timestamp prevents the scheduler from continuously retrying the
            // same overdue refresh.
            AppSettings.library.lastUpdated.set(Date.now)
            return
        }

        // check if connected to wi-fi
        if
            !skipReachabilityCheck,
            AppSettings.library.updateOnlyOnWifi.get(),
            Reachability.getConnectionType() != .wifi
        {
            return
        }

        let skipOptions = forceAll ? [] : AppSettings.library.skipTitles.get()
        let excludedCategories = forceAll ? [] : AppSettings.library.excludedUpdateCategories.get().filter { $0 != category }
        let updateMetadata = forceAll || AppSettings.library.refreshMetadata.get()

        await refreshStarted?()

        let allLoadedSourceKeys = await Set(SourceManager.shared.getLoadedSources().map { $0.key })

        // filter items that we should skip
        let filteredManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            allManga.filter { manga in
                !self.shouldSkip(
                    manga: manga,
                    options: skipOptions,
                    excludedCategories: excludedCategories,
                    loadedSourceKeys: allLoadedSourceKeys,
                    context: context
                )
            }
        }

        let total = filteredManga.count
        var completed = 0

        let isBackground = await UIApplication.shared.applicationState != .active
        let notificationsEnabled = isBackground && NotificationManager.shared.isEnabled()
        var pendingNotifications: [NotificationManager.NewChaptersSummary] = []

        let parallelCount = min(max(AppSettings.general.parallelLibraryRefreshes.get(), 1), 8)
        let newDetails = await withTaskGroup(of: LibraryRefreshResult.self, returning: [Int: AidokuRunner.Manga].self) { group in
            var results: [Int: AidokuRunner.Manga] = [:]
            let progress = Progress(totalUnitCount: Int64(total))
            var nextIndex = 0

            for _ in 0..<min(parallelCount, total) {
                let index = nextIndex
                let manga = filteredManga[index]
                let sourceId = manga.sourceId
                let requestManga = manga.toNew()
                group.addTask {
                    await Self.fetchLibraryUpdate(
                        index: index, sourceId: sourceId, manga: requestManga, updateMetadata: updateMetadata
                    )
                }
                nextIndex += 1
            }

            while let fetched = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }

                let manga = filteredManga[fetched.index]
                if let newManga = fetched.manga {
                    if updateMetadata {
                        results[manga.hashValue] = newManga
                    }
                    let summary = await applyLibraryUpdate(newManga, to: manga, updateMetadata: updateMetadata)
                    if notificationsEnabled, let summary {
                        pendingNotifications.append(summary)
                    }
                } else {
                    LogManager.logger.error(
                        "Library refresh failed for \(manga.title ?? manga.id) [\(manga.sourceId)/\(manga.id)]: \(fetched.error ?? "unknown error")"
                    )
                }

                completed += 1
                progress.completedUnitCount = Int64(completed)
                updateLibraryRefreshProgress(progress)

                // Refill after applying the result so a setting of 1 retains
                // the existing one-at-a-time refresh behavior.
                if nextIndex < total, !Task.isCancelled {
                    let index = nextIndex
                    let nextManga = filteredManga[index]
                    let sourceId = nextManga.sourceId
                    let requestManga = nextManga.toNew()
                    group.addTask {
                        await Self.fetchLibraryUpdate(
                            index: index, sourceId: sourceId, manga: requestManga, updateMetadata: updateMetadata
                        )
                    }
                    nextIndex += 1
                }
            }

            return results
        }

        // The final update is buffered; deliver it before completing the
        // background task so its Live Activity cannot end one item behind.
        await libraryRefreshProgressTask?.value

        if notificationsEnabled, !pendingNotifications.isEmpty {
            await NotificationManager.shared.notifyNewChapters(pendingNotifications)
        }

        if updateMetadata {
            for mangaItem in filteredManga {
                guard let newInfo = newDetails[mangaItem.hashValue] else { continue }
                if let oldCoverURL = mangaItem.coverUrl,
                   oldCoverURL != newInfo.cover.flatMap(URL.init(string:)) {
                    await CoverPalette.invalidate(mangaItem.identifier)
                    await CoverPalette.forgetMemory(for: oldCoverURL.absoluteString)
                    await LibraryPagePreviewCache.shared.invalidateCoverCache(
                        for: oldCoverURL,
                        sourceKey: mangaItem.sourceId
                    )
                }
                mangaItem.load(from: newInfo.toOld())
            }
        }

        AppSettings.library.lastUpdated.set(Date.now)

        Task(priority: .utility) {
            await LibraryPagePreviewCache.shared.prewarmLibrary()
        }
    }

    private func updateLibraryRefreshProgress(_ progress: Progress) {
        libraryRefreshProgressTask?.cancel()
        libraryRefreshProgressTask = Task {
            // buffer progress updates by 100ms
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            await onLibraryRefreshProgress?(progress)
        }
    }
}

// MARK: - Detail Editing
extension MangaManager {
    // sets uploaded cover image and returns the new cover url
    func setCover(manga: AidokuRunner.Manga, cover: PlatformImage) async -> String? {
        if manga.isLocal() {
            let url = await LocalFileManager.shared.setCover(for: manga.key, image: cover)
            if url != nil {
                await CoverPalette.invalidate(manga.identifier)
                if let oldURL = manga.cover { await CoverPalette.forgetMemory(for: oldURL) }
            }
            return url
        }

        // upload cover image to Documents/Covers/id.png
        let documentsDirectory = FileManager.default.documentDirectory
        let targetDirectory = documentsDirectory.appendingPathComponent("Covers")
        let ext = if #available(iOS 17.0, *) {
            "heic"
        } else {
            "png"
        }
        var targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        while targetUrl.exists {
            targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        }
        targetDirectory.createDirectory()
        do {
            let data = if #available(iOS 17.0, *) {
                cover.heicData()
            } else {
                cover.pngData()
            }
            try data?.write(to: targetUrl)
        } catch {
            LogManager.logger.error("MangaManager.setMangaCover: \(error.localizedDescription)")
            return nil
        }

        // set cover in coredata
        let coverUrl = "aidoku-image:///Covers/\(targetUrl.lastPathComponent)"
        await CoreDataManager.shared.setCover(
            mangaId: manga.identifier,
            coverUrl: coverUrl
        )
        await CoverPalette.invalidate(manga.identifier)
        if let oldURL = manga.cover { await CoverPalette.forgetMemory(for: oldURL) }

        return coverUrl
    }

    func resetCover(manga: AidokuRunner.Manga) async -> String? {
        let source = await SourceManager.shared.source(for: manga.sourceKey)
        let cover: String?
        if let source {
            let newManga = try? await source.getMangaUpdate(
                manga: manga,
                needsDetails: true,
                needsChapters: false
            )
            cover = newManga?.cover
        } else {
            cover = nil
        }

        // Clearing the override must also work when the source has disappeared.
        let originalCover = await CoreDataManager.shared.setCover(
            mangaId: manga.identifier,
            coverUrl: cover,
            original: true
        )
        await CoverPalette.invalidate(manga.identifier)
        if let originalCover { await CoverPalette.forgetMemory(for: originalCover) }
        if originalCover != cover, let originalCover, let url = URL(string: originalCover)?.toAidokuFileUrl() {
            url.removeItem()
        }
        return cover
    }
}

// MARK: Migration
extension MangaManager {
    func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async {
        let newDetails = await fetchNewDetails(
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            progressReport: { counter in
                if let progressReport {
                    progressReport(Float(counter) / Float(fromSeries.count * 2))
                }
            }
        )

        await withTaskGroup(of: (from: AidokuRunner.Manga, to: AidokuRunner.Manga)?.self) { group in
            let batchSize = 10
            var counter = fromSeries.count

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                for oldManga in batch {
                    group.addTask {
                        guard
                            let details = newDetails[oldManga.key]
                        else { return nil }

                        let newManga = details.0
                        let newChapters = details.1

                        return await Self.migrate(
                            copy: copy,
                            forceRemoveFromLibrary: forceRemoveFromLibrary,
                            from: oldManga,
                            to: newManga,
                            withChapters: newChapters
                        )
                    }
                }

                for await result in group {
                    counter += 1
                    if let progressReport {
                        progressReport(Float(counter) / Float(fromSeries.count * 2))
                    }
                    if let result {
                        if !copy {
                            await TrackerManager.shared.bindEnhancedTrackers(manga: result.to)
                            NotificationCenter.default.post(name: .migratedManga, object: result)
                        }
                    }
                }
            }
        }
    }

    private static func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool,
        from oldManga: AidokuRunner.Manga,
        to newManga: AidokuRunner.Manga,
        withChapters newChapters: [AidokuRunner.Chapter],
    ) async -> (AidokuRunner.Manga, AidokuRunner.Manga)? {
        // migrate settings
        if let readingMode = UserDefaults.standard.string(forKey: "Reader.readingMode.\(oldManga.identifier)") {
            UserDefaults.standard.set(readingMode, forKey: "Reader.readingMode.\(newManga.identifier)")
            if !copy {
                UserDefaults.standard.removeObject(forKey: "Reader.readingMode.\(oldManga.identifier)")
            }
        }

        // add new item to library if copying
        if copy {
            let inLibrary = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
                let storedNewManga = CoreDataManager.shared.getManga(
                    mangaId: newManga.identifier,
                    context: context
                )
                guard let storedNewManga else {
                    return false // add to library
                }
                // update details
                storedNewManga.load(from: newManga)
                // update chapters
                CoreDataManager.shared.setChapters(
                    newChapters,
                    mangaId: newManga.identifier,
                    context: context
                )
                return true
            }
            if !inLibrary {
                await MangaManager.shared.addToLibrary(
                    manga: newManga,
                    chapters: newChapters
                )
            }
        }

        // migrate/copy data
        let result: (AidokuRunner.Manga, AidokuRunner.Manga)? = await CoreDataManager.shared.container.performBackgroundTask { context in
            do {
                // update manga object in library with new data
                // remove old entry if the new one already exists in library
                if !copy {
                    var mangaObjectToUpdate: MangaObject?

                    // new is already in library
                    if newManga.key != oldManga.key, let storedNewManga = CoreDataManager.shared.getManga(
                        mangaId: newManga.identifier,
                        context: context
                    ) {
                        // update the object in the library with the new details we fetched already
                        mangaObjectToUpdate = storedNewManga
                        // remove old entry
                        CoreDataManager.shared.removeManga(
                            mangaId: oldManga.identifier,
                            context: context
                        )
                    } else {
                        // get existing old object to replace data with new details
                        mangaObjectToUpdate = CoreDataManager.shared.getManga(
                            mangaId: oldManga.identifier,
                            context: context
                        )
                    }

                    mangaObjectToUpdate?.load(from: newManga)
                }

                // copy categories
                if copy {
                    let categories = CoreDataManager.shared.getCategories(
                        mangaId: oldManga.identifier,
                        context: context
                    )
                    CoreDataManager.shared.addCategoriesToManga(
                        mangaId: newManga.identifier,
                        categories: categories,
                        context: context
                    )
                }

                // migrate history
                let storedOldHistory = CoreDataManager.shared.getHistoryForManga(
                    mangaId: oldManga.identifier,
                    context: context
                )

                var maxChapterRead = storedOldHistory
                    .compactMap { history -> NSNumber? in
                        if history.completed, let chapterNum = history.chapter?.chapter {
                            return chapterNum
                        } else {
                            return nil
                        }
                    }
                    .max { $0.decimalValue < $1.decimalValue }?
                    .floatValue

                if maxChapterRead == nil || maxChapterRead == -1 {
                    // try finding max volume read instead, in case of no chapters
                    maxChapterRead = storedOldHistory
                        .compactMap { $0.chapter?.volume != nil ? $0.chapter : nil }
                        .max { $0.volume!.decimalValue < $1.volume!.decimalValue }?
                        .volume?.floatValue
                }

                // remove old chapters and history
                if !copy {
                    CoreDataManager.shared.removeChapters(
                        mangaId: oldManga.identifier,
                        context: context
                    )

                    CoreDataManager.shared.removeHistory(
                        mangaId: oldManga.identifier,
                        context: context
                    )

                    // store new chapters
                    CoreDataManager.shared.setChapters(
                        newChapters,
                        mangaId: newManga.identifier,
                        context: context
                    )
                }

                // mark new chapters as read
                if let maxChapterRead {
                    var chaptersToMark = newChapters.filter({ $0.chapterNumber ?? Float.greatestFiniteMagnitude <= maxChapterRead })
                    if chaptersToMark.isEmpty {
                        // fall back to using volume numbers instead, in case the source we're migrating to uses volumes
                        chaptersToMark = newChapters.filter({ $0.volumeNumber ?? Float.greatestFiniteMagnitude <= maxChapterRead })
                    }
                    if !chaptersToMark.isEmpty {
                        CoreDataManager.shared.setCompleted(
                            chapterIds: chaptersToMark.map {
                                .init(sourceKey: newManga.sourceKey, mangaKey: newManga.key, chapterKey: $0.key)
                            },
                            context: context
                        )
                    }
                }

                // migrate trackers
                let trackItems = CoreDataManager.shared.getTracks(
                    mangaId: oldManga.identifier,
                    context: context
                )

                for item in trackItems {
                    guard
                        let trackId = item.id,
                        let trackerId = item.trackerId,
                        !CoreDataManager.shared.hasTrack(
                            trackerId: trackerId,
                            mangaId: newManga.identifier,
                            context: context
                        ),
                        let tracker = TrackerManager.getTracker(id: trackerId),
                        tracker.canRegister(mangaId: newManga.identifier)
                    else {
                        if !copy && newManga.identifier != oldManga.identifier {
                            context.delete(item)
                        }
                        continue
                    }

                    if copy {
                        CoreDataManager.shared.createTrack(
                            id: trackId,
                            trackerId: trackerId,
                            mangaId: newManga.identifier,
                            title: item.title,
                            context: context
                        )
                    } else {
                        item.sourceId = newManga.sourceKey
                        item.mangaId = newManga.key
                    }
                }

                try context.save()

                return (from: oldManga, to: newManga)
            } catch {
                LogManager.logger.error("Error migrating manga \(oldManga.key): \(error)")
                return nil
            }
        }

        if copy && result != nil {
            // remove old item from library
            if forceRemoveFromLibrary {
                await shared.removeFromLibrary(mangaId: oldManga.identifier)
            } else {
                await MainActor.run {
                    NotificationCenter.default.post(name: .updateLibrary, object: nil)
                }
            }
        }

        return result
    }

    private func fetchNewDetails(
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]],
        progressReport: (Int) -> Void
    ) async -> [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])] {
        await withTaskGroup(
            of: (String, AidokuRunner.Manga, [AidokuRunner.Chapter])?.self,
            returning: [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])].self
        ) { group in
            let batchSize = 5
            var ret: [String: (AidokuRunner.Manga, [AidokuRunner.Chapter])] = [:]
            var counter = 0

            for i in stride(from: 0, to: fromSeries.count, by: batchSize) {
                let batch = Array(fromSeries[i..<min(i + batchSize, fromSeries.count)])

                for oldManga in batch {
                    group.addTask {
                        guard
                            let newManga = toSeries[oldManga.identifier],
                            let newManga,
                            let source = await SourceManager.shared.source(for: newManga.sourceKey)
                        else { return nil }

                        let newChapters = withChapters[oldManga.identifier]

                        let updatedManga = try? await source.getMangaUpdate(
                            manga: newManga,
                            needsDetails: true,
                            needsChapters: newChapters == nil
                        )

                        let mangaDetails = updatedManga ?? newManga
                        let chapters = newChapters ?? updatedManga?.chapters ?? []

                        return (oldManga.key, mangaDetails, chapters)
                    }
                }

                // wait for all results in batch to finish before continuing
                for await result in group {
                    counter += 1
                    progressReport(counter)
                    if let result {
                        ret[result.0] = (result.1, result.2)
                    }
                }
            }

            return ret
        }
    }
}

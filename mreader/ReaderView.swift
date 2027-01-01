import SwiftUI
import ImageIO
import UIKit
import Combine
import os

struct ReaderContainerView: View {
    @State private var comic: ComicBook
    let showsControlsForTesting: Bool
    let nextComic: ComicBook?
    let onOpenNext: ((ComicBook) -> Void)?
    let onComicUpdate: (ComicBook) -> Void
    @State private var manager = ComicManager()
    @State private var isLoaded = false
    @State private var loadFailed = false

    init(
        comic: ComicBook,
        showsControlsForTesting: Bool = false,
        nextComic: ComicBook? = nil,
        onOpenNext: ((ComicBook) -> Void)? = nil,
        onComicUpdate: @escaping (ComicBook) -> Void
    ) {
        _comic = State(initialValue: comic)
        self.showsControlsForTesting = showsControlsForTesting
        self.nextComic = nextComic
        self.onOpenNext = onOpenNext
        self.onComicUpdate = onComicUpdate
    }
    
    var body: some View {
        Group {
            if isLoaded {
                ReaderView(
                    manager: manager,
                    comic: $comic,
                    showsControlsForTesting: showsControlsForTesting,
                    nextComic: nextComic,
                    onOpenNext: onOpenNext
                ) { updatedComic in
                    onComicUpdate(updatedComic)
                }
            } else if loadFailed {
                ContentUnavailableView("reader.loadFailed".localized, systemImage: "exclamationmark.triangle")
            } else {
                ProgressView("reader.parsing".localized)
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            guard !isLoaded && !loadFailed else { return }
            Task {
                let result = await ReaderPageSourceService.loadPages(for: comic)
                if let result {
                    if comic.sourceType == .komga,
                       let remoteProgress = try? await KomgaProvider.remoteReadingProgressSnapshot(for: comic),
                       remoteProgress.updatedAt > comic.progressUpdatedAt {
                        // Progress is a timestamped state, not a monotonic maximum. A newer
                        // explicit reset to page 0 must not be resurrected by an older local
                        // furthest-page value.
                        let remoteIndex = min(max(remoteProgress.pageIndex, 0), max(0, result.pages.count - 1))
                        comic.currentPageIndex = remoteIndex
                        comic.furthestPageIndex = remoteIndex
                        comic.progressUpdatedAt = remoteProgress.updatedAt
                        comic.scrollProgress = 0
                        comic.scrollPageProgress = 0
                        onComicUpdate(comic)
                    }
                    if comic.sourceType == .opds, comic.totalPages != result.pages.count {
                        comic.totalPages = result.pages.count
                        comic.remotePageCount = result.pages.count
                        comic.currentPageIndex = min(comic.currentPageIndex, max(0, result.pages.count - 1))
                        onComicUpdate(comic)
                    }
                    // 在 Reader 第一次创建前完成阅读预设检测（审查 #17）：
                    // 长条漫画第一次出现时就已经是 continuousScroll + fitWidth + 8192，
                    // 不会先产生一套 4096 普通阅读器。
                    // 远程源（Komga/OPDS）不做阻塞式检测：无缓存时先显示当前页，
                    // 由 ReaderView 后台检测（项13），避免首开串行下载第 3/4/5 页。
                    if !comic.hasInitializedReadingPreset, comic.sourceType == .local {
                        let preset = await InitialReadingPresetDetector.detect(
                            comic: comic,
                            pages: result.pages
                        )
                        comic.readingModeRaw = preset.readingMode.rawValue
                        comic.pageTurnAnimationRaw = preset.pageTurnAnimation.rawValue
                        comic.imageFitModeRaw = preset.imageFitMode.rawValue
                        comic.isAutoOCRMagnificationEnabled = false
                        comic.isAutoTranslationEnabled = false
                        comic.hasInitializedReadingPreset = true
                        comic.metadataUpdatedAt = Date()
                        onComicUpdate(comic)
                    }
                    // 连续滚动的占位高度依赖页面几何。本地源只读图片头部即可拿到真实
                    // 宽高比，所以在首屏出现前用有限预算登记前若干页，避免长条漫画
                    // 先按兜底比例布局、图片落地后再整体重排（审查 #17）。
                    if comic.sourceType == .local {
                        await PageGeometryStore.shared.preloadSizes(for: result.pages, around: comic.currentPageIndex)
                    }
                    // Present the reader before any 8192px warm-up.
                    manager.applyLoadedPages(result)
                    isLoaded = true
                } else {
                    loadFailed = true
                }
            }
        }
        .onDisappear {
            // ReaderView 必须先用仍然存在的页面数保存进度，再释放安全作用域和页面。
            DispatchQueue.main.async {
                manager.stopAccessing()
            }
        }
    }

}

nonisolated enum ReadingMode: String, CaseIterable {
    case horizontalPage
    case verticalPage
    case continuousScroll
    case infiniteScroll
    case doublePage
    case guidedPanel

    var isScrollingMode: Bool { self == .continuousScroll || self == .infiniteScroll }
}

nonisolated enum ReadingDirection: String, CaseIterable {
    case leftToRight
    case rightToLeft
}

nonisolated enum PageTurnAnimation: String, CaseIterable {
    case none
    case slide
    case fade
    case curl
}

nonisolated enum ImageFitMode: String, CaseIterable {
    case fitScreen
    case fitWidth
    case fitHeight
    case original
}

nonisolated enum TranslationProgressEffect: String, CaseIterable, Sendable {
    static let defaultsKey = "ai_translation_progress_effect"
    static let defaultEffect: Self = .bubblePulse

    case bubblePulse
    case marquee

    var localizedTitle: String {
        switch self {
        case .bubblePulse:
            return "ocr.translationProgressEffect.bubblePulse".localized
        case .marquee:
            return "ocr.translationProgressEffect.marquee".localized
        }
    }
}

nonisolated enum TranslationProgressRegionPolicy {
    static let maximumRegionCount = 24

    static func regions(from analysis: MangaPageAnalysis) -> [MangaVisionRegion] {
        let balloons = MangaVisionRegionPostProcessor.deduplicated(
            analysis.balloons.filter { region in
                let area = MangaPageCoordinateSpace.area(region.normalizedRect)
                return region.confidence >= 0.30
                    && area > 0
                    && area <= 0.20
            },
            iouThreshold: 0.58,
            containmentThreshold: 0.90
        )
        if !balloons.isEmpty {
            return Array(balloons.prefix(maximumRegionCount))
        }

        let textRegions = MangaVisionRegionPostProcessor.deduplicated(
            analysis.texts.filter { region in
                let area = MangaPageCoordinateSpace.area(region.normalizedRect)
                return region.confidence >= 0.35
                    && area > 0
                    && area <= 0.16
            },
            iouThreshold: 0.58,
            containmentThreshold: 0.88
        )
        return Array(textRegions.prefix(maximumRegionCount))
    }
}

/// 缩放 / 平移的纯几何计算，独立于视图以便直接测试。
///
/// 关键点：图片**不一定**铺满 viewport。`fitScreen` / `fitHeight` 会留下上下或左右留白，
/// `original` 甚至允许真实图片矩形小于容器。因此边界不能写成 `imageRect * (scale - 1) / 2`，
/// 必须看“缩放后的图片有没有超出 viewport”。
nonisolated enum ZoomPanGeometry {
    /// 各轴允许的最大平移距离。缩放后仍未铺满 viewport 的轴不允许平移（避免拖出空白）。
    static func panLimits(imageRect: CGRect, containerSize: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1,
              imageRect.width > 0, imageRect.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        return CGSize(
            width: max((imageRect.width * scale - containerSize.width) / 2, 0),
            height: max((imageRect.height * scale - containerSize.height) / 2, 0)
        )
    }

    static func clampedOffset(_ proposed: CGSize, limits: CGSize) -> CGSize {
        CGSize(
            width: min(max(proposed.width, -limits.width), limits.width),
            height: min(max(proposed.height, -limits.height), limits.height)
        )
    }
}

/// Reader 手势之间的最小协调规则。
///
/// 放大状态由页内图片回传给外层翻页容器；单页使用一个 Bool，双页使用按页维护的
/// Set。把门控规则集中在这里，避免 SwiftUI 手势组合的实现细节和阈值在多个 View
/// 中漂移，也让“只要还有一页放大就不能翻整组”可以直接做单元测试。
nonisolated enum ReaderGestureGate {
    static let zoomedScaleThreshold: CGFloat = 1.05

    static func isZoomed(scale: CGFloat) -> Bool {
        scale > zoomedScaleThreshold
    }

    static func allowsSinglePageTurn(isZoomed: Bool) -> Bool {
        !isZoomed
    }

    static func allowsDoublePageTurn(zoomedPageIndexes: Set<Int>) -> Bool {
        zoomedPageIndexes.isEmpty
    }

    /// 连续滚动必须把单指拖拽完整交给外层 UIScrollView。即便使用一个永不识别的
    /// DragGesture，highPriorityGesture 仍会参与手势仲裁并让滚动出现“划不动/偶尔动一下”。
    static func allowsSingleFingerPan(readingMode: ReadingMode) -> Bool {
        readingMode != .continuousScroll && readingMode != .infiniteScroll
    }
}

/// fit-width 解码只需要保证“显示宽度”达到屏幕需要的像素数；固定 8192 最长边会让
/// 普通长页做无谓大解码。返回离散档位，保证 ReaderImageCache 可以跨请求稳定复用。
nonisolated enum ReaderFitWidthDecodePolicy {
    static let tiers: [CGFloat] = [4096, 6144, 8192]
    static let defaultUnknownPixelSize: CGFloat = 6144
    static let maximumPixelSize: CGFloat = 8192

    static func maxPixelSize(
        sourceSize: CGSize?,
        viewportWidthPoints: CGFloat,
        displayScale: CGFloat
    ) -> CGFloat {
        guard let sourceSize,
              sourceSize.width > 1,
              sourceSize.height > 1 else {
            return defaultUnknownPixelSize
        }
        return maxPixelSize(
            aspectRatio: sourceSize.height / sourceSize.width,
            viewportWidthPoints: viewportWidthPoints,
            displayScale: displayScale
        )
    }

    static func maxPixelSize(
        aspectRatio: CGFloat,
        viewportWidthPoints: CGFloat,
        displayScale: CGFloat
    ) -> CGFloat {
        guard aspectRatio > 0,
              viewportWidthPoints > 1,
              displayScale > 0 else {
            return defaultUnknownPixelSize
        }
        let requiredLongSide = max(4096, viewportWidthPoints * displayScale * max(aspectRatio, 1))
        return tiers.first(where: { $0 >= requiredLongSide }) ?? maximumPixelSize
    }

    /// Continuous-scroll preload runs before every page has its own geometry. Reuse a
    /// neighbouring strip ratio when possible; if no geometry exists yet, callers can
    /// deliberately choose the maximum tier so the warm decode cannot become a useless
    /// 6144px entry that must be decoded again at 8192px when the page reaches the viewport.
    static func preloadMaxPixelSize(
        sourceSize: CGSize?,
        inferredAspectRatio: CGFloat?,
        viewportWidthPoints: CGFloat,
        displayScale: CGFloat,
        unknownPixelSize: CGFloat
    ) -> CGFloat {
        if let sourceSize,
           sourceSize.width > 1,
           sourceSize.height > 1 {
            return maxPixelSize(
                sourceSize: sourceSize,
                viewportWidthPoints: viewportWidthPoints,
                displayScale: displayScale
            )
        }
        if let inferredAspectRatio, inferredAspectRatio > 0 {
            return maxPixelSize(
                aspectRatio: inferredAspectRatio,
                viewportWidthPoints: viewportWidthPoints,
                displayScale: displayScale
            )
        }
        return tiers.first(where: { $0 >= unknownPixelSize }) ?? maximumPixelSize
    }
}

nonisolated enum ReaderContinuousScrollPolicy {
    static let maximumAutomaticPageJump = 12
    static let maximumStabilizingPageJump = 2

    static func shouldAcceptVisiblePage(
        current: Int,
        observed: Int,
        pageCount: Int,
        isStabilizing: Bool,
        isUserInteracting: Bool
    ) -> Bool {
        guard pageCount > 0,
              observed >= 0,
              observed < pageCount else { return false }
        let distance = abs(observed - current)
        if isStabilizing && distance > maximumStabilizingPageJump {
            return false
        }
        if !isUserInteracting && distance > maximumAutomaticPageJump {
            return false
        }
        return true
    }

    static func isStaleFirstPageFrame(_ frame: CGRect, offsetFromTop: CGFloat, viewportHeight: CGFloat) -> Bool {
        // At the end of a tall first strip, the viewport can be many screens from
        // the top. Its first row should still start at approximately -offsetFromTop.
        let tolerance = max(viewportHeight * 0.42, 140)
        return offsetFromTop > tolerance && abs(frame.minY + offsetFromTop) > tolerance
    }

    /// targetFrame 是目标页在 scroll coordinate-space 中的实时 frame。
    /// 只基于当前 contentOffset + 目标页实时 frame 做页内恢复，不再累计 0..<N 的估算页高。
    static func alignedContentOffsetY(
        currentOffsetY: CGFloat,
        targetFrame: CGRect,
        pageProgress: CGFloat,
        minimumOffsetY: CGFloat,
        maximumOffsetY: CGFloat
    ) -> CGFloat {
        guard targetFrame.height > 1 else {
            return min(max(currentOffsetY, minimumOffsetY), maximumOffsetY)
        }
        let normalizedProgress = min(max(pageProgress, 0), 1)
        let pageOffset = min(
            max(targetFrame.height * normalizedProgress, 0),
            max(targetFrame.height - 1, 0)
        )
        return min(
            max(currentOffsetY + targetFrame.minY + pageOffset, minimumOffsetY),
            maximumOffsetY
        )
    }
}

/// Downward reader dismissal is deliberately a two-finger-only gesture. The
/// UIKit recognizer can remain in a recognized state after one finger of a
/// two-finger gesture lifts, so every active update must revalidate touch count.
nonisolated enum ReaderProgressStripPolicy {
    static func clampedPageIndex(_ pageIndex: Int, totalPages: Int) -> Int {
        guard totalPages > 0 else { return 0 }
        return min(max(pageIndex, 0), totalPages - 1)
    }

    static func pageIndex(forFraction fraction: CGFloat, totalPages: Int) -> Int {
        guard totalPages > 1 else { return 0 }
        let normalized = min(max(fraction, 0), 1)
        return clampedPageIndex(
            Int((normalized * CGFloat(totalPages - 1)).rounded()),
            totalPages: totalPages
        )
    }
}

nonisolated enum ReaderDismissGestureGate {
    static let requiredTouchCount = 2

    static func hasRequiredTouches(_ touchCount: Int) -> Bool {
        touchCount == requiredTouchCount
    }

    static func isMostlyDownward(translation: CGPoint) -> Bool {
        translation.y > 0 && abs(translation.x) < max(translation.y * 0.8, 40)
    }

    static func shouldBegin(touchCount: Int, velocity: CGPoint) -> Bool {
        hasRequiredTouches(touchCount)
            && velocity.y > 0
            && abs(velocity.y) > abs(velocity.x)
    }
}

/// Reader 对 ComicBook 的一次 mutation 必须先产生唯一的最新值，再同时写回 Binding
/// 和传给持久化 callback。这个纯函数让 callback 不会意外拿到 mutation 前的旧副本。
nonisolated enum ReaderComicMutation {
    static func applying(
        _ mutate: (inout ComicBook) -> Void,
        to comic: ComicBook,
        now: Date
    ) -> ComicBook {
        var updatedComic = comic
        mutate(&updatedComic)
        updatedComic.metadataUpdatedAt = now
        if !updatedComic.isOCREnabled {
            updatedComic.isAutoOCRMagnificationEnabled = false
        }
        if !updatedComic.isAITranslationEnabled
            || (updatedComic.aiTranslationMode == .ocr && !updatedComic.isOCREnabled) {
            updatedComic.isAutoTranslationEnabled = false
        }
        return updatedComic
    }
}

nonisolated enum ScrollSpeed: String, CaseIterable {
    case slow
    case standard
    case fast

    var screenStepRatio: CGFloat {
        switch self {
        case .slow:
            return 0.45
        case .standard:
            return 0.65
        case .fast:
            return 0.8
        }
    }
}

nonisolated private struct InitialReadingPreset {
    let readingMode: ReadingMode
    let pageTurnAnimation: PageTurnAnimation
    let imageFitMode: ImageFitMode
    let reason: String

    static let longStrip = InitialReadingPreset(
        readingMode: .continuousScroll,
        pageTurnAnimation: .none,
        imageFitMode: .fitWidth,
        reason: "long-strip"
    )

    static let normalPage = InitialReadingPreset(
        readingMode: .horizontalPage,
        pageTurnAnimation: .slide,
        imageFitMode: .fitScreen,
        reason: "normal-page"
    )
}

nonisolated enum ReadingPresetSamplePagePolicy {
    static func pageIndices(totalPages: Int) -> [Int] {
        guard totalPages > 0 else { return [] }
        guard totalPages > 2 else { return Array(0..<totalPages) }

        // A single interior sample avoids inflating three archive entries before first presentation.
        return [2]
    }
}

/// 阅读预设检测器：在 Reader 第一次创建之前完成“这本漫画是不是长条”的判断，
/// 避免先按普通模式预载再切到 8192 重解码（审查 #17）。
nonisolated private enum InitialReadingPresetDetector {
    static func detect(comic: ComicBook, pages: [ComicPage]) async -> InitialReadingPreset {
        if isDocument(comic, "epub") {
            return InitialReadingPreset(
                readingMode: .horizontalPage,
                pageTurnAnimation: .curl,
                imageFitMode: .fitScreen,
                reason: "epub"
            )
        }
        if isDocument(comic, "pdf") {
            return InitialReadingPreset.longStrip
        }
        let sampleIndices = ReadingPresetSamplePagePolicy.pageIndices(totalPages: pages.count)
        guard !sampleIndices.isEmpty else { return .normalPage }
        var ratios: [CGFloat] = []
        for index in sampleIndices {
            guard pages.indices.contains(index),
                  let size = await pagePixelSize(for: pages[index].url) else { continue }
            await MainActor.run { PageGeometryStore.shared.setSize(size, for: pages[index].url) }
            ratios.append(size.height / max(size.width, 1))
        }
        guard let medianRatio = medianRatio(ratios) else { return .normalPage }
        if medianRatio > 1.8 {
            return InitialReadingPreset(
                readingMode: .continuousScroll,
                pageTurnAnimation: .none,
                imageFitMode: .fitWidth,
                reason: String(format: "median ratio %.3f pages %@", medianRatio, sampleIndices.map { "\($0 + 1)" }.joined(separator: ","))
            )
        }
        return InitialReadingPreset(
            readingMode: .horizontalPage,
            pageTurnAnimation: .slide,
            imageFitMode: .fitScreen,
            reason: String(format: "median ratio %.3f pages %@", medianRatio, sampleIndices.map { "\($0 + 1)" }.joined(separator: ","))
        )
    }

    private static func pagePixelSize(for url: URL) async -> CGSize? {
        if RemotePageLoader.isRemotePageURL(url) {
            if let request = RemotePageLoader.RemotePageRequest(url: url) {
                let cachedURL = RemotePageLoader.pageCacheURL(
                    sourceID: request.sourceID,
                    bookID: request.bookID,
                    pageIndex: request.pageIndex
                )
                if let data = try? Data(contentsOf: cachedURL) {
                    return imagePixelSize(from: data)
                }
            }
            guard let data = await RemotePageLoader.imageData(forRemotePageURL: url) else { return nil }
            return imagePixelSize(from: data)
        }
        if ComicManager.isLocalPageURL(url) {
            return await Task.detached(priority: .utility) {
                // 轻量尺寸读取，避免为了读宽高而完整解压图片（审查 #18）
                ComicManager.imagePixelSizeForArchivePageURL(url)
                    ?? ComicManager.imageData(forArchivePageURL: url).flatMap { imagePixelSize(from: $0) }
            }.value
        }
        return await Task.detached(priority: .utility) {
            imagePixelSize(from: url)
        }.value
    }

    private static func isDocument(_ comic: ComicBook, _ expectedExtension: String) -> Bool {
        let rawValues = [comic.libraryPath, comic.chapterPath, comic.sourceURL]
        if rawValues.contains(where: { path in
            guard let path else { return false }
            if let url = URL(string: path), url.scheme != nil {
                return url.pathExtension.lowercased() == expectedExtension
            }
            return URL(fileURLWithPath: path).pathExtension.lowercased() == expectedExtension
        }) {
            return true
        }
        return comic.chapterTypeRaw?.lowercased() == expectedExtension
    }

    private static func medianRatio(_ ratios: [CGFloat]) -> CGFloat? {
        guard !ratios.isEmpty else { return nil }
        let sortedRatios = ratios.sorted()
        let middle = sortedRatios.count / 2
        if sortedRatios.count.isMultiple(of: 2) {
            return (sortedRatios[middle - 1] + sortedRatios[middle]) / 2
        }
        return sortedRatios[middle]
    }
}

nonisolated private func deviceMemoryBytes() -> UInt64 {
    ProcessInfo.processInfo.physicalMemory
}

/// 页面几何缓存：图片解码/尺寸读取后登记真实宽高，供连续滚动占位使用真实比例（审查 #16）。
@MainActor
final class PageGeometryStore {
    static let shared = PageGeometryStore()
    private let maximumEntryCount = 512
    private var sizes: [String: CGSize] = [:]
    private var insertionOrder: [String] = []

    func setSize(_ size: CGSize, for url: URL) {
        let key = url.absoluteString
        if sizes[key] == nil {
            insertionOrder.append(key)
        }
        sizes[key] = size
        while insertionOrder.count > maximumEntryCount {
            sizes[insertionOrder.removeFirst()] = nil
        }
    }

    func size(for url: URL) -> CGSize? {
        sizes[url.absoluteString]
    }

    /// height/width。长条页比例远大于 1，是占位高度唯一的正确来源。
    func aspectRatio(for url: URL) -> CGFloat? {
        guard let size = size(for: url), size.width > 1, size.height > 1 else { return nil }
        return size.height / size.width
    }

    /// 就近页比例：同一本长条漫画的相邻页几乎总是同比例，用于在自身几何尚未登记时
    /// 避免退回 1.35 这种会把长条低估 6-11 倍的兜底值。
    func neighbouringAspectRatio(
        forPageIndex index: Int,
        among pages: [ComicPage],
        maximumDistance: Int = 3
    ) -> CGFloat? {
        guard pages.indices.contains(index) else { return nil }
        for distance in 1...max(1, maximumDistance) {
            for candidate in [index - distance, index + distance] {
                guard pages.indices.contains(candidate),
                      let ratio = aspectRatio(for: pages[candidate].url) else { continue }
                return ratio
            }
        }
        return nil
    }

    /// 只读图片头部预登记页面几何，不做完整解码。连续滚动的占位高度依赖它：
    /// 冷启动时若无几何，长条页会先按兜底比例布局，图片落地后再整体重排（审查 #17）。
    /// `budgetNanoseconds` 限制总耗时，避免为了预登记而拖慢首屏。
    func preloadSizes(
        for pages: [ComicPage],
        around pageIndex: Int = 0,
        limit: Int = 12,
        budgetNanoseconds: UInt64 = 150_000_000
    ) async {
        let candidates = pages.sorted { abs($0.index - pageIndex) < abs($1.index - pageIndex) }
            .prefix(max(0, limit)).filter { size(for: $0.url) == nil }
        guard !candidates.isEmpty else { return }
        let started = DispatchTime.now().uptimeNanoseconds

        for page in candidates {
            if DispatchTime.now().uptimeNanoseconds &- started >= budgetNanoseconds { break }
            if Task.isCancelled { return }
            let url = page.url
            let size = await Task.detached(priority: .userInitiated) { () -> CGSize? in
                if ComicManager.isLocalPageURL(url) {
                    return ComicManager.imagePixelSizeForArchivePageURL(url)
                }
                guard url.isFileURL else { return nil }
                return imagePixelSize(from: url)
            }.value
            if let size { setSize(size, for: page.url) }
        }
    }
}

@MainActor
private final class ReaderImageSourceMetadataStore {
    struct Entry {
        let cacheIdentity: String
        let fileSize: Int

        func cacheKey(maxPixelSize: CGFloat) -> String {
            "\(cacheIdentity)#px=\(Int(maxPixelSize))"
        }
    }

    static let shared = ReaderImageSourceMetadataStore()

    private let maximumEntryCount = 512
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []

    func entry(for url: URL) -> Entry {
        if ComicManager.isLocalPageURL(url) {
            let sourceKey = ComicManager.archivePageCacheKey(for: url) ?? url.absoluteString
            return Entry(cacheIdentity: sourceKey, fileSize: 0)
        }
        if RemotePageLoader.isRemotePageURL(url) {
            return Entry(cacheIdentity: url.absoluteString, fileSize: 0)
        }

        let lookupKey = url.absoluteString
        if let cached = entries[lookupKey] {
            return cached
        }

        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let fileSize = values?.fileSize ?? 0
        let entry = Entry(
            cacheIdentity: "\(url.path)#\(fileSize)#\(modified)",
            fileSize: fileSize
        )
        entries[lookupKey] = entry
        insertionOrder.append(lookupKey)
        while insertionOrder.count > maximumEntryCount {
            entries[insertionOrder.removeFirst()] = nil
        }
        return entry
    }

    func clear() {
        entries.removeAll()
        insertionOrder.removeAll()
    }
}

@MainActor
private final class ReaderProgressThumbnailCache {
    static let shared = ReaderProgressThumbnailCache()

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var generation = UUID()

    private init() {
        cache.countLimit = 32
        cache.totalCostLimit = 48 * 1024 * 1024
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                ReaderProgressThumbnailCache.shared.releaseReaderSessionMemory()
            }
        }
    }

    func image(for url: URL) async -> UIImage? {
        let key = url.absoluteString
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        let epoch = generation
        if let task = inFlight[key] {
            let image = await task.value
            return epoch == generation && !Task.isCancelled ? image : nil
        }
        let task = Task {
            await decodeReaderImage(from: url, maxPixelSize: 640)
        }
        inFlight[key] = task
        let image = await task.value
        if epoch == generation {
            inFlight[key] = nil
        }
        guard epoch == generation, !Task.isCancelled else { return nil }
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: image.cacheCost)
        }
        return image
    }

    func releaseReaderSessionMemory() {
        generation = UUID()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        cache.removeAllObjects()
        MReaderLog.reader.debug("reader thumbnail cache released")
    }
}

actor ReaderAsyncPermitPool {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let maximumConcurrentPermits: Int
    private var activePermits = 0
    private var waiters: [Waiter] = []

    init(maximumConcurrentPermits: Int) {
        self.maximumConcurrentPermits = max(1, maximumConcurrentPermits)
    }

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if activePermits < maximumConcurrentPermits {
            activePermits += 1
            return true
        }

        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }

        // Cancellation may race with release(): if release granted this waiter just
        // before cancelWaiter ran, immediately hand the permit onward instead of
        // letting a cancelled task transiently consume capacity.
        if granted, Task.isCancelled {
            release()
            return false
        }
        return granted
    }

    func release() {
        if waiters.isEmpty {
            activePermits = max(0, activePermits - 1)
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}

private let readerForegroundImageLoadLimiter = ReaderAsyncPermitPool(maximumConcurrentPermits: 3)
private let readerImageDecodeLimiter = ReaderAsyncPermitPool(maximumConcurrentPermits: 2)

@MainActor
private final class ReaderImageCache {
    static let shared = ReaderImageCache()

    private struct PreloadCandidate {
        let url: URL
        let source: ReaderImageSourceMetadataStore.Entry
        var key: String { source.cacheKey(maxPixelSize: maxPixelSize) }
        let cost: Int
        let maxPixelSize: CGFloat
    }

    private struct PendingPreloadRequest {
        let urls: [URL]
        let maxPixelSize: CGFloat
        let maximumConcurrent: Int
        let adaptiveFitWidthSizing: Bool
        let inferredAspectRatios: [URL: CGFloat]
        let unknownAdaptiveMaxPixelSize: CGFloat?
    }

    private let cache = NSCache<NSString, UIImage>()
    private var inFlightLoads: [String: ReaderImageLoadEntry] = [:]
    private var loadingCosts: [UUID: Int] = [:]
    private var scheduledPreload: Task<Void, Never>?
    private var pendingPreloadRequest: PendingPreloadRequest?
    private var preloadQueue: [PreloadCandidate] = []
    private var activePreloadCount = 0
    private var maximumConcurrentPreloads = 2
    private var preloadKeys: Set<String> = []
    private var desiredPreloadKeys: Set<String> = []
    /// A Set cannot represent two LocalImageViews joining the same decode. Track consumers
    /// individually so one cancelled waiter never drops protection for another active waiter.
    private var foregroundConsumers: [String: Set<UUID>] = [:]
    /// Reader 关闭时推进代际。旧解码即使 ImageIO 已经无法中断，也禁止在关闭后回填缓存。
    private var generation = UUID()
    private var preloadBudgetBytes: Int {
        ReaderMemoryBudgetPlanner.budget().decodedImagePreloadMB * 1024 * 1024
    }
    private var lastKnownViewportWidthPoints: CGFloat = 430
    private var lastKnownDisplayScale: CGFloat = 3

    private init() {
        let budget = ReaderMemoryBudgetPlanner.budget()
        cache.countLimit = 0
        cache.totalCostLimit = budget.decodedImageCacheMB * 1024 * 1024
        // 分档结果直接落日志：换设备或换机型的现场可以直接核对是否命中了预期档位。
        MReaderLog.reader.debug(
            "reader memory budget physicalMemoryMB=\(Int(deviceMemoryBytes() / (1024 * 1024)), privacy: .public) decodedImageCacheMB=\(budget.decodedImageCacheMB, privacy: .public) decodedImagePreloadMB=\(budget.decodedImagePreloadMB, privacy: .public)"
        )
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await ReaderImageCache.clearSharedMemoryCache()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .mreaderClearReaderMemoryCaches,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await ReaderImageCache.clearSharedMemoryCache()
            }
        }
    }

    // 升序：选择“最小但 >= 请求”的缓存（项12），避免无谓持有更大 UIImage。
    private let resolutionTiers = ReaderFitWidthDecodePolicy.tiers

    /// Guided Panel renders pages with `.fitScreen`, and panel detection only needs a
    /// 640px analysis image. Detection therefore shares this decode tier with the
    /// on-screen page instead of requesting a larger one: a larger request misses the
    /// 4096 cache entry and decodes the same page a second time.
    static let fitScreenMaxPixelSize: CGFloat = 4096
    /// fitWidth renders long strips at screen width, so it needs more headroom than fitScreen.
    static let fitWidthMaxPixelSize: CGFloat = ReaderFitWidthDecodePolicy.maximumPixelSize

    func fitWidthDecodeMaxPixelSize(
        for url: URL,
        viewportWidthPoints: CGFloat? = nil,
        displayScale: CGFloat? = nil,
        inferredAspectRatio: CGFloat? = nil,
        unknownMaxPixelSize: CGFloat? = nil
    ) -> CGFloat {
        if let viewportWidthPoints, viewportWidthPoints > 1 {
            lastKnownViewportWidthPoints = viewportWidthPoints
        }
        if let displayScale, displayScale > 0 {
            lastKnownDisplayScale = displayScale
        }
        return ReaderFitWidthDecodePolicy.preloadMaxPixelSize(
            sourceSize: PageGeometryStore.shared.size(for: url),
            inferredAspectRatio: inferredAspectRatio,
            viewportWidthPoints: lastKnownViewportWidthPoints,
            displayScale: lastKnownDisplayScale,
            unknownPixelSize: unknownMaxPixelSize ?? ReaderFitWidthDecodePolicy.defaultUnknownPixelSize
        )
    }

    func cachedImage(for url: URL, maxPixelSize: CGFloat = 4096) -> UIImage? {
        cachedImage(for: ReaderImageSourceMetadataStore.shared.entry(for: url), maxPixelSize: maxPixelSize)
    }

    private func cachedImage(for source: ReaderImageSourceMetadataStore.Entry, maxPixelSize: CGFloat) -> UIImage? {
        for tier in resolutionTiers where tier >= maxPixelSize {
            if let image = cache.object(forKey: source.cacheKey(maxPixelSize: tier) as NSString) {
                return image
            }
        }
        return nil
    }

    /// 返回 ≥ 请求分辨率且在途的 task 对应 cacheKey（项11：让低分辨率请求 join 高分辨率在途任务）。
    private func inFlightKeySatisfying(source: ReaderImageSourceMetadataStore.Entry, maxPixelSize: CGFloat) -> String? {
        let requestedKey = source.cacheKey(maxPixelSize: maxPixelSize)
        if inFlightLoads[requestedKey]?.canJoin == true { return requestedKey }
        for tier in resolutionTiers where tier > maxPixelSize {
            let key = source.cacheKey(maxPixelSize: tier)
            if inFlightLoads[key]?.canJoin == true {
                return key
            }
        }
        return nil
    }

    private func hasForegroundConsumer(for key: String) -> Bool {
        !(foregroundConsumers[key]?.isEmpty ?? true)
    }

    private var hasAnyForegroundConsumers: Bool {
        foregroundConsumers.values.contains { !$0.isEmpty }
    }

    private func registerForegroundConsumer(for key: String) -> UUID {
        let token = UUID()
        foregroundConsumers[key, default: []].insert(token)
        return token
    }

    private func finishForegroundConsumer(
        key: String,
        token: UUID,
        epoch: UUID,
        requestID: UUID,
        cancelIfUnneeded: Bool
    ) {
        guard epoch == generation,
              var consumers = foregroundConsumers[key] else { return }
        consumers.remove(token)
        var cancelledInFlightTask = false
        if consumers.isEmpty {
            foregroundConsumers[key] = nil
            if cancelIfUnneeded, inFlightLoads[key]?.id == requestID {
                if preloadKeys.contains(key) {
                    if !desiredPreloadKeys.contains(key) {
                        inFlightLoads[key]?.task.cancel()
                        cancelledInFlightTask = true
                    }
                } else {
                    inFlightLoads[key]?.task.cancel()
                    cancelledInFlightTask = true
                }
            }
        } else {
            foregroundConsumers[key] = consumers
        }

        // A cancelled task may already be inside synchronous ImageIO and still own a decode
        // permit until that call returns. Do not fill the second permit with neighbour work
        // here; the task owner/preload completion drains the queue after capacity is real.
        if !cancelledInFlightTask {
            drainPreloadQueue()
        }
    }

    private func awaitForegroundTask(
        _ entry: ReaderImageLoadEntry,
        key: String,
        epoch: UUID
    ) async -> UIImage? {
        let token = registerForegroundConsumer(for: key)
        defer {
            finishForegroundConsumer(
                key: key,
                token: token,
                epoch: epoch,
                requestID: entry.id,
                cancelIfUnneeded: false
            )
        }
        let image = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            Task { @MainActor in
                ReaderImageCache.shared.finishForegroundConsumer(
                    key: key,
                    token: token,
                    epoch: epoch,
                    requestID: entry.id,
                    cancelIfUnneeded: true
                )
            }
        }
        // Do not discard a completed shared decode merely because this one waiter was
        // cancelled. The task owner may still need to cache the result for another active
        // waiter. Individual callers apply their own cancellation check before returning.
        return epoch == generation ? image : nil
    }

    func loadImage(for url: URL, maxPixelSize: CGFloat = 4096) async -> UIImage? {
        // 跨分辨率复用：已有更高分辨率缓存（如 8192）时，低分辨率请求（如 4096）直接复用（项11）
        let source = ReaderImageSourceMetadataStore.shared.entry(for: url)
        if let cached = cachedImage(for: source, maxPixelSize: maxPixelSize) {
            return cached
        }
        let epoch = generation
        if let existingKey = inFlightKeySatisfying(source: source, maxPixelSize: maxPixelSize),
           let entry = inFlightLoads[existingKey] {
            let image = await awaitForegroundTask(entry, key: existingKey, epoch: epoch)
            return epoch == generation && !Task.isCancelled ? image : nil
        }

        let key = source.cacheKey(maxPixelSize: maxPixelSize)
        let estimatedCost = estimatedDecodedCost(for: url, source: source, maxPixelSize: maxPixelSize)
        applyDynamicMemoryLimit()
        let task = Task.detached(priority: .userInitiated) {
            await loadForegroundReaderImage(from: url, maxPixelSize: maxPixelSize)
        }
        let entry = ReaderImageLoadEntry(task: task)
        inFlightLoads[key] = entry
        loadingCosts[entry.id] = estimatedCost
        let image = await awaitForegroundTask(entry, key: key, epoch: epoch)
        if epoch == generation {
            // The owner still cleans the shared entry only after the detached task has
            // actually completed. Cancellation now reaches tasks that are merely queued
            // for a permit, while synchronous ImageIO already in progress finishes safely.
            loadingCosts[entry.id] = nil
            if inFlightLoads[key]?.id == entry.id {
                inFlightLoads[key] = nil
                preloadKeys.remove(key)
            }
        }

        // clearMemoryCache() may have advanced generation and a new Reader may already own
        // the same key. Old completions must not touch that new session or repopulate cache.
        guard epoch == generation else { return nil }
        if let image, !task.isCancelled {
            // Cache a successful shared decode even if the task that originally created it
            // has since been cancelled. Another LocalImageView may still have been waiting
            // on the same work; tying cache insertion to the creator's lifetime would force
            // an immediate duplicate decode on the next page update.
            cache.setObject(image, forKey: key as NSString, cost: image.cacheCost)
        }
        drainPreloadQueue()
        return Task.isCancelled ? nil : image
    }

    func preload(
        _ urls: [URL],
        maxPixelSize: CGFloat = 4096,
        maximumConcurrent: Int = 2,
        delay: TimeInterval = 0.25,
        adaptiveFitWidthSizing: Bool = false,
        inferredAspectRatios: [URL: CGFloat] = [:],
        unknownAdaptiveMaxPixelSize: CGFloat? = nil
    ) {
        var seenURLs = Set<URL>()
        let uniqueURLs = urls.filter { seenURLs.insert($0).inserted }
        pendingPreloadRequest = PendingPreloadRequest(
            urls: uniqueURLs,
            maxPixelSize: maxPixelSize,
            maximumConcurrent: maximumConcurrent,
            adaptiveFitWidthSizing: adaptiveFitWidthSizing,
            inferredAspectRatios: inferredAspectRatios,
            unknownAdaptiveMaxPixelSize: unknownAdaptiveMaxPixelSize
        )

        // Leading-edge debounce: while the timer is pending, page changes replace only the
        // requested window. They do not restart the timer, so sustained fast scrolling cannot
        // postpone preload forever.
        guard scheduledPreload == nil else { return }

        let epoch = generation
        scheduledPreload = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self, self.generation == epoch else { return }
            let request = self.pendingPreloadRequest
            self.pendingPreloadRequest = nil
            self.scheduledPreload = nil
            guard let request else { return }
            self.startPreloading(request)
        }
    }

    private func startPreloading(_ request: PendingPreloadRequest) {
        func requestedSize(for url: URL) -> CGFloat {
            guard request.adaptiveFitWidthSizing else { return request.maxPixelSize }
            return fitWidthDecodeMaxPixelSize(
                for: url,
                inferredAspectRatio: request.inferredAspectRatios[url],
                unknownMaxPixelSize: request.unknownAdaptiveMaxPixelSize
            )
        }
        // Resolving an archive/PDF revision can stat its file. Share one snapshot
        // across all resolution-tier lookups for this page in the same window.
        let candidates = request.urls.map { url in
            let source = ReaderImageSourceMetadataStore.shared.entry(for: url)
            let size = requestedSize(for: url)
            return PreloadCandidate(
                url: url,
                source: source,
                cost: estimatedDecodedCost(for: url, source: source, maxPixelSize: size),
                maxPixelSize: size
            )
        }
        desiredPreloadKeys = Set(candidates.map { candidate in
            inFlightKeySatisfying(source: candidate.source, maxPixelSize: candidate.maxPixelSize) ?? candidate.key
        })
        for staleKey in preloadKeys.subtracting(desiredPreloadKeys) {
            guard !hasForegroundConsumer(for: staleKey) else { continue }
            inFlightLoads[staleKey]?.task.cancel()
        }

        preloadQueue = candidates.filter {
            cachedImage(for: $0.source, maxPixelSize: $0.maxPixelSize) == nil
                && inFlightKeySatisfying(source: $0.source, maxPixelSize: $0.maxPixelSize) == nil
        }
        maximumConcurrentPreloads = max(1, request.maximumConcurrent)
        let queuedBytes = preloadQueue.reduce(0) { $0 + $1.cost }
        MReaderLog.reader.debug(
            "decoded image preload budget=\(self.preloadBudgetBytes, privacy: .public) queuedBytes=\(queuedBytes, privacy: .public) queued=\(self.preloadQueue.count, privacy: .public)"
        )
        drainPreloadQueue()
    }

    private func drainPreloadQueue() {
        // Two neighbours may start while idle. With foreground demand, leave the
        // second ImageIO permit available when admitting new preloads.
        let limit = hasAnyForegroundConsumers ? 1 : maximumConcurrentPreloads
        while activePreloadCount < limit, !preloadQueue.isEmpty {
            let candidate = preloadQueue[0]
            guard cachedImage(for: candidate.source, maxPixelSize: candidate.maxPixelSize) == nil,
                  inFlightKeySatisfying(source: candidate.source, maxPixelSize: candidate.maxPixelSize) == nil else {
                preloadQueue.removeFirst()
                continue
            }
            let activeBytes = loadingCosts.values.reduce(0, +)
            guard activeBytes == 0 || activeBytes + candidate.cost <= preloadBudgetBytes else {
                return
            }
            preloadQueue.removeFirst()

            activePreloadCount += 1
            preloadKeys.insert(candidate.key)
            let task: Task<UIImage?, Never> = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return nil }
                let image = await decodeReaderImage(from: candidate.url, maxPixelSize: candidate.maxPixelSize)
                return Task.isCancelled ? nil : image
            }
            let entry = ReaderImageLoadEntry(task: task)
            loadingCosts[entry.id] = candidate.cost
            inFlightLoads[candidate.key] = entry
            let epoch = generation
            Task { @MainActor [weak self] in
                let image = await task.value
                guard let self, self.generation == epoch else { return }
                self.loadingCosts[entry.id] = nil
                let isCurrent = self.inFlightLoads[candidate.key]?.id == entry.id
                if isCurrent {
                    self.inFlightLoads[candidate.key] = nil
                    self.preloadKeys.remove(candidate.key)
                }
                self.activePreloadCount = max(0, self.activePreloadCount - 1)
                if let image, isCurrent, !task.isCancelled {
                    self.cache.setObject(image, forKey: candidate.key as NSString, cost: image.cacheCost)
                }
                self.drainPreloadQueue()
            }
        }
    }

    private func applyDynamicMemoryLimit() {
        let dynamicLimit = ReaderMemoryBudgetPlanner.budget().decodedImageCacheMB * 1024 * 1024
        if cache.totalCostLimit != dynamicLimit {
            cache.totalCostLimit = dynamicLimit
        }
    }

    func clearMemoryCache() {
        generation = UUID()
        scheduledPreload?.cancel()
        scheduledPreload = nil
        pendingPreloadRequest = nil
        preloadQueue.removeAll()
        for entry in inFlightLoads.values {
            entry.task.cancel()
        }
        inFlightLoads.removeAll()
        loadingCosts.removeAll()
        preloadKeys.removeAll()
        desiredPreloadKeys.removeAll()
        foregroundConsumers.removeAll()
        activePreloadCount = 0
        cache.removeAllObjects()
        ReaderImageSourceMetadataStore.shared.clear()
        MReaderLog.reader.debug("decoded image cache memory cleared")
    }

    func releaseReaderSessionMemory() {
        clearMemoryCache()
    }

    private static func clearSharedMemoryCache() {
        shared.clearMemoryCache()
    }

    private func estimatedDecodedCost(
        for url: URL, source: ReaderImageSourceMetadataStore.Entry, maxPixelSize: CGFloat
    ) -> Int {
        if let pixelSize = PageGeometryStore.shared.size(for: url),
           pixelSize.width > 0,
           pixelSize.height > 0 {
            let scale = min(1, maxPixelSize / max(pixelSize.width, pixelSize.height))
            return max(1, Int(pixelSize.width * scale * pixelSize.height * scale * 4))
        }
        if ComicManager.isLocalPageURL(url) {
            // 估算阶段不能再次解压 CBZ；优先使用已经登记的几何信息，未知时采用保守预算。
            return max(12 * 1024 * 1024, Int(maxPixelSize * maxPixelSize * 0.55))
        }
        if RemotePageLoader.isRemotePageURL(url) {
            return Int(maxPixelSize * maxPixelSize * 0.55)
        }
        // Geometry is registered after the first decode. Before then, avoid synchronous
        // ImageIO property reads on MainActor and use a conservative compressed-size estimate.
        return max(source.fileSize * 6, 12 * 1024 * 1024)
    }
}

private extension UIImage {
    var cacheCost: Int {
        guard let cgImage else { return 1 }
        return cgImage.bytesPerRow * cgImage.height
    }
}

nonisolated private func loadForegroundReaderImage(from url: URL, maxPixelSize: CGFloat) async -> UIImage? {
    guard await readerForegroundImageLoadLimiter.acquire() else { return nil }
    if Task.isCancelled {
        await readerForegroundImageLoadLimiter.release()
        return nil
    }
    let image = await decodeReaderImage(from: url, maxPixelSize: maxPixelSize)
    await readerForegroundImageLoadLimiter.release()
    return Task.isCancelled ? nil : image
}

nonisolated func decodeReaderImage(from url: URL, maxPixelSize: CGFloat) async -> UIImage? {
    let remoteData: Data?
    if RemotePageLoader.isRemotePageURL(url) {
        remoteData = await RemotePageLoader.imageData(forRemotePageURL: url)
    } else {
        remoteData = nil
    }
    guard await readerImageDecodeLimiter.acquire() else { return nil }
    if Task.isCancelled {
        await readerImageDecodeLimiter.release()
        return nil
    }
    let decoded = autoreleasepool { () -> (image: UIImage, sourceSize: CGSize?)? in
        let source: CGImageSource?
        if ComicManager.isLocalPageURL(url), let data = ComicManager.imageData(forArchivePageURL: url) {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else if let remoteData {
            source = CGImageSourceCreateWithData(remoteData as CFData, nil)
        } else {
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return (UIImage(cgImage: cgImage), readerOrientedPixelSize(of: source))
        }
        return nil
    }
    if Task.isCancelled {
        await readerImageDecodeLimiter.release()
        return nil
    }
    await readerImageDecodeLimiter.release()
    // The geometry store also estimates future decode costs. A 640px progress
    // thumbnail must not replace the dimensions of an 8192px source strip.
    if let sourceSize = decoded?.sourceSize {
        await MainActor.run { PageGeometryStore.shared.setSize(sourceSize, for: url) }
    }
    return decoded?.image
}

nonisolated private func imagePixelSize(from data: Data) -> CGSize? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
        return nil
    }
    return readerOrientedPixelSize(of: source)
}

nonisolated private func imagePixelSize(from url: URL) -> CGSize? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
        return nil
    }
    return readerOrientedPixelSize(of: source)
}

nonisolated func readerOrientedPixelSize(of source: CGImageSource) -> CGSize? {
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
          let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
          width > 0,
          height > 0 else {
        return nil
    }
    // Match kCGImageSourceCreateThumbnailWithTransform, including mirrored rotations.
    if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
        return CGSize(width: height, height: width)
    }
    return CGSize(width: width, height: height)
}

struct ReaderView: View {
    var manager: ComicManager
    @Binding var comic: ComicBook
    let showsControlsForTesting: Bool
    let nextComic: ComicBook?
    let onOpenNext: ((ComicBook) -> Void)?
    let onComicUpdate: (ComicBook) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var readerHasFocus: Bool
    @AppStorage("reader_controls_discovered") private var readerControlsDiscovered = false
    @AppStorage(ReaderAutoAdvancePolicy.scrollSecondsKey) private var autoScrollSeconds = ReaderAutoAdvancePolicy.defaultScrollSeconds
    @AppStorage(ReaderAutoAdvancePolicy.pageSecondsKey) private var autoPageSeconds = ReaderAutoAdvancePolicy.defaultPageSeconds
    
    @AppStorage("translation_target_language") private var translationTargetLanguage = TranslationTargetLanguage.simplifiedChinese.rawValue
    @AppStorage("translation_style_instructions") private var translationStyleInstructions = AITranslator.defaultTranslationStyleInstructions
    @AppStorage("vision_translation_prompt_template") private var visionTranslationPromptTemplate = AITranslator.defaultVisionTranslationPromptTemplate
    @AppStorage("ai_translation_border_progress_enabled") private var aiTranslationBorderProgressEnabled = true
    @AppStorage(TranslationProgressEffect.defaultsKey) private var aiTranslationProgressEffectRaw = TranslationProgressEffect.defaultEffect.rawValue
    @AppStorage("ocr_show_debug_boxes") private var ocrShowDebugBoxes = false
    @AppStorage("ocr_visual_verification_enabled") private var ocrVisualVerificationEnabled = false
    @AppStorage("ocr_local_recognition_mode") private var ocrRecognitionModeRaw = OCRRecognitionMode.adaptive.rawValue
    @AppStorage("translation_color_style") private var translationColorStyleRaw = TranslationColorStyle.contrast.rawValue
    @AppStorage("translation_use_apple_low_latency") private var useAppleLowLatency = false
    @AppStorage("translation_reader_device_only") private var readerDeviceOnly = false
    @AppStorage(MangaVisionHardCaseFeature.shortcutDefaultsKey) private var showMangaVisionFeedbackShortcut = false
    @AppStorage(MangaVisionHardCaseImageRetentionPolicy.defaultsKey) private var mangaVisionHardCaseRetentionPolicyRaw = MangaVisionHardCaseImageRetentionPolicy.developmentDefault.rawValue
    @State private var currentPageIndex: Int
    @State private var progressScrubPageIndex: Int?
    @State private var isProgressScrubbing = false
    @State private var lastScrubHapticAt = Date.distantPast
    @State private var showControls: Bool = false
    @State private var showComicSettings = false
    @State private var showAutoAdvanceControls = false
    @State private var isAutoAdvancing = false
    @State private var idleTimerWasDisabled: Bool?
    @State private var readyAutoTurnPages: Set<Int> = []
    @State private var showMangaVisionFeedbackSheet = false
    @State private var pendingMangaVisionHardCaseFeedback: MangaVisionHardCaseFeedback?
    @State private var mangaVisionHardCaseToast: String?
    @State private var mangaVisionHardCaseToastToken = UUID()
    @State private var showOfflineTranslationStart = false
    @State private var showOfflineTranslationManager = false
    @State private var translateRequestID = UUID()
    @State private var showTranslationRoute = false
    @AppStorage("reader_confirmed_translation_route") private var confirmedTranslationRoute = ""
    @State private var ocrMagnifyRequestID = UUID()
    @State private var isOCRMagnificationVisible = false
    @State private var pageTurnDirection = 1
    @State private var guidedPanelKeyboardTurn: ReaderKeyboardTurn?
    @State private var atFinalGuidedPanel = false
    @State private var jumpPageText = ""
    @State private var scrollJumpRequestID = UUID()
    @State private var didRecordReaderOpen = false
    @State private var lastSavedScrollProgress: Double
    @State private var lastSavedScrollPageProgress: Double
    @State private var liveScrollPosition: ReaderLiveScrollPositionStore
    @State private var lastProgressPersistDate = Date.distantPast
    @State private var lastPrefetchPageIndex: Int
    @State private var activeTranslationCount = 0
    private var isAITranslationInProgress: Bool { activeTranslationCount > 0 }
    private var areReaderControlsVisible: Bool {
        showControls || showsControlsForTesting
    }
    @State private var translationPrefetchTask: Task<Void, Never>?
    @State private var mangaVisionPreanalysisTask: Task<Void, Never>?
    @State private var readerSessionSetupTask: Task<Void, Never>?
    @State private var readerSessionID = UUID()
    @State private var activityLastRecordedAt = Date()
    @State private var activityLastPageIndex: Int
    @State private var dismissGestureProgress: CGFloat = 0
    @State private var isDismissAnimating = false
    @State private var lastReaderInteractionAt = Date()
    @State private var isBurnInProtectionLocked = false
    @AppStorage("burn_in_protection_enabled") private var isBurnInProtectionEnabled = true
    @State private var editingBookmark: ComicBookmark?
    @State private var bookmarkNoteText = ""
    @State private var showBookmarkNoteAlert = false
    @State private var readingModeBeforeGuidedPanelRaw: String

    private var readingMode: ReadingMode {
        ReadingMode(rawValue: comic.readingModeRaw) ?? .horizontalPage
    }

    private var readingDirection: ReadingDirection {
        ReadingDirection(rawValue: comic.readingDirectionRaw) ?? .leftToRight
    }

    private var horizontalControlsAreRTL: Bool {
        PageTurnPolicy.leftSideAdvances(vertical: readingMode == .verticalPage, rtl: readingDirection == .rightToLeft)
    }

    private var isOnLastPage: Bool {
        guard !manager.pages.isEmpty else { return false }
        if readingMode == .guidedPanel { return atFinalGuidedPanel }
        return furthestVisiblePageIndex(from: currentPageIndex) >= manager.pages.count - 1
    }

    private var canStartAutoAdvance: Bool {
        if readingMode.isScrollingMode { return !manager.pages.isEmpty }
        return readingMode != .guidedPanel && nextContainerPageIndex != nil
    }

    private var isAutoAdvanceInterrupted: Bool {
        scenePhase != .active || showComicSettings || showBookmarkNoteAlert
            || showOfflineTranslationStart || showOfflineTranslationManager
            || showMangaVisionFeedbackSheet || showTranslationRoute
            || isProgressScrubbing || isBurnInProtectionLocked || isDismissAnimating
    }

    private var nextContainerPageIndex: Int? {
        ReaderAutoAdvancePolicy.nextPageIndex(
            from: currentPageIndex, pageCount: manager.pages.count, isDoublePage: readingMode == .doublePage
        )
    }

    private var autoTurnPageIndexes: ClosedRange<Int> {
        let firstIndex = readingMode == .doublePage ? currentPageIndex - currentPageIndex % 2 : currentPageIndex
        return firstIndex...max(firstIndex, furthestVisiblePageIndex(from: currentPageIndex))
    }

    private var automaticPageTurn: ReaderAutoPageTurnSchedule? {
        guard isAutoAdvancing, !isAutoAdvanceInterrupted, !readingMode.isScrollingMode,
              readingMode != .guidedPanel, let nextIndex = nextContainerPageIndex,
              autoTurnPageIndexes.allSatisfy(readyAutoTurnPages.contains) else { return nil }
        return ReaderAutoPageTurnSchedule(
            currentIndex: currentPageIndex, nextIndex: nextIndex, seconds: ReaderAutoAdvancePolicy.pageSeconds(autoPageSeconds)
        )
    }

    private var automaticScrollInterval: Double? {
        guard isAutoAdvancing, !isAutoAdvanceInterrupted, readingMode.isScrollingMode else { return nil }
        return ReaderAutoAdvancePolicy.scrollSeconds(autoScrollSeconds)
    }

    private func updateAutoTurnImageState(pageIndex: Int, isReady: Bool, didFail: Bool) {
        guard autoTurnPageIndexes.contains(pageIndex) else { return }
        if isReady {
            readyAutoTurnPages.insert(pageIndex)
        } else {
            readyAutoTurnPages.remove(pageIndex)
        }
        if didFail { stopAutoAdvance() }
    }

    private func toggleAutoAdvance() {
        if isAutoAdvancing {
            stopAutoAdvance()
        } else {
            guard canStartAutoAdvance, !isAutoAdvanceInterrupted else { return }
            idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            isAutoAdvancing = true
            hideControls()
        }
        showAutoAdvanceControls = false
        HapticManager.shared.play(.light)
    }

    private func stopAutoAdvance() {
        guard isAutoAdvancing else { return }
        isAutoAdvancing = false
        if let idleTimerWasDisabled {
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
            self.idleTimerWasDisabled = nil
        }
        recordReaderInteraction()
    }

    private func performAutomaticPageTurn(_ turn: ReaderAutoPageTurnSchedule?) async {
        guard let turn else { return }
        do {
            try await Task.sleep(for: .seconds(turn.seconds))
        } catch {
            return
        }
        guard !Task.isCancelled, turn == automaticPageTurn else { return }
        pageTurnDirection = 1
        currentPageIndex = turn.nextIndex
    }

    private func furthestVisiblePageIndex(from pageIndex: Int) -> Int {
        ReaderProgressPolicy.furthestVisiblePageIndex(
            from: pageIndex,
            pageCount: manager.pages.count,
            isDoublePage: readingMode == .doublePage
        )
    }

    private var guidedPanelReadingDirection: ReadingDirection {
        ReadingDirection(rawValue: comic.guidedPanelReadingDirectionRaw) ?? readingDirection
    }

    private var pageTurnAnimation: PageTurnAnimation {
        reduceMotion ? .none : (PageTurnAnimation(rawValue: comic.pageTurnAnimationRaw) ?? .slide)
    }

    private var imageFitMode: ImageFitMode {
        ImageFitMode(rawValue: comic.imageFitModeRaw) ?? .fitScreen
    }

    private var scrollSpeed: ScrollSpeed {
        ScrollSpeed(rawValue: comic.scrollSpeedRaw) ?? .standard
    }

    private var aiTranslationMode: AITranslationMode {
        comic.aiTranslationMode
    }

    private var selectedTranslationTarget: TranslationTargetLanguage {
        TranslationTargetLanguage.migrateLegacyValue(translationTargetLanguage)
    }

    private var isOCRMagnificationActive: Bool {
        comic.isOCREnabled && (isOCRMagnificationVisible || comic.isAutoOCRMagnificationEnabled)
    }

    private var isMangaVisionFeedbackShortcutVisible: Bool {
        MangaVisionHardCaseFeature.shortcutVisible(
            settingEnabled: showMangaVisionFeedbackShortcut
        )
    }

    private var mangaVisionHardCaseRetentionPolicy: MangaVisionHardCaseImageRetentionPolicy {
        MangaVisionHardCaseImageRetentionPolicy(rawValue: mangaVisionHardCaseRetentionPolicyRaw)
            ?? .developmentDefault
    }

    private var readingModeRaw: Binding<String> {
        Binding(
            get: { comic.readingModeRaw },
            set: { newValue in updateComic { $0.readingModeRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    private var readingDirectionRaw: Binding<String> {
        Binding(
            get: { comic.readingDirectionRaw },
            set: { newValue in updateComic { $0.readingDirectionRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    private var guidedPanelReadingDirectionRaw: Binding<String> {
        Binding(
            get: { comic.guidedPanelReadingDirectionRaw },
            set: { newValue in updateComic { $0.guidedPanelReadingDirectionRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    private var scrollSpeedRaw: Binding<String> {
        Binding(
            get: { comic.scrollSpeedRaw },
            set: { newValue in updateComic { $0.scrollSpeedRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    private var pageTurnAnimationRaw: Binding<String> {
        Binding(
            get: { comic.pageTurnAnimationRaw },
            set: { newValue in updateComic { $0.pageTurnAnimationRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    private var imageFitModeRaw: Binding<String> {
        Binding(
            get: { comic.imageFitModeRaw },
            set: { newValue in updateComic { $0.imageFitModeRaw = newValue; $0.hasInitializedReadingPreset = true } }
        )
    }

    init(
        manager: ComicManager,
        comic: Binding<ComicBook>,
        showsControlsForTesting: Bool = false,
        nextComic: ComicBook? = nil,
        onOpenNext: ((ComicBook) -> Void)? = nil,
        onComicUpdate: @escaping (ComicBook) -> Void
    ) {
        let initialComic = comic.wrappedValue
        self.manager = manager
        self._comic = comic
        self.showsControlsForTesting = showsControlsForTesting
        self.nextComic = nextComic
        self.onOpenNext = onOpenNext
        self.onComicUpdate = onComicUpdate
        let maxIndex = max(0, manager.pages.count - 1)
        _currentPageIndex = State(initialValue: min(max(initialComic.currentPageIndex, 0), maxIndex))
        _progressScrubPageIndex = State(initialValue: nil)
        _lastSavedScrollProgress = State(initialValue: initialComic.scrollProgress)
        _lastSavedScrollPageProgress = State(initialValue: initialComic.scrollPageProgress)
        _liveScrollPosition = State(
            initialValue: ReaderLiveScrollPositionStore(
                pageIndex: min(max(initialComic.currentPageIndex, 0), maxIndex),
                progress: initialComic.scrollProgress,
                pageProgress: initialComic.scrollPageProgress
            )
        )
        _lastPrefetchPageIndex = State(initialValue: min(max(initialComic.currentPageIndex, 0), maxIndex))
        _activityLastPageIndex = State(initialValue: min(max(initialComic.currentPageIndex, 0), maxIndex))
        _readingModeBeforeGuidedPanelRaw = State(
            initialValue: initialComic.readingModeRaw == ReadingMode.guidedPanel.rawValue
                ? ReadingMode.horizontalPage.rawValue
                : initialComic.readingModeRaw
        )
    }

    private var pageTapOverlay: some View {
        let isPagedMode = readingMode == .horizontalPage || readingMode == .verticalPage || readingMode == .doublePage
        let onPreviousPage: () -> Void
        let onNextPage: () -> Void
        if horizontalControlsAreRTL {
            onPreviousPage = nextContainerPage
            onNextPage = previousContainerPage
        } else {
            onPreviousPage = previousContainerPage
            onNextPage = nextContainerPage
        }

        return ReaderPageTapOverlay(
            isEnabled: isPagedMode && !showControls && !showComicSettings,
            onPreviousPage: onPreviousPage,
            onNextPage: onNextPage,
            onLongPress: {
                guard comic.isAITranslationEnabled else { return }
                requestPageTranslation()
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private var readerRootView: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if manager.pages.isEmpty {
                ContentUnavailableView("reader.noImagesFound".localized, systemImage: "photo.on.rectangle.angled", description: Text("reader.noImagesDescription".localized))
                    .foregroundStyle(.white)
            } else if readingMode == .guidedPanel {
                GuidedPanelReader(
                    pages: manager.pages,
                    currentPageIndex: $currentPageIndex,
                    readingDirection: guidedPanelReadingDirection,
                    keyboardTurn: guidedPanelKeyboardTurn,
                    atFinalPanel: $atFinalGuidedPanel,
                    comic: comic,
                    translateRequestID: translateRequestID,
                    ocrMagnifyRequestID: ocrMagnifyRequestID,
                    isOCRMagnificationVisible: isOCRMagnificationActive,
                    targetLanguage: selectedTranslationTarget.rawValue,
                    onTranslationStateChange: updateAITranslationProgress,
                    areControlsVisible: areReaderControlsVisible,
                    onShowControls: showControlsIfNeeded,
                    onHideControls: hideControls
                )
                .ignoresSafeArea()
            } else if readingMode == .horizontalPage || readingMode == .verticalPage {
                AnimatedPageReader(
                    pages: manager.pages,
                    currentPageIndex: $currentPageIndex,
                    pageTurnDirection: $pageTurnDirection,
                    readingDirection: readingDirection,
                    readingMode: readingMode,
                    pageTurnAnimation: pageTurnAnimation,
                    imageFitMode: imageFitMode,
                    comic: comic,
                    translateRequestID: translateRequestID,
                    ocrMagnifyRequestID: ocrMagnifyRequestID,
                    isOCRMagnificationVisible: isOCRMagnificationActive,
                    targetLanguage: selectedTranslationTarget.rawValue,
                    onTranslationStateChange: updateAITranslationProgress,
                    onImageStateChange: updateAutoTurnImageState,
                    onManualInteraction: stopAutoAdvance,
                    onPreviousPage: previousContainerPage,
                    onNextPage: nextContainerPage,
                    areControlsVisible: areReaderControlsVisible,
                    onShowControls: showControlsIfNeeded,
                    onHideControls: hideControls
                )
                .environment(\.layoutDirection, .leftToRight)
                .ignoresSafeArea()
            } else if readingMode == .doublePage {
                DoublePageReader(
                    pages: manager.pages,
                    currentPageIndex: $currentPageIndex,
                    pageTurnDirection: $pageTurnDirection,
                    readingDirection: readingDirection,
                    pageTurnAnimation: pageTurnAnimation,
                    imageFitMode: imageFitMode,
                    comic: comic,
                    translateRequestID: translateRequestID,
                    ocrMagnifyRequestID: ocrMagnifyRequestID,
                    isOCRMagnificationVisible: isOCRMagnificationActive,
                    targetLanguage: selectedTranslationTarget.rawValue,
                    onTranslationStateChange: updateAITranslationProgress,
                    onImageStateChange: updateAutoTurnImageState,
                    onManualInteraction: stopAutoAdvance,
                    onPreviousPage: previousContainerPage,
                    onNextPage: nextContainerPage,
                    areControlsVisible: areReaderControlsVisible,
                    onShowControls: showControlsIfNeeded,
                    onHideControls: hideControls
                )
                .environment(\.layoutDirection, .leftToRight)
                .ignoresSafeArea()
            } else {
                ContinuousScrollReader(
                    pages: manager.pages,
                    currentPageIndex: $currentPageIndex,
                    readingMode: readingMode,
                    scrollSpeed: scrollSpeed,
                    comic: comic,
                    translateRequestID: translateRequestID,
                    ocrMagnifyRequestID: ocrMagnifyRequestID,
                    isOCRMagnificationVisible: isOCRMagnificationActive,
                    targetLanguage: selectedTranslationTarget.rawValue,
                    scrollJumpRequestID: scrollJumpRequestID,
                    scrollProgress: comic.scrollProgress,
                    scrollPageProgress: comic.scrollPageProgress,
                    livePosition: liveScrollPosition,
                    automaticScrollInterval: automaticScrollInterval,
                    onAutoScrollStop: stopAutoAdvance,
                    onScrollPositionChange: saveScrollPosition,
                    onTranslationStateChange: updateAITranslationProgress,
                    areControlsVisible: areReaderControlsVisible,
                    onShowControls: showControlsIfNeeded,
                    onHideControls: hideControls
                )
                .ignoresSafeArea()
            }

            if isAITranslationInProgress,
               aiTranslationBorderProgressEnabled, !reduceMotion,
               TranslationProgressEffect(rawValue: aiTranslationProgressEffectRaw) == .marquee {
                AppleIntelligenceGlowBorder(
                    cornerRadius: 36,
                    lineWidth: 18,
                    blurRadius: 0,
                    animationDuration: 2.0,
                    colors: TranslationTextRenderer.palette
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            TwoFingerSwipeDownDismissView(
                onProgress: { progress in
                    guard !isDismissAnimating else { return }
                    stopAutoAdvance()
                    if !reduceMotion { dismissGestureProgress = progress }
                    recordReaderInteraction()
                },
                onCancel: {
                    guard !isDismissAnimating else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)) {
                        dismissGestureProgress = 0
                    }
                },
                onSwipe: completeTwoFingerDismiss
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .background(ScrollsToTopDisabledView())

            ReaderControlsDoubleTapOverlay(isEnabled: !showComicSettings) {
                toggleControls()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            pageTapOverlay

            if isAITranslationInProgress && reduceMotion {
                Label("reader.translatingPage".localized, systemImage: "character.bubble")
                    .font(.caption.weight(.semibold))
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, areReaderControlsVisible ? 192 : 8)
                    .allowsHitTesting(false)
                    .zIndex(23)
            }

            if !areReaderControlsVisible && !readerControlsDiscovered && !isBurnInProtectionLocked {
                Button(action: showControlsIfNeeded) {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("reader.showControls".localized)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(12)
                .zIndex(20)
            }

            if isAutoAdvancing && !areReaderControlsVisible {
                Button(action: toggleAutoAdvance) {
                    Image(systemName: "pause.fill")
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white)
                        .background(.black.opacity(0.65), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("reader.autoAdvance.pause".localized)
                .accessibilityIdentifier("mreader.reader.autoAdvance.pause")
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .zIndex(24)
            }

            if areReaderControlsVisible {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        readerTopControlBar
                            .padding(.top, proxy.safeAreaInsets.top + 4)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .background(.ultraThinMaterial)
                        Spacer(minLength: 0)
                    }
                    .ignoresSafeArea(edges: .top)
                }
                .transition(.opacity)
                .zIndex(20)
            }

            if areReaderControlsVisible && !manager.pages.isEmpty {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if isOnLastPage {
                            chapterEndButton
                        }
                        readerProgressOverlay
                            .padding(.bottom, max(proxy.safeAreaInsets.bottom, 6))
                    }
                    .ignoresSafeArea(edges: .bottom)
                }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .zIndex(22)
            }

            if let mangaVisionHardCaseToast {
                VStack {
                    Spacer(minLength: 0)
                    Text(mangaVisionHardCaseToast)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                        }
                        .padding(.bottom, areReaderControlsVisible ? 126 : 28)
                        .accessibilityIdentifier("mreader.hardCase.toast")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .zIndex(60)
            }

            if isBurnInProtectionLocked {
                Color.black
                    .ignoresSafeArea()
                    .overlay {
                        VStack(spacing: 14) {
                            Image(systemName: "lock.display")
                                .font(.system(size: 38, weight: .medium))
                            Text("reader.burnInEnabled".localized)
                                .font(.headline)
                            Text("reader.burnInDescription".localized)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(28)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isBurnInProtectionLocked = false
                        recordReaderInteraction()
                    }
                    .zIndex(100)
            }
        }
        .scaleEffect(max(0.72, 1 - dismissGestureProgress * 0.22))
        .offset(y: dismissGestureProgress * 190)
        .opacity(max(0.08, 1 - dismissGestureProgress * 0.88))
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("")
        .navigationBarBackButtonHidden(true) // 核心：拦截原生左侧边缘的滑动返回手势
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mreader.reader.root")
        .focusable(interactions: .edit)
        .focused($readerHasFocus)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .space, .escape]) { press in
            guard !showComicSettings, !showBookmarkNoteAlert, !isBurnInProtectionLocked,
                  !showOfflineTranslationStart, !showOfflineTranslationManager, !showMangaVisionFeedbackSheet else { return .ignored }
            if press.key == .escape {
                if showControls { hideControls() } else { dismiss() }
            } else {
                let advancesFromLeft = readingMode == .guidedPanel
                    ? guidedPanelReadingDirection == .rightToLeft : horizontalControlsAreRTL
                let forward = press.key == .space || ((press.key == .leftArrow) == advancesFromLeft)
                if readingMode == .guidedPanel {
                    guidedPanelKeyboardTurn = ReaderKeyboardTurn(forward: forward)
                } else if readingMode == .continuousScroll || readingMode == .infiniteScroll {
                    jumpToPageIndex(currentPageIndex + (forward ? 1 : -1), dismissSettings: false)
                } else if forward {
                    nextContainerPage()
                } else {
                    previousContainerPage()
                }
            }
            return .handled
        }
        .defersSystemGestures(on: .horizontal) // 将水平滑动优先级完全交给翻页
        .toolbar(.hidden, for: .navigationBar)
    }

    private var readerSheetPresentationView: some View {
        readerRootView
        .confirmationDialog("reader.translatePage".localized, isPresented: $showTranslationRoute, titleVisibility: .visible) {
            Button("reader.translatePage".localized) { beginPageTranslation() }
            Button("reader.translateOnDevice".localized) {
                readerDeviceOnly = true
                beginPageTranslation()
            }
        } message: {
            Text(translationRouteMessage)
        }
        .onChange(of: readerDeviceOnly) { _, _ in
            scheduleTranslationPrefetch(around: currentPageIndex)
        }
        .sheet(isPresented: $showComicSettings) {
            comicSettingsSheet
        }
        .sheet(
            isPresented: $showMangaVisionFeedbackSheet,
            onDismiss: {
                guard let feedback = pendingMangaVisionHardCaseFeedback else { return }
                pendingMangaVisionHardCaseFeedback = nil
                captureMangaVisionHardCase(feedback)
            }
        ) {
            MangaVisionHardCaseFeedbackSheet { feedback in
                pendingMangaVisionHardCaseFeedback = feedback
            }
        }
        .sheet(isPresented: $showOfflineTranslationStart) {
            OfflineTranslationStartView(
                comic: comic,
                currentPageIndex: currentPageIndex,
                intent: .fromCurrent,
                onBackground: {
                    showOfflineTranslationStart = false
                    showOfflineTranslationManager = false
                    dismiss()
                }
            )
        }
        .sheet(isPresented: $showOfflineTranslationManager) {
            OfflineTranslationManagerView(
                comic: comic,
                onBackground: {
                    showOfflineTranslationStart = false
                    showOfflineTranslationManager = false
                    dismiss()
                }
            )
        }
    }

    private var readerLifecycleView: some View {
        readerSheetPresentationView
        .alert("reader.bookmarkEditNote".localized, isPresented: $showBookmarkNoteAlert) {
            TextField("reader.bookmarkNotePlaceholder".localized, text: $bookmarkNoteText)
            Button("nav.cancel".localized, role: .cancel) {
                editingBookmark = nil
                bookmarkNoteText = ""
            }
            Button("nav.save".localized) {
                if let bookmark = editingBookmark {
                    updateBookmarkNote(bookmark: bookmark, note: bookmarkNoteText)
                }
                editingBookmark = nil
                bookmarkNoteText = ""
            }
        }
        .onAppear {
            let migratedLanguage = selectedTranslationTarget.rawValue
            if translationTargetLanguage != migratedLanguage {
                translationTargetLanguage = migratedLanguage
            }
            readerHasFocus = true
            if showsControlsForTesting {
                showControls = true
            }
            recordReaderInteraction()
            applyEPUBPresetBeforeFirstOpen()
            recordReaderOpenIfNeeded()

            readerSessionSetupTask?.cancel()
            let sessionID = UUID()
            readerSessionID = sessionID
            ReaderSessionRegistry.shared.activate(sessionID)
            readerSessionSetupTask = Task { @MainActor in
                await RemotePageCache.shared.beginReaderSession(sessionID: sessionID)
                await AITranslationPageCoordinator.shared.beginReaderSession(sessionID: sessionID)
                await OCRRecognitionCache.shared.beginReaderSession(sessionID: sessionID)
                await AppleTranslationPageCache.shared.beginReaderSession(sessionID: sessionID)
                await TranslationContextRegistry.shared.beginReaderSession(sessionID: sessionID)
                await PanelDetectionService.shared.beginReaderSession(sessionID: sessionID)
                await MangaVisionService.shared.beginReaderSession(
                    sessionID: sessionID,
                    requiresActiveReader: true
                )
                guard !Task.isCancelled, readerSessionID == sessionID else { return }

                // Reader-scoped prefetch starts only after the model service knows a new
                // Reader owns the runtime, so a deferred unload from the previous Reader
                // cannot race with these requests.
                preloadPages(around: currentPageIndex)
                scheduleTranslationPrefetch(around: currentPageIndex)

                await initializeReadingPresetIfNeeded()
                guard !Task.isCancelled, readerSessionID == sessionID else { return }
                readerSessionSetupTask = nil
            }
        }
        .onDisappear {
            // Reader 会话结束必须先阻止所有新工作，再释放内存缓存。
            // 磁盘缓存保留，重新打开时仍可快速恢复；这里只清理会话内存和在途任务。
            stopAutoAdvance()
            let closingSessionID = readerSessionID
            ReaderSessionRegistry.shared.deactivate(closingSessionID)
            readerSessionSetupTask?.cancel()
            readerSessionSetupTask = nil
            RemotePagePrefetcher.shared.cancelAll()
            translationPrefetchTask?.cancel()
            translationPrefetchTask = nil
            mangaVisionPreanalysisTask?.cancel()
            mangaVisionPreanalysisTask = nil
            ReaderImageCache.shared.releaseReaderSessionMemory()
            ReaderProgressThumbnailCache.shared.releaseReaderSessionMemory()
            Task {
                // 远程 Data 缓存可能达到数百 MB，优先释放；模型 runtime 最后卸载，
                // 即使当前 Core ML 同步 prediction 尚未返回，也不阻塞其余缓存清理。
                await RemotePageCache.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await AITranslationPageCoordinator.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await OCRRecognitionCache.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await AppleTranslationPageCache.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await TranslationContextRegistry.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await PanelDetectionService.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await MangaVisionService.shared.releaseReaderSessionMemory(sessionID: closingSessionID)
                await OCRRuntimeService.flush()
                MReaderLog.reader.notice("reader session memory released")
            }
            recordReadingActivity()
            persistCurrentReaderPosition(reason: "readerDisappear", force: true)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { break }
                recordReadingActivity()
                checkBurnInProtection()
            }
        }
    }

    var body: some View {
        readerLifecycleView
        .task(id: automaticPageTurn) { [turn = automaticPageTurn] in
            await performAutomaticPageTurn(turn)
        }
        .onChange(of: isAutoAdvanceInterrupted) { _, interrupted in
            if interrupted { stopAutoAdvance() }
        }
        .onChange(of: readingMode) { _, _ in stopAutoAdvance() }
        .statusBar(hidden: true)
        .onChange(of: currentPageIndex) { oldValue, newValue in
            let clampedValue = min(max(newValue, 0), max(0, manager.pages.count - 1))
            if clampedValue != newValue {
                currentPageIndex = clampedValue
                return
            }
            if newValue != oldValue {
                pageTurnDirection = newValue > oldValue ? 1 : -1
                recordReadingActivity()
                if !isAutoAdvancing { recordReaderInteraction() }
            }
            if !readingMode.isScrollingMode {
                readyAutoTurnPages.formIntersection(autoTurnPageIndexes)
                if isOnLastPage { stopAutoAdvance() }
                persistReadingProgress(pageIndex: clampedValue, reason: "currentPageIndexChanged", force: true)
            }
            preloadPages(around: clampedValue)
            scheduleTranslationPrefetch(around: clampedValue)
        }
        .onChange(of: comic.isAutoTranslationEnabled) { _, isEnabled in
            if isEnabled {
                scheduleTranslationPrefetch(around: currentPageIndex)
            } else {
                translationPrefetchTask?.cancel()
                translationPrefetchTask = nil
                MReaderLog.aiTranslation.debug(
                    "AI translation prefetch disabled comic=\(comic.id.uuidString, privacy: .public)"
                )
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .background || newPhase == .inactive else { return }
            stopAutoAdvance()
            recordReadingActivity()
            persistCurrentReaderPosition(reason: "scenePhase-\(newPhase)", force: true)
        }
    }

    private var displayedProgressPageIndex: Int {
        ReaderProgressStripPolicy.clampedPageIndex(
            progressScrubPageIndex ?? currentPageIndex,
            totalPages: manager.pages.count
        )
    }

    private var progressSliderValue: Binding<Double> {
        Binding(
            get: { Double(displayedProgressPageIndex) },
            set: { newValue in
                let nextIndex = ReaderProgressStripPolicy.clampedPageIndex(
                    Int(newValue.rounded()),
                    totalPages: manager.pages.count
                )
                let previousIndex = progressScrubPageIndex ?? currentPageIndex
                guard nextIndex != previousIndex else { return }
                progressScrubPageIndex = nextIndex
                let now = Date()
                if now.timeIntervalSince(lastScrubHapticAt) >= 0.09 {
                    lastScrubHapticAt = now
                    HapticManager.shared.play(.selection)
                }
            }
        )
    }

    private var readerProgressOverlay: some View {
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(manager.pages.indices, id: \.self) { index in
                            ReaderProgressThumbnail(
                                url: manager.pages[index].url,
                                pageNumber: index + 1,
                                isSelected: index == displayedProgressPageIndex
                            ) {
                                progressScrubPageIndex = nil
                                jumpToPageIndex(index, dismissSettings: false)
                            }
                            .id(index)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .frame(height: 112)
                .onAppear {
                    proxy.scrollTo(displayedProgressPageIndex, anchor: .center)
                }
                .onChange(of: displayedProgressPageIndex) { _, newValue in
                    guard !isProgressScrubbing else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
                .onChange(of: isProgressScrubbing) { _, scrubbing in
                    guard !scrubbing else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        proxy.scrollTo(displayedProgressPageIndex, anchor: .center)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                Text("\(displayedProgressPageIndex + 1)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(minWidth: 42, alignment: .trailing)
                    .padding(.bottom, 9)

                GeometryReader { proxy in
                    let totalPages = max(manager.pages.count, 1)
                    let fraction = totalPages > 1
                        ? CGFloat(displayedProgressPageIndex) / CGFloat(totalPages - 1)
                        : 0
                    let thumbInset: CGFloat = 14
                    let bubbleWidth: CGFloat = 52
                    let trackWidth = max(proxy.size.width - thumbInset * 2, 0)
                    let rawBubbleX = thumbInset + min(max(fraction, 0), 1) * trackWidth
                    let minimumBubbleX = min(bubbleWidth / 2, proxy.size.width / 2)
                    let maximumBubbleX = max(proxy.size.width - bubbleWidth / 2, minimumBubbleX)
                    let bubbleX = min(max(rawBubbleX, minimumBubbleX), maximumBubbleX)

                    ZStack(alignment: .topLeading) {
                        Slider(
                            value: progressSliderValue,
                            in: 0...Double(max(manager.pages.count - 1, 1)),
                            step: 1,
                            onEditingChanged: { isEditing in
                                if isEditing {
                                    stopAutoAdvance()
                                    isProgressScrubbing = true
                                    HapticManager.shared.prepare()
                                    return
                                }

                                isProgressScrubbing = false
                                guard let targetIndex = progressScrubPageIndex else { return }
                                progressScrubPageIndex = nil
                                guard targetIndex != currentPageIndex else { return }
                                jumpToPageIndex(targetIndex, dismissSettings: false)
                            }
                        )
                        .tint(.white)
                        .disabled(manager.pages.count <= 1)
                        .frame(height: 44)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .accessibilityLabel("reader.jumpToPage".localized)
                        .accessibilityValue("\(displayedProgressPageIndex + 1) / \(max(manager.pages.count, 1))")
                        .accessibilityIdentifier("mreader.reader.progressSlider")

                        if isProgressScrubbing {
                            Text("\(displayedProgressPageIndex + 1)")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .frame(minWidth: 32)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(.regularMaterial, in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
                                }
                                .contentTransition(.numericText())
                                .position(x: bubbleX, y: 12)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .animation(.easeOut(duration: 0.12), value: isProgressScrubbing)
                }
                .frame(height: 62)

                Text("\(manager.pages.count)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(minWidth: 42, alignment: .leading)
                    .padding(.bottom, 9)
            }

            HStack(spacing: 10) {
                Spacer()

                if isMangaVisionFeedbackShortcutVisible {
                    MangaVisionFeedbackShortcutButton(
                        onTap: {
                            HapticManager.shared.play(.light)
                            showMangaVisionFeedbackSheet = true
                        },
                        onQuickMark: {
                            quickMarkMangaVisionHardCase()
                        }
                    )
                }

                Button {
                    HapticManager.shared.play(.light)
                    if readingMode == .guidedPanel {
                        let restoreMode = ReadingMode(rawValue: readingModeBeforeGuidedPanelRaw)
                            .flatMap { $0 == .guidedPanel ? nil : $0 }
                            ?? .horizontalPage
                        readingModeRaw.wrappedValue = restoreMode.rawValue
                    } else {
                        readingModeBeforeGuidedPanelRaw = comic.readingModeRaw
                        readingModeRaw.wrappedValue = ReadingMode.guidedPanel.rawValue
                    }
                } label: {
                    Image(systemName: "rectangle.split.2x2")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.thinMaterial, in: Circle())
                        .overlay {
                            Circle()
                                .fill(readingMode == .guidedPanel ? Color.accentColor.opacity(0.55) : Color.clear)
                        }
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    .white.opacity(readingMode == .guidedPanel ? 0.30 : 0.16),
                                    lineWidth: 0.5
                                )
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("reader.mode.guidedPanel".localized)
                .accessibilityIdentifier("mreader.reader.guidedPanelAction")

                if comic.isOCREnabled {
                    Button {
                        HapticManager.shared.play(.light)
                        isOCRMagnificationVisible.toggle()
                        if isOCRMagnificationVisible {
                            ocrMagnifyRequestID = UUID()
                        }
                    } label: {
                        Image(systemName: isOCRMagnificationActive ? "text.magnifyingglass" : "text.viewfinder")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.thinMaterial, in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("reader.ocrMagnify".localized)
                    .accessibilityIdentifier("mreader.reader.ocrAction")
                }

                Button(action: requestPageTranslation) {
                        Image(systemName: "translate")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.thinMaterial, in: Circle())
                            .overlay {
                                Circle()
                                    .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("reader.translatePage".localized)
                    .accessibilityIdentifier("mreader.reader.aiAction")
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mreader.reader.progressActions")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
        .padding(.horizontal, 10)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mreader.reader.progressOverlay")
    }

    private var currentBookmark: ComicBookmark? {
        comic.bookmarks.first { $0.pageIndex == currentPageIndex }
    }

    private var chapterEndButton: some View {
        Button {
            persistCurrentReaderPosition(reason: "chapterEnd", force: true)
            if let nextComic, let onOpenNext { onOpenNext(nextComic) } else { dismiss() }
        } label: {
            if let nextComic {
                VStack(spacing: 2) {
                    Text("reader.nextChapter".localized)
                    Text(nextComic.title).lineLimit(1).font(.caption)
                    let isOffline = OfflineDownloadManager.shared.isAvailableOffline(nextComic)
                    Label(isOffline ? "shelf.offlineOnly".localized : "reader.nextNeedsConnection".localized,
                          systemImage: isOffline ? "checkmark.circle" : "wifi")
                        .font(.caption2)
                }
            } else {
                Label("reader.finishedBack".localized, systemImage: "checkmark")
            }
        }
        .buttonStyle(.borderedProminent)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var translationRouteMessage: String {
        if readerDeviceOnly { return "reader.translationRoute.device".localized }
        let configuration = AIProviderStore.shared.activeConfiguration()
        if aiTranslationMode == .vision {
            return "reader.translationRoute.image".localizedFormat(configuration?.visionModel ?? "reader.translationRoute.unconfigured".localized)
        }
        if useAppleLowLatency {
            let fallback = "reader.translationRoute.appleFallback".localizedFormat(configuration?.textModel ?? "reader.translationRoute.unconfigured".localized)
            if ocrVisualVerificationEnabled, let configuration {
                return fallback + "\n" + "reader.translationRoute.appleReview".localizedFormat(configuration.visionModel)
            }
            return fallback
        }
        if ocrVisualVerificationEnabled, let configuration {
            return "reader.translationRoute.review".localizedFormat(configuration.visionModel, configuration.textModel)
        }
        return "reader.translationRoute.text".localizedFormat(configuration?.textModel ?? "reader.translationRoute.unconfigured".localized)
    }

    private func requestPageTranslation() {
        if confirmedTranslationRoute == translationRouteMessage {
            beginPageTranslation()
        } else {
            showTranslationRoute = true
        }
    }

    private func beginPageTranslation() {
        confirmedTranslationRoute = translationRouteMessage
        if !comic.isAITranslationEnabled || (!comic.isOCREnabled && aiTranslationMode == .ocr) {
            updateComic {
                $0.isAITranslationEnabled = true
                if $0.aiTranslationMode == .ocr { $0.isOCREnabled = true }
            }
        }
        translateRequestID = UUID()
    }

    private var readerTopControlBar: some View {
        HStack(spacing: 4) {
            Button {
                HapticManager.shared.play(.light)
                dismiss()
            } label: {
                Label("nav.back".localized, systemImage: "chevron.backward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Text(manager.pages.isEmpty ? "" : "\(currentPageIndex + 1) / \(manager.pages.count)")
                .font(.system(.headline, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(minHeight: 44)
                .accessibilityIdentifier("mreader.reader.progress")

            Spacer(minLength: 4)

            if readingMode != .guidedPanel && !manager.pages.isEmpty {
                autoAdvanceButton
            }

            Button {
                if let bookmark = currentBookmark {
                    removeBookmark(bookmark: bookmark)
                } else {
                    addBookmark(promptForNote: false)
                }
            } label: {
                Image(systemName: currentBookmark == nil ? "bookmark" : "bookmark.fill")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .accessibilityLabel(currentBookmark == nil
                                ? "reader.addBookmark".localizedFormat(currentPageIndex + 1)
                                : "reader.removeBookmark".localized)

            Menu {
                if let bookmark = currentBookmark {
                    Button {
                        editingBookmark = bookmark
                        bookmarkNoteText = bookmark.note
                        showBookmarkNoteAlert = true
                    } label: {
                        Label("reader.editBookmarkNote".localized, systemImage: "pencil")
                    }
                }
                Button {
                    showOfflineTranslationStart = true
                } label: {
                    Label("offlineTranslation.startFromReader".localized, systemImage: "text.bubble.fill")
                }
                .accessibilityIdentifier("mreader.reader.offlineTranslationStart")
                Button {
                    showOfflineTranslationManager = true
                } label: {
                    Label("offlineTranslation.manage".localized, systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("mreader.reader.offlineTranslationManage")
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("offlineTranslation.menu".localized)
            .accessibilityIdentifier("mreader.reader.offlineTranslationMenu")

            Button {
                HapticManager.shared.play(.light)
                showComicSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("reader.settings".localized)
            .accessibilityIdentifier("mreader.reader.settings")
        }
        .contentShape(Rectangle())
    }

    private var autoAdvanceButton: some View {
        let scrolling = readingMode.isScrollingMode
        let title = (scrolling ? "reader.autoAdvance.scroll" : "reader.autoAdvance.turn").localized
        let intervalLabel = switch readingMode {
        case .continuousScroll, .infiniteScroll: "reader.autoAdvance.screenInterval"
        case .doublePage: "reader.autoAdvance.spreadInterval"
        default: "reader.autoAdvance.pageInterval"
        }
        let interval = Binding<Double>(
            get: {
                scrolling ? ReaderAutoAdvancePolicy.scrollSeconds(autoScrollSeconds)
                    : ReaderAutoAdvancePolicy.pageSeconds(autoPageSeconds)
            },
            set: { value in
                if scrolling { autoScrollSeconds = value } else { autoPageSeconds = value }
            }
        )
        return Button {
            recordReaderInteraction()
            showAutoAdvanceControls = true
        } label: {
            Image(systemName: isAutoAdvancing ? "play.circle.fill" : "play.circle")
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44)
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier("mreader.reader.autoAdvance")
        .popover(isPresented: $showAutoAdvanceControls, arrowEdge: .top) {
            ReaderAutoAdvanceControls(
                title: title,
                intervalLabel: intervalLabel,
                range: scrolling ? ReaderAutoAdvancePolicy.scrollSecondsRange : ReaderAutoAdvancePolicy.pageSecondsRange,
                seconds: interval,
                isRunning: isAutoAdvancing,
                canStart: canStartAutoAdvance,
                onToggle: toggleAutoAdvance
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    private var comicSettingsSheet: some View {
        NavigationStack {
            Form {
                Section(header: Text("reader.mode".localized)) {
                    Picker("reader.mode".localized, selection: readingModeRaw) {
                        Label("reader.mode.horizontalPage".localized, systemImage: "book").tag(ReadingMode.horizontalPage.rawValue)
                        Label("reader.mode.verticalPage".localized, systemImage: "arrow.up.and.down").tag(ReadingMode.verticalPage.rawValue)
                        Label("reader.mode.continuousScroll".localized, systemImage: "scroll").tag(ReadingMode.continuousScroll.rawValue)
                        Label("reader.mode.infiniteScroll".localized, systemImage: "infinity").tag(ReadingMode.infiniteScroll.rawValue)
                        Label("reader.mode.doublePage".localized, systemImage: "book.pages").tag(ReadingMode.doublePage.rawValue)
                        Label("reader.mode.guidedPanel".localized, systemImage: "rectangle.split.2x2").tag(ReadingMode.guidedPanel.rawValue)
                    }
                    .accessibilityIdentifier("mreader.reader.modePicker")

                    Picker("reader.direction".localized, selection: readingDirectionRaw) {
                        Label("reader.direction.leftToRight".localized, systemImage: "arrow.right").tag(ReadingDirection.leftToRight.rawValue)
                        Label("reader.direction.rightToLeft".localized, systemImage: "arrow.left").tag(ReadingDirection.rightToLeft.rawValue)
                    }

                    Picker("reader.animation".localized, selection: pageTurnAnimationRaw) {
                        Label("reader.animation.none".localized, systemImage: "circle.slash").tag(PageTurnAnimation.none.rawValue)
                        Label("reader.animation.slide".localized, systemImage: "rectangle.portrait.on.rectangle.portrait").tag(PageTurnAnimation.slide.rawValue)
                        Label("reader.animation.fade".localized, systemImage: "square.stack.3d.up").tag(PageTurnAnimation.fade.rawValue)
                        Label("reader.animation.curl".localized, systemImage: "book.pages").tag(PageTurnAnimation.curl.rawValue)
                    }

                    Picker("reader.fitMode".localized, selection: imageFitModeRaw) {
                        Label("reader.fitMode.fitScreen".localized, systemImage: "rectangle.inset.filled").tag(ImageFitMode.fitScreen.rawValue)
                        Label("reader.fitMode.fitWidth".localized, systemImage: "arrow.left.and.right").tag(ImageFitMode.fitWidth.rawValue)
                        Label("reader.fitMode.fitHeight".localized, systemImage: "arrow.up.and.down").tag(ImageFitMode.fitHeight.rawValue)
                        Label("reader.fitMode.original".localized, systemImage: "1.magnifyingglass").tag(ImageFitMode.original.rawValue)
                    }

                    Picker("reader.scrollSpeed".localized, selection: scrollSpeedRaw) {
                        Label("reader.scrollSpeed.slow".localized, systemImage: "tortoise").tag(ScrollSpeed.slow.rawValue)
                        Label("reader.scrollSpeed.standard".localized, systemImage: "circle").tag(ScrollSpeed.standard.rawValue)
                        Label("reader.scrollSpeed.fast".localized, systemImage: "hare").tag(ScrollSpeed.fast.rawValue)
                    }
                }

                Section(
                    header: Text("reader.guidedPanel.settings".localized),
                    footer: Text("reader.guidedPanel.directionFooter".localized)
                ) {
                    Picker("reader.guidedPanel.direction".localized, selection: guidedPanelReadingDirectionRaw) {
                        Label("reader.direction.leftToRight".localized, systemImage: "arrow.right")
                            .tag(ReadingDirection.leftToRight.rawValue)
                        Label("reader.direction.rightToLeft".localized, systemImage: "arrow.left")
                            .tag(ReadingDirection.rightToLeft.rawValue)
                    }
                    .accessibilityIdentifier("mreader.reader.guidedPanelDirectionPicker")
                }

                Section(header: Text("ocr.aiTranslation.sectionTitle".localized)) {
                    Toggle("ocr.enable".localized, isOn: Binding(
                        get: { comic.isOCREnabled },
                        set: { newValue in updateComic { $0.isOCREnabled = newValue } }
                    ))

                    Toggle("ocr.autoMagnify".localized, isOn: Binding(
                        get: { comic.isAutoOCRMagnificationEnabled },
                        set: { newValue in updateComic { $0.isAutoOCRMagnificationEnabled = newValue } }
                    ))
                    .disabled(!comic.isOCREnabled)

                    HStack {
                        Text("ocr.magnifySize".localized)
                        Slider(value: Binding(
                            get: { normalizedOCRTextScale(comic.ocrTextScale) },
                            set: { newValue in updateComic { $0.ocrTextScale = newValue } }
                        ), in: 0...1, step: 0.02)
                        Text(ocrTextSizeLabel)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    .disabled(!comic.isOCREnabled)

                    HStack {
                        Text("ocr.safeArea".localized)
                        Slider(value: Binding(
                            get: { comic.ocrSafeAreaInset },
                            set: { newValue in updateComic { $0.ocrSafeAreaInset = newValue } }
                        ), in: 0...0.2, step: 0.01)
                        Text("\(Int(comic.ocrSafeAreaInset * 100))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .disabled(!comic.isOCREnabled)

                    Toggle("ocr.aiTranslation.toggleTitle".localized, isOn: Binding(
                        get: { comic.isAITranslationEnabled },
                        set: { newValue in updateComic { $0.isAITranslationEnabled = newValue } }
                    ))

                    Picker("ocr.translationMode".localized, selection: Binding(
                        get: { comic.aiTranslationMode },
                        set: { newValue in
                            updateComic {
                                $0.aiTranslationModeRaw = newValue.rawValue
                                if newValue == .ocr {
                                    $0.isOCREnabled = true
                                }
                            }
                        }
                    )) {
                        Text("ocr.translationMode.ocr".localized).tag(AITranslationMode.ocr)
                        Text("ocr.translationMode.vision".localized).tag(AITranslationMode.vision)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!comic.isAITranslationEnabled)

                    Toggle("ocr.autoTranslate".localized, isOn: Binding(
                        get: { comic.isAutoTranslationEnabled },
                        set: { newValue in updateComic { $0.isAutoTranslationEnabled = newValue } }
                    ))
                    .disabled(!comic.isAITranslationEnabled || (aiTranslationMode == .ocr && !comic.isOCREnabled))

                    Toggle("offlineTranslation.showLocal".localized, isOn: Binding(
                        get: { comic.isOfflineTranslationOverlayEnabled },
                        set: { newValue in updateComic { $0.isOfflineTranslationOverlayEnabled = newValue } }
                    ))

                    Toggle("reader.translateOnDevice".localized, isOn: $readerDeviceOnly)
                    Toggle("ocr.appleTranslation".localized, isOn: $useAppleLowLatency)
                        .disabled(readerDeviceOnly)
                        .disabled(!comic.isAITranslationEnabled || aiTranslationMode != .ocr)
                    Text("ocr.appleTranslationFooter".localized)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Toggle("ocr.borderProgress".localized, isOn: $aiTranslationBorderProgressEnabled)
                        .disabled(!comic.isAITranslationEnabled)

                    Picker("ocr.translationProgressEffect".localized, selection: $aiTranslationProgressEffectRaw) {
                        ForEach(TranslationProgressEffect.allCases, id: \.rawValue) { effect in
                            Text(effect.localizedTitle).tag(effect.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(!comic.isAITranslationEnabled || !aiTranslationBorderProgressEnabled)

                    Picker("ocr.colorStyle".localized, selection: $translationColorStyleRaw) {
                        ForEach(TranslationColorStyle.allCases, id: \.rawValue) { style in
                            Text(style.title).tag(style.rawValue)
                        }
                    }
                    .disabled(!comic.isAITranslationEnabled || comic.prefersInPlaceTranslation)

                    Picker("ocr.targetLanguage".localized, selection: $translationTargetLanguage) {
                        ForEach(TranslationTargetLanguage.allCases) { language in
                            Text(language.localizedTitle).tag(language.rawValue)
                        }
                    }

                    Picker("ocr.sourceLanguage".localized, selection: Binding(
                        get: { comic.translationSourceLanguageRaw },
                        set: { newValue in updateComic { $0.translationSourceLanguageRaw = newValue } }
                    )) {
                        ForEach(TranslationSourceLanguage.allCases) { language in
                            Text(language.localizedTitle).tag(language.rawValue)
                        }
                    }
                    .disabled(!comic.isAITranslationEnabled)
                }

                Section(header: Text("ocr.filter".localized), footer: Text("ocr.filterDescription".localized)) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("ocr.minTextSize".localized)
                            Slider(value: Binding(
                                get: { comic.ocrMinimumTextHeight },
                                set: { newValue in updateComic { $0.ocrMinimumTextHeight = newValue } }
                            ), in: 0.002...0.035, step: 0.001)
                        }

                        HStack(alignment: .center, spacing: 12) {
                            Text("reader.ocrFilterExample".localized)
                                .font(.system(size: ocrMinimumPreviewFontSize, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.secondary.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("reader.ocrFilterThreshold".localizedFormat(Int(comic.ocrMinimumTextHeight * 1000)))
                                    .font(.caption.monospacedDigit())
                                Text("reader.ocrFilterSmallText".localized)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(!comic.isOCREnabled)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("ocr.measuredTextFontSize".localized)
                            Slider(value: Binding(
                                get: { comic.measuredTextTranslationFontSize },
                                set: { newValue in
                                    updateComic {
                                        $0.measuredTextTranslationFontSize = ComicBook.clampedMeasuredTextTranslationFontSize(newValue)
                                    }
                                }
                            ), in: ComicBook.measuredTextTranslationFontSizeRange, step: 1)
                        }

                        Text("ocr.measuredTextFontSizeValue".localizedFormat(
                            Int(comic.measuredTextTranslationFontSize.rounded())
                        ))
                        .font(.caption.monospacedDigit())

                        Text("ocr.measuredTextFontSizeDescription".localized)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Divider()

                        HStack {
                            Text("ocr.minimumReadableTranslationFontSize".localized)
                            Slider(value: Binding(
                                get: { comic.minimumReadableTranslationFontSize },
                                set: { newValue in
                                    updateComic {
                                        $0.minimumReadableTranslationFontSize = ComicBook.clampedMinimumReadableTranslationFontSize(newValue)
                                    }
                                }
                            ), in: ComicBook.minimumReadableTranslationFontSizeRange, step: 1)
                        }
                        Text("ocr.minimumReadableTranslationFontSizeValue".localizedFormat(
                            Int(comic.minimumReadableTranslationFontSize.rounded())
                        ))
                        .font(.caption.monospacedDigit())
                        Text("ocr.minimumReadableTranslationFontSizeDescription".localized)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Picker("ocr.inPlaceTranslation".localized, selection: Binding(
                            get: { comic.prefersInPlaceTranslation },
                            set: { newValue in updateComic { $0.prefersInPlaceTranslation = newValue } }
                        )) {
                            Text("ocr.presentationStyle.colorful".localized).tag(false)
                            Text("ocr.presentationStyle.neutral".localized).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .disabled(!comic.isAITranslationEnabled)
                        Text("ocr.inPlaceTranslationDescription".localized)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section(header: Text("reader.jumpToPage".localized)) {
                    HStack {
                        TextField("reader.pageNumber".localized, text: $jumpPageText)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                        Button("reader.jumpToPage".localized) {
                            jumpToPage()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Text("reader.currentPageOf".localizedFormat(currentPageIndex + 1, manager.pages.count))
                        .foregroundStyle(.secondary)
                }

                Section(header: Text("reader.bookmark".localized)) {
                    Button {
                        addBookmark()
                    } label: {
                        Label("reader.addBookmark".localizedFormat(currentPageIndex + 1), systemImage: "bookmark.fill")
                    }

                    if comic.bookmarks.isEmpty {
                        Text("reader.noBookmarks".localized)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(comic.bookmarks.sorted(by: { $0.pageIndex < $1.pageIndex })) { bookmark in
                            HStack(spacing: 12) {
                                Button {
                                    jumpToPageIndex(bookmark.pageIndex, dismissSettings: true)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Label("reader.bookmarkPage".localizedFormat(bookmark.pageIndex + 1), systemImage: "bookmark")
                                        if !bookmark.note.isEmpty {
                                            Text(bookmark.note)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    removeBookmark(bookmark: bookmark)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 36, height: 36)
                                }
                                .buttonStyle(.plain)
                            }
                            .contextMenu {
                                Button {
                                    editingBookmark = bookmark
                                    bookmarkNoteText = bookmark.note
                                    showBookmarkNoteAlert = true
                                } label: {
                                    Label("reader.editBookmarkNote".localized, systemImage: "pencil")
                                }
                            }
                        }
                    }
                }


            }
            .navigationTitle(comic.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("nav.done".localized) { showComicSettings = false }
                    .accessibilityIdentifier("mreader.reader.settings.done")
            }
        }
        .accessibilityIdentifier("mreader.reader.settings.sheet")
    }

    private func quickMarkMangaVisionHardCase() {
        HapticManager.shared.play(.light)
        captureMangaVisionHardCase(
            .quickMark,
            successMessage: "已加入模型训练候选",
            successHaptic: nil
        )
    }

    private func captureMangaVisionHardCase(
        _ feedback: MangaVisionHardCaseFeedback,
        successMessage: String = "已加入模型训练候选",
        successHaptic: HapticLevel? = .success
    ) {
        guard manager.pages.indices.contains(currentPageIndex) else { return }
        let pageURL = manager.pages[currentPageIndex].url
        let comicSnapshot = comic
        let pageIndex = currentPageIndex
        let retentionPolicy = mangaVisionHardCaseRetentionPolicy

        Task {
            do {
                _ = try await MangaVisionHardCaseCaptureService.capture(
                    comic: comicSnapshot,
                    pageIndex: pageIndex,
                    pageURL: pageURL,
                    feedback: feedback,
                    retentionPolicy: retentionPolicy
                )
                if let successHaptic {
                    HapticManager.shared.play(successHaptic)
                }
                showMangaVisionHardCaseToast(successMessage)
            } catch {
                HapticManager.shared.play(.error)
                showMangaVisionHardCaseToast("模型反馈保存失败")
                MReaderLog.reader.error(
                    "MangaVision hard case capture failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func showMangaVisionHardCaseToast(_ message: String) {
        let token = UUID()
        mangaVisionHardCaseToastToken = token
        withAnimation(.easeOut(duration: 0.16)) {
            mangaVisionHardCaseToast = message
        }
        Task {
            // Keep the confirmation visible long enough for VoiceOver/XCUITest
            // accessibility snapshots to observe it after sheet dismissal.
            try? await Task.sleep(for: .seconds(5))
            guard mangaVisionHardCaseToastToken == token else { return }
            withAnimation(.easeIn(duration: 0.16)) {
                mangaVisionHardCaseToast = nil
            }
        }
    }

    private func initializeReadingPresetIfNeeded() async {
        guard !comic.hasInitializedReadingPreset else { return }

        let preset = await detectInitialReadingPreset()
        await MainActor.run {
            guard !comic.hasInitializedReadingPreset else { return }
            comic.readingModeRaw = preset.readingMode.rawValue
            comic.pageTurnAnimationRaw = preset.pageTurnAnimation.rawValue
            comic.imageFitModeRaw = preset.imageFitMode.rawValue
            comic.isAutoOCRMagnificationEnabled = false
            comic.isAutoTranslationEnabled = false
            comic.hasInitializedReadingPreset = true
            comic.metadataUpdatedAt = Date()
            MReaderLog.reader.debug(
                "initial preset comic=\(comic.id.uuidString, privacy: .public) mode=\(comic.readingModeRaw, privacy: .public) animation=\(comic.pageTurnAnimationRaw, privacy: .public) fit=\(comic.imageFitModeRaw, privacy: .public) reason=\(preset.reason, privacy: .public)"
            )
            onComicUpdate(comic)
        }
    }

    private func applyEPUBPresetBeforeFirstOpen() {
        guard isEPUBComic, !comic.hasBeenOpened else { return }
        comic.readingModeRaw = ReadingMode.horizontalPage.rawValue
        comic.pageTurnAnimationRaw = PageTurnAnimation.curl.rawValue
        comic.imageFitModeRaw = ImageFitMode.fitScreen.rawValue
        comic.hasInitializedReadingPreset = true
        comic.metadataUpdatedAt = Date()
        onComicUpdate(comic)
    }

    private func detectInitialReadingPreset() async -> InitialReadingPreset {
        if isEPUBComic {
            return InitialReadingPreset(
                readingMode: .horizontalPage,
                pageTurnAnimation: .curl,
                imageFitMode: .fitScreen,
                reason: "epub"
            )
        }
        if isPDFComic {
            return InitialReadingPreset(
                readingMode: InitialReadingPreset.longStrip.readingMode,
                pageTurnAnimation: InitialReadingPreset.longStrip.pageTurnAnimation,
                imageFitMode: InitialReadingPreset.longStrip.imageFitMode,
                reason: "pdf"
            )
        }
        let sampleIndices = ReadingPresetSamplePagePolicy.pageIndices(totalPages: manager.pages.count)
        guard !sampleIndices.isEmpty else {
            MReaderLog.reader.notice(
                "initial preset fallback reason=noSamplePages comic=\(comic.id.uuidString, privacy: .public)"
            )
            return InitialReadingPreset.normalPage
        }
        var ratios: [CGFloat] = []
        for index in sampleIndices {
            guard manager.pages.indices.contains(index),
                  let size = await pagePixelSize(for: manager.pages[index].url) else {
                MReaderLog.reader.notice(
                    "initial preset sample skipped comic=\(comic.id.uuidString, privacy: .public) page=\(index + 1, privacy: .public)"
                )
                continue
            }
            ratios.append(size.height / max(size.width, 1))
        }
        guard let medianRatio = medianRatio(ratios) else {
            MReaderLog.reader.notice(
                "initial preset fallback reason=samplePageSizeUnavailable comic=\(comic.id.uuidString, privacy: .public) samples=\(String(describing: sampleIndices.map { $0 + 1 }), privacy: .public)"
            )
            return InitialReadingPreset.normalPage
        }
        if medianRatio > 1.8 {
            return InitialReadingPreset(
                readingMode: .continuousScroll,
                pageTurnAnimation: .none,
                imageFitMode: .fitWidth,
                reason: String(format: "median ratio %.3f pages %@", medianRatio, sampleIndices.map { "\($0 + 1)" }.joined(separator: ","))
            )
        }
        return InitialReadingPreset(
            readingMode: .horizontalPage,
            pageTurnAnimation: .slide,
            imageFitMode: .fitScreen,
            reason: String(format: "median ratio %.3f pages %@", medianRatio, sampleIndices.map { "\($0 + 1)" }.joined(separator: ","))
        )
    }

    private func medianRatio(_ ratios: [CGFloat]) -> CGFloat? {
        guard !ratios.isEmpty else { return nil }
        let sortedRatios = ratios.sorted()
        let middle = sortedRatios.count / 2
        if sortedRatios.count.isMultiple(of: 2) {
            return (sortedRatios[middle - 1] + sortedRatios[middle]) / 2
        }
        return sortedRatios[middle]
    }

    private var isEPUBComic: Bool {
        hasDocumentExtension("epub")
    }

    private var isPDFComic: Bool {
        hasDocumentExtension("pdf")
    }

    private func hasDocumentExtension(_ expectedExtension: String) -> Bool {
        let rawValues = [comic.libraryPath, comic.chapterPath, comic.sourceURL]
        if rawValues.contains(where: { path in
            guard let path else { return false }
            if let url = URL(string: path), url.scheme != nil {
                return url.pathExtension.lowercased() == expectedExtension
            }
            return URL(fileURLWithPath: path).pathExtension.lowercased() == expectedExtension
        }) {
            return true
        }
        let chapterType = comic.chapterTypeRaw?.lowercased()
        return chapterType == expectedExtension
    }

    private func pagePixelSize(for url: URL) async -> CGSize? {
        if RemotePageLoader.isRemotePageURL(url) {
            if let request = RemotePageLoader.RemotePageRequest(url: url) {
                let cachedURL = RemotePageLoader.pageCacheURL(sourceID: request.sourceID, bookID: request.bookID, pageIndex: request.pageIndex)
                if let data = try? Data(contentsOf: cachedURL) {
                    return imagePixelSize(from: data)
                }
            }
            guard let data = await RemotePageLoader.imageData(forRemotePageURL: url) else { return nil }
            return imagePixelSize(from: data)
        }
        if ComicManager.isLocalPageURL(url) {
            return await Task.detached(priority: .utility) {
                guard let data = ComicManager.imageData(forArchivePageURL: url) else { return nil }
                return imagePixelSize(from: data)
            }.value
        }
        return await Task.detached(priority: .utility) {
            imagePixelSize(from: url)
        }.value
    }

    private func updateComic(_ mutate: (inout ComicBook) -> Void) {
        HapticManager.shared.play(.light)
        let updatedComic = ReaderComicMutation.applying(mutate, to: comic, now: Date())
        comic = updatedComic
        if !updatedComic.isOCREnabled {
            isOCRMagnificationVisible = false
        }
        onComicUpdate(updatedComic)
    }

    private var ocrMinimumPreviewFontSize: CGFloat {
        min(max(CGFloat(comic.ocrMinimumTextHeight) * 900, 2), 32)
    }

    private var ocrTextSizeLabel: String {
        switch normalizedOCRTextScale(comic.ocrTextScale) {
        case ..<0.2:
            return "reader.ocrTextSizeSmall".localized
        case ..<0.55:
            return "reader.ocrTextSizeStandard".localized
        case ..<0.82:
            return "reader.ocrTextSizeLarge".localized
        default:
            return "reader.ocrTextSizeExtraLarge".localized
        }
    }

    private func normalizedOCRTextScale(_ rawValue: Double) -> Double {
        if rawValue > 1 {
            return min(max((rawValue - 0.8) / 2.4, 0), 1)
        }
        return min(max(rawValue, 0), 1)
    }

    private func jumpToPage() {
        let pageNumber = Int(jumpPageText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard pageNumber > 0 else {
            HapticManager.shared.play(.warning)
            return
        }
        jumpToPageIndex(pageNumber - 1, dismissSettings: true)
        jumpPageText = ""
    }

    private func jumpToPageIndex(_ requestedIndex: Int, dismissSettings: Bool) {
        stopAutoAdvance()
        let targetIndex = ReaderProgressStripPolicy.clampedPageIndex(
            requestedIndex,
            totalPages: manager.pages.count
        )
        HapticManager.shared.play(.medium)
        currentPageIndex = targetIndex
        lastSavedScrollProgress = 0
        lastSavedScrollPageProgress = 0
        persistReadingProgress(
            pageIndex: targetIndex,
            scrollProgress: 0,
            scrollPageProgress: 0,
            reason: "jumpToPage",
            force: true
        )
        scrollJumpRequestID = UUID()
        if dismissSettings {
            showComicSettings = false
        }
    }

    private func addBookmark(promptForNote: Bool = true) {
        guard !comic.bookmarks.contains(where: { $0.pageIndex == currentPageIndex }) else {
            HapticManager.shared.play(.warning)
            return
        }
        HapticManager.shared.play(.medium)
        let bookmark = ComicBookmark(pageIndex: currentPageIndex)
        comic.bookmarks.append(bookmark)
        if promptForNote {
            editingBookmark = bookmark
            bookmarkNoteText = ""
            showBookmarkNoteAlert = true
        }
        onComicUpdate(comic)
    }

    private func removeBookmark(bookmark: ComicBookmark) {
        HapticManager.shared.play(.light)
        comic.removedBookmarks[bookmark.id] = Date()
        comic.bookmarks.removeAll { $0.id == bookmark.id }
        onComicUpdate(comic)
    }

    private func updateBookmarkNote(bookmark: ComicBookmark, note: String) {
        guard let index = comic.bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        HapticManager.shared.play(.light)
        comic.bookmarks[index].editedAt = Date()
        comic.bookmarks[index].note = note
        onComicUpdate(comic)
    }

    private func recordReaderOpenIfNeeded() {
        guard !didRecordReaderOpen else { return }
        didRecordReaderOpen = true
        comic.hasBeenOpened = true
        activityLastRecordedAt = Date()
        activityLastPageIndex = currentPageIndex
        let clampedValue = min(max(currentPageIndex, 0), max(0, manager.pages.count - 1))
        MReaderLog.reader.debug(
            "progress open comic=\(comic.id.uuidString, privacy: .public) restoredPage=\(clampedValue, privacy: .public) storedPage=\(comic.currentPageIndex, privacy: .public) mode=\(comic.readingModeRaw, privacy: .public)"
        )
        persistReadingProgress(pageIndex: clampedValue, reason: "readerOpen", force: true)
    }

    private func saveScrollPosition(pageIndex: Int, progress: Double, pageProgress: Double) {
        liveScrollPosition.update(
            pageIndex: pageIndex,
            progress: progress,
            pageProgress: pageProgress
        )
        if !isAutoAdvancing,
           pageIndex != currentPageIndex || abs(progress - lastSavedScrollProgress) > 0.001
               || abs(pageProgress - lastSavedScrollPageProgress) > 0.004 {
            recordReaderInteraction()
        }
        persistReadingProgress(
            pageIndex: pageIndex,
            scrollProgress: progress,
            scrollPageProgress: pageProgress,
            reason: "scrollIdle",
            force: false
        )
    }

    private func persistCurrentReaderPosition(reason: String, force: Bool) {
        let isScrollingMode = readingMode == .continuousScroll || readingMode == .infiniteScroll
        persistReadingProgress(
            pageIndex: isScrollingMode ? liveScrollPosition.pageIndex : currentPageIndex,
            scrollProgress: isScrollingMode ? liveScrollPosition.progress : nil,
            scrollPageProgress: isScrollingMode ? liveScrollPosition.pageProgress : nil,
            reason: reason,
            force: force
        )
    }

    private func updateAITranslationProgress(_ isInProgress: Bool) {
        let next = max(0, activeTranslationCount + (isInProgress ? 1 : -1))
        guard next != activeTranslationCount else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            activeTranslationCount = next
        }
    }

    private func persistReadingProgress(pageIndex: Int, scrollProgress: Double? = nil, scrollPageProgress: Double? = nil, reason: String, force: Bool) {
        let clampedPageIndex = ReaderProgressPolicy.clampedPageIndex(
            pageIndex,
            loadedPageCount: manager.pages.count,
            declaredPageCount: comic.totalPages
        )
        let clampedProgress = min(max(scrollProgress ?? comic.scrollProgress, 0), 1)
        let clampedPageProgress = min(max(scrollPageProgress ?? comic.scrollPageProgress, 0), 1)
        let now = Date()
        if !force {
            guard now.timeIntervalSince(lastProgressPersistDate) >= 0.7 else { return }
        }
        guard force ||
                clampedPageIndex != comic.currentPageIndex ||
                abs(clampedProgress - lastSavedScrollProgress) > 0.003 ||
                abs(clampedPageProgress - lastSavedScrollPageProgress) > 0.01 else { return }

        lastProgressPersistDate = now
        currentPageIndex = clampedPageIndex
        lastSavedScrollProgress = clampedProgress
        lastSavedScrollPageProgress = clampedPageProgress
        comic.currentPageIndex = clampedPageIndex
        comic.furthestPageIndex = max(
            comic.furthestPageIndex,
            clampedPageIndex,
            furthestVisiblePageIndex(from: clampedPageIndex)
        )
        comic.progressUpdatedAt = now
        comic.hasBeenOpened = true
        comic.scrollProgress = clampedProgress
        comic.scrollPageProgress = clampedPageProgress
        comic.lastReadAt = Date()
        MReaderLog.reader.debug(
            "progress persist reason=\(reason, privacy: .public) comic=\(comic.id.uuidString, privacy: .public) page=\(clampedPageIndex, privacy: .public) global=\(String(format: "%.4f", clampedProgress), privacy: .public) pageProgress=\(String(format: "%.4f", clampedPageProgress), privacy: .public)"
        )
        onComicUpdate(comic)
    }

    private func recordReadingActivity() {
        let now = Date()
        guard !manager.pages.isEmpty else { return }
        let pageIndex = furthestVisiblePageIndex(from: currentPageIndex)
        ReadingActivityStore.shared.record(
            comicID: comic.id,
            previousDate: activityLastRecordedAt,
            now: now,
            previousPageIndex: activityLastPageIndex,
            currentPageIndex: pageIndex,
            completed: comic.hasBeenOpened && isOnLastPage
        )
        activityLastRecordedAt = now
        activityLastPageIndex = pageIndex
    }

    private func preloadPages(around index: Int) {
        guard !manager.pages.isEmpty else { return }
        let isContinuous = readingMode == .continuousScroll || readingMode == .infiniteScroll
        let scrollDirection = index >= lastPrefetchPageIndex ? 1 : -1
        lastPrefetchPageIndex = index
        if comic.sourceType == .komga {
            RemotePagePrefetcher.shared.updateWindow(
                currentPageIndex: index,
                pages: manager.pages,
                readingDirection: readingDirection,
                readingMode: readingMode,
                scrollDirection: scrollDirection
            )
        }

        let preferredIndices = ReaderPrefetchPolicy.pageIndices(
            currentPageIndex: index,
            pageCount: manager.pages.count,
            readingDirection: readingDirection,
            readingMode: readingMode,
            scrollDirection: scrollDirection,
            forwardCount: ReaderPrefetchPolicy.cacheForwardCount,
            backwardCount: ReaderPrefetchPolicy.cacheBackwardCount,
            includesCurrentPage: false
        )
        let urls = preferredIndices.compactMap { pageIndex -> URL? in
            guard manager.pages.indices.contains(pageIndex) else { return nil }
            return manager.pages[pageIndex].url
        }
        var inferredAspectRatios: [URL: CGFloat] = [:]
        if isContinuous {
            for pageIndex in preferredIndices where manager.pages.indices.contains(pageIndex) {
                let pageURL = manager.pages[pageIndex].url
                guard PageGeometryStore.shared.size(for: pageURL) == nil,
                      let ratio = PageGeometryStore.shared.neighbouringAspectRatio(
                        forPageIndex: pageIndex,
                        among: manager.pages
                      ) else {
                    continue
                }
                inferredAspectRatios[pageURL] = ratio
            }
        }
        ReaderImageCache.shared.preload(
            urls,
            // A long-strip warm decode must be reusable when the page reaches the viewport.
            // Infer the tier from neighbouring geometry; with no geometry at all, prefer 8192
            // over a speculative 6144 decode that can force the same page to be decoded twice.
            maxPixelSize: isContinuous
                ? ReaderImageCache.fitWidthMaxPixelSize
                : ReaderImageCache.fitScreenMaxPixelSize,
            maximumConcurrent: 2,
            delay: isContinuous
                ? ReaderPrefetchPolicy.continuousDecodedImagePreloadDelay
                : ReaderPrefetchPolicy.pagedDecodedImagePreloadDelay,
            adaptiveFitWidthSizing: isContinuous,
            inferredAspectRatios: inferredAspectRatios,
            unknownAdaptiveMaxPixelSize: isContinuous
                ? ReaderFitWidthDecodePolicy.maximumPixelSize
                : nil
        )

        mangaVisionPreanalysisTask?.cancel()
        mangaVisionPreanalysisTask = nil
        // Guided Panel needs model output before the page boundary, not after it. Run the
        // lightweight model-sized ImageIO preanalysis in parallel with the normal 4096px
        // display-image preloader so N+1/N+2 inference is hidden inside reading time.
        let shouldPreanalyze = readingMode == .guidedPanel
            || comic.isAutoOCRMagnificationEnabled
            || comic.isAutoTranslationEnabled
        if shouldPreanalyze {
            let comicID = comic.id
            let pages = manager.pages
            let visionIndices = readingMode == .guidedPanel
                ? GuidedPanelPrefetchPolicy.visionIndices(
                    currentPageIndex: index,
                    pageCount: pages.count
                )
                : [index] + preferredIndices
            mangaVisionPreanalysisTask = Task(priority: .utility) {
                await MangaVisionService.shared.preanalyze(
                    comicID: comicID,
                    pages: pages,
                    indices: visionIndices
                )
            }
        }
    }

    private func scheduleTranslationPrefetch(around index: Int) {
        translationPrefetchTask?.cancel()
        translationPrefetchTask = nil
        guard !readerDeviceOnly, comic.isAutoTranslationEnabled,
              comic.isAITranslationEnabled,
              comic.aiTranslationMode == .vision || comic.isOCREnabled,
              let configuration = AIProviderStore.shared.activeConfiguration() else {
            return
        }

        let candidates = AITranslationPrefetchPolicy.pageIndices(
            currentPageIndex: index,
            pageCount: manager.pages.count,
            isAutoTranslationEnabled: comic.isAutoTranslationEnabled
        )
        guard !candidates.isEmpty else { return }
        let comicID = comic.id
        let mode = comic.aiTranslationMode
        let target = selectedTranslationTarget
        let isRightToLeft = readingDirection == .rightToLeft
        let minimumTextHeight = comic.ocrMinimumTextHeight
        let safeAreaInset = comic.ocrSafeAreaInset
        let usesVisualVerification = ocrVisualVerificationEnabled
        let ocrRecognitionMode = OCRRecognitionMode(rawValue: ocrRecognitionModeRaw) ?? .adaptive
        let translationPrompt = translationStyleInstructions
        let visionPrompt = visionTranslationPromptTemplate

        translationPrefetchTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(0.9))
                while isAITranslationInProgress && !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(250))
                }
                for pageIndex in candidates {
                    try Task.checkCancellation()
                    guard comic.id == comicID, comic.isAutoTranslationEnabled else { return }
                    let page = manager.pages[pageIndex]
                    guard let image = await ReaderImageCache.shared.loadImage(
                        for: page.url,
                        maxPixelSize: 4096
                    ) else {
                        continue
                    }
                    try Task.checkCancellation()
                    let request = AITranslationPageRequest(
                        pageURL: page.url,
                        image: image,
                        mode: mode,
                        configuration: configuration,
                        target: target,
                        translationPromptTemplate: translationPrompt,
                        visionPromptTemplate: visionPrompt,
                        isRightToLeft: isRightToLeft,
                        minimumTextHeight: minimumTextHeight,
                        ocrRecognitionMode: ocrRecognitionMode,
                        safeAreaInset: safeAreaInset,
                        usesVisualOCRVerification: usesVisualVerification,
                        viewportAspect: 2.0,
                        sourceLanguagePreference: comic.translationSourceLanguage,
                        previousContext: "",
                        comicID: comicID,
                        contextScopeID: TranslationContextBuilder.scopeID(
                            comicID: comicID,
                            target: target
                        ),
                        pageIndex: pageIndex
                    )
                    _ = try await AITranslationPageCoordinator.shared.translatedBlocks(for: request)
                    MReaderLog.aiTranslation.debug(
                        "AI translation prefetched comic=\(comicID.uuidString, privacy: .public) page=\(pageIndex, privacy: .public)"
                    )
                }
            } catch is CancellationError {
                MReaderLog.aiTranslation.debug(
                    "AI translation prefetch cancelled comic=\(comicID.uuidString, privacy: .public)"
                )
            } catch {
                MReaderLog.aiTranslation.notice("translation prefetch failed comic=\(comicID, privacy: .public) reason=\(MReaderLog.describe(error), privacy: .public)")
            }
        }
    }

    private func previousContainerPage() {
        stopAutoAdvance()
        let isDoublePage = readingMode == .doublePage
        let firstPageIndex = isDoublePage ? currentPageIndex - currentPageIndex % 2 : currentPageIndex
        guard firstPageIndex > 0 else {
            HapticManager.shared.play(.warning)
            return
        }
        HapticManager.shared.play(.light)
        pageTurnDirection = -1
        currentPageIndex = max(0, firstPageIndex - (isDoublePage ? 2 : 1))
    }

    private func nextContainerPage() {
        stopAutoAdvance()
        guard let next = nextContainerPageIndex else {
            HapticManager.shared.play(.warning)
            showControlsIfNeeded()
            return
        }
        HapticManager.shared.play(.light)
        pageTurnDirection = 1
        currentPageIndex = next
    }
    
    private func toggleControls() {
        if showControls {
            HapticManager.shared.play(.light)
            hideControls()
        } else {
            showControlsIfNeeded()
        }
    }

    private func showControlsIfNeeded() {
        recordReaderInteraction()
        HapticManager.shared.play(.light)
        readerControlsDiscovered = true
        if !showControls {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                showControls = true
            }
        }
    }

    private func hideControls() {
        recordReaderInteraction()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            showControls = false
        }
    }

    private func recordReaderInteraction() {
        lastReaderInteractionAt = Date()
    }

    private func checkBurnInProtection(now: Date = Date()) {
        guard isBurnInProtectionEnabled,
              !isBurnInProtectionLocked,
              now.timeIntervalSince(lastReaderInteractionAt) >= BurnInProtectionPolicy.timeout else { return }
        stopAutoAdvance()
        recordReadingActivity()
        persistCurrentReaderPosition(reason: "burnInProtection", force: true)
        UIApplication.shared.isIdleTimerDisabled = false
        HapticManager.shared.play(.warning)
        isBurnInProtectionLocked = true
    }

    private func completeTwoFingerDismiss() {
        guard !isDismissAnimating else { return }
        stopAutoAdvance()
        isDismissAnimating = true
        HapticManager.shared.play(.medium)
        recordReadingActivity()
        persistCurrentReaderPosition(reason: "twoFingerDismiss", force: true)
        if reduceMotion {
            dismiss()
        } else {
            withAnimation(.easeIn(duration: 0.24), completionCriteria: .logicallyComplete) {
                dismissGestureProgress = 1
            } completion: {
                dismiss()
            }
        }
    }

}

nonisolated enum BurnInProtectionPolicy {
    static let timeout: TimeInterval = 4 * 60 * 60
}

private struct ReaderKeyboardTurn: Equatable {
    let id = UUID()
    let forward: Bool
}

nonisolated enum PageTurnPolicy {
    static func leftSideAdvances(vertical: Bool, rtl: Bool) -> Bool {
        !vertical && rtl
    }

    static func forwardDelta(_ delta: CGFloat, vertical: Bool, rtl: Bool) -> CGFloat {
        leftSideAdvances(vertical: vertical, rtl: rtl) ? delta : -delta
    }
}

nonisolated enum ReaderProgressPolicy {
    static func furthestVisiblePageIndex(from pageIndex: Int, pageCount: Int, isDoublePage: Bool) -> Int {
        let clamped = min(max(pageIndex, 0), max(0, pageCount - 1))
        guard isDoublePage else { return clamped }
        return min(clamped - clamped % 2 + 1, max(0, pageCount - 1))
    }

    static func clampedPageIndex(_ pageIndex: Int, loadedPageCount: Int, declaredPageCount: Int) -> Int {
        let pageCount = max(loadedPageCount, declaredPageCount)
        return min(max(pageIndex, 0), max(0, pageCount - 1))
    }
}

@MainActor
final class ReaderLiveScrollPositionStore {
    var pageIndex: Int
    var progress: Double
    var pageProgress: Double

    init(pageIndex: Int, progress: Double, pageProgress: Double) {
        self.pageIndex = pageIndex
        self.progress = progress
        self.pageProgress = pageProgress
    }

    func update(pageIndex: Int, progress: Double, pageProgress: Double) {
        self.pageIndex = pageIndex
        self.progress = min(max(progress, 0), 1)
        self.pageProgress = min(max(pageProgress, 0), 1)
    }
}

// MARK: - 支持 AI 的图片加载器
private struct ReaderControlsDoubleTapOverlay: View {
    let isEnabled: Bool
    let onToggle: () -> Void

    var body: some View {
        ReaderControlsDoubleTapRecognizer(isEnabled: isEnabled, onToggle: onToggle)
    }
}

private struct ReaderControlsDoubleTapRecognizer: UIViewRepresentable {
    let isEnabled: Bool
    let onToggle: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onToggle: onToggle)
    }

    func makeUIView(context: Context) -> UIView {
        let view = InstallingView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onToggle = onToggle
        context.coordinator.attach(to: uiView.window)
    }

    final class InstallingView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(to: window)
        }

        deinit {
            // UIView 由 SwiftUI 主线程层级持有，dealloc 在主线程发生；
            // assumeIsolated 把这一前提显式化并在违反时立即暴露。
            MainActor.assumeIsolated {
                coordinator?.detach()
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool
        var onToggle: () -> Void
        private weak var hostView: UIView?
        private var recognizer: UITapGestureRecognizer?

        init(isEnabled: Bool, onToggle: @escaping () -> Void) {
            self.isEnabled = isEnabled
            self.onToggle = onToggle
        }

        func attach(to view: UIView?) {
            if hostView == nil && view == nil {
                return
            }
            if let hostView, let view, hostView === view {
                return
            }
            detach()
            guard let view else { return }
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            recognizer.numberOfTapsRequired = 2
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            view.addGestureRecognizer(recognizer)
            self.hostView = view
            self.recognizer = recognizer
        }

        func detach() {
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            hostView = nil
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onToggle()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, let view = gestureRecognizer.view else { return false }
            guard !ReaderGestureTouchFilter.isInteractiveTouch(touch) else { return false }
            let location = touch.location(in: view)
            let bounds = view.bounds
            guard bounds.width > 1, bounds.height > 1 else { return false }
            return location.x >= bounds.width * 0.35 &&
                location.x <= bounds.width * 0.65 &&
                location.y >= bounds.height * 0.25 &&
                location.y <= bounds.height * 0.75
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

private struct ReaderPageTapOverlay: View {
    let isEnabled: Bool
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        ReaderPageTapRecognizer(
            isEnabled: isEnabled,
            onPreviousPage: onPreviousPage,
            onNextPage: onNextPage,
            onLongPress: onLongPress
        )
    }
}

private struct ReaderPageTapRecognizer: UIViewRepresentable {
    let isEnabled: Bool
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void
    let onLongPress: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isEnabled: isEnabled,
            onPreviousPage: onPreviousPage,
            onNextPage: onNextPage,
            onLongPress: onLongPress
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = InstallingView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onPreviousPage = onPreviousPage
        context.coordinator.onNextPage = onNextPage
        context.coordinator.onLongPress = onLongPress
        context.coordinator.attach(to: uiView.window)
    }

    final class InstallingView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(to: window)
        }

        deinit {
            MainActor.assumeIsolated {
                coordinator?.detach()
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool
        var onPreviousPage: () -> Void
        var onNextPage: () -> Void
        var onLongPress: () -> Void
        private weak var hostView: UIView?
        private var recognizer: UITapGestureRecognizer?
        private var longPressRecognizer: UILongPressGestureRecognizer?

        init(isEnabled: Bool, onPreviousPage: @escaping () -> Void, onNextPage: @escaping () -> Void, onLongPress: @escaping () -> Void) {
            self.isEnabled = isEnabled
            self.onPreviousPage = onPreviousPage
            self.onNextPage = onNextPage
            self.onLongPress = onLongPress
        }

        func attach(to view: UIView?) {
            if hostView == nil && view == nil {
                return
            }
            if let hostView, let view, hostView === view {
                return
            }
            detach()
            guard let view else { return }
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            recognizer.numberOfTapsRequired = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.55
            longPress.allowableMovement = 18
            longPress.cancelsTouchesInView = false
            longPress.delegate = self
            recognizer.require(toFail: longPress)
            view.addGestureRecognizer(recognizer)
            view.addGestureRecognizer(longPress)
            self.hostView = view
            self.recognizer = recognizer
            self.longPressRecognizer = longPress
        }

        func detach() {
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            if let longPressRecognizer {
                longPressRecognizer.view?.removeGestureRecognizer(longPressRecognizer)
            }
            recognizer = nil
            longPressRecognizer = nil
            hostView = nil
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            onLongPress()
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            let location = recognizer.location(in: view)
            let xRatio = location.x / max(view.bounds.width, 1)
            if xRatio < 0.35 {
                onPreviousPage()
            } else if xRatio > 0.65 {
                onNextPage()
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, let view = gestureRecognizer.view else { return false }
            guard !ReaderGestureTouchFilter.isInteractiveTouch(touch) else { return false }
            let location = touch.location(in: view)
            let bounds = view.bounds
            guard bounds.width > 1, bounds.height > 1 else { return false }
            if gestureRecognizer is UILongPressGestureRecognizer {
                return true
            }
            let xRatio = location.x / bounds.width
            return xRatio < 0.35 || xRatio > 0.65
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

private enum ReaderGestureTouchFilter {
    static func isInteractiveTouch(_ touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UIControl ||
                current is UINavigationBar ||
                current is UIToolbar ||
                current is UITextField ||
                current is UITextView {
                return true
            }
            let typeName = String(describing: type(of: current))
            if typeName.contains("NavigationBar") ||
                typeName.contains("Toolbar") ||
                typeName.contains("TextField") {
                return true
            }
            view = current.superview
        }
        return false
    }
}

nonisolated enum ReaderVisiblePageDetector {
    static func visiblePageIndex(frames: [Int: CGRect], viewport: CGRect) -> Int? {
        guard !frames.isEmpty, viewport.width > 0, viewport.height > 0 else { return nil }
        let viewportCenterY = viewport.midY
        let candidates = frames.lazy.compactMap { index, frame -> (index: Int, visibleArea: CGFloat, centerDistance: CGFloat)? in
            let intersection = frame.intersection(viewport)
            guard !intersection.isNull, intersection.width > 1, intersection.height > 1 else { return nil }
            return (
                index: index,
                visibleArea: intersection.width * intersection.height,
                centerDistance: abs(frame.midY - viewportCenterY)
            )
        }
        return candidates.max { lhs, rhs in
            if abs(lhs.visibleArea - rhs.visibleArea) > 1 {
                return lhs.visibleArea < rhs.visibleArea
            }
            if abs(lhs.centerDistance - rhs.centerDistance) > 0.5 {
                return lhs.centerDistance > rhs.centerDistance
            }
            return lhs.index > rhs.index
        }?.index
    }
}

private struct PageFramePreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newValue in newValue })
    }
}

private struct ScrollViewportSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

private struct ScrollViewAccessor: UIViewRepresentable {
    let onResolve: (UIScrollView) -> Void
    let onScroll: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScroll: onScroll)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        DispatchQueue.main.async {
                if let scrollView = view.enclosingScrollView {
                    context.coordinator.attach(to: scrollView)
                    onResolve(scrollView)
            }
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            if let scrollView = uiView.enclosingScrollView {
                context.coordinator.onScroll = onScroll
                context.coordinator.attach(to: scrollView)
                onResolve(scrollView)
            }
        }
    }

    final class Coordinator {
        var onScroll: () -> Void
        weak var scrollView: UIScrollView?
        private var contentOffsetObservation: NSKeyValueObservation?

        init(onScroll: @escaping () -> Void) {
            self.onScroll = onScroll
        }

        func attach(to scrollView: UIScrollView) {
            scrollView.scrollsToTop = false
            guard self.scrollView !== scrollView else { return }
            self.scrollView = scrollView
            contentOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                guard let self else { return }
                // UIScrollView 的 contentOffset 变化只发生在主线程；
                // assumeIsolated 让编译器认可这条路径并保留运行时校验。
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self.onScroll()
                    }
                } else {
                    DispatchQueue.main.async {
                        self.onScroll()
                    }
                }
            }
        }
    }
}

private struct ScrollsToTopDisabledView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async {
            context.coordinator.disableScrollsToTop(from: view.window)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.disableScrollsToTop(from: uiView.window)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.restore()
    }

    final class Coordinator {
        private var originalStates: [ObjectIdentifier: (scrollView: WeakScrollView, scrollsToTop: Bool)] = [:]

        func disableScrollsToTop(from window: UIWindow?) {
            guard let window else { return }
            let scrollViews = window.allScrollViews
            let liveIDs = Set(scrollViews.map(ObjectIdentifier.init))
            originalStates = originalStates.filter { id, state in
                guard let scrollView = state.scrollView.value else { return false }
                return liveIDs.contains(id) && scrollView.window === window
            }
            for scrollView in scrollViews {
                let id = ObjectIdentifier(scrollView)
                if originalStates[id] == nil {
                    originalStates[id] = (WeakScrollView(scrollView), scrollView.scrollsToTop)
                }
                scrollView.scrollsToTop = false
            }
        }

        func restore() {
            for (_, state) in originalStates {
                state.scrollView.value?.scrollsToTop = state.scrollsToTop
            }
            originalStates.removeAll()
        }
    }

    final class WeakScrollView {
        weak var value: UIScrollView?

        init(_ value: UIScrollView) {
            self.value = value
        }
    }
}

private extension UIView {
    var enclosingScrollView: UIScrollView? {
        if let scrollView = self as? UIScrollView {
            return scrollView
        }
        return superview?.enclosingScrollView
    }

    var allScrollViews: [UIScrollView] {
        var result: [UIScrollView] = []
        if let scrollView = self as? UIScrollView {
            result.append(scrollView)
        }
        for subview in subviews {
            result.append(contentsOf: subview.allScrollViews)
        }
        return result
    }
}

/// 连续滚动的页框缓存。
///
/// 页框由滚动位置派生，并且会频繁更新。把字典直接放进 `@State` 会让
/// `ContinuousScrollReader` 的 body 在滚动时反复失效并重建可见页；使用普通引用类型
/// 容器后，更新只影响读取它的回调，不触发 SwiftUI 视图树重建。
private final class ReaderScrollPageMetricsStore {
    var frames: [Int: CGRect] = [:]
}

/// 滚动热路径的纯运行时状态。这里的值可以每帧变化，但不能使用 @State，
/// 否则每次 KVO/contentOffset 更新都会让 SwiftUI 重新计算整个 reader body。
private final class ReaderScrollRuntimeState {
    var lastStepTime = Date.distantPast
    var visiblePageUpdateWorkItem: DispatchWorkItem?
    var scrollIdleTimer: DispatchSourceTimer?
    var lastStableContentOffsetY: CGFloat = 0
    var nextAutomaticProgressCommit = ContinuousClock.now

    func cancelScheduledWork() {
        visiblePageUpdateWorkItem?.cancel()
        visiblePageUpdateWorkItem = nil
        scrollIdleTimer?.cancel()
        scrollIdleTimer = nil
    }
}

private final class ReaderScrollRestoreState {
    var targetIndex: Int?
    var targetPageProgress: CGFloat = 0
    var attemptsRemaining = 0
    var generation = UUID()
    var workItem: DispatchWorkItem?
    var stabilizationUntil = Date.distantPast

    var isRestoring: Bool { targetIndex != nil }

    @discardableResult
    func begin(targetIndex: Int, pageProgress: CGFloat) -> UUID {
        workItem?.cancel()
        generation = UUID()
        self.targetIndex = targetIndex
        targetPageProgress = min(max(pageProgress, 0), 1)
        attemptsRemaining = 20
        stabilizationUntil = .distantPast
        return generation
    }

    func consumeRetry() -> Bool {
        attemptsRemaining = max(0, attemptsRemaining - 1)
        return attemptsRemaining > 0
    }

    func complete(stabilizationDuration: TimeInterval = 1.2) {
        workItem?.cancel()
        workItem = nil
        targetIndex = nil
        attemptsRemaining = 0
        stabilizationUntil = Date().addingTimeInterval(stabilizationDuration)
    }

    func cancel() {
        workItem?.cancel()
        workItem = nil
        targetIndex = nil
        attemptsRemaining = 0
        stabilizationUntil = .distantPast
    }
}

struct ContinuousScrollReader: View {
    private static let coordinateSpaceName = "mreader.readerScroll"

    let pages: [ComicPage]
    @Binding var currentPageIndex: Int
    let readingMode: ReadingMode
    let scrollSpeed: ScrollSpeed
    let comic: ComicBook
    let translateRequestID: UUID
    let ocrMagnifyRequestID: UUID
    let isOCRMagnificationVisible: Bool
    let targetLanguage: String
    let scrollJumpRequestID: UUID
    let scrollProgress: Double
    let scrollPageProgress: Double
    let livePosition: ReaderLiveScrollPositionStore
    let automaticScrollInterval: Double?
    let onAutoScrollStop: () -> Void
    let onScrollPositionChange: (Int, Double, Double) -> Void
    let onTranslationStateChange: (Bool) -> Void
    let areControlsVisible: Bool
    let onShowControls: () -> Void
    let onHideControls: () -> Void

    @State private var scrollView: UIScrollView?
    /// 非观察状态容器：滚动位置派生的页框不能直接写进值类型 `@State`，否则会让
    /// reader 的 body 在滚动时失效并重建可见页。
    @State private var pageMetrics = ReaderScrollPageMetricsStore()
    @State private var restoreState = ReaderScrollRestoreState()
    @State private var runtimeState = ReaderScrollRuntimeState()
    @State private var viewportSize: CGSize = .zero
    @State private var didRestorePosition = false
    @State private var autoScrollDriver = ReaderAutoScrollDriver()

    private var activeAutomaticScrollInterval: Double? {
        guard didRestorePosition, scrollView != nil else { return nil }
        return automaticScrollInterval
    }

    var body: some View {
        GeometryReader { viewportProxy in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(pages) { page in
                            LocalImageView(
                                url: page.url,
                                comic: comic,
                                comicID: comic.id,
                                pageIndex: page.index,
                                isOCREnabled: comic.isOCREnabled,
                                isAITranslationEnabled: comic.isAITranslationEnabled,
                                isAutoTranslationEnabled: comic.isAutoTranslationEnabled && page.index == currentPageIndex,
                                reportsTranslationActivity: page.index == currentPageIndex,
                                aiTranslationModeRaw: comic.aiTranslationModeRaw,
                                translationSourceLanguageRaw: comic.translationSourceLanguageRaw,
                                translateRequestID: translateRequestID,
                                ocrMagnifyRequestID: ocrMagnifyRequestID,
                                isOCRMagnificationVisible: isOCRMagnificationVisible && page.index == currentPageIndex,
                                ocrTextScale: comic.ocrTextScale,
                                ocrSafeAreaInset: comic.ocrSafeAreaInset,
                                ocrMinimumTextHeight: comic.ocrMinimumTextHeight,
                                isRightToLeftReading: comic.readingDirectionRaw == ReadingDirection.rightToLeft.rawValue,
                                targetLanguage: targetLanguage,
                                imageFitMode: .fitWidth,
                                visionViewportAspect: max(viewportProxy.size.height / max(viewportProxy.size.width, 1), 1.25),
                                placeholderHeight: placeholderHeight(
                                    for: page.url,
                                    pageIndex: page.index,
                                    viewport: viewportProxy.size
                                ),
                                imageLoadDelay: 0,
                                showsLoadingIndicator: page.index == currentPageIndex,
                                retainsDecodedImage: abs(page.index - currentPageIndex) <= 3,
                                isPageTapGestureEnabled: !areControlsVisible,
                                isSingleFingerPanEnabled: ReaderGestureGate.allowsSingleFingerPan(readingMode: readingMode),
                                onTranslationStateChange: onTranslationStateChange,
                                onZoomChange: { zoomed in if zoomed { onAutoScrollStop() } },
                                onPreviousPage: { stepScroll(-1) },
                                onNextPage: { stepScroll(1) },
                                areControlsVisible: areControlsVisible,
                                onShowControls: onShowControls,
                                onHideControls: onHideControls
                            )
                            .frame(maxWidth: .infinity)
                            .id(page.index)
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .preference(
                                            key: PageFramePreferenceKey.self,
                                            value: [page.index: geo.frame(in: .named(Self.coordinateSpaceName))]
                                        )
                                }
                            )
                        }
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: ScrollViewportSizePreferenceKey.self,
                                value: viewportProxy.size == .zero ? geo.size : viewportProxy.size
                            )
                        }
                    )
                    .background(scrollViewAccessor)
                }
                .coordinateSpace(name: Self.coordinateSpaceName)
                .onAppear {
                    viewportSize = viewportProxy.size
                    restoreScrollPosition(proxy, animated: false)
                }
                .onChange(of: readingMode) { _, _ in
                    restoreScrollPosition(proxy, animated: false)
                }
                .onChange(of: scrollJumpRequestID) { _, _ in
                    restoreScrollPosition(proxy, animated: true)
                }
                .onChange(of: activeAutomaticScrollInterval, initial: true) { _, _ in updateAutoScrollDriver() }
                .onChange(of: scrollView) { _, _ in updateAutoScrollDriver() }
                .onPreferenceChange(ScrollViewportSizePreferenceKey.self) { size in
                    guard size != .zero else { return }
                    viewportSize = size
                    scheduleVisiblePageUpdate(delay: 0.02)
                }
                .onPreferenceChange(PageFramePreferenceKey.self) { frames in
                    // Keep the final layout sample even when a visible-page update is
                    // already scheduled. The store doesn't invalidate the view.
                    pageMetrics.frames = frames
                    scheduleVisiblePageUpdate(delay: 0.04)
                }
                .onDisappear {
                    autoScrollDriver.stop()
                    runtimeState.cancelScheduledWork()
                    restoreState.cancel()
                    updateCurrentPageFromVisibleFrames(forceNotifyProgress: true)
                }
            }
        }
    }

    private var scrollViewAccessor: ScrollViewAccessor {
        // A ScrollView's own background can be a UIKit sibling of the actual
        // scrolling view. Anchor the probe to its content so the scroll view
        // is an ancestor when the probe walks the hierarchy.
        ScrollViewAccessor(
            onResolve: { resolvedScrollView in
                if scrollView !== resolvedScrollView {
                    scrollView = resolvedScrollView
                }
            },
            onScroll: {
                // A fast reverse flick can reach the top between visibility samples.
                // Record that the offset came from the user before deceleration ends.
                if let scrollView,
                   scrollView.isDragging || scrollView.isDecelerating,
                   scrollView.contentOffset.y <= -scrollView.adjustedContentInset.top + 2 {
                    runtimeState.lastStableContentOffsetY = scrollView.contentOffset.y
                }
                scheduleVisiblePageUpdate(delay: 0.04)
                scheduleScrollIdleProgressCommit()
            }
        )
    }

    private func updateAutoScrollDriver() {
        guard let interval = activeAutomaticScrollInterval, let scrollView else {
            autoScrollDriver.stop()
            return
        }
        autoScrollDriver.start(in: scrollView, secondsPerScreen: interval, onStop: onAutoScrollStop)
    }

    private func stepScroll(_ direction: Int) {
        guard let scrollView else { return }
        onAutoScrollStop()
        let now = Date()
        guard now.timeIntervalSince(runtimeState.lastStepTime) > 0.24 else { return }
        runtimeState.lastStepTime = now

        HapticManager.shared.play(.light)
        let visibleHeight = max(scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom, 1)
        let distance = min(visibleHeight * scrollSpeed.screenStepRatio, visibleHeight * 0.8)
        let maxOffsetY = max(-scrollView.adjustedContentInset.top, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        let minOffsetY = -scrollView.adjustedContentInset.top
        let targetY = min(max(scrollView.contentOffset.y + CGFloat(direction) * distance, minOffsetY), maxOffsetY)

        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: targetY), animated: false)
        } completion: { _ in
            updateCurrentPageFromVisibleFrames()
        }
    }

    private func restoreScrollPosition(_ proxy: ScrollViewProxy, animated: Bool) {
        guard readingMode == .continuousScroll || readingMode == .infiniteScroll else { return }
        let targetIndex = min(max(currentPageIndex, 0), max(0, pages.count - 1))
        let savedPageProgress = min(max(scrollPageProgress, 0), 1)
        let generation = restoreState.begin(
            targetIndex: targetIndex,
            pageProgress: CGFloat(savedPageProgress)
        )
        didRestorePosition = false
        runtimeState.visiblePageUpdateWorkItem?.cancel()
        runtimeState.visiblePageUpdateWorkItem = nil

        DispatchQueue.main.async {
            guard restoreState.generation == generation else { return }
            let animation = animated ? Animation.easeInOut(duration: 0.3) : nil
            withAnimation(animation) {
                proxy.scrollTo(targetIndex, anchor: .top)
            }
            scheduleRestoreAlignment(
                proxy,
                generation: generation,
                delay: animated ? 0.34 : 0.06
            )
        }
    }

    private func scheduleRestoreAlignment(
        _ proxy: ScrollViewProxy,
        generation: UUID,
        delay: TimeInterval
    ) {
        guard restoreState.generation == generation, restoreState.isRestoring else { return }
        restoreState.workItem?.cancel()
        let workItem = DispatchWorkItem {
            guard restoreState.generation == generation, restoreState.isRestoring else { return }
            attemptRestoreAlignment(proxy, generation: generation)
        }
        restoreState.workItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func attemptRestoreAlignment(_ proxy: ScrollViewProxy, generation: UUID) {
        guard restoreState.generation == generation,
              let targetIndex = restoreState.targetIndex,
              let scrollView else {
            retryRestoreAlignment(proxy, generation: generation)
            return
        }

        let visibleHeight = max(scrollView.bounds.height, viewportSize.height, 1)
        guard let targetFrame = pageMetrics.frames[targetIndex],
              targetFrame.height > 1,
              targetFrame.maxY > -visibleHeight * 1.5,
              targetFrame.minY < visibleHeight * 2.5 else {
            retryRestoreAlignment(proxy, generation: generation)
            return
        }

        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let maximumOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        let targetY = ReaderContinuousScrollPolicy.alignedContentOffsetY(
            currentOffsetY: scrollView.contentOffset.y,
            targetFrame: targetFrame,
            pageProgress: restoreState.targetPageProgress,
            minimumOffsetY: minimumOffsetY,
            maximumOffsetY: maximumOffsetY
        )
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: targetY),
            animated: false
        )
        runtimeState.lastStableContentOffsetY = targetY
        didRestorePosition = true
        restoreState.complete()
        MReaderLog.reader.debug(
            "scroll restore aligned page=\(targetIndex, privacy: .public) offsetY=\(Int(targetY), privacy: .public) frameY=\(Int(targetFrame.minY), privacy: .public)"
        )
        scheduleVisiblePageUpdate(delay: 0.08)
    }

    private func retryRestoreAlignment(_ proxy: ScrollViewProxy, generation: UUID) {
        guard restoreState.generation == generation,
              let targetIndex = restoreState.targetIndex else { return }
        guard restoreState.consumeRetry() else {
            // 最坏情况下保留 ScrollViewReader 已完成的 targetIndex 顶部定位；
            // 绝不再退回基于数千个估算页高的绝对 offset。
            proxy.scrollTo(targetIndex, anchor: .top)
            if let scrollView {
                runtimeState.lastStableContentOffsetY = scrollView.contentOffset.y
            }
            didRestorePosition = true
            restoreState.complete(stabilizationDuration: 1.8)
            MReaderLog.reader.notice(
                "scroll restore frame timeout page=\(targetIndex, privacy: .public); kept ScrollViewReader position"
            )
            scheduleVisiblePageUpdate(delay: 0.12)
            return
        }

        // LazyVStack 在超长书籍的大跨度跳转时可能需要数个 layout pass 才实例化目标页。
        // 周期性重申 scrollTo，但不再人工计算 0..<target 的累计高度。
        if restoreState.attemptsRemaining.isMultiple(of: 5) {
            proxy.scrollTo(targetIndex, anchor: .top)
        }
        scheduleRestoreAlignment(proxy, generation: generation, delay: 0.06)
    }

    private func scheduleVisiblePageUpdate(delay: TimeInterval = 0.12) {
        guard runtimeState.visiblePageUpdateWorkItem == nil else { return }
        let workItem = DispatchWorkItem {
            runtimeState.visiblePageUpdateWorkItem = nil
            updateCurrentPageFromVisibleFrames()
        }
        runtimeState.visiblePageUpdateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func updateCurrentPageFromVisibleFrames(forceNotifyProgress: Bool = false) {
        // The idle debounce does not fire during continuous movement. Save a
        // periodic checkpoint through the same sampled scroll-progress path.
        let now = ContinuousClock.now
        let isAutoSaveDue = activeAutomaticScrollInterval != nil
            && now >= runtimeState.nextAutomaticProgressCommit
        if isAutoSaveDue { runtimeState.nextAutomaticProgressCommit = now.advanced(by: .seconds(2)) }
        updateCurrentPageFromViewport(
            frames: pageMetrics.frames,
            viewportSize: viewportSize,
            forceNotifyProgress: forceNotifyProgress || isAutoSaveDue
        )
    }

    private func scheduleScrollIdleProgressCommit(delay: TimeInterval = 0.45) {
        let deadline = DispatchTime.now() + delay
        if let timer = runtimeState.scrollIdleTimer {
            timer.schedule(deadline: deadline)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler {
            runtimeState.scrollIdleTimer?.cancel()
            runtimeState.scrollIdleTimer = nil
            updateCurrentPageFromVisibleFrames(forceNotifyProgress: true)
        }
        runtimeState.scrollIdleTimer = timer
        timer.schedule(deadline: deadline)
        timer.activate()
    }

    private func updateCurrentPageFromViewport(
        frames: [Int: CGRect],
        viewportSize: CGSize,
        forceNotifyProgress: Bool = false
    ) {
        guard didRestorePosition, !frames.isEmpty else { return }
        let visibleSize: CGSize
        if viewportSize != .zero {
            visibleSize = viewportSize
        } else if let scrollView {
            visibleSize = scrollView.bounds.size
        } else {
            return
        }

        if restoreUnexpectedScrollToTopIfNeeded(visibleHeight: visibleSize.height) {
            return
        }

        let viewport = CGRect(origin: .zero, size: visibleSize)
        guard let visiblePageIndex = ReaderVisiblePageDetector.visiblePageIndex(frames: frames, viewport: viewport) else { return }

        let isUserInteracting = scrollView?.isTracking == true
            || scrollView?.isDragging == true
            || scrollView?.isDecelerating == true
        let isStabilizing = Date() < restoreState.stabilizationUntil
        guard ReaderContinuousScrollPolicy.shouldAcceptVisiblePage(
            current: currentPageIndex,
            observed: visiblePageIndex,
            pageCount: pages.count,
            isStabilizing: isStabilizing,
            isUserInteracting: isUserInteracting
        ) else {
            MReaderLog.reader.notice(
                "scroll rejected implausible page jump current=\(currentPageIndex, privacy: .public) observed=\(visiblePageIndex, privacy: .public) stabilizing=\(isStabilizing, privacy: .public) interacting=\(isUserInteracting, privacy: .public)"
            )
            scheduleVisiblePageUpdate(delay: 0.08)
            return
        }

        if visiblePageIndex == 0,
           currentPageIndex > 0,
           let firstFrame = frames[0],
           let scrollView {
            let offsetFromTop = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            if ReaderContinuousScrollPolicy.isStaleFirstPageFrame(
                firstFrame, offsetFromTop: offsetFromTop, viewportHeight: visibleSize.height
            ) {
                MReaderLog.reader.debug(
                    "scroll ignored stale page-zero frame current=\(currentPageIndex, privacy: .public) offsetY=\(Int(scrollView.contentOffset.y), privacy: .public) frames=\(frames.count, privacy: .public)"
                )
                scheduleVisiblePageUpdate(delay: 0.06)
                return
            }
        }
        let didChangePage = currentPageIndex != visiblePageIndex
        if didChangePage {
            MReaderLog.reader.debug(
                "scroll currentPageIndex update old=\(currentPageIndex, privacy: .public) new=\(visiblePageIndex, privacy: .public) frames=\(frames.count, privacy: .public)"
            )
            currentPageIndex = visiblePageIndex
        }

        let progress: CGFloat
        if let scrollView {
            let maxOffsetY = max(-scrollView.adjustedContentInset.top, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let minOffsetY = -scrollView.adjustedContentInset.top
            let denominator = max(maxOffsetY - minOffsetY, 1)
            progress = min(max((scrollView.contentOffset.y - minOffsetY) / denominator, 0), 1)
            if scrollView.contentOffset.y > minOffsetY + 8 {
                runtimeState.lastStableContentOffsetY = scrollView.contentOffset.y
            }
        } else {
            progress = CGFloat(visiblePageIndex) / CGFloat(max(pages.count - 1, 1))
        }
        let activeFrame = frames[visiblePageIndex]
        let pageProgress: CGFloat
        if let activeFrame, activeFrame.height > 1 {
            pageProgress = min(max(-activeFrame.minY / max(activeFrame.height, 1), 0), 1)
        } else {
            pageProgress = 0
        }
        livePosition.update(
            pageIndex: visiblePageIndex,
            progress: Double(progress),
            pageProgress: Double(pageProgress)
        )
        if forceNotifyProgress {
            onScrollPositionChange(visiblePageIndex, Double(progress), Double(pageProgress))
        }
    }

    /// 已知道真实宽高比时用真实比例预留高度，避免长条页加载后大幅重排（审查 #16）。
    private func placeholderHeight(for url: URL, pageIndex: Int, viewport: CGSize) -> CGFloat {
        let store = PageGeometryStore.shared
        let fallbackRatio: CGFloat = 1.35
        if let ratio = store.aspectRatio(for: url), viewport.width > 1 {
            return max(1, viewport.width * ratio)
        }
        let ratio = store.neighbouringAspectRatio(forPageIndex: pageIndex, among: pages) ?? fallbackRatio
        return max(viewport.height, viewport.width * max(ratio, 0.2))
    }

    private func restoreUnexpectedScrollToTopIfNeeded(visibleHeight: CGFloat) -> Bool {
        guard let scrollView, currentPageIndex > 0 else { return false }
        let minOffsetY = -scrollView.adjustedContentInset.top
        let currentY = scrollView.contentOffset.y
        let hadMeaningfulPosition = runtimeState.lastStableContentOffsetY > minOffsetY + max(visibleHeight * 0.45, 160)
        let jumpedToTop = currentY <= minOffsetY + 2
        guard hadMeaningfulPosition, jumpedToTop else { return false }

        let maxOffsetY = max(minOffsetY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        let restoreY = min(max(runtimeState.lastStableContentOffsetY, minOffsetY), maxOffsetY)
        MReaderLog.reader.notice(
            "scroll prevented unexpected top jump page=\(currentPageIndex, privacy: .public) restoreY=\(Int(restoreY), privacy: .public)"
        )
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: restoreY), animated: false)
        scheduleVisiblePageUpdate(delay: 0.04)
        return true
    }
}

/// 分镜模式的邻页布局缓存与预取队列。
///
/// 翻页时要用到下一页的布局才能“直接落到第一个分镜”，而 `PanelDetectionService`
/// 的缓存是 actor 隔离的（同步读不到），所以这里在 MainActor 上留一份同步可读的副本。
/// 副本里连同页面像素尺寸一起存：翻页路径不能再依赖 `PageGeometryStore` 是否已经
/// 登记过该页，否则尺寸未知时会退回整页入场的兜底路径（读者看到的就是加载圈）。
/// 用普通引用类型而非 `@State` 字典：预取落地不应该让分镜视图的 body 失效。
final class GuidedPanelLayoutStore {
    struct Entry {
        let layout: PanelPageLayout
        let sourceSize: CGSize
    }

    var entries: [String: Entry] = [:] {
        didSet {
            // A transient fallback must not be written to PanelDetectionService's disk cache,
            // but it still has to survive in this short-lived reader window. Dropping it here
            // made prefetch compute the same fallback repeatedly and could leave page-boundary
            // preparation with no entry at all.
            if entries.count > 16, let victim = entries.keys.sorted().first {
                entries.removeValue(forKey: victim)
            }
        }
    }
    /// 正在排队或正在预取的页，避免重复提交。
    var scheduled: Set<String> = []
    var pending: [Int] = []
    var prefetchTask: Task<Void, Never>?
    /// 已经由 `moveToPage` 直接把相机落到目标分镜的页；这类页面的 `detectPanels`
    /// 不应再补一次“整页 -> 首分镜”的入场动画。
    var appliedPageURL: URL?
}

/// A short-lived decoded destination page used only while crossing a page boundary.
/// The image already lives in ReaderImageCache; holding it here for the transition prevents
/// LocalImageView's URL/task handoff from becoming visible without pinning whole-book images.
private struct GuidedPanelPageTransitionTarget {
    let pageIndex: Int
    let panelIndex: Int
    let entry: GuidedPanelLayoutStore.Entry
    let image: UIImage
}

private struct GuidedPanelReader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let pages: [ComicPage]
    @Binding var currentPageIndex: Int
    let readingDirection: ReadingDirection
    let keyboardTurn: ReaderKeyboardTurn?
    @Binding var atFinalPanel: Bool
    let comic: ComicBook
    let translateRequestID: UUID
    let ocrMagnifyRequestID: UUID
    let isOCRMagnificationVisible: Bool
    let targetLanguage: String
    let onTranslationStateChange: (Bool) -> Void
    let areControlsVisible: Bool
    let onShowControls: () -> Void
    let onHideControls: () -> Void

    @State private var layout: PanelPageLayout?
    @State private var sourceSize: CGSize = .zero
    @State private var panelIndex = 0
    @State private var isDetecting = false
    @State private var enterCurrentPageAtLastPanel = false
    @State private var cameraFocusOverride: CGRect?
    @State private var isPanelTransitioning = false
    @State private var panelMotionTask: Task<Void, Never>?
    @State private var pageBoundaryPreparationTask: Task<Void, Never>?
    @State private var promotedMangaVisionTask: Task<Void, Never>?
    @State private var layoutStore = GuidedPanelLayoutStore()
    @State private var focusStore = GuidedPanelFocusPreviewStore()
    @State private var pageTransitionTarget: GuidedPanelPageTransitionTarget?
    @State private var pageTransitionProgress: Double = 0

    /// 跨页不做整页过渡：新页直接出现在目标分镜上，由相机在同一个 transaction 里
    /// 从上一页的取景平滑移动到目标分镜取景（见 `moveToPage`）。
    private var currentPage: ComicPage? {
        guard pages.indices.contains(currentPageIndex) else { return nil }
        return pages[currentPageIndex]
    }

    var body: some View {
        GeometryReader { proxy in
            let camera = panelTransform(in: proxy.size)
            let transitionCamera = pageTransitionTarget.map {
                panelTransform(for: $0.entry, panelIndex: $0.panelIndex, in: proxy.size)
            }
            ZStack {
                if let page = currentPage {
                    LocalImageView(
                        url: page.url,
                        comic: comic,
                        comicID: comic.id,
                        pageIndex: page.index,
                        isOCREnabled: comic.isOCREnabled,
                        isAITranslationEnabled: comic.isAITranslationEnabled,
                        isAutoTranslationEnabled: comic.isAutoTranslationEnabled,
                        aiTranslationModeRaw: comic.aiTranslationModeRaw,
                        translationSourceLanguageRaw: comic.translationSourceLanguageRaw,
                        translateRequestID: translateRequestID,
                        ocrMagnifyRequestID: ocrMagnifyRequestID,
                        isOCRMagnificationVisible: isOCRMagnificationVisible,
                        ocrTextScale: comic.ocrTextScale,
                        ocrSafeAreaInset: comic.ocrSafeAreaInset,
                        ocrMinimumTextHeight: comic.ocrMinimumTextHeight,
                        isRightToLeftReading: readingDirection == .rightToLeft,
                        targetLanguage: targetLanguage,
                        imageFitMode: .fitScreen,
                        isPageTapGestureEnabled: false,
                        isLongPressTranslationEnabled: areControlsVisible,
                        onTranslationStateChange: onTranslationStateChange,
                        onPreviousPage: previousPanel,
                        onNextPage: nextPanel,
                        areControlsVisible: areControlsVisible,
                        onShowControls: onShowControls,
                        onHideControls: onHideControls
                    )
                    // 不挂 .id(page.url)：跨页时保留同一个视图身份，相机才能在同一组
                    // scaleEffect/offset 上从上一页的取景插值到目标分镜；挂上 id 会让
                    // SwiftUI 把整棵子树当成新视图，结果是硬切、看不到移动。
                    // 换页后的图片重载由 LocalImageView 里的 loadedPageURL 负责。
                    .scaleEffect(camera.scale)
                    .offset(camera.offset)
                    .opacity(pageTransitionTarget == nil ? 1 : max(0, 1 - pageTransitionProgress))
                    .task(id: "\(page.url.absoluteString)|\(readingDirection.rawValue)") {
                        await detectPanels(for: page)
                    }

                    // Focus isolation is a cheap overlay: the source page remains untouched.
                    // The blur texture is precomputed off the tap path; until it is ready this
                    // automatically falls back to the dim-only layer.
                    GuidedPanelFocusOverlay(
                        store: focusStore,
                        pageURL: page.url,
                        requestPreview: { prewarmFocusPreviewIfCached(for: page.url) },
                        cancelPreviewWork: { focusStore.cancelAll() },
                        normalizedPanel: currentFocusPanelRect,
                        sourceSize: sourceSize,
                        viewportSize: proxy.size,
                        cameraScale: camera.scale,
                        cameraOffset: camera.offset,
                        opacity: pageTransitionTarget == nil ? 1 : max(0, 1 - pageTransitionProgress)
                    )
                }

                if let transitionTarget = pageTransitionTarget,
                   let transitionCamera {
                    Image(uiImage: transitionTarget.image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .scaleEffect(transitionCamera.scale)
                        .offset(transitionCamera.offset)
                        .opacity(pageTransitionProgress)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                    if pages.indices.contains(transitionTarget.pageIndex) {
                        let transitionURL = pages[transitionTarget.pageIndex].url
                        GuidedPanelFocusOverlay(
                            store: focusStore,
                            pageURL: transitionURL,
                            requestPreview: { prewarmFocusPreviewIfCached(for: transitionURL) },
                            cancelPreviewWork: { focusStore.cancelAll() },
                            normalizedPanel: focusPanelRect(
                                for: transitionTarget.entry,
                                panelIndex: transitionTarget.panelIndex
                            ),
                            sourceSize: transitionTarget.entry.sourceSize,
                            viewportSize: proxy.size,
                            cameraScale: transitionCamera.scale,
                            cameraOffset: transitionCamera.offset,
                            opacity: pageTransitionProgress
                        )
                    }
                }

                if isDetecting {
                    ProgressView().tint(.white).allowsHitTesting(false)
                }

            }
            .clipped()
            .simultaneousGesture(
                SpatialTapGesture()
                    .onEnded { value in
                        guard !areControlsVisible, !isPanelTransitioning else { return }

                        let leftAdvances = PageTurnPolicy.leftSideAdvances(vertical: false, rtl: readingDirection == .rightToLeft)
                        if value.location.x < proxy.size.width * 0.35 {
                            if leftAdvances { nextPanel() } else { previousPanel() }
                        } else if value.location.x > proxy.size.width * 0.65 {
                            if leftAdvances { previousPanel() } else { nextPanel() }
                        }
                    }
            )
        }
        .onChange(of: keyboardTurn) { _, turn in
            guard let turn else { return }
            if turn.forward { nextPanel() } else { previousPanel() }
        }
        .onChange(of: showsLastPanel, initial: true) { _, isLast in
            atFinalPanel = isLast
        }
        .onDisappear {
            atFinalPanel = false
            panelMotionTask?.cancel()
            panelMotionTask = nil
            pageBoundaryPreparationTask?.cancel()
            pageBoundaryPreparationTask = nil
            promotedMangaVisionTask?.cancel()
            promotedMangaVisionTask = nil
            isPanelTransitioning = false
            layoutStore.prefetchTask?.cancel()
            layoutStore.prefetchTask = nil
            layoutStore.pending.removeAll()
            layoutStore.scheduled.removeAll()
            focusStore.cancelAll()
            pageTransitionTarget = nil
            pageTransitionProgress = 0
        }
    }

    private func detectPanels(for page: ComicPage) async {
        let pageURL = page.url

        // 无论从哪条路径返回，只要当前页还是这一页，就不要把加载圈留在屏幕上。
        // 之前取消分支直接 return，会让 isDetecting 永久停在 true：加载圈一直在转，
        // 而且 nextPanel/previousPanel 的 `guard !isDetecting` 会连带把翻页锁死。
        defer {
            if currentPage?.url == pageURL {
                isDetecting = false
            }
        }

        // 预取命中：布局已经在本地缓存里，直接落到目标分镜，不显示加载圈。
        if let cached = layoutStore.entries[pageURL.absoluteString] {
            // Layout cache and blur-preview cache have independent lifetimes. Recover a missing
            // preview from ReaderImageCache without disk/network I/O before returning early.
            prewarmFocusPreviewIfCached(for: pageURL)
            if layoutStore.appliedPageURL != pageURL {
                applyCachedLayout(cached, for: page)
            }
            scheduleNeighbourPrefetch(around: currentPageIndex)
            return
        }

        isDetecting = true

        guard let image = await ReaderImageCache.shared.loadImage(
            for: pageURL,
            maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
        ) else {
            guard currentPage?.url == pageURL else { return }
            layout = nil
            sourceSize = .zero
            cameraFocusOverride = nil
            isPanelTransitioning = false
            return
        }

        // Reuse the already-decoded Guided Panel image. Preview generation is queued
        // on its own actor and never delays layout detection or the camera animation.
        focusStore.prewarm(url: pageURL, image: image)

        // Prefer the registered page geometry: it is already known for archive and
        // local pages and avoids deriving the page aspect from a decoded bitmap.
        let detectedSourceSize = PageGeometryStore.shared.size(for: pageURL) ?? CGSize(
            width: image.cgImage.map { CGFloat($0.width) } ?? image.size.width,
            height: image.cgImage.map { CGFloat($0.height) } ?? image.size.height
        )
        let detectedLayout = await PanelDetectionService.shared.layout(
            comicID: comic.id,
            pageIndex: page.index,
            pageURL: pageURL,
            image: image,
            isRightToLeft: readingDirection == .rightToLeft,
            requestClass: .interactive
        )
        layoutStore.entries[pageURL.absoluteString] = GuidedPanelLayoutStore.Entry(
            layout: detectedLayout,
            sourceSize: detectedSourceSize
        )

        // A cached layout can arrive while the previous page is still completing
        // its short context/slide stage. Do not collapse both motions into one snap.
        while isPanelTransitioning, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard !Task.isCancelled, currentPage?.url == pageURL else { return }
        let lastPanelIndex = max(detectedLayout.panels.count - 1, 0)
        let targetPanelIndex = enterCurrentPageAtLastPanel
            ? lastPanelIndex
            : min(max(panelIndex, 0), lastPanelIndex)
        let targetRect = detectedLayout.panelRects.indices.contains(targetPanelIndex)
            ? detectedLayout.panelRects[targetPanelIndex]
            : detectedLayout.contentBounds.cgRect
        let profile = GuidedPanelMotionPlanner.profile(from: nil, to: targetRect)

        withAnimation(cameraAnimation(for: profile)) {
            sourceSize = detectedSourceSize
            layout = detectedLayout
            panelIndex = targetPanelIndex
            cameraFocusOverride = nil
        }
        enterCurrentPageAtLastPanel = false

        // 当前页就绪后立刻预热邻页：读者翻页时布局已经在本地缓存里，不再等检测。
        scheduleNeighbourPrefetch(around: currentPageIndex)
    }

    /// 预取命中时的入场：一次把相机设到目标分镜，不做“整页 -> 首分镜”的缩放。
    private func applyCachedLayout(_ cached: GuidedPanelLayoutStore.Entry, for page: ComicPage) {
        guard !cached.layout.panels.isEmpty else { return }
        let lastPanelIndex = max(cached.layout.panels.count - 1, 0)
        let targetPanelIndex = enterCurrentPageAtLastPanel ? lastPanelIndex : 0
        layout = cached.layout
        sourceSize = cached.sourceSize
        panelIndex = min(max(targetPanelIndex, 0), lastPanelIndex)
        cameraFocusOverride = nil
        enterCurrentPageAtLastPanel = false
        isDetecting = false
        layoutStore.appliedPageURL = page.url
    }

    /// 预热当前页前后的分镜布局。
    ///
    /// 这里刻意**不取消**已经在跑的预取任务：`ReaderView.preloadPages` 每次翻页都会
    /// 取消自己的预分析任务，导致下一页的推理几乎永远跑不完，翻页时又要现场检测并
    /// 显示加载圈。本队列串行消费，翻页只追加目标，不打断进行中的一页。
    private func scheduleNeighbourPrefetch(around pageIndex: Int) {
        // N+1 is always first, followed by N+2 and the previous page. The matching model
        // preanalysis runs from ReaderView on small thumbnails, so this queue mostly turns
        // already-warm model output into a final layout plus a decoded display buffer.
        let desired = GuidedPanelPrefetchPolicy.layoutIndices(
            currentPageIndex: pageIndex, pageCount: pages.count
        )
        for stale in layoutStore.pending where !desired.contains(stale) {
            layoutStore.scheduled.remove(pages[stale].url.absoluteString)
        }
        layoutStore.pending.removeAll { !desired.contains($0) }
        let retained = Set(pages.indices.filter { abs($0 - pageIndex) <= 6 }.map { pages[$0].url.absoluteString })
        layoutStore.entries = layoutStore.entries.filter { retained.contains($0.key) }
        for index in desired {
            let identifier = pages[index].url.absoluteString
            guard layoutStore.entries[identifier] == nil,
                  !layoutStore.scheduled.contains(identifier),
                  !layoutStore.pending.contains(index) else { continue }
            layoutStore.scheduled.insert(identifier)
            layoutStore.pending.append(index)
        }
        drainNeighbourPrefetchQueue()
    }

    private func drainNeighbourPrefetchQueue() {
        guard layoutStore.prefetchTask == nil, !layoutStore.pending.isEmpty else { return }
        layoutStore.prefetchTask = Task { @MainActor in
            while let index = layoutStore.pending.first {
                layoutStore.pending.removeFirst()
                guard !Task.isCancelled else { break }
                await prefetchLayout(at: index)
            }
            layoutStore.prefetchTask = nil
        }
    }

    private func prefetchLayout(at index: Int) async {
        let page = pages[index]
        let identifier = page.url.absoluteString
        defer { layoutStore.scheduled.remove(identifier) }
        guard layoutStore.entries[identifier] == nil else { return }
        // 图片解码与邻页图片预取共用同一条 4096 档缓存，命中时不会重复解码。
        guard let image = await ReaderImageCache.shared.loadImage(
            for: page.url,
            maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
        ) else { return }
        guard !Task.isCancelled else { return }
        // N+1/N+2 layout prefetch already owns this decoded image, so focus preview
        // generation adds no disk/network read and stays completely off the tap path.
        focusStore.prewarm(url: page.url, image: image)
        let sourceSize = PageGeometryStore.shared.size(for: page.url) ?? CGSize(
            width: image.cgImage.map { CGFloat($0.width) } ?? image.size.width,
            height: image.cgImage.map { CGFloat($0.height) } ?? image.size.height
        )
        let prefetched = await PanelDetectionService.shared.layout(
            comicID: comic.id,
            pageIndex: page.index,
            pageURL: page.url,
            image: image,
            isRightToLeft: readingDirection == .rightToLeft,
            requestClass: .prefetch
        )
        guard !Task.isCancelled else { return }
        layoutStore.entries[identifier] = GuidedPanelLayoutStore.Entry(
            layout: prefetched,
            sourceSize: sourceSize
        )
    }

    private func prewarmFocusPreviewIfCached(for url: URL) {
        guard let image = ReaderImageCache.shared.cachedImage(
            for: url,
            maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
        ) else { return }
        focusStore.prewarm(url: url, image: image)
    }

    private var currentFocusPanelRect: CGRect? {
        guard let layout else { return nil }
        return layout.focusRect(at: panelIndex)
    }

    private func focusPanelRect(
        for entry: GuidedPanelLayoutStore.Entry,
        panelIndex: Int
    ) -> CGRect {
        entry.layout.focusRect(at: panelIndex)
    }

    private func panelTransform(
        for entry: GuidedPanelLayoutStore.Entry,
        panelIndex: Int,
        in viewport: CGSize
    ) -> (scale: CGFloat, offset: CGSize) {
        guard viewport.width > 0, viewport.height > 0,
              entry.sourceSize.width > 0, entry.sourceSize.height > 0 else {
            return (1, .zero)
        }
        let normalized = entry.layout.focusRect(at: panelIndex)
        let tuningRect = entry.layout.panelRects.indices.contains(panelIndex)
            ? entry.layout.panelRects[panelIndex]
            : normalized
        let tuning = GuidedPanelMotionPlanner.viewportTuning(for: tuningRect)
        let transform = GuidedPanelViewport.transform(
            normalizedPanel: normalized,
            imageAspectRatio: entry.sourceSize.width / entry.sourceSize.height,
            viewportSize: viewport,
            contextPadding: tuning.contextPadding,
            maximumScale: tuning.maximumScale
        )
        return (transform.scale, transform.offset)
    }

    private func panelTransform(in viewport: CGSize) -> (scale: CGFloat, offset: CGSize) {
        guard viewport.width > 0, viewport.height > 0,
              sourceSize.width > 0, sourceSize.height > 0 else {
            return (1, .zero)
        }
        let normalized: CGRect
        if let cameraFocusOverride {
            normalized = cameraFocusOverride
        } else if let layout {
            normalized = layout.focusRect(at: panelIndex)
        } else {
            return (1, .zero)
        }
        let tuningRect: CGRect
        if cameraFocusOverride != nil {
            tuningRect = normalized
        } else if let layout, layout.panelRects.indices.contains(panelIndex) {
            tuningRect = layout.panelRects[panelIndex]
        } else {
            tuningRect = normalized
        }
        let tuning = GuidedPanelMotionPlanner.viewportTuning(for: tuningRect)
        let transform = GuidedPanelViewport.transform(
            normalizedPanel: normalized,
            imageAspectRatio: sourceSize.width / sourceSize.height,
            viewportSize: viewport,
            contextPadding: tuning.contextPadding,
            maximumScale: tuning.maximumScale
        )
        return (transform.scale, transform.offset)
    }

    private func previousPanel() {
        guard !isDetecting, !isPanelTransitioning else { return }
        if panelIndex > 0 {
            moveWithinPage(to: panelIndex - 1)
        } else if currentPageIndex > 0 {
            moveToPage(currentPageIndex - 1, enterAtLastPanel: true)
        } else {
            HapticManager.shared.play(.warning)
        }
    }

    private var showsLastPanel: Bool {
        !isDetecting && !pages.isEmpty &&
            currentPageIndex == pages.count - 1 &&
            panelIndex + 1 >= max(layout?.panels.count ?? 1, 1)
    }

    private func nextPanel() {
        guard !isDetecting, !isPanelTransitioning else { return }
        let count = max(layout?.panels.count ?? 1, 1)
        if panelIndex + 1 < count {
            moveWithinPage(to: panelIndex + 1)
        } else if currentPageIndex + 1 < pages.count {
            moveToPage(currentPageIndex + 1, enterAtLastPanel: false)
        } else {
            HapticManager.shared.play(.warning)
            onShowControls()
        }
    }

    private func moveWithinPage(to targetIndex: Int) {
        guard let layout,
              layout.panelRects.indices.contains(panelIndex),
              layout.panelRects.indices.contains(targetIndex) else { return }
        let sourceRect = layout.panelRects[panelIndex]
        let destinationRect = layout.panelRects[targetIndex]
        let profile = GuidedPanelMotionPlanner.profile(
            from: sourceRect,
            to: destinationRect
        )
        HapticManager.shared.play(.light)
        panelMotionTask?.cancel()
        promoteNextPagePrefetchIfNeeded(
            targetPanelIndex: targetIndex,
            panelCount: layout.panels.count
        )

        guard !reduceMotion, profile.usesContextBridge else {
            withAnimation(cameraAnimation(for: profile)) {
                panelIndex = targetIndex
                cameraFocusOverride = nil
            }
            return
        }

        isPanelTransitioning = true
        let bridgeRect = GuidedPanelMotionPlanner.bridgeRect(
            from: sourceRect,
            to: destinationRect
        )
        withAnimation(.easeOut(duration: profile.bridgeDuration)) {
            cameraFocusOverride = bridgeRect
        }
        panelMotionTask = Task { @MainActor in
            defer { isPanelTransitioning = false }
            try? await Task.sleep(for: .seconds(profile.bridgeDuration))
            guard !Task.isCancelled else {
                cameraFocusOverride = nil
                return
            }
            withAnimation(cameraAnimation(for: profile, duration: profile.settleDuration)) {
                panelIndex = targetIndex
                cameraFocusOverride = nil
            }
            try? await Task.sleep(for: .seconds(profile.settleDuration))
        }
    }

    private func moveToPage(_ pageIndex: Int, enterAtLastPanel: Bool) {
        guard pages.indices.contains(pageIndex) else {
            HapticManager.shared.play(.warning)
            return
        }

        panelMotionTask?.cancel()
        panelMotionTask = nil
        pageBoundaryPreparationTask?.cancel()
        pageBoundaryPreparationTask = nil
        isPanelTransitioning = false
        HapticManager.shared.play(.light)

        let targetPage = pages[pageIndex]
        let targetURL = targetPage.url
        let cachedLayout = layoutStore.entries[targetURL.absoluteString]
        let bufferedImage = ReaderImageCache.shared.cachedImage(
            for: targetURL,
            maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
        )

        // A page boundary is always a two-buffer handoff. Even a layout with zero explicit
        // panels can use contentBounds as its single fallback focus, so there is no reason to
        // expose an intermediate full-page/loading state to the reader.
        if let cached = cachedLayout,
           let bufferedImage {
            let lastPanelIndex = max(cached.layout.panels.count - 1, 0)
            let targetPanelIndex = enterAtLastPanel ? lastPanelIndex : 0
            beginBufferedPageTransition(
                to: pageIndex,
                panelIndex: min(max(targetPanelIndex, 0), lastPanelIndex),
                entry: cached,
                image: bufferedImage
            )
            return
        }

        MReaderLog.reader.notice(
            "guided panel page buffer miss page=\(pageIndex + 1, privacy: .public) layoutReady=\(cachedLayout != nil, privacy: .public) imageReady=\(bufferedImage != nil, privacy: .public)"
        )

        // Do not mutate currentPageIndex on a miss. Keep the current last/first panel visible,
        // prepare the destination behind it, then perform the exact same buffered handoff used
        // by a cache hit. This removes the old visible ProgressView/full-page fallback entirely.
        prepareBufferedPageTransition(
            to: pageIndex,
            enterAtLastPanel: enterAtLastPanel
        )
    }

    private func prepareBufferedPageTransition(
        to pageIndex: Int,
        enterAtLastPanel: Bool
    ) {
        guard pages.indices.contains(pageIndex) else { return }
        let originPageIndex = currentPageIndex
        isPanelTransitioning = true

        pageBoundaryPreparationTask = Task { @MainActor in
            let targetPage = pages[pageIndex]
            let targetURL = targetPage.url
            let identifier = targetURL.absoluteString

            if layoutStore.entries[identifier] == nil {
                await prefetchLayout(at: pageIndex)
            }

            guard !Task.isCancelled,
                  currentPageIndex == originPageIndex,
                  let entry = layoutStore.entries[identifier] else {
                if !Task.isCancelled, currentPageIndex == originPageIndex {
                    isPanelTransitioning = false
                }
                pageBoundaryPreparationTask = nil
                return
            }

            var bufferedImage = ReaderImageCache.shared.cachedImage(
                for: targetURL,
                maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
            )
            if bufferedImage == nil {
                bufferedImage = await ReaderImageCache.shared.loadImage(
                    for: targetURL,
                    maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize
                )
            }

            guard !Task.isCancelled,
                  currentPageIndex == originPageIndex,
                  let bufferedImage else {
                if !Task.isCancelled, currentPageIndex == originPageIndex {
                    isPanelTransitioning = false
                }
                pageBoundaryPreparationTask = nil
                return
            }

            let lastPanelIndex = max(entry.layout.panels.count - 1, 0)
            let targetPanelIndex = enterAtLastPanel ? lastPanelIndex : 0
            pageBoundaryPreparationTask = nil
            beginBufferedPageTransition(
                to: pageIndex,
                panelIndex: min(max(targetPanelIndex, 0), lastPanelIndex),
                entry: entry,
                image: bufferedImage
            )
        }
    }

    private func promoteNextPagePrefetchIfNeeded(targetPanelIndex: Int, panelCount: Int) {
        guard GuidedPanelPrefetchPolicy.shouldPromoteNextPage(
            panelIndex: targetPanelIndex,
            panelCount: panelCount
        ) else { return }
        let nextPageIndex = currentPageIndex + 1
        guard pages.indices.contains(nextPageIndex) else { return }
        let nextPage = pages[nextPageIndex]
        let identifier = nextPage.url.absoluteString

        // Decode N+1 immediately instead of waiting for the ordinary 150 ms neighbour delay.
        ReaderImageCache.shared.preload(
            [nextPage.url],
            maxPixelSize: ReaderImageCache.fitScreenMaxPixelSize,
            maximumConcurrent: 1,
            delay: 0
        )

        // If layout work is queued behind N+2/N-1, move N+1 to the front. If it has not yet
        // been scheduled, add it now. Already-running work is not cancelled.
        if layoutStore.entries[identifier] == nil {
            if let pendingIndex = layoutStore.pending.firstIndex(of: nextPageIndex) {
                layoutStore.pending.remove(at: pendingIndex)
                layoutStore.pending.insert(nextPageIndex, at: 0)
            } else if !layoutStore.scheduled.contains(identifier) {
                layoutStore.scheduled.insert(identifier)
                layoutStore.pending.insert(nextPageIndex, at: 0)
            }
            drainNeighbourPrefetchQueue()
        }

        // The reader-level utility preanalysis normally has N+1 warm already. This foreground
        // request is a cheap cache/in-flight join when warm, and a priority safety net when the
        // user reaches the page boundary unusually quickly.
        let comicID = comic.id
        let pages = pages
        promotedMangaVisionTask?.cancel()
        promotedMangaVisionTask = Task(priority: .userInitiated) {
            await MangaVisionService.shared.preanalyze(
                comicID: comicID,
                pages: pages,
                indices: [nextPageIndex]
            )
        }
    }

    private func beginBufferedPageTransition(
        to pageIndex: Int,
        panelIndex targetPanelIndex: Int,
        entry: GuidedPanelLayoutStore.Entry,
        image: UIImage
    ) {
        let target = GuidedPanelPageTransitionTarget(
            pageIndex: pageIndex,
            panelIndex: targetPanelIndex,
            entry: entry,
            image: image
        )
        MReaderLog.reader.debug(
            "guided panel page buffer hit page=\(pageIndex + 1, privacy: .public) panels=\(entry.layout.panels.count, privacy: .public)"
        )

        guard !reduceMotion else {
            adoptBufferedPage(target)
            pageTransitionTarget = nil
            pageTransitionProgress = 0
            isPanelTransitioning = false
            return
        }

        isPanelTransitioning = true
        pageTransitionTarget = target
        pageTransitionProgress = 0
        withAnimation(.easeInOut(duration: GuidedPanelPrefetchPolicy.bufferedPageTransitionDuration)) {
            pageTransitionProgress = 1
        }

        panelMotionTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(GuidedPanelPrefetchPolicy.bufferedPageTransitionDuration))
            guard !Task.isCancelled else {
                resetBufferedPageTransition()
                return
            }

            // Swap the logical page while the predecoded target still fully covers the view.
            // LocalImageView now gets a cache hit and can rebuild OCR/translation overlays out
            // of sight instead of exposing its URL/task handoff to the reader.
            adoptBufferedPage(target)
            try? await Task.sleep(for: .seconds(GuidedPanelPrefetchPolicy.bufferedPageHandoffDelay))
            guard !Task.isCancelled else {
                resetBufferedPageTransition()
                return
            }

            withAnimation(.easeOut(duration: GuidedPanelPrefetchPolicy.bufferedPageRevealDuration)) {
                pageTransitionProgress = 0
            }
            try? await Task.sleep(for: .seconds(GuidedPanelPrefetchPolicy.bufferedPageRevealDuration))
            guard !Task.isCancelled else {
                resetBufferedPageTransition()
                return
            }
            pageTransitionTarget = nil
            pageTransitionProgress = 0
            isPanelTransitioning = false
            panelMotionTask = nil
        }
    }

    private func adoptBufferedPage(_ target: GuidedPanelPageTransitionTarget) {
        layout = target.entry.layout
        sourceSize = target.entry.sourceSize
        panelIndex = target.panelIndex
        cameraFocusOverride = nil
        currentPageIndex = target.pageIndex
        enterCurrentPageAtLastPanel = false
        isDetecting = false
        layoutStore.appliedPageURL = pages[target.pageIndex].url
        scheduleNeighbourPrefetch(around: target.pageIndex)
    }

    private func resetBufferedPageTransition() {
        pageTransitionTarget = nil
        pageTransitionProgress = 0
        isPanelTransitioning = false
        panelMotionTask = nil
    }

    private func cameraAnimation(
        for profile: GuidedPanelMotionProfile,
        duration overrideDuration: TimeInterval? = nil
    ) -> Animation? {
        guard !reduceMotion else { return nil }
        let duration = overrideDuration ?? profile.duration
        switch profile.kind {
        case .sameRow, .nearby:
            // Standard ease-out: the eased distance is spread across the whole
            // duration. The previous custom curve placed its second control point at
            // x=0.34, so it covered the entire distance in the first third of the
            // duration and then coasted — a dead tail that felt like a stall.
            return .easeOut(duration: duration)
        case .nextRow, .farJump:
            return .timingCurve(0.24, 0.58, 0.58, 1.0, duration: duration)
        case .pageBoundary:
            return .easeInOut(duration: duration)
        case .focusEntry:
            return .easeOut(duration: duration)
        }
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

struct AnimatedPageReader: View {
    let pages: [ComicPage]
    @Binding var currentPageIndex: Int
    @Binding var pageTurnDirection: Int
    let readingDirection: ReadingDirection
    let readingMode: ReadingMode
    let pageTurnAnimation: PageTurnAnimation
    let imageFitMode: ImageFitMode
    let comic: ComicBook
    let translateRequestID: UUID
    let ocrMagnifyRequestID: UUID
    let isOCRMagnificationVisible: Bool
    let targetLanguage: String
    let onTranslationStateChange: (Bool) -> Void
    let onImageStateChange: (Int, Bool, Bool) -> Void
    let onManualInteraction: () -> Void
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void
    let areControlsVisible: Bool
    let onShowControls: () -> Void
    let onHideControls: () -> Void

    @GestureState private var dragOffset: CGFloat = 0
    /// 当前页是否处于放大态：放大时单指拖动属于平移，必须屏蔽翻页拖拽。
    @State private var isPageZoomed = false

    var body: some View {
        GeometryReader { geo in
            let isRTL = readingDirection == .rightToLeft

            ZStack {
                if pageTurnAnimation == .curl,
                   let revealedPageIndex = revealedPageIndex(isRTL: isRTL),
                   pages.indices.contains(revealedPageIndex) {
                    pageView(index: revealedPageIndex)
                        .id("revealed-\(pages[revealedPageIndex].id)")
                }

                if pages.indices.contains(currentPageIndex) {
                    pageView(index: currentPageIndex)
                        .id(pages[currentPageIndex].id)
                        .transition(transition)
                        .modifier(
                            InteractiveBookPageCurlModifier(
                                dragOffset: pageTurnAnimation == .curl ? dragOffset : 0,
                                pageExtent: readingMode == .verticalPage ? geo.size.height : geo.size.width,
                                isVertical: readingMode == .verticalPage
                            )
                        )
                        .offset(pageOffset)
                        .animation(pageChangeAnimation, value: currentPageIndex)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 28)
                    .updating($dragOffset) { value, state, _ in
                        guard ReaderGestureGate.allowsSinglePageTurn(isZoomed: isPageZoomed) else { return }
                        state = readingMode == .verticalPage ? value.translation.height : value.translation.width
                    }
                    .onChanged { _ in onManualInteraction() }
                    .onEnded { value in
                        guard ReaderGestureGate.allowsSinglePageTurn(isZoomed: isPageZoomed) else { return }
                        let axisLength = readingMode == .verticalPage ? geo.size.height : geo.size.width
                        let threshold = max(axisLength * 0.2, 72)
                        let rawDelta = readingMode == .verticalPage ? value.translation.height : value.translation.width
                        let logicalDelta = PageTurnPolicy.forwardDelta(rawDelta, vertical: readingMode == .verticalPage, rtl: isRTL)
                        if logicalDelta > threshold {
                            onNextPage()
                        } else if logicalDelta < -threshold {
                            onPreviousPage()
                        }
                    }
            )
            .onChange(of: currentPageIndex) { _, _ in isPageZoomed = false }
        }
    }

    private var transition: AnyTransition {
        switch pageTurnAnimation {
        case .none:
            return .identity
        case .slide:
            return directionalSlideTransition
        case .curl:
            return .asymmetric(
                insertion: .modifier(
                    active: PageCurlTransitionModifier(
                        angle: pageTurnDirection >= 0 ? 68 : -68,
                        opacity: 0.08,
                        isVertical: readingMode == .verticalPage
                    ),
                    identity: PageCurlTransitionModifier(angle: 0, opacity: 1, isVertical: readingMode == .verticalPage)
                ),
                removal: .modifier(
                    active: PageCurlTransitionModifier(
                        angle: pageTurnDirection >= 0 ? -68 : 68,
                        opacity: 0.08,
                        isVertical: readingMode == .verticalPage
                    ),
                    identity: PageCurlTransitionModifier(angle: 0, opacity: 1, isVertical: readingMode == .verticalPage)
                )
            )
        case .fade:
            return .opacity.combined(with: .scale(scale: 0.975))
        }
    }

    private var pageChangeAnimation: Animation? {
        switch pageTurnAnimation {
        case .none:
            return nil
        case .slide:
            return .easeOut(duration: 0.28)
        case .fade:
            return .easeInOut(duration: 0.34)
        case .curl:
            return .spring(response: 0.44, dampingFraction: 0.84)
        }
    }

    private var directionalSlideTransition: AnyTransition {
        let isForward = pageTurnDirection >= 0
        if readingMode == .verticalPage {
            return .asymmetric(
                insertion: .move(edge: isForward ? .bottom : .top),
                removal: .move(edge: isForward ? .top : .bottom)
            )
        }

        let forwardInsertion: Edge = readingDirection == .rightToLeft ? .leading : .trailing
        let forwardRemoval: Edge = readingDirection == .rightToLeft ? .trailing : .leading
        return .asymmetric(
            insertion: .move(edge: isForward ? forwardInsertion : forwardRemoval),
            removal: .move(edge: isForward ? forwardRemoval : forwardInsertion)
        )
    }

    private var pageOffset: CGSize {
        guard pageTurnAnimation == .slide else { return .zero }
        if readingMode == .verticalPage {
            return CGSize(width: 0, height: dragOffset * 0.18)
        }
        return CGSize(width: dragOffset * 0.18, height: 0)
    }

    private func revealedPageIndex(isRTL: Bool) -> Int? {
        guard abs(dragOffset) > 2 else { return nil }
        let isForwardDrag = PageTurnPolicy.forwardDelta(dragOffset, vertical: readingMode == .verticalPage, rtl: isRTL) > 0
        return currentPageIndex + (isForwardDrag ? 1 : -1)
    }

    private func pageView(index: Int) -> some View {
        LocalImageView(
            url: pages[index].url,
            comic: comic,
            comicID: comic.id,
            pageIndex: index,
            isOCREnabled: comic.isOCREnabled,
            isAITranslationEnabled: comic.isAITranslationEnabled,
            // 卷曲动画的“被揭示页”不在此触发自动翻译，避免拖拽松手时白做；
            // 下一页的翻译由 Reader 层 scheduleTranslationPrefetch 统一预取。
            isAutoTranslationEnabled: index == currentPageIndex ? comic.isAutoTranslationEnabled : false,
            reportsTranslationActivity: index == currentPageIndex,
            aiTranslationModeRaw: comic.aiTranslationModeRaw,
            translationSourceLanguageRaw: comic.translationSourceLanguageRaw,
            translateRequestID: translateRequestID,
            ocrMagnifyRequestID: ocrMagnifyRequestID,
            isOCRMagnificationVisible: isOCRMagnificationVisible,
            ocrTextScale: comic.ocrTextScale,
            ocrSafeAreaInset: comic.ocrSafeAreaInset,
            ocrMinimumTextHeight: comic.ocrMinimumTextHeight,
            isRightToLeftReading: readingDirection == .rightToLeft,
            targetLanguage: targetLanguage,
            imageFitMode: imageFitMode,
            isPageTapGestureEnabled: false,
            isLongPressTranslationEnabled: areControlsVisible,
            onTranslationStateChange: onTranslationStateChange,
            onZoomChange: { zoomed in
                guard index == currentPageIndex else { return }
                isPageZoomed = zoomed
                if zoomed { onManualInteraction() }
            },
            onImageStateChange: { ready, failed in
                if index == currentPageIndex { onImageStateChange(index, ready, failed) }
            },
            onPreviousPage: onPreviousPage,
            onNextPage: onNextPage,
            areControlsVisible: areControlsVisible,
            onShowControls: onShowControls,
            onHideControls: onHideControls
        )
    }

}

struct DoublePageReader: View {
    let pages: [ComicPage]
    @Binding var currentPageIndex: Int
    @Binding var pageTurnDirection: Int
    let readingDirection: ReadingDirection
    let pageTurnAnimation: PageTurnAnimation
    let imageFitMode: ImageFitMode
    let comic: ComicBook
    let translateRequestID: UUID
    let ocrMagnifyRequestID: UUID
    let isOCRMagnificationVisible: Bool
    let targetLanguage: String
    let onTranslationStateChange: (Bool) -> Void
    let onImageStateChange: (Int, Bool, Bool) -> Void
    let onManualInteraction: () -> Void
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void
    let areControlsVisible: Bool
    let onShowControls: () -> Void
    let onHideControls: () -> Void

    @GestureState private var dragOffset: CGFloat = 0
    /// 左/右两页可以各自放大：必须按页记录，任何一个 Bool 都会被另一页的回调覆盖。
    /// 只有集合为空（两页都是 1x）才允许跨页拖拽。
    @State private var zoomedPageIndexes: Set<Int> = []

    private var leftPageIndex: Int {
        currentPageIndex - currentPageIndex % 2
    }

    private var rightPageIndex: Int {
        leftPageIndex + 1
    }

    var body: some View {
        GeometryReader { geo in
            let isRTL = readingDirection == .rightToLeft
            HStack(spacing: 0) {
                let pair = isRTL ? [rightPageIndex, leftPageIndex] : [leftPageIndex, rightPageIndex]
                ForEach(pair, id: \.self) { index in
                    if pages.indices.contains(index) {
                        pageView(index: index)
                            .frame(width: geo.size.width / 2, height: geo.size.height)
                    } else {
                        Color.black.frame(width: geo.size.width / 2, height: geo.size.height)
                    }
                }
            }
            .id(leftPageIndex)
            .transition(doublePageTransition)
            .offset(x: (pageTurnAnimation == .slide || pageTurnAnimation == .curl) ? dragOffset * 0.16 : 0)
            .animation(pageChangeAnimation, value: leftPageIndex)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 28)
                    .updating($dragOffset) { value, state, _ in
                        guard ReaderGestureGate.allowsDoublePageTurn(zoomedPageIndexes: zoomedPageIndexes) else { return }
                        state = value.translation.width
                    }
                    .onChanged { _ in onManualInteraction() }
                    .onEnded { value in
                        guard ReaderGestureGate.allowsDoublePageTurn(zoomedPageIndexes: zoomedPageIndexes) else { return }
                        let threshold = max(geo.size.width * 0.2, 72)
                        let logicalDelta = PageTurnPolicy.forwardDelta(value.translation.width, vertical: false, rtl: isRTL)
                        if logicalDelta > threshold {
                            onNextPage()
                        } else if logicalDelta < -threshold {
                            onPreviousPage()
                        }
                    }
            )
            .onChange(of: leftPageIndex) { _, _ in zoomedPageIndexes.removeAll() }
        }
    }

    private func pageView(index: Int) -> some View {
        LocalImageView(
            url: pages[index].url,
            comic: comic,
            comicID: comic.id,
            pageIndex: index,
            isOCREnabled: comic.isOCREnabled,
            isAITranslationEnabled: comic.isAITranslationEnabled,
            isAutoTranslationEnabled: comic.isAutoTranslationEnabled,
            aiTranslationModeRaw: comic.aiTranslationModeRaw,
            translationSourceLanguageRaw: comic.translationSourceLanguageRaw,
            translateRequestID: translateRequestID,
            ocrMagnifyRequestID: ocrMagnifyRequestID,
            isOCRMagnificationVisible: isOCRMagnificationVisible,
            ocrTextScale: comic.ocrTextScale,
            ocrSafeAreaInset: comic.ocrSafeAreaInset,
            ocrMinimumTextHeight: comic.ocrMinimumTextHeight,
            isRightToLeftReading: readingDirection == .rightToLeft,
            targetLanguage: targetLanguage,
            imageFitMode: imageFitMode,
            isPageTapGestureEnabled: false,
            isLongPressTranslationEnabled: areControlsVisible,
            onTranslationStateChange: onTranslationStateChange,
            onZoomChange: { zoomed in
                guard index == leftPageIndex || index == rightPageIndex else { return }
                // 按页登记：左页回到 1x 不能把右页的放大状态一起清掉。
                if zoomed {
                    zoomedPageIndexes.insert(index)
                    onManualInteraction()
                } else {
                    zoomedPageIndexes.remove(index)
                }
            },
            onImageStateChange: { ready, failed in onImageStateChange(index, ready, failed) },
            onPreviousPage: {},
            onNextPage: {},
            areControlsVisible: areControlsVisible,
            onShowControls: onShowControls,
            onHideControls: onHideControls
        )
    }

    private var doublePageTransition: AnyTransition {
        switch pageTurnAnimation {
        case .fade:
            return .opacity.combined(with: .scale(scale: 0.975))
        case .slide:
            let isForward = pageTurnDirection >= 0
            let forwardInsertion: Edge = readingDirection == .rightToLeft ? .leading : .trailing
            let forwardRemoval: Edge = readingDirection == .rightToLeft ? .trailing : .leading
            return .asymmetric(
                insertion: .move(edge: isForward ? forwardInsertion : forwardRemoval),
                removal: .move(edge: isForward ? forwardRemoval : forwardInsertion)
            )
        case .curl:
            return .asymmetric(
                insertion: .modifier(
                    active: PageCurlTransitionModifier(angle: pageTurnDirection >= 0 ? 68 : -68, opacity: 0.08, isVertical: false),
                    identity: PageCurlTransitionModifier(angle: 0, opacity: 1, isVertical: false)
                ),
                removal: .modifier(
                    active: PageCurlTransitionModifier(angle: pageTurnDirection >= 0 ? -68 : 68, opacity: 0.08, isVertical: false),
                    identity: PageCurlTransitionModifier(angle: 0, opacity: 1, isVertical: false)
                )
            )
        case .none:
            return .identity
        }
    }

    private var pageChangeAnimation: Animation? {
        switch pageTurnAnimation {
        case .none:
            return nil
        case .slide:
            return .easeOut(duration: 0.28)
        case .fade:
            return .easeInOut(duration: 0.34)
        case .curl:
            return .spring(response: 0.44, dampingFraction: 0.84)
        }
    }

}

private struct PageCurlTransitionModifier: AnimatableModifier {
    var angle: Double
    var opacity: Double
    let isVertical: Bool

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(angle, opacity) }
        set {
            angle = newValue.first
            opacity = newValue.second
        }
    }

    func body(content: Content) -> some View {
        let progress = min(abs(angle) / 90, 1)
        content
            .overlay {
                LinearGradient(
                    colors: [
                        .clear,
                        .black.opacity(0.08 + progress * 0.18),
                        .white.opacity(progress * 0.22)
                    ],
                    startPoint: isVertical ? .top : (angle >= 0 ? .leading : .trailing),
                    endPoint: isVertical ? .bottom : (angle >= 0 ? .trailing : .leading)
                )
                .allowsHitTesting(false)
            }
            .rotation3DEffect(
                .degrees(angle),
                axis: isVertical ? (x: 1, y: 0, z: 0) : (x: 0, y: 1, z: 0),
                anchor: angle >= 0 ? (isVertical ? .top : .leading) : (isVertical ? .bottom : .trailing),
                perspective: 0.58
            )
            .scaleEffect(0.985 + opacity * 0.015)
            .opacity(opacity)
            .shadow(
                color: .black.opacity(0.52 * progress),
                radius: 10 + progress * 20,
                x: isVertical ? 0 : (angle >= 0 ? -14 : 14),
                y: isVertical ? (angle >= 0 ? -14 : 14) : 0
            )
    }
}

private struct InteractiveBookPageCurlModifier: ViewModifier {
    let dragOffset: CGFloat
    let pageExtent: CGFloat
    let isVertical: Bool

    func body(content: Content) -> some View {
        let extent = max(pageExtent, 1)
        let progress = min(abs(dragOffset) / extent, 1)
        let direction: CGFloat = dragOffset < 0 ? -1 : 1
        let angle = Double(direction * progress * 86)
        let anchor: UnitPoint = isVertical
            ? (direction < 0 ? .top : .bottom)
            : (direction < 0 ? .leading : .trailing)

        content
            .overlay {
                if progress > 0 {
                    ZStack {
                        Color.white.opacity(progress * 0.10)
                        LinearGradient(
                            colors: [
                                .clear,
                                .black.opacity(progress * 0.30),
                                .white.opacity(progress * 0.34),
                                .clear
                            ],
                            startPoint: foldStart(direction: direction),
                            endPoint: foldEnd(direction: direction)
                        )
                    }
                    .allowsHitTesting(false)
                }
            }
            .rotation3DEffect(
                .degrees(angle),
                axis: isVertical ? (x: 1, y: 0, z: 0) : (x: 0, y: 1, z: 0),
                anchor: anchor,
                perspective: 0.52
            )
            .offset(
                x: isVertical ? 0 : direction * extent * progress * 0.12,
                y: isVertical ? direction * extent * progress * 0.12 : 0
            )
            .shadow(
                color: .black.opacity(progress * 0.62),
                radius: 8 + progress * 26,
                x: isVertical ? 0 : -direction * (8 + progress * 18),
                y: isVertical ? -direction * (8 + progress * 18) : 0
            )
    }

    private func foldStart(direction: CGFloat) -> UnitPoint {
        if isVertical {
            return direction < 0 ? .bottom : .top
        }
        return direction < 0 ? .trailing : .leading
    }

    private func foldEnd(direction: CGFloat) -> UnitPoint {
        if isVertical {
            return direction < 0 ? .top : .bottom
        }
        return direction < 0 ? .leading : .trailing
    }
}

struct TwoFingerSwipeDownDismissView: UIViewRepresentable {
    let onProgress: (CGFloat) -> Void
    let onCancel: () -> Void
    let onSwipe: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress, onCancel: onCancel, onSwipe: onSwipe)
    }

    func makeUIView(context: Context) -> UIView {
        let view = WindowGestureInstallView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onProgress = onProgress
        context.coordinator.onCancel = onCancel
        context.coordinator.onSwipe = onSwipe
        (uiView as? WindowGestureInstallView)?.coordinator = context.coordinator
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onProgress: (CGFloat) -> Void
        var onCancel: () -> Void
        var onSwipe: () -> Void
        let recognizer = UIPanGestureRecognizer()
        private var hasTriggered = false
        private var maintainedExactlyTwoTouches = false

        init(
            onProgress: @escaping (CGFloat) -> Void,
            onCancel: @escaping () -> Void,
            onSwipe: @escaping () -> Void
        ) {
            self.onProgress = onProgress
            self.onCancel = onCancel
            self.onSwipe = onSwipe
            super.init()
            recognizer.minimumNumberOfTouches = 2
            recognizer.maximumNumberOfTouches = 2
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            recognizer.addTarget(self, action: #selector(handlePan(_:)))
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)
            switch recognizer.state {
            case .began:
                hasTriggered = false
                maintainedExactlyTwoTouches = ReaderDismissGestureGate.hasRequiredTouches(recognizer.numberOfTouches)
                guard maintainedExactlyTwoTouches else {
                    onCancel()
                    return
                }
            case .changed:
                guard maintainedExactlyTwoTouches,
                      ReaderDismissGestureGate.hasRequiredTouches(recognizer.numberOfTouches) else {
                    maintainedExactlyTwoTouches = false
                    hasTriggered = false
                    onCancel()
                    return
                }
                let isMostlyVertical = ReaderDismissGestureGate.isMostlyDownward(translation: translation)
                onProgress(isMostlyVertical ? min(max(translation.y / 320, 0), 1) : 0)
                guard !hasTriggered else { return }
                let isDownward = translation.y > 110 && velocity.y > 220
                if isDownward && isMostlyVertical {
                    hasTriggered = true
                    onSwipe()
                }
            case .ended:
                guard !hasTriggered else { return }
                // A recognizer whose touch count fell from two to one can end
                // while that remaining finger is still moving. Never treat that
                // transition as a two-finger dismissal.
                guard maintainedExactlyTwoTouches, recognizer.numberOfTouches == 0 else {
                    maintainedExactlyTwoTouches = false
                    onCancel()
                    return
                }
                let isMostlyVertical = ReaderDismissGestureGate.isMostlyDownward(translation: translation)
                let shouldDismiss = isMostlyVertical && (translation.y > 160 || velocity.y > 720)
                maintainedExactlyTwoTouches = false
                if shouldDismiss {
                    hasTriggered = true
                    onSwipe()
                } else {
                    onCancel()
                }
            case .cancelled, .failed:
                hasTriggered = false
                maintainedExactlyTwoTouches = false
                onCancel()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === recognizer, let view = recognizer.view else { return true }
            return ReaderDismissGestureGate.shouldBegin(
                touchCount: recognizer.numberOfTouches,
                velocity: recognizer.velocity(in: view)
            )
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }

    final class WindowGestureInstallView: UIView {
        weak var coordinator: Coordinator? {
            didSet {
                installRecognizerIfNeeded()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installRecognizerIfNeeded()
        }

        private func installRecognizerIfNeeded() {
            guard let window, let coordinator else { return }
            if coordinator.recognizer.view !== window {
                coordinator.recognizer.view?.removeGestureRecognizer(coordinator.recognizer)
                window.addGestureRecognizer(coordinator.recognizer)
            }
        }

        deinit {
            MainActor.assumeIsolated {
                if let recognizer = coordinator?.recognizer {
                    recognizer.view?.removeGestureRecognizer(recognizer)
                }
            }
        }
    }
}

private struct ReaderProgressThumbnail: View {
    let url: URL
    let pageNumber: Int
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var image: UIImage?

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Color.black.opacity(0.28)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                }
                .frame(width: 74, height: 104)
                .clipped()

                Text("\(pageNumber)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.thinMaterial, in: Capsule())
                    .padding(6)
            }
            .frame(width: 74, height: 104)
            .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.white.opacity(0.95) : Color.white.opacity(0.12),
                        lineWidth: isSelected ? 2 : 0.5
                    )
            }
            .scaleEffect(isSelected ? 1.035 : 1)
            .shadow(color: isSelected ? .black.opacity(0.28) : .clear, radius: 8, y: 3)
            .animation(.easeOut(duration: 0.16), value: isSelected)
        }
        .buttonStyle(.plain)
        .frame(minWidth: 74, minHeight: 104)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityLabel("\(pageNumber)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: url.absoluteString) {
            image = await ReaderProgressThumbnailCache.shared.image(for: url)
        }
    }
}

private struct ReaderOptionalPanGestureModifier: ViewModifier {
    let isEnabled: Bool
    let gesture: AnyGesture<Void>

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.highPriorityGesture(gesture)
        } else {
            content
        }
    }
}

struct LocalImageView: View {
    let url: URL
    var comic: ComicBook? = nil
    var comicID: UUID? = nil
    var pageIndex: Int? = nil
    let isOCREnabled: Bool
    let isAITranslationEnabled: Bool
    let isAutoTranslationEnabled: Bool
    /// 当前 LocalImageView 是否是 Reader 的活动页。翻页后旧页仍需保留稳定回调，
    /// 以便归还它之前上报的翻译进行中名额。
    var reportsTranslationActivity: Bool = true
    let aiTranslationModeRaw: String
    let translationSourceLanguageRaw: String
    let translateRequestID: UUID
    let ocrMagnifyRequestID: UUID
    let isOCRMagnificationVisible: Bool
    let ocrTextScale: Double
    let ocrSafeAreaInset: Double
    let ocrMinimumTextHeight: Double
    let isRightToLeftReading: Bool
    let targetLanguage: String
    let imageFitMode: ImageFitMode
    var visionViewportAspect: CGFloat? = nil
    var placeholderHeight: CGFloat? = nil
    var imageLoadDelay: TimeInterval = 0
    var showsLoadingIndicator: Bool = true
    var retainsDecodedImage: Bool = true
    var isPageTapGestureEnabled: Bool = true
    var isSingleFingerPanEnabled: Bool = true
    var isLongPressTranslationEnabled: Bool = true
    var onTranslationStateChange: (Bool) -> Void = { _ in }
    /// 缩放态回传：外层翻页容器据此在 scale > 1 时屏蔽翻页拖拽。
    var onZoomChange: (Bool) -> Void = { _ in }
    var onImageStateChange: ((Bool, Bool) -> Void)? = nil
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void
    let areControlsVisible: Bool
    let onShowControls: () -> Void
    let onHideControls: () -> Void
    @State private var uiImage: UIImage? = nil
    @State private var imageLoadID = UUID()
    /// 已经加载进 `uiImage` 的页面。分镜跨页会复用同一个视图身份，靠它判断是否需要重新加载。
    @State private var loadedPageURL: URL?
#if DEBUG
    @State private var mangaVisionDebugAnalysis: MangaPageAnalysis?
    @AppStorage("manga_vision_debug_panels") private var mangaVisionDebugPanels = true
    @AppStorage("manga_vision_debug_texts") private var mangaVisionDebugTexts = true
    @AppStorage("manga_vision_debug_faces") private var mangaVisionDebugFaces = true
    @AppStorage("manga_vision_debug_bodies") private var mangaVisionDebugBodies = true
    @AppStorage("manga_vision_debug_relations") private var mangaVisionDebugRelations = true
#endif
    @State private var isLoadingImage = true
    @State private var loadFailed = false
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    /// 单指平移的基准位移：拖动开始时 offset 的取值，避免每次 onChanged 累积抖动。
    @State private var lastOffset: CGSize = .zero
    /// 覆盖层 GeometryReader 报告的未缩放内容尺寸，用于平移边界 clamp。
    @State private var zoomContentSize: CGSize = .zero
    /// 覆盖层布局缓存：只有排版输入真正变化时才重算整页 O(n²) 布局（审查 #7）。
    @State private var layoutStore = TranslationLayoutStore()
    @State private var pendingSingleTapWorkItem: DispatchWorkItem?
    @State private var lastDoubleTapTime = Date.distantPast
    @State private var viewportWidth: CGFloat = 0
    @State private var viewportSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale
    
    // AI 相关的状态
    @State private var textBlocks: [TextBlock] = []
    @State private var ocrTextBlocks: [TextBlock] = []
    @State private var debugRawBlocks: [TextBlock] = []
    @State private var debugCandidateBlocks: [TextBlock] = []
    @State private var debugFilteredBlocks: [TextBlock] = []
    @State private var debugFilteredOutBlocks: [TextBlock] = []
    @State private var debugLineBlocks: [TextBlock] = []
    @State private var debugBubbleBlocks: [TextBlock] = []
    @State private var debugRejectedBlocks: [TextBlock] = []
    @State private var recognizedPipelineCache: OCRPipelineResult?
    @State private var recognizedPipelineCacheKey: String?
    @State private var isTranslating = false
    @State private var didReportTranslationActivity = false
    @State private var isRecognizingOCR = false
    @State private var translationErrorMessage: String?
    @State private var translationTask: Task<Void, Never>?
    @State private var translationProgressGeometryTask: Task<Void, Never>?
    @State private var translationProgressRegions: [MangaVisionRegion] = []
    @State private var offlineTranslationTask: Task<OfflineTranslationOverlayResult, Never>?
    @State private var isOfflineTranslationDisplayed = false
    @State private var translationGeneration = UUID()
    @State private var ocrMagnificationTask: Task<Void, Never>?
    @State private var cloudFallbackTask: Task<Void, Never>?
    @State private var cloudFallbackGeneration = UUID()
    @AppStorage("translation_use_apple_low_latency") private var useAppleLowLatency = false
    @AppStorage("translation_reader_device_only") private var readerDeviceOnly = false
    @State private var appleTranslationRequests: [AppleTranslationBlockRequest] = []
    @State private var appleTranslationGeneration = UUID()
    @State private var appleSourceLanguageCode: String? = nil
    @AppStorage("translation_style_instructions") private var translationStyleInstructions = AITranslator.defaultTranslationStyleInstructions
    @AppStorage("vision_translation_prompt_template") private var visionTranslationPromptTemplate = AITranslator.defaultVisionTranslationPromptTemplate
    @AppStorage("ai_translation_border_progress_enabled") private var aiTranslationBorderProgressEnabled = true
    @AppStorage(TranslationProgressEffect.defaultsKey) private var aiTranslationProgressEffectRaw = TranslationProgressEffect.defaultEffect.rawValue
    @AppStorage("ocr_show_debug_boxes") private var ocrShowDebugBoxes = false
    @AppStorage("ocr_debug_stage") private var ocrDebugStageRaw = OCRDebugStage.raw.rawValue
    @AppStorage("ocr_visual_verification_enabled") private var ocrVisualVerificationEnabled = false
    @AppStorage("ocr_local_recognition_mode") private var ocrRecognitionModeRaw = OCRRecognitionMode.adaptive.rawValue
    @AppStorage("translation_color_style") private var translationColorStyleRaw = TranslationColorStyle.contrast.rawValue

    private var shouldDisplayOfflineTranslation: Bool {
        comic?.isOfflineTranslationOverlayEnabled ?? true
    }

    private var aiTranslationMode: AITranslationMode {
        readerDeviceOnly ? .ocr : (AITranslationMode(rawValue: aiTranslationModeRaw) ?? .ocr)
    }

    private var comicTranslationSourceLanguage: TranslationSourceLanguage {
        TranslationSourceLanguage(rawValue: translationSourceLanguageRaw) ?? .automatic
    }

    private var selectedOCRDebugStage: OCRDebugStage {
        OCRDebugStage(rawValue: ocrDebugStageRaw) ?? .raw
    }

    private var canTranslate: Bool {
        isAITranslationEnabled && (readerDeviceOnly || aiTranslationMode == .vision || isOCREnabled)
    }

    private var imageLoadTaskID: String {
        "\(url.absoluteString)#delay=\(Int((imageLoadDelay * 1_000).rounded()))#retain=\(retainsDecodedImage)"
    }

    private enum ImageDisplayState: Equatable {
        case loading, ready, failed
    }

    private var imageDisplayState: ImageDisplayState {
        if loadedPageURL == url { return .ready }
        return loadFailed ? .failed : .loading
    }

    var body: some View {
        secondaryLifecycleContent
    }

    private var renderedPageContent: some View {
        ZStack(alignment: .bottomTrailing) {
            if let uiImage {
                fittedImage(uiImage)
                    .overlay {
                        GeometryReader { geo in
                            imageOverlayContent(in: geo.size)
                                .onAppear { zoomContentSize = geo.size }
                                .onChange(of: geo.size) { _, newValue in
                                    zoomContentSize = newValue
                                }
                        }
                    }
                    .scaleEffect(scale)
                    .offset(offset)
                    .clipped()
                    .gesture(zoomGesture)
                    .modifier(
                        ReaderOptionalPanGestureModifier(
                            isEnabled: isSingleFingerPanEnabled,
                            gesture: gatedPanGesture
                        )
                    )
                    .simultaneousGesture(tapPageGesture)
                    .simultaneousGesture(longPressTranslationGesture)
                    .frame(height: displayHeight(for: uiImage))
            } else if isLoadingImage {
                if showsLoadingIndicator {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.regular)
                } else {
                    Color.clear
                }
            } else if loadFailed {
                ContentUnavailableView(
                    "reader.imageLoadFailed".localized,
                    systemImage: "exclamationmark.triangle",
                    description: Text(url.lastPathComponent)
                )
                .foregroundStyle(.white)
            }
        }
        .overlay(alignment: .bottom) {
            translationErrorOverlay
        }
        .background {
            appleTranslationBridgeBackground
        }
    }

    @ViewBuilder
    private func imageOverlayContent(in size: CGSize) -> some View {
        ZStack {
            translationOverlay(in: size)
            translationProgressOverlay(in: size)
            ocrMagnificationOverlay(in: size)
            ocrDebugOverlay(in: size)
#if DEBUG
            mangaVisionDebugOverlay(in: size)
#endif
        }
    }

    @ViewBuilder
    private var translationErrorOverlay: some View {
        if let message = translationErrorMessage {
            VStack(spacing: 6) {
                Text(message)
                    .multilineTextAlignment(.center)
                HStack {
                    Button("nav.retry".localized) { startTranslation(force: true) }
                        .frame(minHeight: 44)
                    Button("reader.showOriginal".localized) {
                        cancelLiveTranslationForPage()
                        translationErrorMessage = nil
                        textBlocks.removeAll()
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(10)
            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private var appleTranslationBridgeBackground: some View {
        if (useAppleLowLatency || readerDeviceOnly),
           aiTranslationMode == .ocr,
           !appleTranslationRequests.isEmpty,
           let sourceCode = appleSourceLanguageCode {
            let bridgeGeneration = appleTranslationGeneration
            let bridgeTarget = TranslationTargetLanguage.migrateLegacyValue(targetLanguage).rawValue
            AppleTranslationBridge(
                sourceLanguage: Locale.Language(identifier: sourceCode),
                targetLanguage: Locale.Language(identifier: bridgeTarget),
                requests: appleTranslationRequests,
                onResult: { id, text in
                    handleAppleTranslationResult(
                        id: id,
                        text: text,
                        generation: bridgeGeneration,
                        targetLanguage: bridgeTarget
                    )
                },
                onFinished: { seen in
                    handleAppleTranslationFinished(
                        seen: seen,
                        sourceCode: sourceCode,
                        generation: bridgeGeneration,
                        targetLanguage: bridgeTarget
                    )
                }
            )
            .id(appleTranslationGeneration)
        }
    }

    private var sizedPageContent: some View {
        renderedPageContent
            .frame(height: reservedDisplayHeight)
            .frame(
                maxWidth: .infinity,
                minHeight: imageFitMode == .fitWidth ? nil : 0,
                maxHeight: imageFitMode == .fitWidth ? nil : .infinity
            )
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            viewportWidth = proxy.size.width
                            viewportSize = proxy.size
                        }
                        .onChange(of: proxy.size) { _, newValue in
                            viewportWidth = newValue.width
                            viewportSize = newValue
                        }
                }
            }
    }

    private var imageLoadingContent: some View {
        sizedPageContent
            .task(id: imageLoadTaskID) {
                await performImageLoadTask()
            }
            .onDisappear {
                handleLocalImageDisappear()
            }
            .onChange(of: imageDisplayState, initial: true) { _, state in
                onImageStateChange?(state == .ready, state == .failed)
            }
    }

    private var primaryLifecycleContent: some View {
        imageLoadingContent
            .onChange(of: isZoomedIn) { _, zoomed in
                handleZoomStateChange(zoomed)
            }
            .onChange(of: translateRequestID) { _, _ in
                startTranslation(force: true)
            }
            .onChange(of: ocrMagnifyRequestID) { _, _ in
                startOCRMagnification()
            }
            .onChange(of: isOCRMagnificationVisible) { _, newValue in
                handleOCRMagnificationVisibilityChange(newValue)
            }
            .onChange(of: isAutoTranslationEnabled) { _, newValue in
                handleAutoTranslationChange(newValue)
            }
            .onChange(of: reportsTranslationActivity) { _, isActivePage in
                handleTranslationActivityEligibilityChange(isActivePage)
            }
    }

    private var secondaryLifecycleContent: some View {
        primaryLifecycleContent
            .onChange(of: aiTranslationProgressEffectRaw) { _, _ in
                refreshTranslationProgressEffectIfNeeded()
            }
            .onChange(of: aiTranslationBorderProgressEnabled) { _, _ in
                refreshTranslationProgressEffectIfNeeded()
            }
            .onChange(of: shouldDisplayOfflineTranslation) { _, newValue in
                handleOfflineTranslationVisibilityChange(newValue)
            }
            .onChange(of: isOCREnabled) { _, newValue in
                if !newValue {
                    ocrTextBlocks.removeAll()
                }
            }
            .onChange(of: canTranslate) { _, newValue in
                if !newValue, !isOfflineTranslationDisplayed {
                    textBlocks.removeAll()
                }
            }
            .onChange(of: targetLanguage) { _, _ in
                handleTargetLanguageChange()
            }
            .onChange(of: translationSourceLanguageRaw) { _, _ in
                handleSourceLanguageChange()
            }
            .onChange(of: readerDeviceOnly) { _, _ in
                cancelLiveTranslationForPage()
                translationErrorMessage = nil
                if !isOfflineTranslationDisplayed { textBlocks.removeAll() }
            }
            .onChange(of: aiTranslationModeRaw) { _, _ in
                handleTranslationModeChange()
            }
            .onReceive(NotificationCenter.default.publisher(for: .offlineTranslationPageDidUpdate)) { notification in
                handleOfflineTranslationPageUpdate(notification)
            }
            .onChange(of: ocrRecognitionModeRaw) { _, _ in
                handleOCRRecognitionModeChange()
            }
    }

    private func handleAppleTranslationResult(
        id: UUID,
        text: String,
        generation: UUID,
        targetLanguage: String
    ) {
        guard isAppleBridgeCurrent(
            generation: generation,
            pageURL: url,
            targetLanguage: targetLanguage
        ) else { return }
        guard let index = textBlocks.firstIndex(where: { $0.id == id }) else { return }
        let target = TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
        guard let normalized = TranslationOutputValidator.normalizedAcceptableTranslation(
            text,
            sourceText: textBlocks[index].text,
            target: target
        ) else {
            return
        }
        textBlocks[index].translation = normalized
        textBlocks[index].translationLines = [normalized]
    }

    private func handleAppleTranslationFinished(
        seen: Set<UUID>,
        sourceCode: String,
        generation: UUID,
        targetLanguage: String
    ) {
        guard isAppleBridgeCurrent(
            generation: generation,
            pageURL: url,
            targetLanguage: targetLanguage
        ) else { return }

        let cacheKey = AppleTranslationPageCache.key(
            pageURL: url,
            sourceLanguage: sourceCode,
            targetLanguage: targetLanguage,
            segmentationRevision: AITranslationPageRequest.ocrGeometryRevision,
            ocrRecognitionMode: OCRRecognitionMode(rawValue: ocrRecognitionModeRaw) ?? .adaptive,
            usesVisualOCRVerification: !readerDeviceOnly && ocrVisualVerificationEnabled,
            isRightToLeft: isRightToLeftReading,
            minimumTextHeight: ocrMinimumTextHeight,
            safeAreaInset: ocrSafeAreaInset
        )
        let blocksSnapshot = textBlocks
        let target = TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
        Task {
            await AppleTranslationPageCache.shared.store(blocksSnapshot, key: cacheKey)
            await TranslationContextRegistry.shared.record(
                scopeID: TranslationContextBuilder.scopeID(
                    comicID: comicID,
                    target: target
                ),
                pageIndex: pageIndex,
                blocks: blocksSnapshot
            )
        }

        let missing = appleTranslationRequests
            .filter { request in
                guard seen.contains(request.id),
                      let block = textBlocks.first(where: { $0.id == request.id }) else {
                    return true
                }
                return (block.translation ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty
            }
            .map(\.id)
        if !missing.isEmpty {
            cloudFallbackForMissing(
                missing,
                generation: generation,
                pageURL: url,
                targetLanguage: targetLanguage
            )
        }
    }

    private func handleLocalImageDisappear() {
        cancelLiveTranslationForPage()
        offlineTranslationTask?.cancel()
        offlineTranslationTask = nil
        ocrMagnificationTask?.cancel()
        ocrMagnificationTask = nil
        if isZoomedIn {
            onZoomChange(false)
        }
    }

    private func handleZoomStateChange(_ zoomed: Bool) {
        if !zoomed {
            offset = .zero
            lastOffset = .zero
            lastScale = 1
        }
        onZoomChange(zoomed)
    }

    private func handleOCRMagnificationVisibilityChange(_ isVisible: Bool) {
        if isVisible {
            startOCRMagnification()
        } else {
            ocrTextBlocks.removeAll()
        }
    }

    private func handleAutoTranslationChange(_ enabled: Bool) {
        if enabled {
            startTranslation()
        } else {
            cancelLiveTranslationForPage()
        }
    }

    private func handleOfflineTranslationVisibilityChange(_ isVisible: Bool) {
        offlineTranslationTask?.cancel()
        if isOfflineTranslationDisplayed {
            isOfflineTranslationDisplayed = false
            textBlocks.removeAll()
        }
        guard isVisible else { return }
        Task {
            let loaded = await loadOfflineTranslationIfAvailable()
            if !loaded, isAutoTranslationEnabled {
                startTranslation()
            }
        }
    }

    private func handleTargetLanguageChange() {
        textBlocks.removeAll()
        isOfflineTranslationDisplayed = false
        guard isAutoTranslationEnabled else { return }
        Task {
            let loaded = await loadOfflineTranslationIfAvailable()
            if !loaded {
                startTranslation()
            }
        }
    }

    private func handleSourceLanguageChange() {
        textBlocks.removeAll()
        isOfflineTranslationDisplayed = false
        appleTranslationRequests.removeAll()
        clearStableSourceLanguage()
        guard isAutoTranslationEnabled else { return }
        Task {
            let loaded = await loadOfflineTranslationIfAvailable()
            if !loaded {
                startTranslation()
            }
        }
    }

    private func handleTranslationModeChange() {
        textBlocks.removeAll()
        if isAutoTranslationEnabled {
            startTranslation()
        }
    }

    private func handleOfflineTranslationPageUpdate(_ notification: Notification) {
        guard shouldDisplayOfflineTranslation,
              let comicID = notification.userInfo?[OfflineTranslationNotificationKey.comicID] as? UUID,
              comicID == comic?.id,
              let updatedPageIndex = notification.userInfo?[OfflineTranslationNotificationKey.pageIndex] as? Int,
              updatedPageIndex == pageIndex else {
            return
        }
        Task {
            _ = await loadOfflineTranslationIfAvailable()
        }
    }

    private func handleOCRRecognitionModeChange() {
        recognizedPipelineCacheKey = nil
        recognizedPipelineCache = nil
        ocrTextBlocks.removeAll()
        textBlocks.removeAll()
        if isOCRMagnificationVisible {
            startOCRMagnification()
        }
    }

    private func performImageLoadTask() async {
        imageLoadID = UUID()
        guard retainsDecodedImage else {
            cancelLiveTranslationForPage()
            offlineTranslationTask?.cancel()
            offlineTranslationTask = nil
            ocrMagnificationTask?.cancel()
            ocrMagnificationTask = nil
            uiImage = nil
            loadedPageURL = nil
            isLoadingImage = false
            return
        }

        // The same LocalImageView identity may be reused across guided-panel page
        // transitions, so verify the loaded URL rather than only checking uiImage.
        guard loadedPageURL != url || uiImage == nil else { return }
        if imageLoadDelay > 0 {
            do {
                try await Task.sleep(for: .seconds(imageLoadDelay))
            } catch {
                return
            }
        }
        guard !Task.isCancelled else { return }
        await loadImage()
    }

    private func handleTranslationActivityEligibilityChange(_ isActivePage: Bool) {
        if !isActivePage {
            cancelLiveTranslationForPage()
            return
        }
        refreshTranslationProgressEffectIfNeeded()
    }

    private func refreshTranslationProgressEffectIfNeeded() {
        guard aiTranslationBorderProgressEnabled else {
            translationProgressGeometryTask?.cancel()
            translationProgressGeometryTask = nil
            translationProgressRegions.removeAll()
            return
        }
        guard isTranslating, let image = uiImage else { return }
        startTranslationProgressGeometryPreparation(
            image: image,
            pageURL: url,
            generation: translationGeneration
        )
    }

    @ViewBuilder
    private func fittedImage(_ image: UIImage) -> some View {
        switch imageFitMode {
        case .fitScreen:
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        case .fitWidth:
            if let cgImage = image.cgImage, image.size.height / max(image.size.width, 1) >= 3 {
                ReaderStripTiles(image: cgImage, isZoomed: isZoomedIn)
                    .frame(width: max(viewportWidth, 1), height: displayHeight(for: image))
            } else {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
            }
        case .fitHeight:
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: .infinity)
        case .original:
            // “原始尺寸”：不放大显示。小图按原生像素 1:1 显示，超出容器则等比缩小到容器内。
            let nativeWidth = max(image.size.width * image.scale, 1)
            let nativeHeight = max(image.size.height * image.scale, 1)
            let scaleFactor = min(
                1,
                min(
                    max(viewportWidth, 1) / nativeWidth,
                    max(viewportSize.height, 1) / nativeHeight
                )
            )
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: max(nativeWidth * scaleFactor, 1), height: max(nativeHeight * scaleFactor, 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func displayHeight(for image: UIImage) -> CGFloat? {
        guard imageFitMode == .fitWidth, viewportWidth > 1, image.size.width > 0 else { return nil }
        return max(1, viewportWidth * image.size.height / image.size.width)
    }

    private var reservedDisplayHeight: CGFloat? {
        if let uiImage {
            return displayHeight(for: uiImage)
        }
        guard imageFitMode == .fitWidth else { return nil }
        return placeholderHeight
    }

    @ViewBuilder
    private func translationOverlay(in size: CGSize) -> some View {
        if (shouldDisplayOfflineTranslation && isOfflineTranslationDisplayed) || canTranslate {
            let items = translationLayoutItems(in: size)
            ZStack {
                // F07: all surfaces are one real layer below every glyph layer.
                ForEach(items) { item in
                    TranslationSurfaceRenderer(
                        layoutSize: item.surfaceRect.size,
                        contour: item.surfacePolygon,
                        surfaceStyle: item.surfaceStyle,
                        displayMode: item.displayMode,
                        layoutStatus: item.layoutStatus
                    )
                    .position(x: item.surfaceRect.midX, y: item.surfaceRect.midY)
                    .zIndex(TranslationSurfaceLayering.surfaceZIndex)
                    .allowsHitTesting(false)
                }
                ForEach(items) { item in
                    TranslationTextRenderer(
                        segments: item.displayText.map { [$0] } ?? item.blocks.compactMap {
                            let value = displayTranslation(for: $0)
                            return value.isEmpty ? nil : value
                        },
                        fontSize: item.fontSize,
                        layoutSize: item.rect.size,
                        contentPadding: item.contentPadding,
                        style: TranslationColorStyle(rawValue: translationColorStyleRaw) ?? .contrast,
                        textOrientation: item.textOrientation,
                        displayMode: item.displayMode,
                        layoutStatus: item.layoutStatus
                    )
                    .position(x: item.rect.midX, y: item.rect.midY)
                    .zIndex(TranslationSurfaceLayering.textZIndex)
                }
            }
        }
    }

    @ViewBuilder
    private func translationProgressOverlay(in size: CGSize) -> some View {
        if isTranslating,
           reportsTranslationActivity,
           aiTranslationBorderProgressEnabled,
           TranslationProgressEffect(rawValue: aiTranslationProgressEffectRaw) == .bubblePulse,
           !translationProgressRegions.isEmpty {
            let transform = ocrDisplayTransform(in: size)
            ZStack {
                ForEach(translationProgressRegions) { region in
                    let surfaceRect = OCRCoordinateMapper.displayRect(
                        forNormalizedPageRect: region.normalizedRect,
                        using: transform
                    )
                    let mappedContour = (region.contour?.cgPoints ?? []).map {
                        OCRCoordinateMapper.displayPoint(
                            forNormalizedPagePoint: $0,
                            using: transform
                        )
                    }
                    .filter { $0.x.isFinite && $0.y.isFinite }
                    .map {
                        CGPoint(
                            x: $0.x - surfaceRect.minX,
                            y: $0.y - surfaceRect.minY
                        )
                    }

                    TranslationProgressPulseStroke(
                        layoutSize: surfaceRect.size,
                        contour: mappedContour
                    )
                    .position(x: surfaceRect.midX, y: surfaceRect.midY)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    private var visibleTranslationBlocks: [TextBlock] {
        let candidates = textBlocks.filter {
            ($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return AITranslator.sortedTextBlocks(
            candidates,
            isRightToLeft: isRightToLeftReading
        )
    }

    private func displayTranslation(for block: TextBlock) -> String {
        // translationLines are a horizontal layout suggestion. Vertical
        // CoreText layout must receive the natural string so it can create
        // real vertical columns and apply vertical punctuation forms.
        if block.textOrientation == .vertical {
            return (block.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return TranslationOutputValidator.validatedDisplayTranslation(
            canonicalTranslation: block.translation ?? "",
            translationLines: block.translationLines,
            sourceText: block.text,
            target: TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
        )
    }

    private func validatedTranslationLines(for block: TextBlock) -> [String] {
        TranslationOutputValidator.validatedTranslationLines(
            block.translationLines,
            canonicalTranslation: block.translation ?? "",
            sourceText: block.text,
            target: TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
        )
    }

    @ViewBuilder
    private func ocrMagnificationOverlay(in size: CGSize) -> some View {
        if isOCRMagnificationVisible {
            ForEach(ocrLayoutItems(in: size)) { item in
                let text = item.blocks.map(\.text).joined(separator: "\n\n")
                Text(text)
                    .font(.system(size: uniformOCRFontSize, weight: .semibold))
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.92))
                    .foregroundColor(.black)
                    .cornerRadius(6)
                    .frame(width: item.rect.size.width)
                    .position(x: item.rect.midX, y: item.rect.midY)
                    // 放大镜是纯展示层：白卡不得吞掉其下方的翻页/长按/缩放手势。
                    .allowsHitTesting(false)
            }
        }
    }

#if DEBUG
    @ViewBuilder
    private func mangaVisionDebugOverlay(in size: CGSize) -> some View {
        if ocrShowDebugBoxes, let analysis = mangaVisionDebugAnalysis {
            MangaVisionDebugOverlay(
                analysis: analysis,
                semanticPage: MangaSemanticAnalyzer.makeSemanticPage(
                    from: analysis,
                    isRightToLeft: isRightToLeftReading
                ),
                imageRect: ocrDisplayTransform(in: size).imageRect,
                configuration: MangaVisionDebugOverlayConfiguration(
                    showsPanels: mangaVisionDebugPanels,
                    showsTexts: mangaVisionDebugTexts,
                    showsFaces: mangaVisionDebugFaces,
                    showsBodies: mangaVisionDebugBodies,
                    showsRelations: mangaVisionDebugRelations
                )
            )
        }
    }
#endif

    @ViewBuilder
    private func ocrDebugOverlay(in size: CGSize) -> some View {
        if ocrShowDebugBoxes, isOCREnabled {
            switch selectedOCRDebugStage {
            case .raw:
                ocrDebugStage(debugRawBlocks, stage: selectedOCRDebugStage.token, color: .yellow, in: size)
            case .candidate:
                ocrDebugStage(debugCandidateBlocks, stage: selectedOCRDebugStage.token, color: .orange, in: size)
            case .filtered:
                ocrDebugStage(debugFilteredBlocks, stage: selectedOCRDebugStage.token, color: .cyan, in: size)
            case .filteredOut:
                ocrDebugStage(debugFilteredOutBlocks, stage: selectedOCRDebugStage.token, color: .pink, in: size)
            case .rejected:
                ocrDebugStage(debugRejectedBlocks, stage: selectedOCRDebugStage.token, color: .red, in: size)
            case .bubble:
                ocrDebugStage(debugBubbleBlocks, stage: selectedOCRDebugStage.token, color: .green, in: size)
            case .translation:
                ocrDebugTranslationStage(in: size)
            }
        }
    }

    @ViewBuilder
    private func ocrDebugStage(
        _ blocks: [TextBlock],
        stage: String,
        color: Color,
        in size: CGSize
    ) -> some View {
        ForEach(blocks) { block in
            // Debug geometry must be the exact mapped OCR rectangle. The
            // readable label is allowed to overflow/float; it must never
            // enlarge the rectangle used to diagnose OCR or layout.
            let rect = exactOCRDebugRect(for: block, in: size)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .strokeBorder(color, lineWidth: 1.2)
                Text(debugLabel(for: block, stage: stage))
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .lineLimit(4)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(2)
                    .background(color.opacity(0.86))
                    .foregroundStyle(.white)
                    .offset(x: 2, y: -2)
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
        }
    }

    private func debugLabel(for block: TextBlock, stage: String) -> String {
        let confidence = Int((block.confidence * 100).rounded())
        if block.isFiltered {
            return "\(stage) \(confidence)% \(block.filterReason ?? "common.filter".localized)\n\(block.text)"
        }
        return "\(stage) \(confidence)% \(block.ocrSource)\n\(block.text)"
    }

    @ViewBuilder
    private func ocrDebugTranslationStage(in size: CGSize) -> some View {
        ForEach(translationDebugItems(in: size)) { item in
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .stroke(.yellow, style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                    .frame(width: item.sourceRect.width, height: item.sourceRect.height)
                    .position(x: item.sourceRect.midX, y: item.sourceRect.midY)
                Rectangle()
                    .stroke(.blue, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .frame(width: item.allowedBounds.width, height: item.allowedBounds.height)
                    .position(x: item.allowedBounds.midX, y: item.allowedBounds.midY)
                Rectangle()
                    .stroke(.green, lineWidth: 1.5)
                    .frame(width: item.layoutRect.width, height: item.layoutRect.height)
                    .position(x: item.layoutRect.midX, y: item.layoutRect.midY)
                Text("SOURCE / ALLOWED / CARD\n\(item.block.text)")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .lineLimit(3)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(2)
                    .background(Color.black.opacity(0.78))
                    .foregroundStyle(.white)
                    .position(
                        x: item.layoutRect.minX + 2,
                        y: max(item.layoutRect.minY - 10, 10)
                    )
            }
            .allowsHitTesting(false)
        }
    }

    private func exactOCRDebugRect(for block: TextBlock, in size: CGSize) -> CGRect {
        OCRCoordinateMapper.displayRect(
            forNormalizedPageRect: block.boundingBox,
            using: ocrDisplayTransform(in: size)
        )
    }

    private func overlayRect(for block: TextBlock, in size: CGSize, scaleMultiplier: CGFloat) -> CGRect {
        overlayRect(
            forNormalizedPageRect: block.boundingBox,
            in: size,
            scaleMultiplier: scaleMultiplier
        )
    }

    private func overlayRect(
        forNormalizedPageRect normalizedRect: CGRect,
        in size: CGSize,
        scaleMultiplier: CGFloat
    ) -> CGRect {
        let mapped = OCRCoordinateMapper.displayRect(
            forNormalizedPageRect: normalizedRect,
            using: ocrDisplayTransform(in: size)
        )
        let width = max(mapped.width * scaleMultiplier, 44)
        let height = max(mapped.height * scaleMultiplier, 24)
        return CGRect(
            x: mapped.midX - width / 2,
            y: mapped.midY - height / 2,
            width: width,
            height: height
        )
    }

    private func ocrDisplayTransform(in size: CGSize) -> OCRDisplayTransform {
        let sourceSize: CGSize
        if let cgImage = uiImage?.cgImage {
            sourceSize = CGSize(width: cgImage.width, height: cgImage.height)
        } else if let uiImage {
            sourceSize = CGSize(
                width: uiImage.size.width * uiImage.scale,
                height: uiImage.size.height * uiImage.scale
            )
        } else {
            sourceSize = size
        }
        let fitMode: OCRImageFitMode
        switch imageFitMode {
        case .fitScreen: fitMode = .fitScreen
        case .fitWidth: fitMode = .fitWidth
        case .fitHeight: fitMode = .fitHeight
        case .original: fitMode = .original
        }
        // 覆盖层附着在图片上，外层 scaleEffect/offset 会同时作用于两者。
        return OCRCoordinateMapper.displayTransform(
            sourcePixelSize: sourceSize,
            containerSize: size,
            fitMode: fitMode
        )
    }

    private func translationLayoutItem(for block: TextBlock, in size: CGSize) -> TranslationLayoutItem {
        let geometry = translationLayoutGeometry(for: block, in: size)
        let translation = (block.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return TranslationLayoutItem(
            blocks: [block],
            rect: geometry.choice.layout.rect,
            surfaceRect: geometry.surfaceRect,
            surfacePolygon: geometry.surfacePolygon,
            allowedBounds: geometry.allowedBounds,
            fontSize: geometry.choice.layout.fontSize,
            contentPadding: geometry.choice.layout.contentPadding,
            displayText: translation.isEmpty ? nil : geometry.choice.text,
            textOrientation: geometry.translationOrientation,
            layoutRole: block.layoutRole,
            contentRole: block.translationContentRole,
            displayMode: geometry.displayMode,
            surfaceStyle: geometry.surfaceStyle,
            layoutStatus: geometry.choice.layout.status
        )
    }

    private func translationLayoutGeometry(
        for block: TextBlock,
        in size: CGSize
    ) -> (
        sourceRect: CGRect,
        allowedBounds: CGRect,
        layoutBounds: CGRect,
        translationOrientation: TextOrientation,
        displayMode: TranslationDisplayMode,
        surfaceStyle: TranslationSurfaceStyle,
        surfaceRect: CGRect,
        surfacePolygon: [CGPoint],
        choice: OCRBubbleLayoutEngine.TranslationLayoutChoice
    ) {
        let transform = ocrDisplayTransform(in: size)
        // 离线译文以 OCR textBox 的真实显示矩形为锚点；不能复用带最小点击尺寸的 overlayRect。
        let textRect = OCRCoordinateMapper.displayRect(
            forNormalizedPageRect: block.boundingBox,
            using: transform
        )
        let translation = (block.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTranslation = translation.isEmpty ? block.text : translation
        let translationOrientation = OCRBubbleLayoutEngine.effectiveTranslationOrientation(
            sourceOrientation: block.textOrientation,
            targetLanguage: TranslationTargetLanguage.migrateLegacyValue(targetLanguage),
            translatedText: effectiveTranslation
        )
        let imageBounds = transform.imageRect
        let usableBubbleBounds = usableTranslationBubbleBounds(
            for: block,
            textRect: textRect,
            using: transform
        )
        // 气泡存在性只判定一次：allowedBounds、字号策略与渲染层的表面样式都从这
        // 一个结果派生，避免"布局判断 A、渲染判断 B"的状态漂移。
        let hasReliableBubble = usableBubbleBounds != nil
        let displayMode = TranslationDisplayPolicy.mode(
            contentRole: block.translationContentRole,
            hasReliableDetectedBubble: hasReliableBubble,
            prefersInPlace: comic?.prefersInPlaceTranslation ?? false
        )
        let surfaceStyle = TranslationSurfacePolicy.surfaceStyle(
            hasReliableBubble: hasReliableBubble
        )
        let mappedSafeRegion = block.effectiveLayoutSafeRegion.map {
            OCRCoordinateMapper.displayRect(forNormalizedPageRect: $0, using: transform)
        }
        let resolvedSafeRegion = TranslationRegionPolicy.resolvedLayoutSafeRegion(
            sourceTextRegion: textRect,
            proposedSafeRegion: mappedSafeRegion,
            detectedBubble: usableBubbleBounds,
            pageBounds: imageBounds
        )
        let fallbackBounds: CGRect
        if OCRBubbleLayoutEngine.usesStandaloneLayout(for: block) {
            fallbackBounds = OCRBubbleLayoutEngine.standaloneTranslationBounds(
                around: textRect,
                within: imageBounds
            )
        } else {
            fallbackBounds = limitedTranslationFallbackBounds(
                around: textRect,
                within: imageBounds
            )
        }
        // Compute from the physical contour at display time as well: cloud and
        // offline blocks may not have passed through the local OCR enrichment.
        let mappedContour = block.bubblePolygon.map {
            OCRCoordinateMapper.displayPoint(forNormalizedPagePoint: $0, using: transform)
        }
        let contourSafe = usableBubbleBounds.flatMap {
            BubbleContourGeometry.safeRectangle(polygon: mappedContour, bounds: $0)
        }
        let allowedBounds = contourSafe ?? resolvedSafeRegion ?? usableBubbleBounds ?? fallbackBounds
        let layoutBounds = contourSafe ?? OCRBubbleLayoutEngine.resolvedTranslationLayoutBounds(
            sourceRect: textRect,
            resolvedSafeRegion: resolvedSafeRegion,
            reliableBubbleBounds: usableBubbleBounds,
            fallbackBounds: fallbackBounds,
            imageBounds: imageBounds
        )
        // Geometry and presentation are independent. Both paths normally start from the
        // reader-selected preferred size. Reliable bubbles additionally provide the OCR-derived
        // automatic estimate so the sizing policy can reject pathological geometry before layout.
        let configuredFontSize = CGFloat(
            ComicBook.clampedMeasuredTextTranslationFontSize(
                comic?.measuredTextTranslationFontSize
                    ?? ComicBook.defaultMeasuredTextTranslationFontSize
            )
        )
        let automaticFontSize = hasReliableBubble
            ? preferredTranslationFontSize(
                for: block,
                in: size,
                textRect: textRect,
                sizingMode: .bubble
            )
            : configuredFontSize
        let requestedFontSize = OCRBubbleLayoutEngine.requestedTranslationFontSize(
            hasReliableBubble: hasReliableBubble,
            automaticFontSize: automaticFontSize,
            measuredTextFontSize: configuredFontSize
        )
        let choice = OCRBubbleLayoutEngine.preferredTranslationLayout(
            translation: effectiveTranslation,
            translationLines: translation.isEmpty ? [] : validatedTranslationLines(for: block),
            sourceFontSize: requestedFontSize,
            sourceRect: textRect,
            allowedBounds: layoutBounds,
            lineSpacing: 2,
            textOrientation: translationOrientation,
            // detected bubble 沿用真实气泡范围；measuredText 只按译文测量结果排版。
            geometryStrategy: hasReliableBubble ? .detectedBubble : .measuredText,
            minimumReadableFontSize: CGFloat(comic?.minimumReadableTranslationFontSize ?? ComicBook.defaultMinimumReadableTranslationFontSize)
        )
        let bubbleSurface = mappedTranslationBubbleSurface(
            for: block,
            usableBubbleBounds: usableBubbleBounds,
            using: transform
        )
        let surfaceRect = OCRBubbleLayoutEngine.translationSurfaceRect(
            reliableBubbleBounds: usableBubbleBounds,
            measuredLayoutRect: bubbleSurface?.rect ?? choice.layout.rect
        )
        let surfacePolygon = bubbleSurface?.polygon ?? []

        #if DEBUG
        MReaderLog.aiTranslation.debug(
            "translation layout sourceOrientation=\(block.textOrientation.rawValue, privacy: .public) translationOrientation=\(translationOrientation.rawValue, privacy: .public) role=\(block.layoutRole.rawValue, privacy: .public) sourceFont=\(String(format: "%.1f", requestedFontSize), privacy: .public) chosenFont=\(String(format: "%.1f", choice.layout.fontSize), privacy: .public) contentPadding=\(String(format: "%.1f", choice.layout.contentPadding), privacy: .public) sourceRect=\(String(describing: textRect), privacy: .public) allowedBounds=\(String(describing: allowedBounds), privacy: .public) layoutBounds=\(String(describing: layoutBounds), privacy: .public) bubble=\(hasReliableBubble, privacy: .public) surface=\(surfaceStyle.rawValue, privacy: .public) layoutRect=\(String(describing: choice.layout.rect), privacy: .public)"
        )
        #endif
        return (
            sourceRect: textRect,
            allowedBounds: allowedBounds,
            layoutBounds: layoutBounds,
            translationOrientation: translationOrientation,
            displayMode: displayMode,
            surfaceStyle: surfaceStyle,
            surfaceRect: surfaceRect,
            surfacePolygon: surfacePolygon,
            choice: choice
        )
    }

    private func usableTranslationBubbleBounds(
        for block: TextBlock,
        textRect: CGRect,
        using transform: OCRDisplayTransform
    ) -> CGRect? {
        OCRBubbleLayoutEngine.usableTranslationBubbleBounds(
            for: block,
            textRect: textRect,
            using: transform
        )
    }

    private func mappedTranslationBubbleSurface(
        for block: TextBlock,
        usableBubbleBounds: CGRect?,
        using transform: OCRDisplayTransform
    ) -> (rect: CGRect, polygon: [CGPoint])? {
        guard let surfaceRect = usableBubbleBounds else {
            return nil
        }

        // bubbleBox and bubblePolygon are independent evidence. A validated
        // physical bubble must keep its real rectangle even when contour points
        // are absent or unusable; the renderer then falls back to a rounded
        // rectangle instead of collapsing the surface to the translated text box.
        let mapped = block.bubblePolygon.map {
            OCRCoordinateMapper.displayPoint(
                forNormalizedPagePoint: $0,
                using: transform
            )
        }.filter { $0.x.isFinite && $0.y.isFinite }
        guard mapped.count >= 3,
              BubbleContourGeometry.safeRectangle(polygon: mapped, bounds: surfaceRect) != nil else {
            return (surfaceRect, [])
        }

        let local = mapped.map {
            CGPoint(
                x: $0.x - surfaceRect.minX,
                y: $0.y - surfaceRect.minY
            )
        }
        return (surfaceRect, local)
    }

    private func translationDebugItems(in size: CGSize) -> [OCRTranslationDebugItem] {
        translationLayoutItems(in: size).compactMap { item in
            guard let block = item.blocks.first else { return nil }
            let geometry = translationLayoutGeometry(for: block, in: size)
            return OCRTranslationDebugItem(
                block: block,
                sourceRect: geometry.sourceRect,
                allowedBounds: geometry.allowedBounds,
                layoutRect: item.rect
            )
        }
    }

    private func limitedTranslationFallbackBounds(around textRect: CGRect, within imageBounds: CGRect) -> CGRect {
        guard !imageBounds.isNull, imageBounds.width > 0, imageBounds.height > 0 else {
            return textRect
        }
        let maximumWidth = min(textRect.width * 2.5, imageBounds.width * 0.55)
        let maximumHeight = min(textRect.height * 3.5, imageBounds.height * 0.45)
        let bounds = CGRect(
            x: textRect.midX - maximumWidth / 2,
            y: textRect.midY - maximumHeight / 2,
            width: maximumWidth,
            height: maximumHeight
        ).intersection(imageBounds)
        return bounds.isNull || bounds.width <= 0 || bounds.height <= 0 ? textRect : bounds
    }

    // MARK: - 布局缓存键（审查 #7）

    private func translationLayoutCacheKey(in size: CGSize) -> TranslationLayoutStore.Key {
        TranslationLayoutStore.Key(
            scope: "translation",
            content: layoutContentFingerprint(visibleTranslationBlocks),
            width: size.width,
            height: size.height,
            image: layoutImagePixelToken,
            style: layoutStyleToken
        )
    }

    private func ocrLayoutCacheKey(in size: CGSize) -> TranslationLayoutStore.Key {
        TranslationLayoutStore.Key(
            scope: "ocr-magnification",
            content: layoutContentFingerprint(ocrTextBlocks),
            width: size.width,
            height: size.height,
            image: layoutImagePixelToken,
            style: layoutStyleToken
        )
    }

    /// 排版输入指纹。只组合真正影响布局的 block 字段，O(n) 且不触碰 CoreText。
    /// `Hasher` 在进程内稳定，用于缓存相等性判断足够。
    private func layoutContentFingerprint(_ blocks: [TextBlock]) -> String {
        var hasher = Hasher()
        hasher.combine(blocks.count)
        for block in blocks {
            hasher.combine(block.id)
            hasher.combine(block.text)
            hasher.combine(block.translation ?? "")
            hasher.combine(block.translationLines)
            hasher.combine(block.textOrientation)
            hasher.combine(block.layoutRole)
            hasher.combine(block.translationContentRole)
            hasher.combine(block.boundingBox)
            hasher.combine(block.bubbleBox)
            hasher.combine(block.bubblePolygon)
            hasher.combine(block.layoutSafeRegion)
            hasher.combine(block.estimatedFontScale)
            hasher.combine(block.confidence)
            hasher.combine(block.isFiltered)
        }
        return String(hasher.finalize())
    }

    private var layoutImagePixelToken: String {
        if let cgImage = uiImage?.cgImage {
            return "\(cgImage.width)x\(cgImage.height)"
        }
        if let uiImage {
            return "\(Int(uiImage.size.width * uiImage.scale))x\(Int(uiImage.size.height * uiImage.scale))"
        }
        return "none"
    }

    private var layoutStyleToken: String {
        [
            "layout-v\(TranslationLayoutStore.layoutRevision)",
            imageFitMode.rawValue,
            targetLanguage,
            isRightToLeftReading ? "rtl" : "ltr",
            (comic?.prefersInPlaceTranslation ?? false) ? "in-place" : "overlay",
            String(format: "%.4f", ocrTextScale),
            String(format: "%.4f", ocrSafeAreaInset),
            String(format: "%.5f", ocrMinimumTextHeight),
            String(format: "%.4f", normalizedOCRScale),
            String(format: "%.4f", uniformOCRFontSize),
            String(format: "%.2f", measuredTextTranslationFontSize),
            String(format: "%.2f", comic?.minimumReadableTranslationFontSize ?? ComicBook.defaultMinimumReadableTranslationFontSize)
        ].joined(separator: "|")
    }

    private func translationLayoutItems(in size: CGSize) -> [TranslationLayoutItem] {
        layoutStore.translationItems(for: translationLayoutCacheKey(in: size)) {
            computeTranslationLayoutItems(in: size)
        }
    }

    private func computeTranslationLayoutItems(in size: CGSize) -> [TranslationLayoutItem] {
        let initialItems = visibleTranslationBlocks.map { translationLayoutItem(for: $0, in: size) }
        var occupiedRects: [CGRect] = []
        var items: [TranslationLayoutItem] = []
        let transform = ocrDisplayTransform(in: size)

        for item in initialItems {
            let original = item.rect
            let sourceRect = item.blocks.reduce(CGRect.null) { $0.union($1.boundingBox) }
            let mappedSourceRect = OCRCoordinateMapper.displayRect(
                forNormalizedPageRect: sourceRect,
                using: transform
            )
            let boundedMovement = item.allowedBounds.intersection(transform.imageRect)
            let movementBounds = boundedMovement.isNull || boundedMovement.width <= 0 || boundedMovement.height <= 0
                ? transform.imageRect
                : boundedMovement

            // A detected physical bubble is the placement boundary itself: moving
            // its text to another "free" slot detaches the translation from the
            // balloon. Only measured-text cards participate in global collision
            // avoidance.
            let presentationRect: CGRect
            if item.surfaceStyle == .detectedBubble {
                presentationRect = original
            } else {
                presentationRect = OCRBubbleLayoutEngine.nonOverlappingRect(
                    original,
                    anchor: CGPoint(x: mappedSourceRect.midX, y: mappedSourceRect.midY),
                    occupiedRects: occupiedRects,
                    bounds: movementBounds,
                    margin: 0
                )
            }
            let presentationSurfaceRect = OCRBubbleLayoutEngine.presentationSurfaceRect(
                surfaceStyle: item.surfaceStyle,
                originalSurfaceRect: item.surfaceRect,
                originalTextRect: original,
                presentationTextRect: presentationRect
            )
            let layoutStatus = item.layoutStatus

            // Measured cards occupy their translated card. Physical balloons
            // occupy their actual surface so later fallback cards do not get
            // packed on top of an already translated speech balloon.
            let occupied = item.surfaceStyle == .detectedBubble
                ? presentationSurfaceRect
                : presentationRect
            occupiedRects.append(occupied.insetBy(dx: -4, dy: -4))
            items.append(TranslationLayoutItem(
                blocks: item.blocks,
                rect: presentationRect,
                surfaceRect: presentationSurfaceRect,
                surfacePolygon: item.surfacePolygon,
                allowedBounds: item.allowedBounds,
                fontSize: item.fontSize,
                contentPadding: item.contentPadding,
                displayText: item.displayText,
                textOrientation: item.textOrientation,
                layoutRole: item.layoutRole,
                contentRole: item.contentRole,
                displayMode: item.displayMode,
                surfaceStyle: item.surfaceStyle,
                layoutStatus: layoutStatus
            ))
        }
        return items
    }

    private func ocrBubbleRect(for block: TextBlock, in size: CGSize) -> CGRect {
        let rectScale = 1 + (ocrTextSizeFactor - 1) * 0.28
        let original = overlayRect(for: block, in: size, scaleMultiplier: rectScale)
        let safeMargin: CGFloat = 12
        let imageBounds = ocrDisplayTransform(in: size).imageRect
        let maxWidth = max(44, imageBounds.width - safeMargin * 2)
        let width = min(max(original.width, 72), maxWidth)
        let characterCount = max(block.text.count, 1)
        let charactersPerLine = max(Int(width / max(uniformOCRFontSize * 0.72, 1)), 1)
        let lineCount = max(1, Int(ceil(Double(characterCount) / Double(charactersPerLine))))
        let height = min(
            max(CGFloat(lineCount) * uniformOCRFontSize * 1.3 + 8, 34),
            min(140, max(imageBounds.height - safeMargin * 2, 34))
        )
        return OCRBubbleLayoutEngine.clamped(
            CGRect(
                x: original.midX - width / 2,
                y: original.midY - height / 2,
                width: width,
                height: height
            ),
            to: imageBounds,
            margin: safeMargin
        )
    }

    private func ocrLayoutItems(in size: CGSize) -> [TranslationLayoutItem] {
        layoutStore.ocrItems(for: ocrLayoutCacheKey(in: size)) {
            computeOCRLayoutItems(in: size)
        }
    }

    private func computeOCRLayoutItems(in size: CGSize) -> [TranslationLayoutItem] {
        var occupiedRects: [CGRect] = []
        var items: [TranslationLayoutItem] = []
        let transform = ocrDisplayTransform(in: size)
        for block in ocrTextBlocks {
            let original = ocrBubbleRect(for: block, in: size)
            let mappedSourceRect = OCRCoordinateMapper.displayRect(
                forNormalizedPageRect: block.boundingBox,
                using: transform
            )
            let rect = OCRBubbleLayoutEngine.nonOverlappingRect(
                original,
                anchor: CGPoint(x: mappedSourceRect.midX, y: mappedSourceRect.midY),
                occupiedRects: occupiedRects,
                bounds: transform.imageRect
            )
            occupiedRects.append(rect.insetBy(dx: -4, dy: -4))
            items.append(TranslationLayoutItem(
                blocks: [block],
                rect: rect,
                surfaceRect: rect,
                surfacePolygon: [],
                allowedBounds: transform.imageRect,
                fontSize: uniformOCRFontSize,
                contentPadding: TranslationLayoutMetrics.contentPadding,
                displayText: nil,
                textOrientation: block.textOrientation,
                layoutRole: block.layoutRole,
                contentRole: block.translationContentRole,
                displayMode: .assistOverlay,
                // OCR 放大本身就是要盖住原文字，属于有意绘制的白底卡片。
                surfaceStyle: .detectedBubble,
                layoutStatus: .fitted
            ))
        }
        return items
    }

    private func loadImage() async {
        let loadID = UUID()
        imageLoadID = loadID
        let pageURL = url
        await MainActor.run {
            cancelLiveTranslationForPage()
            offlineTranslationTask?.cancel()
            offlineTranslationTask = nil
            isOfflineTranslationDisplayed = false
            ocrMagnificationTask?.cancel()
            ocrMagnificationTask = nil
        }
        let maxPixelSize = preferredDecodeMaxPixelSize
        if let cachedImage = ReaderImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
            await MainActor.run {
                guard self.url == pageURL, self.imageLoadID == loadID, self.retainsDecodedImage, !Task.isCancelled else { return }
                isLoadingImage = false
                loadFailed = false
                uiImage = cachedImage
                loadedPageURL = pageURL
                isOfflineTranslationDisplayed = false
                textBlocks.removeAll()
                ocrTextBlocks.removeAll()
                debugRawBlocks.removeAll()
                debugCandidateBlocks.removeAll()
                debugFilteredBlocks.removeAll()
                debugFilteredOutBlocks.removeAll()
                debugLineBlocks.removeAll()
                debugBubbleBlocks.removeAll()
                debugRejectedBlocks.removeAll()
                translationErrorMessage = nil
                recognizedPipelineCache = nil
                recognizedPipelineCacheKey = nil
                scale = 1
                lastScale = 1
                offset = .zero
                lastOffset = .zero
                pendingSingleTapWorkItem?.cancel()
                pendingSingleTapWorkItem = nil
            }
            guard imageLoadID == loadID, !Task.isCancelled, retainsDecodedImage else { return }
            let hasOfflineTranslation = await loadOfflineTranslationIfAvailable()
            guard imageLoadID == loadID, !Task.isCancelled, retainsDecodedImage else { return }
            if isAutoTranslationEnabled, !hasOfflineTranslation {
                await MainActor.run { startTranslation() }
            }
            if isOCRMagnificationVisible {
                await MainActor.run { startOCRMagnification() }
            }
            return
        }

        await MainActor.run {
            isLoadingImage = true
            loadFailed = false
            uiImage = nil
            loadedPageURL = nil
            isOfflineTranslationDisplayed = false
            textBlocks.removeAll()
            ocrTextBlocks.removeAll()
            debugRawBlocks.removeAll()
            debugCandidateBlocks.removeAll()
            debugFilteredBlocks.removeAll()
            debugFilteredOutBlocks.removeAll()
            debugLineBlocks.removeAll()
            debugBubbleBlocks.removeAll()
            debugRejectedBlocks.removeAll()
            translationErrorMessage = nil
            recognizedPipelineCache = nil
            recognizedPipelineCacheKey = nil
            scale = 1
            lastScale = 1
            offset = .zero
            pendingSingleTapWorkItem?.cancel()
            pendingSingleTapWorkItem = nil
        }

        let loadedImage = await ReaderImageCache.shared.loadImage(for: url, maxPixelSize: maxPixelSize)
        await MainActor.run {
            guard self.url == pageURL, self.imageLoadID == loadID, self.retainsDecodedImage, !Task.isCancelled else { return }
            self.uiImage = loadedImage
            self.loadedPageURL = loadedImage == nil ? nil : pageURL
            self.loadFailed = loadedImage == nil
            self.isLoadingImage = false
        }
        guard imageLoadID == loadID, !Task.isCancelled, retainsDecodedImage else { return }
        let hasOfflineTranslation = await loadOfflineTranslationIfAvailable()
        guard imageLoadID == loadID, !Task.isCancelled, retainsDecodedImage else { return }
        if isAutoTranslationEnabled, !hasOfflineTranslation {
            await MainActor.run { startTranslation() }
        }
        if isOCRMagnificationVisible {
            await MainActor.run { startOCRMagnification() }
        }
    }

    /// 先检查运行中的 Set，再回退到 active Set；开关关闭或没有漫画上下文时不读取离线仓库。
    private func loadOfflineTranslationIfAvailable() async -> Bool {
        guard shouldDisplayOfflineTranslation,
              let comic,
              let pageIndex,
              uiImage != nil else {
            return false
        }
        offlineTranslationTask?.cancel()
        let page = ComicPage(index: pageIndex, url: url)
        let pageURL = url
        let target = TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
        let source = comicTranslationSourceLanguage
        let task = Task {
            await OfflineTranslationOverlayProvider.validOverlay(
                comic: comic,
                page: page,
                targetLanguage: target,
                sourceLanguage: source
            )
        }
        offlineTranslationTask = task
        let result = await task.value
        guard !Task.isCancelled,
              self.url == pageURL,
              self.comic?.id == comic.id else {
            return false
        }
        offlineTranslationTask = nil
        switch result {
        case .displayed(let blocks, _):
            textBlocks = blocks
            isOfflineTranslationDisplayed = true
            return true
        case .confirmedNoText:
            // “确认无文字”不是不可用：允许自动实时 OCR 再检查，手动强制翻译仍走原有路径。
            textBlocks.removeAll()
            isOfflineTranslationDisplayed = false
            return false
        case .unavailable:
            isOfflineTranslationDisplayed = false
            return false
        }
    }

    /// scale > 1.05 视为“已放大”。与点击/长按手势的门控阈值保持一致，
    /// 单指拖动只有在放大态才被当作平移消费。
    private var isZoomedIn: Bool {
        ReaderGestureGate.isZoomed(scale: scale)
    }

    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                let updated = min(max(lastScale * value, 1), 5)
                scale = updated
                // 缩小过程中同步收敛位移，避免图片被推出可视区域。
                offset = clampedOffset(offset, scale: updated)
            }
            .onEnded { _ in
                lastScale = scale
                if !ReaderGestureGate.isZoomed(scale: scale) {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                        scale = 1
                        lastScale = 1
                        offset = .zero
                        lastOffset = .zero
                    }
                } else {
                    offset = clampedOffset(offset, scale: scale)
                    lastOffset = offset
                }
            }
    }

    /// 单指平移：只在放大态生效，位移按图片实际显示矩形做边界 clamp，
    /// 保证放大后图片始终铺满自身布局框（不露出空白）。
    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard ReaderGestureGate.isZoomed(scale: scale) else { return }
                offset = clampedOffset(
                    CGSize(
                        width: lastOffset.width + value.translation.width,
                        height: lastOffset.height + value.translation.height
                    ),
                    scale: scale
                )
            }
            .onEnded { _ in
                guard ReaderGestureGate.isZoomed(scale: scale) else { return }
                lastOffset = offset
            }
    }

    /// 未放大时挂一个永不识别的拖拽，避免子视图手势抢占外层翻页拖拽；
    /// 放大后切换为真正的平移手势（子视图手势优先于父级翻页手势）。
    private var gatedPanGesture: AnyGesture<Void> {
        guard isZoomedIn else {
            return AnyGesture(DragGesture(minimumDistance: .infinity).map { _ in () })
        }
        return AnyGesture(panGesture.map { _ in () })
    }

    private func clampedOffset(_ proposed: CGSize, scale currentScale: CGFloat) -> CGSize {
        let container = zoomContentSize
        guard container.width > 1, container.height > 1, currentScale > 1 else { return .zero }
        // 覆盖层与图片共用同一套 scaleEffect/offset，坐标映射仍按 1x 计算；
        // 因此边界由 1x 的图片显示矩形推导。letterbox / original 下图片小于容器，
        // 缩放后未铺满的轴不允许平移。
        let imageRect = ocrDisplayTransform(in: container).imageRect
        let limits = ZoomPanGeometry.panLimits(
            imageRect: imageRect,
            containerSize: container,
            scale: currentScale
        )
        return ZoomPanGeometry.clampedOffset(proposed, limits: limits)
    }

    private var tapPageGesture: some Gesture {
        SpatialTapGesture(count: 1, coordinateSpace: .local)
            .onEnded { value in
                guard isPageTapGestureEnabled else { return }
                guard !ReaderGestureGate.isZoomed(scale: scale) else { return }
                guard Date().timeIntervalSince(lastDoubleTapTime) > 0.28 else { return }

                pendingSingleTapWorkItem?.cancel()
                let tapLocation = value.location
                let workItem = DispatchWorkItem {
                    guard Date().timeIntervalSince(lastDoubleTapTime) > 0.28 else { return }
                    let width = max(viewportWidth, 1)
                    if tapLocation.x < width / 3.0 {
                        onPreviousPage()
                    } else if tapLocation.x > width * 2.0 / 3.0 {
                        onNextPage()
                    }
                }
                pendingSingleTapWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
            }
    }

    private var longPressTranslationGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.55, maximumDistance: 18)
            .onEnded { _ in
                guard isLongPressTranslationEnabled, canTranslate, readerDeviceOnly,
                      !ReaderGestureGate.isZoomed(scale: scale) else { return }
                pendingSingleTapWorkItem?.cancel()
                pendingSingleTapWorkItem = nil
                HapticManager.shared.play(.medium)
                startTranslation(force: true)
            }
    }

    private var uniformOCRFontSize: CGFloat {
        11 + CGFloat(normalizedOCRScale) * 8
    }

    private var measuredTextTranslationFontSize: CGFloat {
        CGFloat(
            ComicBook.clampedMeasuredTextTranslationFontSize(
                comic?.measuredTextTranslationFontSize
                    ?? ComicBook.defaultMeasuredTextTranslationFontSize
            )
        )
    }

    private func preferredTranslationFontSize(
        for block: TextBlock,
        in size: CGSize,
        textRect: CGRect,
        sizingMode: OCRBubbleLayoutEngine.TranslationTextSizingMode? = nil
    ) -> CGFloat {
        let imageRect = ocrDisplayTransform(in: size).imageRect
        // 字号缩放统一由 LayoutEngine 在“确实装不下”时决定，避免 0.98 被重复套用。
        let mode: OCRBubbleLayoutEngine.TranslationTextSizingMode =
            sizingMode
            ?? (OCRBubbleLayoutEngine.usesStandaloneLayout(for: block) ? .standaloneGlyph : .bubble)
        return OCRBubbleLayoutEngine.geometryCappedSourceFontSize(
            for: block,
            imageRect: imageRect,
            textRect: textRect,
            sizingMode: mode
        )
    }

    private var ocrTextSizeFactor: CGFloat {
        0.92 + CGFloat(normalizedOCRScale) * 0.44
    }

    private var normalizedOCRScale: Double {
        if ocrTextScale > 1 {
            return min(max((ocrTextScale - 0.8) / 2.4, 0), 1)
        }
        return min(max(ocrTextScale, 0), 1)
    }

    private func preparedOCRResult(from result: OCRPipelineResult) -> OCRPipelineResult {
        // Recognition now returns the canonical translation-ready result. This method
        // only mirrors that shared result into the debug overlay; it must not regroup
        // or filter blocks a second time.
        if ocrShowDebugBoxes {
            debugRawBlocks = result.rawBlocks
            debugCandidateBlocks = result.resolvedBlocks
            debugFilteredBlocks = result.resolvedBlocks
            debugFilteredOutBlocks = result.rejectedBlocks.filter(\.isFiltered)
            debugLineBlocks = result.lineBlocks
            debugBubbleBlocks = result.bubbleBlocks
            debugRejectedBlocks = result.rejectedBlocks
        } else {
            debugRawBlocks.removeAll()
            debugCandidateBlocks.removeAll()
            debugFilteredBlocks.removeAll()
            debugFilteredOutBlocks.removeAll()
            debugLineBlocks.removeAll()
            debugBubbleBlocks.removeAll()
            debugRejectedBlocks.removeAll()
        }
        return result
    }

    private var preferredDecodeMaxPixelSize: CGFloat {
        imageFitMode == .fitWidth
            ? ReaderImageCache.shared.fitWidthDecodeMaxPixelSize(
                for: url,
                viewportWidthPoints: viewportWidth,
                displayScale: displayScale
            )
            : ReaderImageCache.fitScreenMaxPixelSize
    }

    private func startOCRMagnification() {
        guard isOCREnabled, isOCRMagnificationVisible, !isRecognizingOCR, let image = uiImage else { return }
        isRecognizingOCR = true
        let pageURL = url

        ocrMagnificationTask?.cancel()
        ocrMagnificationTask = Task {
            do {
                let recognizedResult = try await recognizedPipelineResult(for: image)
                let blocks = preparedOCRResult(from: recognizedResult).bubbleBlocks
                await MainActor.run {
                    self.isRecognizingOCR = false
                    // 识别期间翻了页：丢弃旧页结果，并为当前页重新识别
                    guard self.url == pageURL else {
                        if self.isOCRMagnificationVisible {
                            self.startOCRMagnification()
                        }
                        return
                    }
                    self.ocrTextBlocks = blocks
                }
            } catch {
                await MainActor.run {
                    self.isRecognizingOCR = false
                    if self.url == pageURL {
                        self.ocrTextBlocks.removeAll()
                    }
                }
            }
            await MainActor.run {
                self.ocrMagnificationTask = nil
            }
        }
    }
    
    private func startTranslationProgressGeometryPreparation(
        image: UIImage,
        pageURL: URL,
        generation: UUID
    ) {
        translationProgressGeometryTask?.cancel()
        translationProgressGeometryTask = nil
        translationProgressRegions.removeAll()

        guard reportsTranslationActivity,
              aiTranslationBorderProgressEnabled,
              TranslationProgressEffect(rawValue: aiTranslationProgressEffectRaw) == .bubblePulse else {
            return
        }

        translationProgressGeometryTask = Task {
            // The indicator is decorative geometry, not OCR input. Reuse the
            // already-decoded reader image instead of triggering a second
            // high-resolution decode just to draw a thin progress outline.
            guard !Task.isCancelled else { return }
            let analysis = try? await MangaVisionService.shared.analysis(
                comicID: comicID,
                pageIndex: pageIndex,
                pageURL: pageURL,
                image: image
            )
            guard !Task.isCancelled else { return }

            // A physical balloon is preferred. Text regions are a stroke-only
            // fallback when the model cannot provide balloon geometry.
            let regions = analysis.map {
                TranslationProgressRegionPolicy.regions(from: $0)
            } ?? []

            await MainActor.run {
                guard self.translationGeneration == generation,
                      self.url == pageURL,
                      self.isTranslating,
                      self.reportsTranslationActivity,
                      self.aiTranslationBorderProgressEnabled,
                      TranslationProgressEffect(rawValue: self.aiTranslationProgressEffectRaw) == .bubblePulse else {
                    return
                }
                self.translationProgressRegions = regions
                self.translationProgressGeometryTask = nil
            }
        }
    }

    private func beginTranslationActivityIfNeeded() {
        guard reportsTranslationActivity, !didReportTranslationActivity else { return }
        didReportTranslationActivity = true
        onTranslationStateChange(true)
    }

    private func endTranslationActivityIfNeeded() {
        guard didReportTranslationActivity else { return }
        didReportTranslationActivity = false
        onTranslationStateChange(false)
    }

    /// 当前 LocalImageView 失去自动翻译资格（通常意味着用户已经翻到下一页）时，
    /// 必须立即取消本页实时翻译，而不是等视图真正 onDisappear。
    ///
    /// 连续滚动和分页动画都会让上一页视图继续存活一段时间；只依赖 onDisappear 会让
    /// 上一页任务长期占着 Reader 的 activeTranslationCount，从而堵住后续自动翻译。
    private func cancelLiveTranslationForPage() {
        translationTask?.cancel()
        translationTask = nil
        translationProgressGeometryTask?.cancel()
        translationProgressGeometryTask = nil
        translationProgressRegions.removeAll()
        translationGeneration = UUID()

        appleTranslationGeneration = UUID()
        appleTranslationRequests.removeAll()
        appleSourceLanguageCode = nil

        cloudFallbackTask?.cancel()
        cloudFallbackTask = nil
        cloudFallbackGeneration = UUID()

        if isTranslating {
            isTranslating = false
        }
        endTranslationActivityIfNeeded()
    }

    // 触发 AI 流程
    private func startTranslation(force: Bool = false) {
        translationTask?.cancel()
        guard canTranslate, let image = uiImage else { return }
        guard force || !isOfflineTranslationDisplayed else { return }
        if force {
            isOfflineTranslationDisplayed = false
            textBlocks.removeAll()
        }
        let pageURL = url
        let generation = UUID()
        translationGeneration = generation
        // 新一轮翻译开始：让在途 Apple 桥接的旧结果失效，避免旧 generation 写回
        appleTranslationGeneration = UUID()
        appleTranslationRequests = []
        appleSourceLanguageCode = nil
        translationErrorMessage = nil
        // 同一个 LocalImageView 的翻译重启仍然只占一个进行中名额。
        // 旧 task 会因 generation 失效而退出，不能重复 +1。
        if !isTranslating {
            isTranslating = true
        }
        beginTranslationActivityIfNeeded()
        startTranslationProgressGeometryPreparation(
            image: image,
            pageURL: pageURL,
            generation: generation
        )

        translationTask = Task {
            do {
                // 翻译执行路径只由模式 / 低延迟策略决定，调试开关不得参与选择（审查 #5）。
                if (useAppleLowLatency || readerDeviceOnly), aiTranslationMode == .ocr {
                    try await startAppleLowLatencyTranslation(image: image, pageURL: pageURL, generation: generation)
                } else {
                    let request = try makeTranslationPageRequest(image: image)
                    let result = try await AITranslationPageCoordinator.shared.translationResult(for: request)
                    try Task.checkCancellation()
                    await MainActor.run {
                        guard self.translationGeneration == generation, self.url == pageURL else { return }
                        self.textBlocks = result.blocks
                        if !result.isComplete {
                            self.translationErrorMessage = "reader.translationPartial".localized
                        }
                    }
                }
                // Debug 只负责“数据采集 / 渲染”：在真实 pipeline 之外独立抓取中间 blocks，
                // 既不影响调用哪条翻译路径，也不影响生产结果。
                if ocrShowDebugBoxes, aiTranslationMode == .ocr {
                    await captureOCRDebugBlocks(image: image, pageURL: pageURL, generation: generation)
                }
            } catch {
                if !Task.isCancelled {
                    MReaderLog.aiTranslation.error("translation failed reason=\(MReaderLog.describe(error), privacy: .public)")
                    await MainActor.run {
                        guard self.translationGeneration == generation else { return }
                        self.translationErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        HapticManager.shared.play(.error)
                    }
                }
            }
            // 只有仍属于当前页、当前 generation 的任务才有权归还进行中名额。
            // 被翻页/重启淘汰的旧 task 已在取消路径里归还，不能再替新任务 -1。
            await MainActor.run {
                guard self.translationGeneration == generation,
                      self.url == pageURL else { return }
                if self.translationErrorMessage == nil, !Task.isCancelled {
                    HapticManager.shared.play(.success)
                }
                if self.isTranslating {
                    self.isTranslating = false
                }
                self.translationProgressGeometryTask?.cancel()
                self.translationProgressGeometryTask = nil
                self.translationProgressRegions.removeAll()
                self.endTranslationActivityIfNeeded()
                self.translationTask = nil
            }
        }
    }

    /// Apple 原生翻译路径：本地 OCR → 先显示未翻译气泡 → AppleTranslationBridge 批量翻译 → 云端兜底。
    ///
    /// 源语言不由 TranslationSession 猜测：用户手动指定优先，否则用整页文本 + OCR 线索
    /// 由 TranslationSourceResolver 判断；仍无法判断时不创建 `source = nil` 的会话，
    /// 直接交给云端文本模型兜底。
    private func startAppleLowLatencyTranslation(image: UIImage, pageURL: URL, generation: UUID) async throws {
        let recognizedResult = try await recognizedPipelineResult(for: image)
        try Task.checkCancellation()
        let blocks = preparedOCRResult(from: recognizedResult).bubbleBlocks

        let targetCode = TranslationTargetLanguage.migrateLegacyValue(targetLanguage).rawValue
        let decision = TranslationSourceResolver.resolve(
            preference: comicTranslationSourceLanguage,
            blocks: blocks,
            previousStableLanguage: stableSourceLanguage,
            ocrHint: recognizedResult.detectedLanguage
        )
        let bridgeGeneration = UUID()

        if let decision {
            // 只有 automatic 的高可信检测才允许写入 stable language；
            // 手动指定语言不污染 stable（审查 #9）
            if comicTranslationSourceLanguage == .automatic, decision.confidence >= 0.8 {
                persistStableSourceLanguage(decision.languageCode)
            }
            let cacheKey = AppleTranslationPageCache.key(
                pageURL: pageURL,
                sourceLanguage: decision.languageCode,
                targetLanguage: targetCode,
                segmentationRevision: AITranslationPageRequest.ocrGeometryRevision,
                ocrRecognitionMode: OCRRecognitionMode(rawValue: ocrRecognitionModeRaw) ?? .adaptive,
                usesVisualOCRVerification: !readerDeviceOnly && ocrVisualVerificationEnabled,
                isRightToLeft: isRightToLeftReading,
                minimumTextHeight: ocrMinimumTextHeight,
                safeAreaInset: ocrSafeAreaInset
            )
            if let cached = await AppleTranslationPageCache.shared.cachedBlocks(key: cacheKey),
               !cached.isEmpty,
               cached.allSatisfy({ $0.translation?.isEmpty == false }) {
                await MainActor.run {
                    guard self.translationGeneration == generation, self.url == pageURL else { return }
                    self.textBlocks = cached
                    self.appleTranslationRequests = []
                }
                return
            }
            await MainActor.run {
                guard self.translationGeneration == generation, self.url == pageURL else { return }
                self.textBlocks = blocks
                self.appleTranslationRequests = blocks.map { AppleTranslationBlockRequest(id: $0.id, text: $0.text) }
                self.appleTranslationGeneration = bridgeGeneration
                self.appleSourceLanguageCode = decision.languageCode
            }
        } else {
            // 无法可靠判断源语言：不创建 Apple 会话（避免 source=nil 被 Apple 误判），
            // 全部交给云端文本模型兜底。
            await MainActor.run {
                guard self.translationGeneration == generation, self.url == pageURL else { return }
                self.textBlocks = blocks
                self.appleTranslationRequests = []
                self.appleSourceLanguageCode = nil
            }
            await MainActor.run {
                self.cloudFallbackForMissing(
                    blocks.map(\.id),
                    generation: generation,
                    pageURL: pageURL,
                    targetLanguage: targetCode
                )
            }
        }
    }

    /// 这本漫画已稳定识别的原文语言（按 comicID 持久化到 UserDefaults）。
    private var stableSourceLanguage: String? {
        guard let comicID else { return nil }
        let key = "translation_stable_source_\(comicID.uuidString)"
        return UserDefaults.standard.string(forKey: key)
    }

    private func persistStableSourceLanguage(_ code: String) {
        guard let comicID else { return }
        UserDefaults.standard.set(code, forKey: "translation_stable_source_\(comicID.uuidString)")
    }

    private func clearStableSourceLanguage() {
        guard let comicID else { return }
        UserDefaults.standard.removeObject(forKey: "translation_stable_source_\(comicID.uuidString)")
    }

    /// Apple 桥接结果是否仍属于当前代际/页面/目标语言（防止旧结果写回新翻译）。
    private func isAppleBridgeCurrent(
        generation: UUID,
        pageURL: URL,
        targetLanguage: String
    ) -> Bool {
        appleTranslationGeneration == generation
            && self.url == pageURL
            && self.targetLanguage == targetLanguage
    }

    /// Apple 翻译缺失项 → 整页云端 AI 兜底（只翻译缺失的 id）。
    @MainActor
    private func cloudFallbackForMissing(
        _ missingIDs: [UUID],
        generation: UUID,
        pageURL: URL,
        targetLanguage targetCode: String
    ) {
        guard !missingIDs.isEmpty else { return }
        if readerDeviceOnly {
            translationErrorMessage = "reader.translationDeviceUnavailable".localized
            return
        }
        cloudFallbackTask?.cancel()
        let fallbackGeneration = UUID()
        cloudFallbackGeneration = fallbackGeneration
        cloudFallbackTask = Task {
            defer {
                if self.cloudFallbackGeneration == fallbackGeneration {
                    self.cloudFallbackTask = nil
                }
            }
            guard !Task.isCancelled, self.cloudFallbackGeneration == fallbackGeneration else { return }
            let missingBlocks = textBlocks.filter {
                missingIDs.contains($0.id) &&
                ($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard !missingBlocks.isEmpty,
                  let activeConfiguration = AIProviderStore.shared.activeConfiguration() else {
                if !missingBlocks.isEmpty { translationErrorMessage = "reader.translationRoute.unconfigured".localized }
                return
            }
            let requestTarget = TranslationTargetLanguage.migrateLegacyValue(self.targetLanguage)
            let contextScopeID = TranslationContextBuilder.scopeID(comicID: self.comicID, target: requestTarget)
            let inheritedContext = await TranslationContextRegistry.shared.context(
                scopeID: contextScopeID,
                pageIndex: self.pageIndex
            )
            let pageSnapshot = self.textBlocks
            do {
                // 纯文本兜底：用文本模型而不是昂贵的视觉模型（审查 #14）
                let pageResult = try await TranslationRuntimeService.translatePage(
                    blocks: missingBlocks,
                    apiKey: activeConfiguration.apiKey,
                    baseURL: activeConfiguration.baseURL,
                    model: activeConfiguration.textModel,
                    target: requestTarget,
                    promptTemplate: translationStyleInstructions,
                    sourceLanguage: comicTranslationSourceLanguage,
                    previousContext: TranslationContextBuilder.promptContext(
                        previousContext: inheritedContext,
                        pageBlocks: pageSnapshot,
                        requestedIndexes: pageSnapshot.indices.filter { index in
                            missingIDs.contains(pageSnapshot[index].id)
                        }
                    ),
                    modelDescriptor: activeConfiguration.textModelDescriptor
                )
                try Task.checkCancellation()
                guard self.cloudFallbackGeneration == fallbackGeneration else { return }
                await MainActor.run {
                    guard !self.readerDeviceOnly, self.cloudFallbackGeneration == fallbackGeneration,
                          (self.translationGeneration == generation || self.appleTranslationGeneration == generation),
                          self.url == pageURL,
                          self.targetLanguage == targetCode else { return }
                    // 线上 ID 是 b0/b1/...，顺序 = missingBlocks 中的位置
                    for (position, block) in missingBlocks.enumerated() {
                        guard let index = self.textBlocks.firstIndex(where: { $0.id == block.id }),
                              let value = pageResult.translation(for: "b\(position)") else { continue }
                        self.textBlocks[index].translation = value.translation
                        self.textBlocks[index].translationLines = value.translationLines
                    }
                }
                await TranslationContextRegistry.shared.record(
                    scopeID: contextScopeID,
                    pageIndex: self.pageIndex,
                    blocks: self.textBlocks
                )
            } catch {
                if !Task.isCancelled, self.cloudFallbackGeneration == fallbackGeneration {
                    self.translationErrorMessage = "reader.translationPartial".localized
                }
                MReaderLog.aiTranslation.notice("Apple translation cloud fallback failed reason=\(MReaderLog.describe(error), privacy: .public)")
            }
        }
    }

    private func makeTranslationPageRequest(image: UIImage) throws -> AITranslationPageRequest {
        guard let activeConfiguration = AIProviderStore.shared.activeConfiguration() else {
            throw AIProviderStoreError.missingProfile
        }
        return AITranslationPageRequest(
            pageURL: url,
            image: image,
            mode: aiTranslationMode,
            configuration: activeConfiguration,
            target: TranslationTargetLanguage.migrateLegacyValue(targetLanguage),
            translationPromptTemplate: translationStyleInstructions,
            // 自定义模板缺少协议锚点时回退默认模板：坏协议不进请求，也进不了缓存 key。
            visionPromptTemplate: AITranslator.VisionPromptContract.effectiveTemplate(visionTranslationPromptTemplate),
            isRightToLeft: isRightToLeftReading,
            minimumTextHeight: ocrMinimumTextHeight,
            ocrRecognitionMode: OCRRecognitionMode(rawValue: ocrRecognitionModeRaw) ?? .adaptive,
            safeAreaInset: ocrSafeAreaInset,
            usesVisualOCRVerification: !readerDeviceOnly && ocrVisualVerificationEnabled,
            viewportAspect: visionViewportAspect
                ?? max(viewportSize.height / max(viewportSize.width, 1), 1.25),
            sourceLanguagePreference: comicTranslationSourceLanguage,
            previousContext: "",
            comicID: comicID,
            contextScopeID: TranslationContextBuilder.scopeID(
                comicID: comicID,
                target: TranslationTargetLanguage.migrateLegacyValue(targetLanguage)
            ),
            pageIndex: pageIndex
        )
    }

    /// 调试数据采集：只在 `ocrShowDebugBoxes` 打开时额外抓取一次 OCR 中间结果，
    /// 用于渲染 raw / candidate / filtered / bubble 框。
    /// 它不参与翻译 pipeline 选择，也不写回 `textBlocks`，因此调试与生产结果一致。
    private func captureOCRDebugBlocks(image: UIImage, pageURL: URL, generation: UUID) async {
        guard ocrShowDebugBoxes, isOCREnabled else { return }
        guard let recognizedResult = try? await recognizedPipelineResult(for: image) else { return }
        guard !Task.isCancelled else { return }
        await MainActor.run {
            guard self.url == pageURL, self.translationGeneration == generation else { return }
            _ = self.preparedOCRResult(from: recognizedResult)
        }
    }

    private func recognizedPipelineResult(for image: UIImage) async throws -> OCRPipelineResult {
        let activeConfiguration = readerDeviceOnly ? nil : AIProviderStore.shared.activeConfiguration()
        let modelIdentity = "text=\(activeConfiguration?.textModel ?? "none")|text-protocol=\(activeConfiguration?.textModelDescriptor.apiProtocol.rawValue ?? "none")|vision=\(activeConfiguration?.visionModel ?? "none")|vision-protocol=\(activeConfiguration?.visionModelDescriptor.apiProtocol.rawValue ?? "none")"
        let key = "\(url.absoluteString)#ocr-revision=\(JapaneseVerticalOCRService.revision)#geometry=\(AITranslationPageRequest.ocrGeometryRevision)#rtl=\(isRightToLeftReading)#min=\(ocrMinimumTextHeight)#localMode=\(ocrRecognitionModeRaw)#visual=\(ocrVisualVerificationEnabled)#source=\(translationSourceLanguageRaw)#model=\(modelIdentity)"
        if recognizedPipelineCacheKey == key, let recognizedPipelineCache {
            return recognizedPipelineCache
        }
        let options = OCRPreprocessor.Options(
            isRightToLeft: isRightToLeftReading,
            minimumTextHeight: ocrMinimumTextHeight,
            recognitionMode: OCRRecognitionMode(rawValue: ocrRecognitionModeRaw) ?? .adaptive,
            sourceLanguagePreference: comicTranslationSourceLanguage
        )
        let cacheRequest = OCRRecognitionCacheRequest(
            pageURL: url,
            fallbackImage: image,
            options: options,
            comicID: comicID,
            pageIndex: pageIndex
        )
        let localResult = try await OCRRuntimeService.recognize(for: cacheRequest)
        let analysisImage = await OCRPreprocessor.highResolutionImage(
            from: url,
            fallback: image
        ) ?? image
        let analysis = try? await MangaVisionService.shared.analysis(
            comicID: comicID,
            pageIndex: pageIndex,
            pageURL: url,
            image: analysisImage
        )
#if DEBUG
        if ocrShowDebugBoxes, let analysis {
            await MainActor.run {
                self.mangaVisionDebugAnalysis = analysis
            }
        }
#endif

        let candidateBlocks: [TextBlock]
        if ocrVisualVerificationEnabled, let activeConfiguration {
            let reviewBlocks = localResult.resolvedBlocks + localResult.rejectedBlocks
            candidateBlocks = try await TranslationRuntimeService.visualVerifyOCRRegions(
                image: analysisImage,
                blocks: reviewBlocks,
                apiKey: activeConfiguration.apiKey,
                baseURL: activeConfiguration.baseURL,
                model: activeConfiguration.visionModel,
                isRightToLeft: isRightToLeftReading,
                modelDescriptor: activeConfiguration.visionModelDescriptor,
                sourceLanguagePreference: comicTranslationSourceLanguage,
                detectedLanguage: localResult.detectedLanguage,
                visualVerificationEnabled: ocrVisualVerificationEnabled,
                coverageRecoveryRequested: localResult.quality?.isSuspicious == true
                    || !localResult.rejectedBlocks.isEmpty
            )
        } else {
            candidateBlocks = localResult.resolvedBlocks
        }

        let result = MangaVisionOCRTranslationPreparation.prepare(
            baseResult: localResult,
            candidateBlocks: candidateBlocks,
            analysis: analysis,
            safeAreaInset: ocrSafeAreaInset,
            minimumTextHeight: ocrMinimumTextHeight,
            isRightToLeft: isRightToLeftReading
        )
        if let comicID, let pageIndex {
            await OCRRuntimeService.index(
                comicID: comicID,
                pageIndex: pageIndex,
                blocks: result.bubbleBlocks
            )
        }
        await MainActor.run {
            self.recognizedPipelineCacheKey = key
            self.recognizedPipelineCache = result
        }
        return result
    }
}

private struct TranslationLayoutItem: Identifiable {
    let blocks: [TextBlock]
    let rect: CGRect
    /// Background surface. For Manga Vision balloon contours this remains
    /// anchored to the physical balloon while the text can move within it.
    let surfaceRect: CGRect
    let surfacePolygon: [CGPoint]
    /// Region inside which collision avoidance is allowed to move this item.
    let allowedBounds: CGRect
    let fontSize: CGFloat
    /// 与 OCRBubbleLayoutEngine 测量时完全一致的卡片内边距。
    let contentPadding: CGFloat
    /// 译文布局阶段选出的实际排版文本；OCR 放大气泡保持 nil。
    let displayText: String?
    let textOrientation: TextOrientation
    let layoutRole: TranslationLayoutRole
    let contentRole: TranslationContentRole
    let displayMode: TranslationDisplayMode
    /// 有可靠漫画气泡时为 detectedBubble；否则为 measuredText。可靠 contour
    /// 会直接绘制物理气泡形状，其余路径继续使用圆角表面。
    let surfaceStyle: TranslationSurfaceStyle
    let layoutStatus: OCRBubbleLayoutEngine.TranslationLayoutStatus

    var id: UUID { blocks.first?.id ?? Self.emptyBlockIdentity }

    /// 空 blocks 是异常路径；仍必须返回稳定 id，否则 ForEach 每帧都会重建整页视图。
    private static let emptyBlockIdentity = UUID()
}

/// 翻译 / OCR 放大覆盖层的布局缓存层。
///
/// `translationLayoutItems` / `ocrLayoutItems` 内部对每个 block 跑 `nonOverlappingRect`
/// （48 个候选 × 遍历已占用矩形）与多次 CoreText 测量，整体是 O(n²)。它们原本由
/// `body` 直接调用，任何无关 State 变化、动画帧或手势都会重算整页布局（审查 #7）。
///
/// 缓存键只包含真正影响排版的输入：页面内容指纹、覆盖层尺寸、图片像素尺寸、目标语言、
/// 字体与布局样式。命中缓存时直接复用上一次的结果。
private final class TranslationLayoutStore {
    /// 排版算法版本。算法语义变化时必须 +1，避免旧布局被复用。
    static let layoutRevision = 6

    struct Key: Equatable {
        let scope: String
        let content: String
        let width: CGFloat
        let height: CGFloat
        let image: String
        let style: String
    }

    private var translationKey: Key?
    private var translationItems: [TranslationLayoutItem] = []
    private var ocrKey: Key?
    private var ocrItems: [TranslationLayoutItem] = []

    #if DEBUG
    private(set) var translationRecomputeCount = 0
    private(set) var ocrRecomputeCount = 0
    #endif

    func translationItems(for key: Key, build: () -> [TranslationLayoutItem]) -> [TranslationLayoutItem] {
        if translationKey == key { return translationItems }
        let built = build()
        translationKey = key
        translationItems = built
        #if DEBUG
        translationRecomputeCount += 1
        #endif
        return built
    }

    func ocrItems(for key: Key, build: () -> [TranslationLayoutItem]) -> [TranslationLayoutItem] {
        if ocrKey == key { return ocrItems }
        let built = build()
        ocrKey = key
        ocrItems = built
        #if DEBUG
        ocrRecomputeCount += 1
        #endif
        return built
    }
}

private struct OCRTranslationDebugItem: Identifiable {
    let block: TextBlock
    let sourceRect: CGRect
    let allowedBounds: CGRect
    let layoutRect: CGRect

    var id: UUID { block.id }
}

private enum TranslationColorStyle: String, CaseIterable {
    case contrast
    case coolWarm
    case jewel

    var title: String {
        switch self {
        case .contrast: return "ocr.colorStyle.contrast".localized
        case .coolWarm: return "ocr.colorStyle.coolWarm".localized
        case .jewel: return "ocr.colorStyle.jewel".localized
        }
    }

    var palettes: [[Color]] {
        switch self {
        case .contrast:
            return [
                [Color(red: 0.02, green: 0.22, blue: 0.72), Color(red: 0.52, green: 0.05, blue: 0.58)],
                [Color(red: 0.0, green: 0.42, blue: 0.48), Color(red: 0.72, green: 0.16, blue: 0.18)],
                [Color(red: 0.18, green: 0.15, blue: 0.62), Color(red: 0.65, green: 0.22, blue: 0.04)]
            ]
        case .coolWarm:
            return [
                [Color(red: 0.0, green: 0.32, blue: 0.82), Color(red: 0.0, green: 0.62, blue: 0.68)],
                [Color(red: 0.86, green: 0.10, blue: 0.28), Color(red: 0.76, green: 0.34, blue: 0.02)],
                [Color(red: 0.30, green: 0.12, blue: 0.72), Color(red: 0.74, green: 0.12, blue: 0.52)]
            ]
        case .jewel:
            return [
                [Color(red: 0.05, green: 0.30, blue: 0.66), Color(red: 0.36, green: 0.08, blue: 0.54)],
                [Color(red: 0.0, green: 0.46, blue: 0.36), Color(red: 0.64, green: 0.08, blue: 0.18)],
                [Color(red: 0.12, green: 0.20, blue: 0.58), Color(red: 0.58, green: 0.28, blue: 0.0)]
            ]
        }
    }

    var coreTextColor: UIColor {
        switch self {
        case .contrast:
            return UIColor(red: 0.02, green: 0.22, blue: 0.72, alpha: 1)
        case .coolWarm:
            return UIColor(red: 0.0, green: 0.32, blue: 0.82, alpha: 1)
        case .jewel:
            return UIColor(red: 0.05, green: 0.30, blue: 0.66, alpha: 1)
        }
    }
}

nonisolated private struct TranslationBubbleContourShape: Shape {
    let points: [CGPoint]

    func path(in rect: CGRect) -> Path {
        guard let first = points.first else { return Path() }
        var path = Path()
        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }
}

private struct TranslationProgressPulseStroke: View {
    let layoutSize: CGSize
    let contour: [CGPoint]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let progressColor = Color(red: 0.12, green: 0.58, blue: 1.0)

    var body: some View {
        Group {
            if reduceMotion {
                stroke(opacity: 0.56, lineWidth: 1.35)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0 / 12.0)) { context in
                    let duration: TimeInterval = 1.9
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: duration) / duration
                    let pulse = phase <= 0.5 ? phase * 2 : (1 - phase) * 2
                    stroke(
                        opacity: 0.38 + pulse * 0.32,
                        lineWidth: 1.25 + CGFloat(pulse) * 0.40
                    )
                }
            }
        }
        .frame(width: layoutSize.width, height: layoutSize.height)
    }

    @ViewBuilder
    private func stroke(opacity: Double, lineWidth: CGFloat) -> some View {
        if contour.count >= 3 {
            TranslationBubbleContourShape(points: contour)
                .stroke(
                    progressColor.opacity(opacity),
                    style: StrokeStyle(
                        lineWidth: lineWidth,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
                .shadow(
                    color: progressColor.opacity(opacity * 0.32),
                    radius: 1.8
                )
        } else {
            RoundedRectangle(
                cornerRadius: max(min(layoutSize.width, layoutSize.height) * 0.12, 4),
                style: .continuous
            )
            .stroke(
                progressColor.opacity(opacity),
                lineWidth: lineWidth
            )
            .shadow(
                color: progressColor.opacity(opacity * 0.32),
                radius: 1.8
            )
        }
    }
}

private struct TranslationSurfaceRenderer: View {
    let layoutSize: CGSize
    let contour: [CGPoint]
    let surfaceStyle: TranslationSurfaceStyle
    let displayMode: TranslationDisplayMode
    let layoutStatus: OCRBubbleLayoutEngine.TranslationLayoutStatus

    private var usesPhysicalContour: Bool {
        contour.count >= 3 && surfaceStyle == .detectedBubble && displayMode != .annotation
    }

    @ViewBuilder
    var body: some View {
        // There is no expansion interaction anymore, so every translation uses
        // its normal inline surface. Never draw the legacy grey preview card.
        if usesPhysicalContour {
            switch displayMode {
            case .inPlace:
                TranslationBubbleContourShape(points: contour)
                    .fill(Color.white.opacity(0.94))
                    .frame(width: layoutSize.width, height: layoutSize.height)
            case .assistOverlay:
                // Colourful and black-text modes share the exact same physical
                // surface/coordinates. Only the glyph colour differs below.
                TranslationBubbleContourShape(points: contour)
                    .fill(Color.white.opacity(0.94))
                    .frame(width: layoutSize.width, height: layoutSize.height)
            case .annotation:
                EmptyView()
            }
        } else {
            switch displayMode {
            case .inPlace:
                RoundedRectangle(cornerRadius: max(surfaceStyle.cornerRadius * 0.55, 3), style: .continuous)
                    .fill(Color.white.opacity(0.94))
                    .frame(width: layoutSize.width, height: layoutSize.height)
            case .assistOverlay:
                RoundedRectangle(cornerRadius: max(surfaceStyle.cornerRadius * 0.55, 3), style: .continuous)
                    .fill(Color.white.opacity(0.94))
                    .frame(width: layoutSize.width, height: layoutSize.height)
            case .annotation:
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.white.opacity(0.30))
                    }
                    .frame(width: layoutSize.width, height: layoutSize.height)
            }
        }
    }
}

private struct TranslationTextRenderer: View {
    let segments: [String]
    let fontSize: CGFloat
    let layoutSize: CGSize
    let contentPadding: CGFloat
    let style: TranslationColorStyle
    let textOrientation: TextOrientation
    let displayMode: TranslationDisplayMode
    let layoutStatus: OCRBubbleLayoutEngine.TranslationLayoutStatus

    private var fullText: String {
        segments.joined(separator: "\n\n")
    }

    var body: some View {
        // 译文覆盖层始终只是被动绘制，不生成 Button / Sheet。
        CoreTextTranslationView(
            text: fullText,
            fontSize: fontSize,
            color: displayMode == .inPlace ? UIColor.label : style.coreTextColor,
            textOrientation: textOrientation,
            lineSpacing: 2
        )
        .padding(contentPadding)
        .frame(width: layoutSize.width, height: layoutSize.height)
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            if layoutStatus == .needsExpansion {
                Image(systemName: "ellipsis")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(2)
                    .background(.white.opacity(0.9), in: Capsule())
                    .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
    }

    static let palette: [Color] = [
        Color(red: 0.10, green: 0.38, blue: 0.82),
        Color(red: 0.32, green: 0.22, blue: 0.78),
        Color(red: 0.55, green: 0.18, blue: 0.72),
        Color(red: 0.75, green: 0.20, blue: 0.55),
        Color(red: 0.12, green: 0.58, blue: 0.65),
        Color(red: 0.18, green: 0.50, blue: 0.78),
        Color(red: 0.72, green: 0.38, blue: 0.18).opacity(0.7)
    ]
}

private extension UIColor {
    var swiftUIColor: Color { Color(self) }
}

/// Measurement and drawing both use TranslationTypesetter. The renderer no
/// longer has a second line-breaking algorithm that can disagree with layout.
private struct CoreTextTranslationView: UIViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let color: UIColor
    let textOrientation: TextOrientation
    let lineSpacing: CGFloat

    func makeUIView(context: Context) -> TranslationTextUIView {
        TranslationTextUIView()
    }

    func updateUIView(_ uiView: TranslationTextUIView, context: Context) {
        var needsRedraw = false
        uiView.isAccessibilityElement = true
        uiView.accessibilityLabel = text
        uiView.accessibilityTraits = .staticText
        if uiView.text != text {
            uiView.text = text
            needsRedraw = true
        }
        if uiView.fontSize != fontSize {
            uiView.fontSize = fontSize
            needsRedraw = true
        }
        if !uiView.color.isEqual(color) {
            uiView.color = color
            needsRedraw = true
        }
        if uiView.textOrientation != textOrientation {
            uiView.textOrientation = textOrientation
            needsRedraw = true
        }
        if uiView.lineSpacing != lineSpacing {
            uiView.lineSpacing = lineSpacing
            needsRedraw = true
        }
        if needsRedraw {
            uiView.setNeedsDisplay()
        }
    }
}

private final class TranslationTextUIView: UIView {
    var text = ""
    var fontSize: CGFloat = 16
    var color = UIColor.label
    var textOrientation: TextOrientation = .horizontal
    var lineSpacing: CGFloat = 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    override func draw(_ rect: CGRect) {
        guard !text.isEmpty, bounds.width > 0, bounds.height > 0,
              let context = UIGraphicsGetCurrentContext() else { return }
        TranslationTypesetter.draw(
            text: text,
            in: bounds,
            context: context,
            fontSize: fontSize,
            orientation: textOrientation,
            lineSpacing: lineSpacing,
            color: color
        )
    }
}

private struct AppleIntelligenceGlowBorder: View {
    let cornerRadius: CGFloat
    let lineWidth: CGFloat
    let blurRadius: CGFloat
    let animationDuration: TimeInterval
    let colors: [Color]

    var body: some View {
        // Restore the original layered marquee appearance that existed before
        // ff1c87a4. The later three-stroke approximation was cheaper, but its
        // thicker bands changed the visual character substantially.
        TimelineView(.animation) { context in
            let duration = max(animationDuration, 0.1)
            let phase = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: duration) / duration
            GeometryReader { proxy in
                let bandWidth = max(lineWidth, 1)
                let screenCornerRadius = adaptiveScreenCornerRadius(for: proxy.size)
                let outerCornerRadius = (screenCornerRadius > 0 ? screenCornerRadius : cornerRadius) + 5
                let layerCount = 36
                let layerWidth = bandWidth / CGFloat(layerCount)
                let outwardExpansion = max(layerWidth * 1.5, 1)
                let drawingSize = CGSize(
                    width: proxy.size.width + outwardExpansion * 2,
                    height: proxy.size.height + outwardExpansion * 2
                )

                ZStack {
                    ForEach(0..<layerCount, id: \.self) { index in
                        let progress = CGFloat(index) / CGFloat(max(layerCount - 1, 1))
                        let opacity = 1.0 - Double(progress) * 0.94
                        RoundedRectangle(
                            cornerRadius: max(outerCornerRadius - CGFloat(index) * layerWidth, 0),
                            style: .continuous
                        )
                        .inset(by: outwardExpansion + CGFloat(index) * layerWidth)
                        .strokeBorder(
                            flowingGradient(phase: phase + Double(index) * 0.004),
                            lineWidth: max(layerWidth + 0.12, 0.55),
                            antialiased: true
                        )
                        .opacity(opacity)
                    }

                    RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous)
                        .inset(by: outwardExpansion)
                        .strokeBorder(
                            flowingGradient(phase: phase),
                            lineWidth: max(layerWidth * 2.2, 1.2),
                            antialiased: true
                        )
                        .opacity(1)
                        .brightness(0.16)
                }
                .frame(width: drawingSize.width, height: drawingSize.height)
                .offset(x: -outwardExpansion, y: -outwardExpansion)
            }
            .drawingGroup()
        }
    }

    private func flowingGradient(phase: Double) -> AngularGradient {
        let palette = colors.isEmpty ? TranslationTextRenderer.palette : colors
        let normalizedPhase = phase.truncatingRemainder(dividingBy: 1)
        let gradientColors = palette + palette.prefix(2)
        return AngularGradient(
            colors: gradientColors,
            center: .center,
            angle: .degrees(normalizedPhase * 360)
        )
    }

    private func adaptiveScreenCornerRadius(for size: CGSize) -> CGFloat {
        let modelIdentifier = Self.deviceModelIdentifier
        if UIDevice.current.userInterfaceIdiom == .pad {
            if let exactRadius = Self.iPadCornerRadiusByIdentifier[modelIdentifier] {
                return exactRadius
            }
            let screen = Self.normalizedScreenSize(for: size)
            if screen.minSide >= 740 && screen.minSide <= 770 && screen.maxSide >= 1000 && screen.maxSide <= 1040 {
                return 22
            }
            return min(max(min(size.width, size.height) * 0.035, 20), 30)
        }
        if Self.squareScreenIPhoneIdentifiers.contains(modelIdentifier) {
            return 0
        }
        if let exactRadius = Self.iPhoneCornerRadiusByIdentifier[modelIdentifier] {
            return exactRadius
        }
        let screen = Self.normalizedScreenSize(for: size)
        if screen.minSide >= 400 && screen.minSide <= 405 && screen.maxSide >= 870 && screen.maxSide <= 878 {
            return 62
        }
        if screen.minSide >= 410 && screen.minSide <= 416 && screen.maxSide >= 890 && screen.maxSide <= 900 {
            return 46
        }
        let shortSide = min(size.width, size.height)
        guard shortSide > 0 else { return cornerRadius }
        switch shortSide {
        case ..<380:
            return 39
        case ..<395:
            return 47
        case ..<430:
            return 55
        default:
            return 62
        }
    }

    private static func normalizedScreenSize(for size: CGSize) -> (minSide: CGFloat, maxSide: CGFloat) {
        let width = min(size.width, size.height)
        let height = max(size.width, size.height)
        return (width, height)
    }

    private static let deviceModelIdentifier: String = {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) { machinePointer in
                String(cString: machinePointer)
            }
        }
    }()

    private static let squareScreenIPhoneIdentifiers: Set<String> = [
        "iPhone10,1", "iPhone10,4",
        "iPhone12,8",
        "iPhone14,6"
    ]

    private static let iPhoneCornerRadiusByIdentifier: [String: CGFloat] = [
        "iPhone10,3": 39,
        "iPhone10,6": 39,
        "iPhone11,2": 39,
        "iPhone11,4": 41,
        "iPhone11,6": 41,
        "iPhone11,8": 39,
        "iPhone12,1": 46,
        "iPhone12,3": 39,
        "iPhone12,5": 41,
        "iPhone13,1": 44,
        "iPhone13,2": 47,
        "iPhone13,3": 47,
        "iPhone13,4": 53,
        "iPhone14,2": 55,
        "iPhone14,3": 55,
        "iPhone14,4": 44,
        "iPhone14,5": 47,
        "iPhone14,7": 47,
        "iPhone14,8": 53,
        "iPhone15,2": 55,
        "iPhone15,3": 55,
        "iPhone15,4": 55,
        "iPhone15,5": 55,
        "iPhone16,1": 55,
        "iPhone16,2": 55,
        "iPhone17,1": 62,
        "iPhone17,2": 66,
        "iPhone17,3": 62,
        "iPhone17,4": 62,
        "iPhone17,5": 62,
        "iPhone18,1": 62,
        "iPhone18,2": 62,
        "iPhone18,3": 58,
        "iPhone18,4": 58
    ]

    private static let iPadCornerRadiusByIdentifier: [String: CGFloat] = [
        "iPad14,1": 22,
        "iPad14,2": 22,
        "iPad16,1": 22,
        "iPad16,2": 22
    ]
}


import Foundation
import UIKit

/// 仅在 UI 测试通过 launch argument 请求时创建的本地 Reader fixture。
///
/// CI 不依赖开发机上的书库或 NAS：fixture 放在临时目录中，并通过普通安全范围
/// bookmark 交给既有 ComicManager 页面加载路径，Reader 本身仍走真实的加载、手势
/// 和保存生命周期。没有该 launch argument 时不会创建文件，也不会改变正常书架。
@MainActor
enum ReaderUITestFixture {
    static let launchArgument = "-mreader-ui-testing"

    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    static func makeComic(force: Bool = false) -> ComicBook? {
        guard force || isEnabled else { return nil }

        let arguments = ProcessInfo.processInfo.arguments
        let longStrip = arguments.contains("-mreader-ui-testing-long-strip")
        let mode: ReadingMode
        if longStrip || arguments.contains("-mreader-ui-testing-scroll") {
            mode = .continuousScroll
        } else if arguments.contains("-mreader-ui-testing-vertical") {
            mode = .verticalPage
        } else if arguments.contains("-mreader-ui-testing-double") {
            mode = .doublePage
        } else {
            mode = .horizontalPage
        }
        let direction: ReadingDirection = arguments.contains("-mreader-ui-testing-rtl") ? .rightToLeft : .leftToRight
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(longStrip ? "MReaderUITestLongStrip" : "MReaderUITestReader", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let colors: [UIColor] = [
                .systemIndigo,
                .systemTeal,
                .systemOrange,
                .systemPurple,
                .systemGreen
            ]
            for (index, color) in colors.enumerated() {
                let pageURL = root.appendingPathComponent(String(format: "%02d.png", index + 1))
                if !FileManager.default.fileExists(atPath: pageURL.path) {
                    try (longStrip ? longStripData(index: index) : pageData(color: color)).write(to: pageURL, options: .atomic)
                }
            }
            let bookmarkData = try root.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let firstPage = root.appendingPathComponent("01.png")
            return ComicBook(
                id: UUID(uuidString: "A0D0C0DE-7E57-4D2C-9B2A-7D6F2C2B9E01")!,
                title: longStrip ? "UI Test Long Strip" : "UI Test Reader",
                bookmarkData: bookmarkData,
                totalPages: colors.count,
                coverImagePath: firstPage.path,
                fileSize: 2,
                libraryPath: root.path,
                libraryRelativePath: root.lastPathComponent,
                sourceTypeRaw: ComicSourceType.local.rawValue,
                chapterTypeRaw: ComicManager.ChapterType.folder.rawValue,
                chapterPath: root.path,
                currentPageIndex: 0,
                furthestPageIndex: 0,
                progressUpdatedAt: Date.distantPast,
                metadataUpdatedAt: Date.distantPast,
                hasBeenOpened: true,
                isOCREnabled: true,
                isAITranslationEnabled: true,
                hasInitializedReadingPreset: true,
                readingDirectionRaw: direction.rawValue,
                readingModeRaw: mode.rawValue,
                pageTurnAnimationRaw: mode == .verticalPage ? PageTurnAnimation.curl.rawValue : PageTurnAnimation.slide.rawValue,
                imageFitModeRaw: longStrip ? ImageFitMode.fitWidth.rawValue : ImageFitMode.fitScreen.rawValue
            )
        } catch {
            return nil
        }
    }

    private static func longStripData(index: Int) -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 800, height: 20_000), format: format).pngData { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 800, height: 20_000))
            for (panel, y) in stride(from: 80, to: 19_400, by: 900).enumerated() {
                UIColor(hue: CGFloat((index + panel) % 10)/10, saturation: 0.5, brightness: 0.65, alpha: 1).setFill()
                context.fill(CGRect(x: 30, y: y, width: 740, height: 720))
                UIColor.black.setStroke(); context.cgContext.setLineWidth(4)
                context.cgContext.stroke(CGRect(x: 30, y: y, width: 740, height: 720))
                let bubble = UIBezierPath(ovalIn: CGRect(x: 170, y: y+90, width: 460, height: 280))
                UIColor.white.setFill(); bubble.fill(); bubble.lineWidth = 4; bubble.stroke()
                ("PAGE \(index+1) PANEL \(panel+1)" as NSString).draw(
                    in: CGRect(x: 240, y: y+170, width: 320, height: 100),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28), .foregroundColor: UIColor.black])
            }
        }
    }

    private static func pageData(color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 720, height: 1_080), format: format)
        return renderer.pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 720, height: 1_080))
            UIColor.white.withAlphaComponent(0.86).setFill()
            context.fill(CGRect(x: 90, y: 180, width: 540, height: 720))
        }
    }
}

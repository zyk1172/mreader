import Foundation

/// 本地库与导入入口的运行时边界。
/// ComicManager 保留为兼容 façade，具体调用集中在此处，便于后续继续拆出归档实现。
nonisolated enum LibraryImportService {
    static func importFilesOrFolders(urls: [URL]) async -> [ComicManager.ImportResult] {
        await ComicManager.importFilesOrFolders(urls: urls)
    }

    static func importItem(url: URL, destinationRoot: URL? = nil) async throws -> ComicManager.ImportResult {
        try await Task.detached(priority: .utility) {
            if url.pathExtension.lowercased() == "pdf" {
                return try ComicManager.importPDF(url, destinationRoot: destinationRoot)
            }
            if let result = await ComicManager.importFileOrFolder(url: url, destinationRoot: destinationRoot) {
                return result
            }
            throw ImportError(reason: ComicManager.zipImportFailureReason(for: url))
        }.value
    }

    private struct ImportError: LocalizedError {
        let reason: String

        var errorDescription: String? { reason.isEmpty ? "import.noReadableImages".localized : reason }
    }

    static func scanLocalLibraryHierarchy() -> ComicManager.LibraryScanResult {
        ComicManager.scanLocalLibraryHierarchy()
    }

    static func createSeriesFolder(title: String) -> URL? {
        ComicManager.createSeriesFolder(title: title)
    }

    static func moveComicFile(bookmarkData: Data, to destinationFolder: URL) -> Data? {
        ComicManager.moveComicFile(bookmarkData: bookmarkData, to: destinationFolder)
    }

    static func libraryPathOfMovedFile(oldBookmark: Data, newBookmark: Data) -> String? {
        ComicManager.libraryPathOfMovedFile(oldBookmark: oldBookmark, newBookmark: newBookmark)
    }
}

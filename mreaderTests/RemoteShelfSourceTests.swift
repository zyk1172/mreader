import Foundation
import Testing
@testable import mreader

@MainActor
struct RemoteShelfSourceTests {
    @Test(arguments: [MediaSourceType.komga, .opds])
    func disabledSourceKeepsSeriesMembersAcrossRefreshAndRestart(type: MediaSourceType) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = MediaSource(name: "3D 书库", type: type, baseURL: "https://first.invalid")
        let otherSource = MediaSource(name: "其他书库", type: type, baseURL: "https://second.invalid")
        let series = ComicSeries(title: "3D 漫画")
        let first = remoteComic(bookID: "chapter-1", source: source, seriesID: series.id)
        let second = remoteComic(bookID: "chapter-2", source: source, seriesID: series.id)
        let other = remoteComic(bookID: "chapter-1", source: otherSource, seriesID: series.id)
        let local = ComicBook(title: "本地漫画", bookmarkData: Data(), totalPages: 1)
        let comics = [first, second, other, local]
        try JSONEncoder().encode(comics).write(to: directory.appendingPathComponent("library.json"))
        try JSONEncoder().encode([series]).write(to: directory.appendingPathComponent("series.json"))

        let repository = MediaSourceRepository(directoryURL: directory)
        try await repository.saveSources([source, otherSource])
        let library = ComicLibraryStore(directoryURL: directory, mediaSourceRepository: repository)
        await library.waitUntilLoaded()
        #expect(library.sourceName(for: first) == "3D 书库")
        #expect(library.sourceName(for: other) == "其他书库")
        #expect(library.sourceName(for: local) == nil)

        try await library.setMediaSourceEnabled(id: source.id, isEnabled: false)
        #expect(Set(library.activeComics.map(\.id)) == [other.id, local.id])
        #expect(Set(library.comics.map(\.id)) == Set(comics.map(\.id)))

        // No credentials are installed for these sources, so refresh exercises the
        // disabled and unavailable paths without contacting a server.
        await library.syncKomgaSources()
        await library.syncOPDSSources()
        #expect(Set(library.comics.map(\.id)) == Set(comics.map(\.id)))

        let reopenedRepository = MediaSourceRepository(directoryURL: directory)
        let reopened = ComicLibraryStore(directoryURL: directory, mediaSourceRepository: reopenedRepository)
        await reopened.waitUntilLoaded()
        #expect(Set(reopened.activeComics.map(\.id)) == [other.id, local.id])
        #expect(reopened.series == [series])

        var renamedSource = source
        renamedSource.name = "新名称"
        renamedSource.isEnabled = false
        try await reopenedRepository.updateSource(renamedSource)
        try await reopened.setMediaSourceEnabled(id: source.id, isEnabled: true)
        #expect(reopened.sourceName(for: first) == "新名称")
        #expect(Set(reopened.activeComics.filter { $0.seriesID == series.id }.map(\.id)) == [first.id, second.id, other.id])

        await reopened.syncKomgaSources()
        await reopened.syncOPDSSources()
        #expect(reopened.mediaSyncErrors[type] != nil)
        let chapters = reopened.activeComics.filter { $0.seriesID == series.id }
        #expect(Set(chapters.map(\.id)) == [first.id, second.id, other.id])
        #expect(chapters.first(where: { $0.id == first.id })?.currentPageIndex == 3)
    }

    private func remoteComic(bookID: String, source: MediaSource, seriesID: UUID) -> ComicBook {
        ComicBook(
            title: bookID,
            bookmarkData: Data(),
            totalPages: 12,
            sourceTypeRaw: source.type.rawValue,
            mediaSourceID: source.id,
            komgaBookID: source.type == .komga ? bookID : nil,
            remoteCoverID: source.type == .opds ? bookID : nil,
            seriesID: seriesID,
            currentPageIndex: 3
        )
    }
}

import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import LakeKit

private final class ExporterStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class FileDownloadExporterTests: XCTestCase {
    private func makeSession(
        statusCode: Int,
        payload: Data = Data("downloaded-content".utf8)
    ) -> URLSession {
        ExporterStubURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, payload)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExporterStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override func tearDown() {
        ExporterStubURLProtocol.handler = nil
        super.tearDown()
    }

    func testSanitizedFilenameStripsPathTraversalAndSeparators() {
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("../secret.epub"), "secret.epub")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("a/b/c.pdf"), "c.pdf")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename(".."), "download")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("."), "download")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("   "), "download")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename(".env"), "env")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("foo/.hidden.txt"), "hidden.txt")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("foo/..txt"), "txt")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("book.epub/"), "book.epub")
        XCTAssertEqual(TemporaryDownloadedFileDocument.sanitizedFilename("bar\0baz.txt"), "bar-baz.txt")
        XCTAssertFalse(TemporaryDownloadedFileDocument.sanitizedFilename("foo\\bar:baz.txt").contains("/"))
    }

    func testPrepareRejectsHTTP4xxAnd5xxStatusCodes() async throws {
        for status in [404, 500, 503] {
            let session = makeSession(statusCode: status, payload: Data("<html>error</html>".utf8))
            defer { session.invalidateAndCancel() }
            let request = FileDownloadExportRequest(
                url: URL(string: "https://exporter.test/file-\(status).epub")!,
                defaultFilename: "book.epub",
                contentType: .data
            )
            do {
                _ = try await TemporaryDownloadedFileDocument.prepare(for: request, session: session)
                XCTFail("Expected HTTP \(status) to throw")
            } catch let error as FileDownloadExporterError {
                XCTAssertEqual(error, .invalidHTTPStatus(status))
            }
        }
    }

    func testPrepareConfinesTraversalFilenameToWorkingDirectoryAndPreservesSiblingFiles() async throws {
        let sentinelName = "LakeKitTraversalSentinel-\(UUID().uuidString).txt"
        let sentinelURL = FileManager.default.temporaryDirectory.appendingPathComponent(sentinelName)
        let sentinelData = Data("do-not-delete".utf8)
        try sentinelData.write(to: sentinelURL)
        defer { try? FileManager.default.removeItem(at: sentinelURL) }

        let session = makeSession(statusCode: 200, payload: Data("safe-payload".utf8))
        defer { session.invalidateAndCancel() }

        let request = FileDownloadExportRequest(
            url: URL(string: "https://exporter.test/book.epub")!,
            defaultFilename: "../\(sentinelName)",
            contentType: .data
        )
        let document = try await TemporaryDownloadedFileDocument.prepare(for: request, session: session)

        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinelData)
        XCTAssertEqual(try Data(contentsOf: document.fileURL), Data("safe-payload".utf8))
        XCTAssertNotEqual(document.fileURL.standardizedFileURL, sentinelURL.standardizedFileURL)
        XCTAssertTrue(document.fileURL.deletingLastPathComponent().lastPathComponent.hasPrefix("FileDownloadExporter-"))
    }

    func testPrepareHandlesFilenameWithNestedSlashes() async throws {
        let session = makeSession(statusCode: 200, payload: Data("epub-bytes".utf8))
        defer { session.invalidateAndCancel() }

        let request = FileDownloadExportRequest(
            url: URL(string: "https://exporter.test/nested.epub")!,
            defaultFilename: "Author / Volume 1.epub",
            contentType: .data
        )
        let document = try await TemporaryDownloadedFileDocument.prepare(for: request, session: session)

        XCTAssertEqual(document.fileURL.lastPathComponent, "Volume 1.epub")
        XCTAssertEqual(try Data(contentsOf: document.fileURL), Data("epub-bytes".utf8))
    }

    func testFileNameSanitizerTrimsDotsAndWhitespaceAndBoundsUTF8Bytes() throws {
        XCTAssertEqual(FileNameSanitizer.sanitizedBaseName(".   .", fallback: "Archive"), "Archive")
        XCTAssertEqual(FileNameSanitizer.sanitizedBaseName("  . . \n . ", fallback: "Fallback"), "Fallback")

        let longJapaneseTitle = String(repeating: "日本語", count: 40) // 120 chars, 360 UTF-8 bytes
        let sanitized = FileNameSanitizer.sanitizedBaseName(longJapaneseTitle, fallback: "Archive")
        XCTAssertLessThanOrEqual(sanitized.utf8.count, 180)
        XCTAssertFalse(sanitized.isEmpty)

        let archive = ZIPArchive(title: longJapaneseTitle, content: Data("zip-bytes".utf8))
        let fileURL = try archive.writeTransferFile()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("zip-bytes".utf8))
        XCTAssertLessThanOrEqual(fileURL.lastPathComponent.utf8.count, 255)

        let emojiTitle = String(repeating: "🇯🇵", count: 50)
        let sanitizedEmoji = FileNameSanitizer.sanitizedBaseName(emojiTitle, fallback: "Archive")
        XCTAssertLessThanOrEqual(sanitizedEmoji.utf8.count, 180)
        XCTAssertTrue(sanitizedEmoji.allSatisfy { $0 == "🇯🇵" })
    }
}

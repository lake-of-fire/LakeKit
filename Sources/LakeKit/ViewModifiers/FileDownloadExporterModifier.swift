import SwiftUI
import UniformTypeIdentifiers

enum FileDownloadExporterError: LocalizedError, Equatable {
    case unsupported
    case invalidHTTPStatus(Int)

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return "Reading downloaded export files is not supported."
        case .invalidHTTPStatus(let statusCode):
            return "Server returned HTTP status \(statusCode)."
        }
    }
}

public struct FileDownloadExportRequest: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let url: URL
    public let defaultFilename: String
    public let contentType: UTType
    
    public init(url: URL, defaultFilename: String, contentType: UTType) {
        self.url = url
        self.defaultFilename = defaultFilename
        self.contentType = contentType
    }
}

public struct FileDownloadExporterModifier: ViewModifier {
    @Binding private var request: FileDownloadExportRequest?
    private let progressTitle: LocalizedStringKey
    private let cancelButtonTitle: LocalizedStringKey
    private let errorTitle: LocalizedStringKey
    private let onCompletion: (() -> Void)?
    
    public init(
        request: Binding<FileDownloadExportRequest?>,
        progressTitle: LocalizedStringKey,
        cancelButtonTitle: LocalizedStringKey,
        errorTitle: LocalizedStringKey,
        onCompletion: (() -> Void)?
    ) {
        self._request = request
        self.progressTitle = progressTitle
        self.cancelButtonTitle = cancelButtonTitle
        self.errorTitle = errorTitle
        self.onCompletion = onCompletion
    }
    
    public func body(content: Content) -> some View {
        content
            .sheet(item: $request) { item in
                FileDownloadExporterSheet(
                    request: item,
                    progressTitle: progressTitle,
                    cancelButtonTitle: cancelButtonTitle,
                    errorTitle: errorTitle
                ) {
                    guard request?.id == item.id else { return }
                    request = nil
                    onCompletion?()
                }
            }
    }
}

public extension View {
    func fileDownloadExporter(
        request: Binding<FileDownloadExportRequest?>,
        progressTitle: LocalizedStringKey = "Preparing file…",
        cancelButtonTitle: LocalizedStringKey = "Cancel",
        errorTitle: LocalizedStringKey = "Unable to Save File",
        onCompletion: (() -> Void)? = nil
    ) -> some View {
        modifier(
            FileDownloadExporterModifier(
                request: request,
                progressTitle: progressTitle,
                cancelButtonTitle: cancelButtonTitle,
                errorTitle: errorTitle,
                onCompletion: onCompletion
            )
        )
    }
}

private struct FileDownloadExporterSheet: View {
    let request: FileDownloadExportRequest
    let progressTitle: LocalizedStringKey
    let cancelButtonTitle: LocalizedStringKey
    let errorTitle: LocalizedStringKey
    let onDismiss: () -> Void
    
    @State private var exporterDocument: TemporaryDownloadedFileDocument?
    @State private var downloadTask: Task<Void, Never>?
    @State private var isFileExporterPresented = false
    @State private var errorMessage: String?
    @State private var didComplete = false
    
    var body: some View {
        VStack(spacing: 16) {
            if let errorMessage {
                Label(errorTitle, systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(errorMessage)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                Button(cancelButtonTitle) {
                    finishAndDismiss()
                }
            } else {
                ProgressView(progressTitle)
                    .controlSize(.small)
                Button(cancelButtonTitle) {
                    cancelAndDismiss()
                }
            }
        }
        .padding(24)
        .modifier {
#if os(iOS)
            if #available(iOS 16, *) {
                $0.presentationDetents([.fraction(0.25)])
            } else {
                $0
            }
#elseif os(macOS)
            $0.frame(minWidth: 280, idealWidth: 320, minHeight: 130)
#else
            $0
#endif
        }
        .interactiveDismissDisabled(true)
        .onAppear(perform: startDownloadIfNeeded)
        .onDisappear(perform: cleanupIfNeeded)
        .background(exporterBridge)
    }
    
    @ViewBuilder
    private var exporterBridge: some View {
        if let document = exporterDocument {
            Color.clear
                .fileExporter(
                    isPresented: $isFileExporterPresented,
                    document: document,
                    contentType: request.contentType,
                    defaultFilename: TemporaryDownloadedFileDocument.sanitizedFilename(request.defaultFilename)
                ) { _ in
                    finishAndDismiss()
                }
                .onChange(of: isFileExporterPresented) { presented in
                    if !presented {
                        finishAndDismiss()
                    }
                }
        }
    }
    
    private func startDownloadIfNeeded() {
        guard downloadTask == nil, exporterDocument == nil else { return }
        errorMessage = nil
        let request = self.request
        downloadTask = Task(priority: .userInitiated) {
            do {
                let document = try await TemporaryDownloadedFileDocument.prepare(for: request)
                if Task.isCancelled {
                    throw CancellationError()
                }
                await MainActor.run {
                    if Task.isCancelled || didComplete {
                            return
                    }
                    exporterDocument = document
                    isFileExporterPresented = true
                }
            } catch is CancellationError {
                // No-op, cancellation handled elsewhere.
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled, !didComplete else { return }
                    errorMessage = error.localizedDescription
                }
            }
            await MainActor.run {
                downloadTask = nil
            }
        }
    }
    
    private func cancelAndDismiss() {
        downloadTask?.cancel()
        finishAndDismiss()
    }
    
    private func finishAndDismiss() {
        guard !didComplete else { return }
        didComplete = true
        cleanupIfNeeded()
        onDismiss()
    }
    
    private func cleanupIfNeeded() {
        downloadTask?.cancel()
        downloadTask = nil
        exporterDocument = nil
    }
}

struct TemporaryDownloadedFileDocument: FileDocument, Sendable {
    static var readableContentTypes: [UTType] { [] }
    static var writableContentTypes: [UTType] { [.data] }
    
    // SwiftUI can retain a copy for writing after it clears isPresented.
    // Keep the download alive until the last document copy is released.
    private final class Directory: Sendable {
        let url: URL
        init(url: URL) { self.url = url }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    let fileURL: URL
    private let directory: Directory
    
    private init(fileURL: URL, directory: Directory) {
        self.fileURL = fileURL
        self.directory = directory
    }
    
    init(configuration: ReadConfiguration) throws {
        throw FileDownloadExporterError.unsupported
    }
    
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try withExtendedLifetime(directory) { try FileWrapper(url: fileURL, options: .immediate) }
    }

    static func sanitizedFilename(_ rawFilename: String, fallback: String = "download") -> String {
        let trimmed = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        let leaf = (components.last.map(String.init) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let nsLeaf = leaf as NSString
        let rawExtension = nsLeaf.pathExtension
        let rawStem = rawExtension.isEmpty ? leaf : nsLeaf.deletingPathExtension

        let safeExtension = rawExtension
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
            .prefix(20)
        let extString = String(String.UnicodeScalarView(safeExtension))
        let safeStem = FileNameSanitizer.sanitizedBaseName(rawStem, fallback: fallback)

        return extString.isEmpty ? safeStem : "\(safeStem).\(extString)"
    }
    
    static func prepare(
        for request: FileDownloadExportRequest,
        session: URLSession = .shared
    ) async throws -> TemporaryDownloadedFileDocument {
        let (temporaryURL, response) = try await session.download(from: request.url)
        var didMoveTemporaryFile = false
        defer {
            if !didMoveTemporaryFile {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }
        if let httpResponse = response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            throw FileDownloadExporterError.invalidHTTPStatus(httpResponse.statusCode)
        }
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileDownloadExporter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let directory = Directory(url: workingDirectory)
        let destinationURL = workingDirectory.appendingPathComponent(sanitizedFilename(request.defaultFilename), isDirectory: false)
        try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
        didMoveTemporaryFile = true
        return TemporaryDownloadedFileDocument(fileURL: destinationURL, directory: directory)
    }
}

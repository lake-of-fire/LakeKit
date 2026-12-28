import SwiftUI
import Logging
import Puppy
import OSLog
import ZIPFoundation

fileprivate let loggerSubsystemIdentifier = "io.manabi.ManabiReader"

fileprivate extension Logging.Logger.Level {
    func toPuppyLogLevel() -> LogLevel {
        switch self {
        case .trace:
            return .trace
        case .debug:
            return .debug
        case .info:
            return .info
        case .notice:
            return .notice
        case .warning:
            return .warning
        case .error:
            return .error
        case .critical:
            return .critical
        }
    }
}

fileprivate final class MutablePuppySink: @unchecked Sendable {
    private var puppy: Puppy
    private let lock = NSLock()

    init(puppy: Puppy) {
        self.puppy = puppy
    }

    func add(_ logger: any Loggerable) {
        lock.lock()
        puppy.add(logger)
        lock.unlock()
    }

    func log(
        level: Logging.Logger.Level,
        message: Logging.Logger.Message,
        metadata: Logging.Logger.Metadata,
        source: String,
        file: String,
        function: String,
        line: UInt,
        label: String
    ) {
        let metadataString = metadata.isEmpty ? "" : "\(metadata)"
        let swiftLogInfo = ["label": label, "source": source, "metadata": metadataString]
        lock.lock()
        puppy.logMessage(
            level.toPuppyLogLevel(),
            message: "\(message)",
            tag: "swiftlog",
            function: function,
            file: file,
            line: line,
            swiftLogInfo: swiftLogInfo
        )
        lock.unlock()
    }
}

fileprivate struct MutablePuppyLogHandler: LogHandler {
    var logLevel: Logging.Logger.Level = .info
    var metadata: Logging.Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    private let label: String
    private let puppySink: MutablePuppySink

    init(label: String, puppySink: MutablePuppySink) {
        self.label = label
        self.puppySink = puppySink
    }

    func log(
        level: Logging.Logger.Level,
        message: Logging.Logger.Message,
        metadata: Logging.Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        let mergedMetadata = mergedMetadata(metadata)
        puppySink.log(
            level: level,
            message: message,
            metadata: mergedMetadata,
            source: source,
            file: file,
            function: function,
            line: line,
            label: label
        )
    }

    private func mergedMetadata(_ metadata: Logging.Logger.Metadata?) -> Logging.Logger.Metadata {
        guard let metadata else { return self.metadata }
        return self.metadata.merging(metadata, uniquingKeysWith: { _, new in new })
    }
}

public final class Logger: @unchecked Sendable /*: ObservableObject*/ {
    public static let shared = Logger()
    public let logger: Logging.Logger
    private let puppySink: MutablePuppySink
    
    private var fileLogger: FileRotationLogger?
    private static let fileIOQueueKey = DispatchSpecificKey<Void>()
    private static let fileIOQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "LakeKit.Logger.FileIO", qos: .utility)
        queue.setSpecific(key: fileIOQueueKey, value: ())
        return queue
    }()
    
    init() {
        let configured = Self.makeLogger()
        self.logger = configured.logger
        self.puppySink = configured.puppySink
        configureFileLogger()
    }
    
    /// Deletes all log files from the log directory while preserving the
    /// directory and active log file so subsequent writes continue working.
    public func clearLogFiles() {
        do {
            try Self.performFileIO { [self] in
                let url = try Self.logDirectoryURL()
                try Self.clearLogFiles(in: url, fileLogger: fileLogger)
                print("All log files deleted from \(url.path)")
            }
        } catch {
            print("Failed to clear log files: \(error)")
        }
    }

    internal static func clearLogFiles(
        in directoryURL: URL,
        fileLogger: FileRotationLogger? = nil,
        defaultLogURL: URL? = nil
    ) throws {
        let perform = {
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: directoryURL.path) {
                let items = try fileManager.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: nil
                )
                for item in items {
                    try fileManager.removeItem(at: item)
                }
            } else {
                try fileManager.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }
            let targetFileURL = fileLogger?.fileURL
                ?? defaultLogURL
                ?? directoryURL.appendingPathComponent("default.log")
            if !fileManager.fileExists(atPath: targetFileURL.path) {
                let permission = fileLogger.flatMap { UInt16($0.filePermission, radix: 8) } ?? 0o640
                fileManager.createFile(
                    atPath: targetFileURL.path,
                    contents: nil,
                    attributes: [.posixPermissions: permission]
                )
            }
        }
        if let fileLogger {
            try fileLogger.queue.sync(execute: perform)
        } else {
            try perform()
        }
    }
    
    // MARK: Methods
    private static func performFileIO<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: fileIOQueueKey) != nil {
            return try work()
        }
        return try fileIOQueue.sync {
            try work()
        }
    }

    // This method throws in theory, but not in practice.
    static func logDirectoryURL() throws -> URL {
        try performFileIO {
            rawLogDirectoryURL()
        }
    }

    private static func rawLogDirectoryURL() -> URL {
        // Derive the sandboxed app-support path without a .userDomainMask lookup.
        let baseURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
        return baseURL.appendingPathComponent("logs", isDirectory: true)
    }
    
    func createLogDirectory() throws {
        try Self.performFileIO {
            let url = try Self.logDirectoryURL()
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: nil)
            }
        }
    }
    
    private static func makeLogger() -> (logger: Logging.Logger, puppySink: MutablePuppySink) {
        var puppy = Puppy()
#if DEBUG
        puppy.add(makeConsoleLogger())
        puppy.add(ConsoleLogger("print", logFormat: ConsoleLogFormatter()))
#endif
        let puppySink = MutablePuppySink(puppy: puppy)
        
        LoggingSystem.bootstrap { label in
            var handler = MutablePuppyLogHandler(label: label, puppySink: puppySink)
            // Set the logging level.
#if DEBUG
            handler.logLevel = .trace
#else
            handler.logLevel = .info
#endif
            return handler
        }
        
        return (
            logger: Logging.Logger(label: loggerSubsystemIdentifier + ".swiftlog"),
            puppySink: puppySink
        )
    }

    private func configureFileLogger() {
        // Startup logger bootstrap stays immediate; file-backed logging setup is deferred
        // to avoid launch-time file system work on the main thread.
        Self.fileIOQueue.async { [weak self] in
            guard let self else { return }
            do {
                try createLogDirectory()
                let fileLogger = try Self.makeFileLogger()
                self.fileLogger = fileLogger
                self.puppySink.add(fileLogger)
            } catch {
                print("Could not create the file logger: \(error)")
            }
        }
    }
    
    func getCurrentLogs() -> [URL] {
        do {
            return try Self.performFileIO {
                let url = Self.rawLogDirectoryURL()
                let items = try FileManager.default.contentsOfDirectory(atPath: url.path)
                return items.compactMap { url.appendingPathComponent($0) } .sorted(by: { $0.lastPathComponent > $1.lastPathComponent })
            }
        } catch {
            print("Could not list the logs: \(error)")
            return []
        }
    }
    
    // MARK: Private Methods
#if DEBUG
    static private func makeConsoleLogger() -> OSLogger {
        OSLogger(loggerSubsystemIdentifier + ".console", logFormat: OSLogFormatter())
    }
#endif
    
    static private func makeFileLogger() throws -> FileRotationLogger {
        let url = try Self.logDirectoryURL()
        let fileURL = url.appendingPathComponent("default.log")
        let rotationConfig = RotationConfig(
            suffixExtension: .date_uuid,
            maxFileSize: UInt64((30 * Double(1_024 * 1_024)).rounded()),
            maxArchivedFilesCount: 1)
        
#if DEBUG
        let logLevel: LogLevel = .trace
#else
        let logLevel: LogLevel = .info
#endif
        
        return try FileRotationLogger(
            loggerSubsystemIdentifier + ".file",
            logLevel: logLevel,
            logFormat: FileLogFormatter(),
            fileURL: fileURL,
            rotationConfig: rotationConfig)
    }
    
    // MARK: Inner Types
    struct FileLogFormatter: LogFormattable {
        private let dateFormat: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSZ"
            return formatter
        }()
        
        // swiftlint:disable:next function_parameter_count
        func formatMessage(
            _ level: LogLevel,
            message: String,
            tag: String,
            function: String,
            file: String,
            line: UInt,
            swiftLogInfo: [String: String],
            label: String,
            date: Date,
            threadID: UInt64
        ) -> String {
            let date = dateFormat.string(from: date)
            let fileName = fileName(file)
            
            // swiftlint:disable:next line_length
            return "\(date) \(loggerSubsystemIdentifier)[\(threadID)] [\(level)] \(fileName)#L.\(line) \(function) \(message)"
        }
    }
    
    struct OSLogFormatter: LogFormattable {
        private let dateFormat: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSZ"
            return formatter
        }()
        
        // swiftlint:disable:next function_parameter_count
        func formatMessage(
            _ level: LogLevel,
            message: String,
            tag: String,
            function: String,
            file: String,
            line: UInt,
            swiftLogInfo: [String: String],
            label: String,
            date: Date,
            threadID: UInt64
        ) -> String {
            let fileName = fileName(file)
            return "\(fileName)#L.\(line) \(function) \(message)"
        }
    }
}

@MainActor
public class LoggingViewModel: ObservableObject {
    @Published public var logs: [TransferableLog]?
    @Published public var logsText: String?
    //    @Published public var clippedReversedLogsText: String?
    @Published public var clippedLogsText: String?
    @Published public var logsZIPArchive: ZIPArchive?
    @Published public var emailLogsZIPArchive: ZIPArchive?
    @Published private var loadTask: (id: UUID, task: Task<Void, Error>)?
    
    private let logger: Logger
    private let loadLogURLs: @Sendable () async throws -> [URL]
    
    // MARK: Initialization
    public init(logger: Logger = Logger.shared) {
        self.logger = logger
        self.loadLogURLs = { logger.getCurrentLogs() }
    }

    init(logger: Logger = Logger.shared, loadLogURLs: @escaping @Sendable () async throws -> [URL]) {
        self.logger = logger
        self.loadLogURLs = loadLogURLs
    }
    
    public func clearLogs() async {
        logger.clearLogFiles()
        await load()
    }
    
    public var isLoading: Bool {
        loadTask != nil
    }
    
    public func load() async {
        guard !Task.isCancelled else { return }
        let previousTask = loadTask?.task
        let loadID = UUID()
        let loadLogURLs = self.loadLogURLs
        let newTask = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let urls = try await loadLogURLs()
            try Task.checkCancellation()
            let logs = urls.map { url in
                TransferableLog(url: url, name: url.lastPathComponent)
            }
            
            let logsCount = logs.count
            let fileContents = try logs.compactMap { log -> String? in
                try Task.checkCancellation()
                guard let content = try? String(contentsOf: log.url) else { return nil }
                if logsCount == 1 {
                    return content
                }
                return "LOG: \(log.name) (\(log.url.lastPathComponent))\n\n" + content
            }
            let logsText = fileContents.joined(separator: "\n\n")
            
            //            let clippedReversedFileContents = logs.compactMap { log -> String? in
            //                guard let content = try? String(contentsOf: log.url)
            //                    .split(separator: "\n")
            //                    .suffix(2000)
            //                    .reversed()
            //                    .joined(separator: "\n") else { return nil }
            //                if logsCount == 1 {
            //                    return content
            //                }
            //                return "LOG: \(log.name) (\(log.url.lastPathComponent))\n\n" + content
            //            }
            //            let clippedReversedLogsText = clippedReversedFileContents.joined(separator: "\n\n")
            let clippedLogsText = String(logsText.suffix(Int((0.75 * Double(1_024 * 1_024)).rounded())))
            
            try await { @MainActor [weak self] in
                guard let self, self.loadTask?.id == loadID else { throw CancellationError() }
                try Task.checkCancellation()
                // Once the displayed text advances, its previous ZIPs no longer
                // describe it. An already presented export owns its own snapshot.
                self.logsZIPArchive = nil
                self.emailLogsZIPArchive = nil
                self.logs = logs
                self.logsText = logsText
                self.clippedLogsText = clippedLogsText
                //                self.clippedReversedLogsText = clippedReversedLogsText
            }()
            
            try Task.checkCancellation()
            let archive = try makeLogsZIPArchive(title: "ManabiReaderLogs", logsText: logsText)
            let emailArchive = try makeLogsZIPArchive(
                title: "ManabiReaderLogs-Recent",
                logsText: recentLogsText(from: fileContents, byteLimit: 1_024 * 1_024)
            )
            try await { @MainActor [weak self] in
                guard let self, self.loadTask?.id == loadID else { throw CancellationError() }
                try Task.checkCancellation()
                self.logsZIPArchive = archive
                self.emailLogsZIPArchive = emailArchive
            }()
        }

        loadTask = (loadID, newTask)
        previousTask?.cancel()
        defer {
            if loadTask?.id == loadID {
                loadTask = nil
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await newTask.value
            } onCancel: {
                newTask.cancel()
            }
        } catch is CancellationError {
            return
        } catch {
            if loadTask?.id == loadID, !newTask.isCancelled {
                Logger.shared.logger.error("LoggingViewModel error: \(error)")
            }
        }
    }
}

func recentLogsText(from newestFirstLogContents: [String], byteLimit: Int) -> String {
    guard byteLimit > 0 else { return "" }
    var decodedSegments = [String]()
    var remainingByteCount = byteLimit
    for logText in newestFirstLogContents {
        guard remainingByteCount > 0 else { break }
        let logData = Data(logText.utf8)
        if logData.count <= remainingByteCount {
            decodedSegments.append(logText)
            remainingByteCount -= logData.count
        } else {
            // Repair the cut in this file before decoding it. Cap continuation-byte
            // trimming to at most 3 bytes (the max trailing bytes of a split UTF-8 scalar)
            // so corrupt bytes never discard valid newer log lines.
            var suffix = logData.suffix(remainingByteCount)
            var dropped = 0
            while dropped < 3, let first = suffix.first, (first & 0xC0) == 0x80 {
                suffix = suffix.dropFirst()
                dropped += 1
            }
            if !suffix.isEmpty {
                decodedSegments.append(String(decoding: suffix, as: UTF8.self))
            }
            break
        }
    }
    let text = decodedSegments.joined()
    guard !text.isEmpty else { return "" }
    return "Logs truncated to the most recent 1 MiB for email.\n\n\(text)"
}

private func makeLogsZIPArchive(title: String, logsText: String) throws -> ZIPArchive {
    let logsData = Data(logsText.utf8)
    guard let archive = Archive(accessMode: .create) else {
        throw NSError(domain: "LoggingViewModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize in-memory ZIP archive."])
    }
    let progress = Progress(totalUnitCount: Int64(logsData.count))
    try archive.addEntry(
        with: "ManabiReaderLogs.txt",
        type: .file,
        uncompressedSize: Int64(logsData.count),
        modificationDate: Date(),
        permissions: nil,
        compressionMethod: .deflate,
        progress: progress
    ) { position, size -> Data in
        if Task.isCancelled {
            progress.cancel()
        }
        let start = Int(position)
        return logsData.subdata(in: start..<(start + size))
    }
    guard let zipData = archive.data else {
        throw NSError(domain: "LoggingViewModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to get archive data."])
    }
    return ZIPArchive(title: title, content: zipData)
}

public struct TransferableLog: Hashable, Transferable {
    // MARK: Properties
    /// The URL on-disk.
    public let url: URL
    
    /// The name of the log.
    public let name: String
    
    @available(iOS 16, macOS 13, *)
    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .text) { transferable in
            SentTransferredFile(transferable.url)
        }
    }
}

extension Logger {
    public func writeLogFile() {
        let fileManager = FileManager.default
        
        do {
            // Create an in-memory ZIP archive
            guard let archive = Archive(accessMode: .create) else {
                print("Failed to initialize in-memory ZIP archive.")
                return
            }
            
            // Add log files to the archive
            try getCurrentLogs().forEach { logFileURL in
                if fileManager.fileExists(atPath: logFileURL.path) {
                    try archive.addEntry(with: logFileURL.lastPathComponent, relativeTo: logFileURL.deletingLastPathComponent(), compressionMethod: .deflate)
                    
                }
            }
            
            // Retrieve the archive data from the in-memory archive
            guard let zipData = archive.data else {
                print("In-memory ZIP archive creation failed.")
                return
            }
            
            // Define the path for the ZIP file in the documents directory
            let documentsDirectory = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let zipFileURL = documentsDirectory.appendingPathComponent("ManabiReaderLogs.zip")
            
            // Write ZIP file to disk, overwriting if it exists
            try zipData.write(to: zipFileURL, options: .atomic)
            print("Successfully wrote ZIP file to disk at \(zipFileURL.path)")
            
        } catch {
            print("Failed to create or write ZIP archive: \(error)")
        }
    }
}

struct ConsoleLogFormatter: LogFormattable {
    func formatMessage(
        _ level: LogLevel,
        message: String,
        tag: String,
        function: String,
        file: String,
        line: UInt,
        swiftLogInfo: [String: String],
        label: String,
        date: Date,
        threadID: UInt64
    ) -> String {
        return "[\(level)] \(message)"
    }
    }

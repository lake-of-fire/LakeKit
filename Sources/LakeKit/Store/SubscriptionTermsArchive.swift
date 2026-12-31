import SwiftUI
import UniformTypeIdentifiers

/// Retain the exact pre-contract information on this device. Never rebuild it
/// from current prices, the active Apple Account or a mutable web page.
struct SubscriptionTermsArchive {
    struct Copy: Identifiable, Codable, Sendable {
        let id: UUID
        let date: Date
        let text: String

        var documentText: String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_GB")
            formatter.timeZone = TimeZone(identifier: "Europe/London")
            formatter.dateFormat = "d MMMM yyyy 'at' HH:mm:ss z"
            return "Terms saved on \(formatter.string(from: date)) before Apple confirmation. This is not a receipt.\n\n" + text
        }
    }

    static let didSave = Notification.Name("LakeKit.subscriptionTermsSaved")

    private static func directory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: false)
            .appendingPathComponent("SubscriptionTerms", isDirectory: true)
    }

    static func save(_ text: String, directory: URL? = nil) throws {
        let folder = try directory ?? Self.directory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = Copy(id: UUID(), date: Date(), text: text)
        let file = folder.appendingPathComponent(copy.id.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(copy).write(to: file, options: .withoutOverwriting)
        NotificationCenter.default.post(name: didSave, object: nil)
    }

    static func load(directory: URL? = nil) -> [Copy] {
        guard let folder = try? directory ?? Self.directory(),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            try? JSONDecoder().decode(Copy.self, from: Data(contentsOf: file))
        }.sorted { $0.date > $1.date }
    }
}

private struct TermsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String
    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct SubscriptionTermsView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Subscription terms").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }.padding()
            Divider()
            ScrollView {
                Text(verbatim: text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            Divider()
            if let exportError { Text(exportError).foregroundColor(.red).padding() }
            Button("Save a copy…") { exporting = true }
                .padding()
        }
#if os(macOS)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 360, idealHeight: 560)
#endif
        .fileExporter(isPresented: $exporting, document: TermsDocument(text), contentType: .plainText,
                      defaultFilename: "Subscription terms") { result in
            if case let .failure(error) = result { exportError = error.localizedDescription }
        }
    }
}

/// Keep historical copies available even after a storefront change or cancellation.
public struct SubscriptionTermsHistoryButton: View {
    @State private var copies = [SubscriptionTermsArchive.Copy]()
    @State private var selected: SubscriptionTermsArchive.Copy?
    @State private var revision = 0

    public init() {}

    public var body: some View {
        Group {
            if !copies.isEmpty {
                Menu("Saved subscription terms") {
                    ForEach(copies) { copy in
                        let name = String(copy.text.prefix(while: { !$0.isNewline }))
                        Button("\(name) · \(copy.date.formatted(date: .abbreviated, time: .shortened))") {
                            selected = copy
                        }
                    }
                }
                .padding(8)
                .sheet(item: $selected) { copy in SubscriptionTermsView(text: copy.documentText) }
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: revision) {
            let saved = await Task.detached(priority: .utility) { SubscriptionTermsArchive.load() }.value
            guard !Task.isCancelled else { return }
            copies = saved
        }
        .onReceive(NotificationCenter.default.publisher(for: SubscriptionTermsArchive.didSave)) { _ in
            revision += 1
        }
    }
}

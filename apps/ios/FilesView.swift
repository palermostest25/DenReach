import CryptoKit
import DenReachNet
import DenReachProtocol
import QuickLook
import SwiftUI

/// Files never start video. They use their own connection and their own permission on the Mac.
@MainActor final class FilesModel: ObservableObject {
    @Published var roots: [FileRoot]?
    @Published var transfer: (name: String, done: Int64, total: Int64)?
    @Published var problem: String?
    private var link: FileLink?
    private var task: Task<Void, Never>?
    unowned let app: AppModel
    init(app: AppModel) { self.app = app }

    /// Copies kept on this device until they're cleared or a day old.
    static let folder: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Files")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        for f in (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < Date(timeIntervalSinceNow: -86_400) { try? FileManager.default.removeItem(at: f) }
        }
        return u
    }()
    static func clear() { for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) } }

    private func open() async throws -> FileLink {
        if let link, link.isOpen { return link }
        guard let h = app.host else { throw WireError(.notFound, "No Mac is paired.") }
        let l = try await FileLink.open(identity: app.unlocked(), host: h, hello: app.hello(.files)); link = l; return l
    }
    func loadRoots() async { do { roots = try await open().roots(); problem = nil } catch { fail(error) } }
    func list(_ r: FileRef) async -> [FileEntry]? { do { return try await open().list(r) } catch { fail(error); return nil } }
    private func fail(_ e: Error) { if !(e is CancellationError) { problem = (e as? WireError)?.message ?? "Couldn’t reach the Mac." } }

    /// Picks up an interrupted download where it stopped if the file hasn't changed.
    func fetch(_ r: FileRef, _ e: FileEntry, done: @escaping (URL) -> Void) {
        let key = SHA256.hash(data: Data((r.root + "/" + r.path.joined(separator: "/")).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let dir = Self.folder.appendingPathComponent(key), file = dir.appendingPathComponent(e.name), partial = dir.appendingPathComponent(".partial"), versionFile = dir.appendingPathComponent(".version")
        transfer = (e.name, 0, e.size)
        task = Task {
            defer { transfer = nil }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
                @MainActor func attempt(_ v: String?) async throws {
                    try await open().download(r, to: partial, version: v, onVersion: { v, size in try? Data(v.utf8).write(to: versionFile); transfer?.total = size }, progress: { [weak self] n in Task { @MainActor in self?.transfer?.done = n } })
                }
                let v = FileManager.default.fileExists(atPath: partial.path) ? try? String(contentsOf: versionFile, encoding: .utf8) : nil
                do { try await attempt(v) } catch let x as WireError where x.code == .changed && v != nil { try await attempt(nil) }
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: partial, to: file)
                done(file)
            } catch { fail(error) }
        }
    }
    func cancel() { task?.cancel() }
    func close() { task?.cancel(); link?.close(); link = nil }
}

struct FilesView: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View { Inner(files: FilesModel(app: app), dismiss: { dismiss() }) }

    struct Inner: View {
        @StateObject var files: FilesModel
        var dismiss: () -> Void
        init(files: @autoclosure @escaping () -> FilesModel, dismiss: @escaping () -> Void) { _files = StateObject(wrappedValue: files()); self.dismiss = dismiss }
        var body: some View {
            NavigationStack {
                Group {
                    if let r = files.roots {
                        if r.isEmpty { ContentUnavailableView("Nothing is shared", systemImage: "folder.badge.questionmark", description: Text("On the Mac, open DenReach Settings, choose Files, then share a folder such as Downloads.")) }
                        else if r.count == 1 { FolderView(files: files, ref: FileRef(root: r[0].id, path: []), name: r[0].name) }
                        else { List(r) { r in NavigationLink(r.name, value: FileRef(root: r.id, path: [])) }.navigationTitle("Files") }
                    } else if files.problem == nil { ProgressView() } else { ContentUnavailableView { Label("No files", systemImage: "wifi.exclamationmark") } description: { Text(files.problem ?? "") } actions: { Button("Try again") { files.problem = nil; Task { await files.loadRoots() } } } }
                }
                .navigationDestination(for: FileRef.self) { r in FolderView(files: files, ref: r, name: r.path.last ?? files.roots?.first { $0.id == r.root }?.name ?? "") }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: dismiss) } }
            }
            .task { await files.loadRoots() }
            .onDisappear { files.close() }
            .safeAreaInset(edge: .bottom) {
                if let t = files.transfer {
                    HStack { VStack(alignment: .leading) { Text(t.name).lineLimit(1); ProgressView(value: Double(t.done), total: Double(max(t.total, 1))) }; Button("Cancel") { files.cancel() }.frame(minHeight: 44) }.padding().background(.bar)
                }
            }
        }
    }
}

struct FolderView: View {
    @ObservedObject var files: FilesModel
    let ref: FileRef, name: String
    @State private var entries: [FileEntry]?
    @State private var preview: URL?
    @State private var share: URL?
    var body: some View {
        List {
            if let p = files.problem { Label(p, systemImage: "exclamationmark.triangle") }
            ForEach(entries ?? []) { e in
                let r = FileRef(root: ref.root, path: ref.path + [e.name])
                if e.folder { NavigationLink(value: r) { row(e) } }
                else {
                    Button { files.problem = nil; files.fetch(r, e) { preview = $0 } } label: { row(e) }.buttonStyle(.plain).disabled(files.transfer != nil)
                        .swipeActions { Button("Share", systemImage: "square.and.arrow.up") { files.fetch(r, e) { share = $0 } } }
                        .contextMenu { Button("Save or share", systemImage: "square.and.arrow.up") { files.fetch(r, e) { share = $0 } } }
                }
            }
            Section {} footer: { Text("Files you open are copied to this device for up to a day. Copies you save or share stay, even if this device is removed on the Mac.") }
        }
        .overlay { if entries == nil, files.problem == nil { ProgressView() } else if entries?.isEmpty == true { ContentUnavailableView("Empty folder", systemImage: "folder") } }
        .navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }.task { await load() }
        .quickLookPreview($preview)
        .sheet(item: $share) { ShareSheet(url: $0) }
    }
    private func load() async { if let e = await files.list(ref) { entries = e; files.problem = nil } }
    private func row(_ e: FileEntry) -> some View {
        HStack {
            Image(systemName: e.folder ? "folder" : "doc").frame(width: 28).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(e.name).lineLimit(2)
                HStack(spacing: 4) { Text(Date(timeIntervalSince1970: e.modified), format: .relative(presentation: .named)); if !e.folder { Text("·"); Text(e.size, format: .byteCount(style: .file)) } }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.frame(minHeight: 44).contentShape(.rect)
    }
}
extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

/// Includes "Save to Files".
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ v: UIActivityViewController, context: Context) {}
}

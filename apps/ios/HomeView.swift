import DenReachNet
import DenReachProtocol
import SwiftUI

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var search = ""
    @State private var sheet: Sheet?
    @State private var reorder = false
    @ScaledMetric private var big = 76.0
    enum Sheet: String, Identifiable { case files, settings, away, unlock; var id: String { rawValue } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if model.status == .ready, model.catalog != nil {
                        if search.isEmpty {
                            if !model.lastApp.isEmpty {
                                Button { model.open(app: model.lastApp) } label: {
                                    HStack(spacing: 14) {
                                        if let i = model.icons[model.lastApp] { Image(uiImage: i).resizable().frame(width: 44, height: 44).accessibilityHidden(true) }
                                        VStack(alignment: .leading) { Text("Resume").font(.title2.bold()); Text(model.lastAppName) }
                                        Spacer(); Image(systemName: "arrow.forward").accessibilityHidden(true)
                                    }.padding(6).frame(minHeight: 60)
                                }.buttonStyle(.borderedProminent)
                            }
                            if wide { HStack(alignment: .top, spacing: 32) { pins.frame(maxWidth: .infinity, alignment: .topLeading); windows.frame(maxWidth: .infinity, alignment: .topLeading) } } else { pins; windows }
                        } else {
                            AppsAndWindows(search: search, open: { model.open(app: $0) }, show: { model.open($0) })
                        }
                    } else { trouble }
                }.padding(.horizontal).padding(.bottom, 24)
            }
            .refreshable { if model.status == .ready { await model.refresh() } else { model.connect() } }
            .searchable(text: $search, prompt: "Apps and windows")
            .navigationTitle(model.host?.name ?? "Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.hosts.count > 1 { ToolbarItem(placement: .topBarLeading) { Menu("Macs", systemImage: "chevron.up.chevron.down") { ForEach(model.hosts) { h in Button(h.name) { model.select(h) } } } } }
                ToolbarItem(placement: .topBarTrailing) { Button("Settings", systemImage: "gearshape") { sheet = .settings } }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button { sheet = .files } label: { Label("Files", systemImage: "folder").frame(maxWidth: .infinity, minHeight: 36) }.disabled(!filesPossible)
                    Button { if let d = model.catalog?.displays.first { model.open(display: d) } } label: { Label("Desktop", systemImage: "display").frame(maxWidth: .infinity, minHeight: 36) }.disabled(model.catalog?.displays.isEmpty != false)
                }.buttonStyle(.bordered).controlSize(.large).padding().background(.bar)
            }
        }
        .sheet(item: $sheet) { s in
            switch s { case .files: FilesView(); case .settings: SettingsView(); case .away: AwayTestView(); case .unlock: UnlockView() }
        }
        .sheet(isPresented: $reorder) { PinOrder() }
    }
    private var canUnlock: Bool { model.status == .macLocked && model.capabilities.contains(Capability.screenSharing) }
    @Environment(\.horizontalSizeClass) private var width
    private var wide: Bool { width == .regular }
    private var filesPossible: Bool { model.link != nil }

    private var header: some View {
        HStack(spacing: 8) {
            if model.status == .connecting { ProgressView() }
            else { Image(systemName: model.status == .ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(model.status == .ready ? .green : .orange).accessibilityHidden(true) }
            Text(model.status.text).font(.headline)
            Spacer()
        }.frame(minHeight: 44)
    }

    /// Pins first. An iPad has room for the rest of the Dock too.
    private var shownApps: [AppInfo] {
        let all = model.catalog?.apps ?? [], pinned = model.pins.compactMap { id in all.first { $0.id == id } }
        return wide ? pinned + all.filter { a in (a.dock || a.running) && !pinned.contains { $0.id == a.id } } : pinned
    }
    private var pins: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(wide ? "Apps" : "Pinned").font(.headline); Spacer(); Button("Edit") { reorder = true }.frame(minHeight: 44) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: big + 6), spacing: 8)], spacing: 12) {
                ForEach(shownApps) { a in
                    Button { model.open(app: a.id) } label: { AppIcon(app: a, size: big) }.buttonStyle(.plain)
                }
            }
        }
    }
    private var windows: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recent windows").font(.headline)
            let ws = model.catalog?.windows.prefix(wide ? 20 : 6) ?? []
            if ws.isEmpty { Text("Nothing is open on the Mac.").foregroundStyle(.secondary).padding(.vertical, 12) }
            ForEach(ws) { w in WindowRow(w: w, show: { model.open($0) }); Divider() }
        }
    }

    @ViewBuilder private var trouble: some View {
        switch model.status {
        case .connecting: EmptyView()
        case .ready: ProgressView().frame(maxWidth: .infinity).task { await model.refresh() }
        case .locked:
            note("DenReach is locked.") { Button("Unlock") { model.connect() }.buttonStyle(.borderedProminent) }
        case .macLocked, .loggedOut:
            note(model.status == .macLocked
                 ? "DenReach shows nothing while the Mac is locked. Unlock it at the Mac" + (canUnlock ? ", or from here with your Mac password." : ", or turn on “Unlock through Screen Sharing” in DenReach on the Mac before you leave.")
                 : "Someone needs to sign in at the Mac before it can be used from here.") {
                if canUnlock { Button("Unlock…") { sheet = .unlock }.buttonStyle(.borderedProminent) }
                Text("Files still work.").foregroundStyle(.secondary)
            }
        case .busy: note("Only one device controls the Mac at a time.") { Button("Take over") { model.connect(takeover: true) }.buttonStyle(.borderedProminent) }
        case .refused(let why): note(why) { Button("Pair again") { model.pairing = .scan }.buttonStyle(.borderedProminent); Button("Try again") { model.connect() } }
        case .unreachable(let why):
            note(why) { Button("Try again") { model.connect() }.buttonStyle(.borderedProminent); Button("Check the connection") { sheet = .away } }
        }
    }
    private func note<A: View>(_ s: String, @ViewBuilder _ actions: () -> A) -> some View {
        VStack(alignment: .leading, spacing: 14) { Text(s); HStack(spacing: 12, content: actions).controlSize(.large) }
    }
}

struct PinOrder: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Pinned") {
                    ForEach(model.pins, id: \.self) { Text(model.name($0)) }
                        .onMove { var p = model.pins; p.move(fromOffsets: $0, toOffset: $1); model.pins = p }
                        .onDelete { var p = model.pins; p.remove(atOffsets: $0); model.pins = p }
                }
                Section("More apps") {
                    ForEach((model.catalog?.apps ?? []).filter { !model.pins.contains($0.id) }) { a in Button { model.togglePin(a.id) } label: { Label(a.name, systemImage: "plus.circle") } }
                }
            }
            .environment(\.editMode, .constant(.active)).navigationTitle("Pinned apps").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

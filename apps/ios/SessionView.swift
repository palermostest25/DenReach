import DenReachProtocol
import SwiftUI

struct SessionView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionModel
    @State private var typing = false
    @State private var mods: Set<Modifier> = []
    @State private var sheet: Sheet?
    enum Sheet: String, Identifiable { case apps, read, compose; var id: String { rawValue } }

    var body: some View {
        HStack(spacing: 0) {
            // An iPad has room for the Mac's Dock beside the window.
            if wide { rail }
            main
        }
        .sheet(item: $sheet) { s in
            switch s {
            case .apps: SwitcherView(session: session)
            case .read: ReadView(session: session)
            case .compose: ComposeView(session: session)
            }
        }
        .sheet(item: $session.dialog) { DialogView(session: session, dialog: $0) }
        .statusBarHidden(typing)
        // Back after a lost connection: carry on composing where it stopped.
        .onAppear { if let d = model.draft, d.open, d.app == session.app { sheet = .compose } }
        .onChange(of: sheet) { _, s in if model.session === session, s != .compose { model.draft?.open = false } }
    }
    @Environment(\.horizontalSizeClass) private var width
    private var wide: Bool { width == .regular && UIDevice.current.userInterfaceIdiom == .pad }
    private var rail: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 10) {
                ForEach((model.catalog?.apps ?? []).filter { $0.dock || $0.running }) { a in
                    Button { model.open(app: a.id) } label: {
                        VStack(spacing: 3) {
                            Group { if let i = model.icons[a.id] { Image(uiImage: i).resizable() } else { RoundedRectangle(cornerRadius: 10).fill(.quaternary).padding(4) } }.frame(width: 52, height: 52)
                            Circle().fill(a.running ? Color.secondary : .clear).frame(width: 4, height: 4)
                        }
                    }
                    .buttonStyle(.plain).hoverEffect().accessibilityLabel(a.name).accessibilityValue(a.running ? "Running" : "")
                }
            }.padding(.vertical, 12)
        }.frame(width: 76).background(.bar)
    }
    private var main: some View {
        VStack(spacing: 0) {
            StreamCanvas(session: session, typing: $typing, mods: $mods) { sheet = .compose }
                .overlay {
                    if let p = session.problem, !session.live {
                        VStack(spacing: 12) {
                            Text("Couldn’t show \(session.title)").font(.headline)
                            Text(p).font(.callout).foregroundStyle(.secondary)
                            Button("Try again") { session.retry() }.buttonStyle(.borderedProminent).controlSize(.large)
                        }.multilineTextAlignment(.center).padding(20).frame(maxWidth: 320).background(.regularMaterial, in: .rect(cornerRadius: 16)).padding()
                    } else if !session.live { ProgressView("Opening \(session.title)…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) }
                }
                .overlay { if let m = session.mark { Image(systemName: "scope").font(.system(size: 34)).foregroundStyle(.tint).background(.background.opacity(0.35), in: .circle).position(m).allowsHitTesting(false).accessibilityHidden(true) } }
                .overlay(alignment: .top) { if let t = session.toast { Text(t).font(.callout).padding(.horizontal, 14).padding(.vertical, 10).background(.regularMaterial, in: .capsule).padding(8) } }
                .overlay(alignment: .topTrailing) { if session.panning, session.canPan { MiniMap(session: session).padding(10) } }
                .overlay(alignment: .bottomTrailing) {
                    if !session.following, session.focus?.rect != nil, !session.trackpad {
                        Button { session.returnToFocus() } label: { Image(systemName: "text.cursor").frame(width: 44, height: 44).background(.regularMaterial, in: .circle) }.accessibilityLabel("Return to the text cursor").padding(10)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let p = session.previous { Button { session.backToWindow() } label: { Label("Back to \(model.name(p.app))", systemImage: "chevron.backward").padding(.horizontal, 14).frame(height: 44).background(.regularMaterial, in: .capsule) }.padding(10) }
                }
            if !typing { strip }
        }
    }

    private var strip: some View {
        HStack(spacing: 0) {
            item("Apps", "square.grid.2x2") { sheet = .apps }
                .simultaneousGesture(DragGesture(minimumDistance: 15).onEnded { if $0.translation.height < -20 { sheet = .apps } })
            item("Keyboard", "keyboard") { typing = true }
            if wide { item("Compose", "square.and.pencil") { sheet = .compose } }
            item("Read", "text.page") { sheet = .read }.disabled(session.isDesktop)
            Menu {
                Button("Disconnect", systemImage: "xmark.circle", role: .destructive) { session.end(); model.leaveSession() }
                Toggle("Trackpad", systemImage: "hand.point.up.left", isOn: $session.trackpad)
                Button("Precise tap", systemImage: "scope") { session.togglePrecise() }
                Section("Size") {
                    ControlGroup { Button("Smaller", systemImage: "textformat.size.smaller") { session.step(0.85) }; Button("Larger", systemImage: "textformat.size.larger") { session.step(1.18) } }
                    Button(session.inOverview ? "Back to reading size" : "Overview", systemImage: "arrow.down.right.and.arrow.up.left") { session.toggleOverview() }
                    if model.capabilities.contains(Capability.fit), session.window?.actions.contains("resize") == true {
                        Button(session.fitted ? "Restore window size" : "Fit window to \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "phone")", systemImage: "rectangle.portrait.arrowtriangle.2.inward") { session.toggleFit() }
                    }
                }
                Section("Displays") { ForEach(model.catalog?.displays ?? []) { d in Button(d.name, systemImage: "display") { model.open(display: d) } } }
                Section("Clipboard") {
                    Button("Copy from Mac", systemImage: "arrow.down.doc") { Task { do { try await session.getClipboard() } catch { model.report(error) } } }
                    Button("Send to Mac", systemImage: "arrow.up.doc") { Task { do { try await session.sendClipboard() } catch { model.report(error) } } }
                }
                if model.capabilities.contains(Capability.audio) { Button(session.sound ? "Turn sound off" : "Play Mac’s sound", systemImage: "speaker.wave.2") { session.toggleSound() } }
            } label: { label("More", "ellipsis.circle") }
        }
        .padding(.horizontal, 8).background(.bar)
    }
    private func item(_ t: String, _ i: String, _ f: @escaping () -> Void) -> some View { Button(action: f) { label(t, i) }.accessibilityIdentifier("bar-\(t)") }
    private func label(_ t: String, _ i: String) -> some View {
        VStack(spacing: 2) { Image(systemName: i).font(.title3); Text(t).font(.caption2) }.frame(maxWidth: .infinity, minHeight: 50).contentShape(.rect)
    }
}

/// Where the view sits in the window. Tap to look somewhere else.
struct MiniMap: View {
    @ObservedObject var session: SessionModel
    var body: some View {
        if let v = session.viewport {
            let k = min(110 / v.content.w, 110 / v.content.h), r = v.visible
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4).fill(.regularMaterial)
                RoundedRectangle(cornerRadius: 3).stroke(.tint, lineWidth: 2)
                    .frame(width: min(r.w, v.content.w) * k, height: min(r.h, v.content.h) * k).offset(x: max(r.x, 0) * k, y: max(r.y, 0) * k)
            }
            .frame(width: v.content.w * k, height: v.content.h * k).contentShape(.rect)
            .onTapGesture { p in session.look(at: Point(p.x / k, p.y / k)) }
            .accessibilityHidden(true)
        }
    }
}

struct SwitcherView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    var body: some View {
        NavigationStack {
            ScrollView { AppsAndWindows(search: search, open: { model.open(app: $0); dismiss() }, show: { model.open($0); dismiss() }, act: { session.window($0, $1) }).padding(.horizontal) }
                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Apps and windows")
                .navigationTitle("Apps").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await model.refresh() }
    }
}

/// The Dock and every window, shared by Home and the switcher.
struct AppsAndWindows: View {
    @EnvironmentObject var model: AppModel
    var search: String
    var open: (String) -> Void
    var show: (WindowInfo) -> Void
    var act: ((WindowInfo, WindowAction.Action) -> Void)?
    @ScaledMetric private var icon = 60.0

    private func hit(_ s: String) -> Bool { search.isEmpty || s.localizedCaseInsensitiveContains(search) }
    var body: some View {
        let c = model.catalog
        VStack(alignment: .leading, spacing: 20) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: icon + 14), spacing: 8)], spacing: 14) {
                ForEach((c?.apps ?? []).filter { hit($0.name) }) { a in
                    Button { open(a.id) } label: { AppIcon(app: a, size: icon) }.buttonStyle(.plain)
                        .contextMenu { Button(model.pins.contains(a.id) ? "Unpin" : "Pin", systemImage: "pin") { model.togglePin(a.id) } }
                }
            }
            let ws = (c?.windows ?? []).filter { hit($0.title) || hit(model.name($0.app)) }
            if !ws.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Windows").font(.headline).padding(.bottom, 6)
                    ForEach(ws) { w in WindowRow(w: w, show: show, act: act); Divider() }
                }
            }
        }.padding(.vertical)
    }
}

struct AppIcon: View {
    @EnvironmentObject var model: AppModel
    let app: AppInfo
    let size: Double
    var body: some View {
        VStack(spacing: 4) {
            Group { if let i = model.icons[app.id] { Image(uiImage: i).resizable() } else { RoundedRectangle(cornerRadius: size * 0.22).fill(.quaternary).padding(size * 0.08) } }.frame(width: size, height: size)
            Text(app.name).font(.caption).lineLimit(1)
            Circle().fill(app.running ? Color.secondary : .clear).frame(width: 4, height: 4)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(app.name).accessibilityValue(app.running ? "Running" : "").accessibilityAddTraits(.isButton)
    }
}

struct WindowRow: View {
    @EnvironmentObject var model: AppModel
    let w: WindowInfo
    var show: (WindowInfo) -> Void
    var act: ((WindowInfo, WindowAction.Action) -> Void)?
    var body: some View {
        HStack {
            Button { show(w) } label: {
                HStack(spacing: 12) {
                    if let i = model.icons[w.app] { Image(uiImage: i).resizable().frame(width: 32, height: 32).accessibilityHidden(true) }
                    VStack(alignment: .leading) { Text(w.title.isEmpty ? model.name(w.app) : w.title).lineLimit(2); Text(model.name(w.app) + (w.minimised ? ", minimised" : "")).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                }.frame(minHeight: 52).contentShape(.rect)
            }.buttonStyle(.plain)
            if let act, !w.actions.isEmpty {
                Menu {
                    if w.actions.contains("minimise") { Button(w.minimised ? "Restore" : "Minimise", systemImage: "minus") { act(w, .minimise) } }
                    if w.actions.contains("fullscreen") { Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { act(w, .fullscreen) } }
                    if w.actions.contains("close") { Button("Close on the Mac", systemImage: "xmark", role: .destructive) { act(w, .close) } }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.accessibilityLabel("Window actions")
            }
        }
    }
}

struct ReadView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("readSize") private var size = 18.0
    @AppStorage("readWrap") private var wrap = true
    @State private var result: ReadResult?
    @State private var problem: WireError?
    @State private var loading = false
    @State private var selected = false

    var body: some View {
        NavigationStack {
            Group {
                if let r = result {
                    VStack(spacing: 0) {
                        if r.source == .ocr { Label("Read from a picture. It may contain mistakes and won’t update.", systemImage: "text.viewfinder").font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.yellow.opacity(0.2)) }
                        SelectableText(text: r.text, size: size, mono: r.monospaced, wrap: wrap)
                    }
                } else if let p = problem {
                    ContentUnavailableView {
                        Label(p.code == .secure ? "Hidden for safety" : "No text to show", systemImage: p.code == .secure ? "lock" : "text.page.slash")
                    } description: { Text(p.message) } actions: {
                        if p.code == .unsupported, model.capabilities.contains(Capability.ocr) { Button("Read from the picture") { load(.ocr) }.buttonStyle(.borderedProminent) }
                    }
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .navigationTitle(session.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Window") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Smaller", systemImage: "textformat.size.smaller") { size = max(12, size - 2) }
                    Button("Larger", systemImage: "textformat.size.larger") { size = min(48, size + 2) }
                    Toggle("Wrap lines", systemImage: "text.word.spacing", isOn: $wrap)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") { load(selected ? .selection : .visible) }.disabled(loading)
                    Button("Copy all", systemImage: "doc.on.doc") { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: result?.text ?? ""]], options: [.localOnly: true]); session.say("Copied") }.disabled(result == nil)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Source", systemImage: "ellipsis.circle") {
                        Button("Visible text") { load(.visible) }; Button("Mac’s selection") { load(.selection) }
                        if model.capabilities.contains(Capability.ocr) { Button("Read from the picture") { load(.ocr) } }
                    }
                }
            }
        }
        .task { load(.visible) }
    }
    private func load(_ s: ReadRequest.Source) {
        loading = true; selected = s == .selection
        Task {
            do { result = try await session.read(s); problem = nil } catch { problem = error as? WireError ?? WireError(.failed, error.localizedDescription); result = nil }
            loading = false
        }
    }
}

struct SelectableText: UIViewRepresentable {
    var text: String, size: Double, mono: Bool, wrap: Bool
    func makeUIView(context: Context) -> UITextView {
        let v = UITextView(); v.accessibilityIdentifier = "reader"; v.isEditable = false; v.alwaysBounceVertical = true; v.textContainerInset = .init(top: 16, left: 12, bottom: 24, right: 12); return v
    }
    func updateUIView(_ v: UITextView, context: Context) {
        let f = UIFontMetrics.default.scaledFont(for: mono ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size))
        if v.text != text { v.text = text }
        v.font = f; v.textColor = .label
        let longest = wrap ? 0 : text.split(separator: "\n").map { String($0).size(withAttributes: [.font: f]).width }.max() ?? 0
        v.textContainer.widthTracksTextView = wrap
        if !wrap { v.textContainer.size = CGSize(width: longest + 40, height: .greatestFiniteMagnitude) }
        v.showsHorizontalScrollIndicator = !wrap
    }
}
extension String { fileprivate func size(withAttributes a: [NSAttributedString.Key: Any]) -> CGSize { (self as NSString).size(withAttributes: a) } }

/// A real text field, so dictation, correction and other languages work. Inserting and pressing Return are separate.
struct ComposeView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var inserted = false
    @State private var busy = false
    @State private var checking = false
    @FocusState private var focused: Bool
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if inserted {
                    Label("Inserted, not sent", systemImage: "checkmark.circle").font(.headline)
                    Text("Look at it on the Mac, then press Return there if you’re ready.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Press Return on the Mac") { session.key("return"); dismiss() }.buttonStyle(.borderedProminent).controlSize(.large)
                    Button("Look first") { dismiss() }.controlSize(.large)
                    Spacer()
                } else {
                    Group {
                        if session.isTerminal { TextEditor(text: $text).autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.asciiCapable).font(.system(.body, design: .monospaced)) } else { TextEditor(text: $text) }
                    }
                    .focused($focused).accessibilityIdentifier("composer")
                    .overlay(alignment: .topLeading) { if text.isEmpty { Text("Text for \(session.title)").foregroundStyle(.tertiary).padding(8).allowsHitTesting(false) } }
                    if session.focus?.editable != true { Label("Tap a text field on the Mac first.", systemImage: "exclamationmark.triangle").font(.callout) }
                }
            }
            .padding().navigationTitle(session.isTerminal ? "Command" : "Compose").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.draft = nil; dismiss() } }
                ToolbarItem(placement: .confirmationAction) { if !inserted { Button("Insert") { if session.isTerminal, PasteRisk.needsPreview(text) { checking = true } else { insert(text) } }.disabled(text.isEmpty || busy) } }
            }
            .confirmationDialog("This has line breaks. In a terminal each one can run a command.", isPresented: $checking, titleVisibility: .visible) {
                if PasteRisk.trailingNewlines(text) > 0 { Button("Remove the last line break and insert") { insert(PasteRisk.removingTrailingNewlines(text)) } }
                Button("Insert as it is", role: .destructive) { insert(text) }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if let d = model.draft, d.app == session.app { text = d.text }
            model.draft = .init(app: session.app, text: text, open: true); focused = true
        }
        .onChange(of: text) { _, t in if !inserted { model.draft?.text = t } }
    }
    private func insert(_ s: String) { busy = true; Task { do { try await session.insert(s); model.draft = nil; inserted = true; focused = false } catch { model.report(error); dismiss() }; busy = false } }
}

struct DialogView: View {
    @ObservedObject var session: SessionModel
    let dialog: Dialog
    var body: some View {
        VStack(spacing: 14) {
            // macOS titles can run to several lines. The words scroll; the buttons always stay in view.
            ViewThatFits(in: .vertical) { words; ScrollView { words } }
            ForEach(dialog.buttons) { b in
                if b.isDefault { Button { session.press(dialog, b) } label: { Text(b.title).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent) }
                else { Button { session.press(dialog, b) } label: { Text(b.title).frame(maxWidth: .infinity) }.buttonStyle(.bordered) }
            }
            Button("Show it in the window") { session.dialog = nil }.font(.callout)
        }
        .controlSize(.large).padding(24).presentationDetents([.medium, .large])
    }
    private var words: some View {
        VStack(spacing: 14) {
            Text(dialog.title).font(.headline)
            if !dialog.message.isEmpty { Text(dialog.message) }
        }.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
    }
}

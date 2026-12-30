import DenReachProtocol
import SwiftUI

@main struct DenReachApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(model)
                // Covers the app switcher's snapshot and anything seen over a shoulder on the way out.
                .overlay { if phase != .active { Color(.systemBackground).ignoresSafeArea().overlay { Image(systemName: "macwindow").font(.largeTitle).foregroundStyle(.secondary) } } }
                .onOpenURL { model.openedLink($0) }
                .onChange(of: phase) { _, p in
                    if p == .background { model.suspend() }
                    if p == .active { model.resume() }
                }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.hosts.isEmpty { WelcomeView() }
            else if let s = model.session { SessionView(session: s).id(ObjectIdentifier(s)) }
            else { HomeView() }
        }
        .sheet(item: $model.pairing) { PairSheet(start: $0) }
        .alert("Couldn’t do that", isPresented: .init(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) { Button("OK") {} } message: { Text(model.notice ?? "") }
    }
}

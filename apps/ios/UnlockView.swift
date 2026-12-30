import DenReachNet
import DenReachProtocol
import SwiftUI

/// macOS's own lock screen, through macOS's own Screen Sharing. The Mac does the checking.
/// Nothing typed here is kept: the name and password go once, over the paired connection.
struct UnlockView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var user = ""
    @State private var password = ""
    @State private var typed = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var screen: UIImage?
    @State private var client: ScreenSharingClient?
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Group { if client != nil { live } else { signIn } }
                .navigationTitle("Unlock the Mac").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .interactiveDismissDisabled(client != nil)
        .onDisappear { client?.close(); client = nil; password = ""; typed = "" }
        .onChange(of: model.status) { if $1 == .ready { dismiss() } }
    }

    private var signIn: some View {
        Form {
            Section {
                TextField("Mac account name", text: $user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
            } footer: { Text("This signs in to Screen Sharing on your Mac, then shows its lock screen. DenReach doesn’t save either one.") }
            if let problem { Text(problem).foregroundStyle(.red) }
            Button { connect() } label: { HStack { Text("Show the lock screen"); if busy { Spacer(); ProgressView() } } }.disabled(user.isEmpty || password.isEmpty || busy)
        }
    }

    private var live: some View {
        VStack(spacing: 12) {
            GeometryReader { g in
                if let screen {
                    Image(uiImage: screen).resizable().scaledToFit().frame(width: g.size.width, height: g.size.height)
                        .contentShape(.rect).accessibilityLabel("The Mac’s screen")
                        .onTapGesture { p in
                            let k = min(g.size.width / screen.size.width, g.size.height / screen.size.height)
                            let x = (p.x - (g.size.width - screen.size.width * k) / 2) / k, y = (p.y - (g.size.height - screen.size.height * k) / 2) / k
                            guard x >= 0, y >= 0, x < screen.size.width, y < screen.size.height else { return }
                            client?.pointer(x: Int(x), y: Int(y), down: true); client?.pointer(x: Int(x), y: Int(y), down: false)
                        }
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            HStack {
                SecureField("Type your Mac password", text: $typed).textContentType(.password).focused($typing).submitLabel(.go).onSubmit(send).textFieldStyle(.roundedBorder)
                Button("Enter", action: send).buttonStyle(.borderedProminent).disabled(typed.isEmpty)
            }.controlSize(.large)
            Text("Tap the password field on the Mac if it isn’t ready for typing. This closes by itself when the Mac unlocks.").font(.callout).foregroundStyle(.secondary)
        }.padding().onAppear { typing = true }
    }
    private func send() { guard !typed.isEmpty else { return }; client?.type(typed); client?.key(ScreenSharingClient.returnKey); typed = "" }

    private func connect() {
        guard let h = model.host else { return }
        busy = true; problem = nil
        let c = ScreenSharingClient(), gate = Gate()
        c.onUpdate = { [weak c] in
            guard let c, gate.pass(), let i = Self.picture(c) else { return }
            DispatchQueue.main.async { screen = i }
        }
        c.onEnd = { e in DispatchQueue.main.async { guard client != nil else { return }; client = nil; screen = nil; problem = e?.message ?? "Screen Sharing closed the connection." } }
        Task {
            do {
                try await c.connect(identity: model.unlocked(), addresses: h.allAddresses, port: h.port, hello: model.hello(.screenSharing), pin: { $0 == h.fingerprint }, user: user, password: password)
                client = c
                c.pointer(x: c.width / 2, y: c.height / 2, down: false)   // wakes the display
            } catch { problem = (error as? WireError)?.message ?? error.localizedDescription }
            password = ""; busy = false
        }
    }
    nonisolated private static func picture(_ c: ScreenSharingClient) -> UIImage? {
        guard let p = CGDataProvider(data: Data(c.pixels) as CFData),
              let i = CGImage(width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: c.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: i)
    }
    /// Ten pictures a second is plenty for a lock screen.
    private final class Gate: @unchecked Sendable {
        private var last = Date.distantPast
        func pass() -> Bool { let n = Date(); guard n.timeIntervalSince(last) > 0.1 else { return false }; last = n; return true }
    }
}

import AppKit
import CoreImage.CIFilterBuiltins
import DenReachHostCore
import DenReachProtocol
import SwiftUI

@main struct DenReachHostApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @StateObject private var model = HostModel.shared
    var body: some Scene {
        MenuBarExtra {
            Panel().environmentObject(model)
        } label: {
            // The icon itself says when someone is connected.
            Image(systemName: model.session != nil ? "rectangle.inset.filled.and.person.filled" : model.needsSetup ? "exclamationmark.triangle" : "macwindow.on.rectangle")
                .accessibilityLabel(model.session.map { "DenReach, \($0.device) is connected" } ?? "DenReach")
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView().environmentObject(model) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ n: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0.processIdentifier != getpid() }
        if !others.isEmpty { exit(0) }   // launchd starts a second copy when "launch at login" is switched on
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        HostModel.shared.start()
        if HostModel.shared.needsSetup || HostModel.shared.devices.isEmpty { PairWindow.show() }
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { PairWindow.show(); return false }
}

/// Setup and pairing share one ordinary window, since a menu bar panel closes when you visit System Settings.
@MainActor enum PairWindow {
    private static var window: NSWindow?
    static func show() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DENREACH_AUTOPAIR"] == "1" { return }
        #endif
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView().environmentObject(HostModel.shared)))
            w.title = "DenReach"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false
            w.center(); window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    static func close() { window?.close() }
}

struct Permissions: View {
    @EnvironmentObject var model: HostModel
    var body: some View {
        row("Screen Recording", "Shows your windows on your phone. Only while you’re connected.", model.state.screenRecording, .screen)
        row("Accessibility", "Lets your phone click, type and read text.", model.state.accessibility, .accessibility)
    }
    private func row(_ t: String, _ why: String, _ ok: Bool, _ p: HostModel.Pane) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ok ? .green : .orange).accessibilityLabel(ok ? "Allowed" : "Not allowed")
            VStack(alignment: .leading, spacing: 2) { Text(t).fontWeight(.medium); Text(why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Spacer()
            if !ok { Button("Allow…") { model.grant(p) } }
        }
        .accessibilityElement(children: .combine)
    }
}

struct Panel: View {
    @EnvironmentObject var model: HostModel
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let p = model.problem { Label(p, systemImage: "exclamationmark.octagon").font(.callout) }
            if let s = model.session {
                HStack {
                    VStack(alignment: .leading) {
                        Text(s.device).font(.headline)
                        Text(s.streaming ? "Viewing and controlling this Mac" : "Connected").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { model.stopSession() }.buttonStyle(.borderedProminent).tint(.red)
                }
            } else {
                Text(model.needsSetup ? "Finish setting up" : model.devices.isEmpty ? "No devices paired" : "Ready for your phone").font(.headline)
            }
            if model.needsSetup { Permissions() }
            Divider()
            if let u = model.state.awakeUntil {
                HStack { Text("Staying awake until \(Date(timeIntervalSince1970: u), style: .time)"); Spacer(); Button("End") { model.stayAwake(0) } }
            } else {
                Menu("Keep this Mac awake") { ForEach([1, 4, 8, 12], id: \.self) { h in Button(h == 1 ? "For 1 hour" : "For \(h) hours") { model.stayAwake(h * 60) } } }
                    .disabled(!model.state.onPower)
                if !model.state.onPower { Text("Needs power. On battery, or with the lid closed, this Mac may sleep and be out of reach.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            HStack {
                Button("Pair a Device…") { model.newOffer(); PairWindow.show() }
                Button("Settings…") { NSApp.activate(ignoringOtherApps: true); openSettings() }
                Spacer()
                Button("Quit Host") { model.quit() }.help("Your phone can’t connect until you open DenReach again.")
            }
        }
        .padding(16).frame(width: 340)
    }
}

struct SetupView: View {
    @EnvironmentObject var model: HostModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let r = model.request {
                Text("Allow “\(r.info.device)” to control this Mac?").font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                Text("It can see your windows, click, type and read shared folders, until you remove it. Only allow a device you’re holding.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Connecting from", value: r.info.address)
                HStack { Spacer(); Button("Don’t Allow", role: .cancel) { r.answer(false) }.keyboardShortcut(.defaultAction); Button("Allow") { r.answer(true); PairWindow.close() } }
            } else if model.needsSetup {
                Text("Two permissions").font(.title2.bold())
                Text("macOS asks for each separately. This page updates by itself.").foregroundStyle(.secondary)
                Permissions()
                Text("If macOS says to quit and reopen DenReach, do that once.").font(.callout).foregroundStyle(.secondary)
            } else if let o = model.offer {
                Text("Scan with DenReach on your phone").font(.title2.bold())
                HStack(alignment: .top, spacing: 20) {
                    QR(text: o.link.url.absoluteString).frame(width: 200, height: 200)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("No camera?").font(.headline)
                        Text("Choose “Enter code” in the app and type:").fixedSize(horizontal: false, vertical: true)
                        Text(o.code.text).font(.system(.title3, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Text("The code also proves this is your Mac.").font(.callout).foregroundStyle(.secondary)
                        Text("Expires in \(o.link.expires, style: .timer)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                HStack { Spacer(); Button("Done") { model.cancelOffer(); PairWindow.close() } }
            } else {
                Text(model.devices.isEmpty ? "Pair your phone" : "Pair another device").font(.title2.bold())
                Text("Install DenReach on it, then show the code here.").foregroundStyle(.secondary)
                Toggle("Open DenReach when I log in", isOn: .init(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                HStack { Spacer(); Button("Show Code") { model.newOffer() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
            }
        }
        .padding(24).frame(width: 480)
    }
}

struct QR: View {
    let text: String
    var body: some View {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8); f.correctionLevel = "M"
        let img = f.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
        return Group { if let img { Image(decorative: img, scale: 1).interpolation(.none).resizable().padding(10).background(.white).accessibilityLabel("Pairing code") } }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: HostModel
    var body: some View {
        TabView {
            devices.tabItem { Label("Devices", systemImage: "iphone") }
            files.tabItem { Label("Files", systemImage: "folder") }
            options.tabItem { Label("Options", systemImage: "gearshape") }
            diagnostics.tabItem { Label("Diagnostics", systemImage: "stethoscope") }
        }
        .frame(width: 520, height: 380)
    }
    private var devices: some View {
        Form {
            if model.devices.isEmpty { Text("Nothing is paired yet.").foregroundStyle(.secondary) }
            ForEach(model.devices) { d in
                HStack {
                    VStack(alignment: .leading) { Text(d.name); Text("Last connected \(d.lastSeen, style: .relative) ago").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Toggle("Files", isOn: .init(get: { d.files }, set: { model.setFiles($0, d) })).toggleStyle(.switch).controlSize(.small)
                    Button("Remove", role: .destructive) { model.revoke(d) }
                }
            }
            Section { Text("Removing a device disconnects it at once. Files it already saved stay on it.").font(.callout).foregroundStyle(.secondary); Button("Pair a Device…") { model.newOffer(); PairWindow.show() } }
        }.formStyle(.grouped)
    }
    private var files: some View {
        Form {
            Section("Shared folders, read only") {
                ForEach(model.settings.folders) { f in
                    HStack { Label(f.url.lastPathComponent, systemImage: "folder").help(f.url.path); Spacer(); Button("Stop Sharing") { model.settings.folders.removeAll { $0.id == f.id } } }
                }
                Button("Share a Folder…") { model.shareFolder() }
            }
            Text("Nothing is shared until you add it. Hidden files and links are never sent.").font(.callout).foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }
    private var options: some View {
        Form {
            Toggle("Open DenReach when I log in", isOn: .init(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            Toggle(isOn: .init(get: { model.settings.allowFit }, set: { model.settings.allowFit = $0 })) {
                Text("Fit windows"); Text("Your phone can make one window narrower while you use it. It goes back when you’re done, unless you’ve moved it.")
            }
            Toggle(isOn: .init(get: { model.settings.allowAudio }, set: { model.settings.allowAudio = $0 })) {
                Text("Sound"); Text("Your phone can play this Mac’s sound.")
            }
            Toggle(isOn: .init(get: { model.settings.allowUnlock }, set: { model.settings.allowUnlock = $0 })) {
                Text("Unlock through Screen Sharing"); Text("When this Mac is locked, your phone can reach macOS Screen Sharing through DenReach’s encrypted connection. You type your Mac name and password on the phone each time. DenReach doesn’t keep them.")
            }
            if model.settings.allowUnlock { Button("Turn on Screen Sharing in System Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!) } }
        }.formStyle(.grouped)
    }
    private var diagnostics: some View {
        Form {
            Permissions()
            LabeledContent("Listening on port", value: model.server.map { String($0.port) } ?? "Not listening")
            LabeledContent("Addresses") { Text(HostModel.addresses().joined(separator: "\n")).textSelection(.enabled).multilineTextAlignment(.trailing) }
            LabeledContent("macOS", value: ProcessInfo.processInfo.operatingSystemVersionString)
            LabeledContent("DenReach", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        }.formStyle(.grouped)
    }
}

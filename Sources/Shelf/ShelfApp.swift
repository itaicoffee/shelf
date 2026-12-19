import SwiftUI
import ServiceManagement
import ShelfCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var store: LibraryStore?

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { Self.store?.importURLs(urls) }
    }

    // Keep running in the menu bar so a plugged-in Kindle still syncs with the window closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct ShelfApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store: LibraryStore
    @State private var kindle: KindleController

    init() {
        let s = LibraryStore()
        _store = State(initialValue: s)
        _kindle = State(initialValue: KindleController(store: s))
        AppDelegate.store = s
    }

    var body: some Scene {
        Window("Shelf", id: "main") {
            ContentView()
                .environment(store)
                .environment(kindle)
                .frame(minWidth: 760, minHeight: 480)
                .background(FirstLaunchSizer())
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Books…") { store.showImporter = true }.keyboardShortcut("o")
            }
            CommandMenu("Kindle") {
                Button("Sync Now") { kindle.sync() }
                    .keyboardShortcut("k")
                    .disabled(kindle.device == nil || kindle.syncing)
                Button("Eject") { kindle.eject() }
                    .keyboardShortcut("e")
                    .disabled(kindle.device == nil || kindle.device?.isMTP == true || kindle.syncing)
            }
        }

        MenuBarExtra {
            MenuBarContent().environment(store).environment(kindle)
        } label: {
            Image(systemName: kindle.syncing ? "arrow.triangle.2.circlepath" : "books.vertical")
        }

        Settings {
            SettingsView().environment(store)
        }
    }
}

struct MenuBarContent: View {
    @Environment(LibraryStore.self) private var store
    @Environment(KindleController.self) private var kindle
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("\(store.books.count) books")
        Text(kindle.device == nil ? "Kindle not connected" : "Kindle: \(kindle.statusLine)")
        Divider()
        Button("Sync Kindle Now") { kindle.sync() }.disabled(kindle.device == nil || kindle.syncing)
        Button("Eject Kindle") { kindle.eject() }.disabled(kindle.device == nil || kindle.device?.isMTP == true || kindle.syncing)
        Divider()
        Button("Open Shelf") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Show Library in Finder") { NSWorkspace.shared.open(store.root) }
        Divider()
        Button("Quit Shelf") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct SettingsView: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("autoSync") private var autoSync = true
    @AppStorage("sendNewBooks") private var sendNewBooks = true
    @AppStorage("importFromKindle") private var importFromKindle = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                LabeledContent("Library") {
                    HStack {
                        Text(store.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Change…") { pickFolder() }
                    }
                }
            }
            Section("Kindle") {
                Toggle("Sync automatically when connected", isOn: $autoSync)
                Toggle("Send newly added books to Kindle", isOn: $sendNewBooks)
                Toggle("Copy books found on Kindle to this Mac", isOn: $importFromKindle)
            }
            Section {
                Toggle("Open at login (lives in the menu bar)", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize()
    }

    private func pickFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Use as Library"
        if p.runModal() == .OK, let url = p.url { store.switchRoot(url) }
    }
}

/// First launch: open roomy and centered (SwiftUI otherwise starts near the minimum size).
private struct FirstLaunchSizer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !UserDefaults.standard.bool(forKey: "sizedOnce") else { return }
            UserDefaults.standard.set(true, forKey: "sizedOnce")
            DispatchQueue.main.async {
                guard let v = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
                let size = NSSize(width: min(1180, v.width - 40), height: min(780, v.height - 40))
                w.setFrame(NSRect(x: v.midX - size.width / 2, y: v.midY - size.height / 2, width: size.width, height: size.height), display: true)
            }
        }
    }
}

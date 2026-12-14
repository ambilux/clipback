import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        // Snapshot modes render parts of the UI to PNG and exit (no recording).
        // Add `demo` to use default settings instead of this Mac's saved ones.
        if args.contains("demo") {
            UserDefaults.standard.setVolatileDomain(
                ["saveFolder": AppModel.defaultFolder.path, "clipSeconds": 30, "resolution": "p1080",
                 "fps": 60, "videoQuality": "medium", "codec": "h264", "recordAudio": true,
                 "recordMicrophone": false, "captureSource": "display", "displayID": 0,
                 "microphoneID": "", "checkForUpdates": true, "shortcut": "controlShiftC",
                 "saveSound": "Glass"],
                forName: UserDefaults.argumentDomain
            )
        }
        if let i = args.firstIndex(of: "--snapshot-menubar-icon"), i + 1 < args.count {
            MainActor.assumeIsolated { Snapshot.renderMenuBarIcon(to: args[i + 1]) }
            return
        }
        if let i = args.firstIndex(of: "--snapshot-library"), i + 1 < args.count {
            MainActor.assumeIsolated {
                Snapshot.renderLibrary(to: args[i + 1], dark: args.contains("dark"))
            }
            return
        }
        if let i = args.firstIndex(of: "--snapshot-settings"), i + 1 < args.count {
            MainActor.assumeIsolated {
                Snapshot.renderSettings(to: args[i + 1], dark: args.contains("dark"))
            }
            return
        }
        ClipbackApp.main()
    }
}

struct ClipbackApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(nsImage: model.menuBarImage)
        }
        .menuBarExtraStyle(.menu)

        Window("Clipback Settings", id: AppWindows.settings) {
            SettingsView(model: model)
                .background(WindowProbe { AppWindows.configure($0, closeButtonOnly: true) })
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        Window("Clips", id: AppWindows.library) {
            LibraryView(model: model)
                .background(WindowProbe { AppWindows.configure($0, closeButtonOnly: false) })
        }
        .defaultSize(width: 1000, height: 640)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            // "Clipback → About Clipback" in the menu bar while a window is open
            CommandGroup(replacing: .appInfo) {
                Button("About Clipback") { AboutPanel.show() }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.launch()
        }
    }
}

// MARK: - Menu

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.statusText)
        if let message = model.message {
            Text(message)
        }
        if let update = model.availableUpdate {
            Button("Update Available (\(update.label))…") { model.openAvailableUpdate() }
        }

        Button(model.isSaving
               ? "Saving…"
               : "Save Last \(AppModel.lengthLabel(model.clipSeconds))   \(model.shortcut.label)") {
            model.saveClip()
        }
        .disabled(model.status != .recording || model.isSaving)

        switch model.status {
        case .needsPermission:
            Button("Open Screen Recording Settings…") { model.openPermissionSettings() }
            Button("Try Again") { model.restart() }
        case .needsApp:
            Button("Choose App in Settings…") { AppWindows.show(AppWindows.settings, using: openWindow) }
        case .failed:
            Button("Try Again") { model.restart() }
        case .paused:
            Button("Resume Recording") { model.restart() }
        case .recording, .starting, .waitingForApp:
            Button("Pause Recording") { model.pause() }
        }
        if model.microphonePermissionDenied {
            Text("Microphone access is off")
            Button("Open Microphone Settings…") { model.openMicrophoneSettings() }
        }

        Divider()

        if !model.recentClips.isEmpty {
            Section("Recent Clips") {
                ForEach(model.recentClips) { clip in
                    Menu(clip.dateText) {
                        Button("Play") { model.open(clip.url) }
                        Button("Show in Finder") { model.reveal(clip.url) }
                        Button("Copy") { model.copy(clip) }
                    }
                }
            }
        }

        // ⌘L, ⌘, and ⌘Q only work while this menu is open, so they never clash with other apps.
        Button("Show All Clips…") { AppWindows.show(AppWindows.library, using: openWindow) }
            .keyboardShortcut("l")
        Button("Open Clips Folder") { model.openSaveFolder() }

        Divider()

        Button("Settings…") { AppWindows.show(AppWindows.settings, using: openWindow) }
            .keyboardShortcut(",")

        Button("About Clipback") { AboutPanel.show() }
        Button("Quit Clipback") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - About

/// The standard About window, with a small credit line under the version (as in Sprawl).
@MainActor
enum AboutPanel {
    static func show() {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        // A menu bar app may not be in front; make sure the panel is. It's either a new
        // window or, if it was opened before, the visible "About" panel.
        let panels = NSApp.windows.filter {
            !before.contains(ObjectIdentifier($0)) || ($0.isVisible && $0.className.contains("About"))
        }
        panels.forEach { $0.orderFrontRegardless() }
    }

    static var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let plain: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString(string: "Made by ", attributes: plain)
        var link = plain
        link[.link] = URL(string: "https://github.com/ambilux")!
        text.append(NSAttributedString(string: "@ambilux", attributes: link))
        text.append(NSAttributedString(string: " on GitHub", attributes: plain))
        return text
    }
}

// MARK: - Settings window behavior

/// Opens Clipback's windows in front of other apps and keeps the Dock icon
/// only while one of them is open.
@MainActor
enum AppWindows {
    static let settings = "settings"
    static let library = "library"

    private static let windows = NSHashTable<NSWindow>.weakObjects()
    private static var lastShown: String?

    static func show(_ id: String, using openWindow: OpenWindowAction) {
        // A menu bar app is an "accessory" app, which macOS sometimes leaves behind the
        // active app. While a window is open Clipback becomes a normal app (with a Dock
        // icon), so the window reliably comes to the front.
        NSApp.setActivationPolicy(.regular)
        lastShown = id
        openWindow(id: id)
        DispatchQueue.main.async { bringToFront(id) }
    }

    static func configure(_ window: NSWindow, closeButtonOnly: Bool) {
        guard !windows.contains(window) else { return }
        windows.add(window)
        if closeButtonOnly {
            window.styleMask.remove([.miniaturizable, .resizable])
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
        }
        window.collectionBehavior.insert(.moveToActiveSpace)
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                let closing = note.object as? NSWindow
                let othersOpen = windows.allObjects.contains { $0 !== closing && $0.isVisible }
                if !othersOpen { _ = NSApp.setActivationPolicy(.accessory) }
            }
        }
        if let lastShown { bringToFront(lastShown) }
    }

    private static func bringToFront(_ id: String) {
        NSApp.activate()
        let window = windows.allObjects.first { $0.identifier?.rawValue.hasPrefix(id) == true }
            ?? windows.allObjects.last
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

/// Hands the NSWindow that hosts a SwiftUI view to `onWindow`.
struct WindowProbe: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

// MARK: - Settings content

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: -12) {
            Form {
                Section {
                    Picker("Record", selection: $model.captureSource) {
                        ForEach(CaptureSource.allCases) { Text($0.label).tag($0) }
                    }
                    if model.captureSource == .display {
                        Picker("Display", selection: $model.displayID) {
                            Text("Main display (with menu bar)").tag(UInt32(0))
                            ForEach(model.availableDisplays) { Text($0.name).tag($0.id) }
                            if model.displayID != 0 && !model.availableDisplays.contains(where: { $0.id == model.displayID }) {
                                Text("\(model.savedDisplayName) (not connected)")
                                    .tag(model.displayID)
                            }
                        }
                    } else {
                        Picker("Application", selection: $model.appBundleID) {
                            if model.appBundleID.isEmpty {
                                Text("Choose an app…").tag("")
                            }
                            ForEach(model.runningApps) { Text($0.name).tag($0.id) }
                            if !model.appBundleID.isEmpty && !model.runningApps.contains(where: { $0.id == model.appBundleID }) {
                                Text("\(model.selectedAppName) (not running)")
                                    .tag(model.appBundleID)
                            }
                        }
                    }
                    Picker("Clip length", selection: $model.clipSeconds) {
                        ForEach(AppModel.clipLengths, id: \.self) { Text(AppModel.lengthLabel($0)).tag($0) }
                    }
                    Picker("Resolution", selection: $model.resolution) {
                        ForEach(Resolution.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Frame rate", selection: $model.fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    Picker("Quality", selection: $model.videoQuality) {
                        ForEach(VideoQuality.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Format", selection: $model.codec) {
                        ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Recording")
                } footer: {
                    Text(model.captureSource == .application
                         ? "Single app excludes notifications and other windows. Changing these restarts the buffer."
                         : "Changing these restarts the buffer, so the seconds before the change are not kept.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Audio") {
                    Toggle("Record Mac sound", isOn: $model.recordAudio)
                    Toggle("Record microphone", isOn: $model.recordMicrophone)
                    if model.recordMicrophone {
                        Picker("Microphone", selection: $model.microphoneID) {
                            Text("System default").tag("")
                            ForEach(model.microphones) { Text($0.name).tag($0.id) }
                            if !model.microphoneID.isEmpty && !model.microphones.contains(where: { $0.id == model.microphoneID }) {
                                Text("\(model.savedMicrophoneName) (not connected)")
                                    .tag(model.microphoneID)
                            }
                        }
                        if model.microphonePermissionDenied {
                            HStack {
                                Text("Allow microphone access in System Settings.")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Open Settings…") { model.openMicrophoneSettings() }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 415)
            .fixedSize(horizontal: false, vertical: true)

            Form {
                Section {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text((model.saveFolder.path as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Change…") { model.chooseSaveFolder() }
                        }
                    }
                    HStack {
                        Button("Show in Finder") { model.openSaveFolder() }
                        Spacer()
                        if model.saveFolder.standardizedFileURL != AppModel.defaultFolder.standardizedFileURL {
                            Button("Use Default Folder") { model.resetSaveFolder() }
                        }
                    }
                    Picker("Shortcut to save", selection: $model.shortcut) {
                        ForEach(ShortcutPreset.allCases) { preset in
                            let taken = model.shortcutsUsedByMacOS.contains(preset)
                            Text(taken ? "\(preset.label)  (used by macOS)" : preset.label)
                                .tag(preset)
                                .selectionDisabled(taken)
                        }
                    }
                    HStack {
                        Text("Fullscreen games")
                        Spacer()
                        if model.hasFullscreenShortcutAccess {
                            Label("Ready", systemImage: "checkmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Allow Input Monitoring…") { model.requestFullscreenShortcutAccess() }
                        }
                    }
                    Picker("Sound when saved", selection: $model.saveSound) {
                        Text("None").tag("")
                        Divider()
                        ForEach(AppModel.systemSounds, id: \.self) { Text($0).tag($0) }
                    }
                } header: {
                    Text("Saving")
                } footer: {
                    Text(model.shortcutNote
                         ?? "None of these replace a macOS shortcut. While Clipback runs, the chosen keys save a clip in every app.")
                        .font(.footnote)
                        .foregroundStyle(model.shortcutNote == nil ? Color.secondary : Color.orange)
                }

                Section("General") {
                    Toggle("Launch at login", isOn: $model.launchAtLogin)
                    Toggle("Check for updates", isOn: $model.checkForUpdates)
                    HStack {
                        Button("Check Now") { model.checkForUpdatesNow() }
                            .disabled(model.isCheckingUpdates)
                        Spacer()
                        if let update = model.availableUpdate {
                            Button("Update (\(update.label))…") { model.openAvailableUpdate() }
                        } else if let text = model.updateStatusText {
                            Text(text)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 415)
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize()
        .onAppear { model.refreshDevices() }
    }
}

// MARK: - Snapshots (README images and layout checks)

@MainActor
enum Snapshot {
    /// The settings window with its title bar, rounded corners and a soft shadow.
    static func renderSettings(to path: String, dark: Bool) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        // Draw controls as in a focused window (an offscreen window is never key).
        let content = NSHostingView(rootView: SettingsView(model: AppModel.shared)
            .environment(\.controlActiveState, .key))
        content.frame.size = content.fittingSize
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "Clipback Settings"
        window.contentView = content
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2
        let bounds = frameView.bounds
        guard let windowRep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        frameView.cacheDisplay(in: bounds, to: windowRep)
        let windowImage = NSImage(size: bounds.size)
        windowImage.addRepresentation(windowRep)

        let padding: CGFloat = 48
        let canvasSize = NSSize(width: bounds.width + padding * 2, height: bounds.height + padding * 2)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvasSize.width * scale),
                                   pixelsHigh: Int(canvasSize.height * scale), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = canvasSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = NSRect(x: padding, y: padding, width: bounds.width, height: bounds.height)
        let shape = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -12)
        shadow.set()
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        shape.addClip()
        windowImage.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()

        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("Wrote \(path) (window \(Int(bounds.width))×\(Int(bounds.height)))")
    }

    /// The Clips window (1000×640) with the clips from the save folder
    /// (pass `-saveFolder <path>` to point it at test clips).
    static func renderLibrary(to path: String, dark: Bool) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let model = AppModel.shared
        model.reloadClips()

        // Load thumbnails first so the snapshot shows them.
        var done = false
        let clips = model.clips
        Task.detached {
            for clip in clips { _ = await ThumbnailCache.shared.load(clip.url) }
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        let view = NSHostingView(rootView: LibraryView(model: model)
            .environment(\.controlActiveState, .key))
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = view
        window.title = "Clips"
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("Wrote \(path) with \(clips.count) clips")
    }

    /// The menu bar icon at 8× on a light and a dark strip, to check it reads well.
    static func renderMenuBarIcon(to path: String) {
        let scale: CGFloat = 8
        let size = 18 * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size * 4), pixelsHigh: Int(size),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext
        let cells: [(background: CGFloat, ink: CGFloat, alpha: CGFloat)] = [
            (0.93, 0, 1), (0.93, 0, 0.4), (0.12, 1, 1), (0.12, 1, 0.4),
        ]
        for (i, cell) in cells.enumerated() {
            let rect = CGRect(x: CGFloat(i) * size, y: 0, width: size, height: size)
            ctx.setFillColor(CGColor(gray: cell.background, alpha: 1))
            ctx.fill(rect)
            Logo.draw(in: ctx, rect: rect.insetBy(dx: 0.5 * scale, dy: 0.5 * scale),
                      color: CGColor(gray: cell.ink, alpha: cell.alpha))
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("Wrote \(path)")
    }
}

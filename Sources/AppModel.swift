import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import ServiceManagement
import SwiftUI

enum CaptureSource: String, CaseIterable, Identifiable {
    case display, application

    var id: String { rawValue }

    var label: String {
        switch self {
        case .display: return "Display"
        case .application: return "Single app"
        }
    }
}

enum Resolution: String, CaseIterable, Identifiable {
    case p720, p1080, p1440, native

    var id: String { rawValue }

    var label: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p1440: return "1440p"
        case .native: return "Native (full Retina)"
        }
    }

    var maxHeight: Int {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        case .p1440: return 1440
        case .native: return 0
        }
    }
}

enum VideoQuality: String, CaseIterable, Identifiable {
    case low, medium, high

    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return "Low – small files"
        case .medium: return "Medium"
        case .high: return "High – sharpest"
        }
    }

    var bitsPerPixel: Double {
        switch self {
        case .low: return 0.06
        case .medium: return 0.1
        case .high: return 0.16
        }
    }
}

/// Shortcut choices. Picked so they don't collide with macOS, the standard
/// text-editing keys (⌃A, ⌃E, ⌃K, …), common app shortcuts (which use ⌘) or
/// popular window tools like Rectangle (⌃⌥ + letter).
/// On top of that, `isUsedByMacOS` checks this Mac's own system shortcuts.
enum ShortcutPreset: String, CaseIterable, Identifiable {
    case controlShiftC, controlShiftS, controlShiftX, controlOptionCommandC

    var id: String { rawValue }

    var label: String {
        switch self {
        case .controlShiftC: return "⌃⇧C"
        case .controlShiftS: return "⌃⇧S"
        case .controlShiftX: return "⌃⇧X"
        case .controlOptionCommandC: return "⌃⌥⌘C"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .controlShiftC, .controlOptionCommandC: return UInt32(kVK_ANSI_C)
        case .controlShiftS: return UInt32(kVK_ANSI_S)
        case .controlShiftX: return UInt32(kVK_ANSI_X)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .controlShiftC, .controlShiftS, .controlShiftX: return UInt32(controlKey | shiftKey)
        case .controlOptionCommandC: return UInt32(controlKey | optionKey | cmdKey)
        }
    }

    var isUsedByMacOS: Bool {
        HotKey.isUsedByMacOS(keyCode: keyCode, modifiers: modifiers)
    }
}

struct Clip: Identifiable, Hashable {
    let url: URL
    let created: Date
    let bytes: Int64

    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
    var dateText: String { created.formatted(date: .abbreviated, time: .shortened) }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    var folderText: String {
        (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    static let clipLengths = [15, 30, 45, 60, 90, 120, 180, 300]
    static let isSnapshot = CommandLine.arguments.contains { $0.hasPrefix("--snapshot") }
    static let defaultFolder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Clipback", isDirectory: true)

    enum Status: Equatable {
        case starting, recording, paused, needsPermission
        case needsApp
        case waitingForApp(String)
        case failed(String)
    }

    @Published private(set) var status: Status = .starting
    @Published private(set) var isSaving = false
    @Published private(set) var flashSaved = false
    @Published private(set) var microphonePermissionDenied = false
    @Published private(set) var hasFullscreenShortcutAccess = HotKey.canListenEvents
    @Published private(set) var availableDisplays: [DisplayOption] = []
    @Published private(set) var runningApps: [AppOption] = []
    @Published private(set) var microphones: [MicrophoneOption] = []
    @Published private(set) var availableUpdate: UpdateChecker.UpdateInfo?
    @Published private(set) var isCheckingUpdates = false
    @Published private(set) var updateStatusText: String?
    /// Every saved clip that still exists, newest first, from all folders ever used.
    @Published private(set) var clips: [Clip] = []
    var recentClips: [Clip] { Array(clips.prefix(5)) }
    @Published private(set) var message: String?

    // Settings that change how the screen is recorded restart the recorder.
    @Published var captureSource: CaptureSource {
        didSet { defaults.set(captureSource.rawValue, forKey: "captureSource"); restart() }
    }
    /// Display to record: 0 = whichever display has the menu bar.
    @Published var displayID: UInt32 {
        didSet {
            defaults.set(Int(displayID), forKey: "displayID")
            defaults.set(Self.displays().first { $0.id == displayID }?.name, forKey: "displayName")
            restart()
        }
    }
    /// Bundle ID of the single app to record when `captureSource == .application`.
    @Published var appBundleID: String {
        didSet {
            defaults.set(appBundleID, forKey: "appBundleID")
            if let name = Self.runningApplications().first(where: { $0.id == appBundleID })?.name {
                defaults.set(name, forKey: "appName")
            }
            restart()
        }
    }
    @Published var clipSeconds: Int {
        didSet { defaults.set(clipSeconds, forKey: "clipSeconds"); restart() }
    }
    @Published var resolution: Resolution {
        didSet { defaults.set(resolution.rawValue, forKey: "resolution"); restart() }
    }
    @Published var fps: Int {
        didSet { defaults.set(fps, forKey: "fps"); restart() }
    }
    @Published var videoQuality: VideoQuality {
        didSet { defaults.set(videoQuality.rawValue, forKey: "videoQuality"); restart() }
    }
    @Published var codec: VideoCodec {
        didSet { defaults.set(codec.rawValue, forKey: "codec"); restart() }
    }
    @Published var recordAudio: Bool {
        didSet { defaults.set(recordAudio, forKey: "recordAudio"); restart() }
    }
    @Published var recordMicrophone: Bool {
        didSet { defaults.set(recordMicrophone, forKey: "recordMicrophone"); restart() }
    }
    /// Microphone device uniqueID; empty = system default microphone.
    @Published var microphoneID: String {
        didSet {
            defaults.set(microphoneID, forKey: "microphoneID")
            defaults.set(Self.availableMicrophones().first { $0.id == microphoneID }?.name, forKey: "microphoneName")
            if recordMicrophone { restart() }
        }
    }

    // Settings that don't need a restart.
    @Published var saveFolder: URL {
        didSet { defaults.set(saveFolder.path, forKey: "saveFolder"); reloadClips() }
    }
    @Published var shortcut: ShortcutPreset {
        didSet { defaults.set(shortcut.rawValue, forKey: "shortcut"); registerShortcut() }
    }
    /// System sound played after a clip is saved. Empty means no sound.
    @Published var saveSound: String {
        didSet {
            defaults.set(saveSound, forKey: "saveSound")
            Self.play(saveSound)
        }
    }
    @Published var launchAtLogin: Bool {
        didSet { applyLaunchAtLogin() }
    }
    @Published var checkForUpdates: Bool {
        didSet {
            defaults.set(checkForUpdates, forKey: "checkForUpdates")
            scheduleUpdateChecks()
        }
    }

    /// Presets that macOS already uses on this Mac (checked once at launch).
    let shortcutsUsedByMacOS = Set(ShortcutPreset.allCases.filter(\.isUsedByMacOS))

    private let defaults = UserDefaults.standard
    private let recorder = ReplayRecorder()
    private var hotKey: HotKey?
    private var restartTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0
    private static let retryDelays = [2, 5, 10, 15, 30]
    private var updateTask: Task<Void, Never>?
    private var launched = false

    private init() {
        let d = UserDefaults.standard
        captureSource = CaptureSource(rawValue: d.string(forKey: "captureSource") ?? "") ?? .display
        displayID = UInt32(d.integer(forKey: "displayID"))
        appBundleID = d.string(forKey: "appBundleID") ?? ""
        clipSeconds = d.object(forKey: "clipSeconds") as? Int ?? 30
        resolution = Resolution(rawValue: d.string(forKey: "resolution") ?? "") ?? .p1080
        fps = d.object(forKey: "fps") as? Int ?? 60
        videoQuality = VideoQuality(rawValue: d.string(forKey: "videoQuality") ?? "") ?? .medium
        codec = VideoCodec(rawValue: d.string(forKey: "codec") ?? "") ?? .h264
        recordAudio = d.object(forKey: "recordAudio") as? Bool ?? true
        recordMicrophone = d.object(forKey: "recordMicrophone") as? Bool ?? false
        microphoneID = d.string(forKey: "microphoneID") ?? ""
        if let path = d.string(forKey: "saveFolder") {
            saveFolder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            saveFolder = Self.defaultFolder
        }
        shortcut = ShortcutPreset(rawValue: d.string(forKey: "shortcut") ?? "") ?? .controlShiftC
        if let sound = d.string(forKey: "saveSound") {
            saveSound = sound.isEmpty || Self.systemSounds.contains(sound) ? sound : "Glass"
        } else {
            // Older versions only had an on/off switch.
            saveSound = (d.object(forKey: "playSound") as? Bool ?? true) ? "Glass" : ""
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        checkForUpdates = d.object(forKey: "checkForUpdates") as? Bool ?? true
        refreshDevices()
    }

    /// The sounds macOS ships with (Glass, Ping, Pop, …), sorted by name.
    static let systemSounds: [String] = {
        let folder = URL(fileURLWithPath: "/System/Library/Sounds")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let names = files.map { $0.deletingPathExtension().lastPathComponent }
        return names.isEmpty ? ["Glass"] : names.sorted()
    }()

    static func play(_ name: String) {
        guard !name.isEmpty, let sound = NSSound(named: NSSound.Name(name)) else { return }
        sound.stop()  // restart it if it's still playing
        sound.play()
    }

    // MARK: Lifecycle

    func launch() {
        launched = true
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        reloadClips()
        registerShortcut()

        recorder.onUnexpectedStop = { [weak self] error in
            Task { @MainActor in self?.captureStopped(error) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeRestart() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeRestart() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeRestart() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeRestart() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor in self?.appLaunched(bundleID) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor in self?.appTerminated(bundleID) }
        }
        // macOS also sends this when only the Dock or menu bar changes (for example when
        // Clipback's Dock icon appears with a window). Restart only if the display really
        // changed, otherwise the buffer would be thrown away for nothing.
        recordedDisplay = mainDisplaySignature()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.screenParametersChanged() }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.audioDevicesChanged() }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.audioDevicesChanged() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.checkMicrophonePermissionAfterReturn() }
        }

        restart()
        UpdateNotifier.shared.install()
        scheduleUpdateChecks()
    }

    func restart(isRetry: Bool = false) {
        guard launched else { return }
        retryTask?.cancel()
        retryTask = nil
        if !isRetry {
            wakeTask?.cancel()
            wakeTask = nil
            retryAttempt = 0
        }
        refreshDevices()

        let target: CaptureTarget
        switch captureSource {
        case .display:
            target = .display(resolvedDisplayID)
        case .application:
            guard !appBundleID.isEmpty else {
                let previous = restartTask
                restartTask = Task {
                    await previous?.value
                    await recorder.stop()
                    status = .needsApp
                }
                return
            }
            guard Self.isAppRunning(appBundleID) else {
                let name = selectedAppName
                let previous = restartTask
                restartTask = Task {
                    await previous?.value
                    await recorder.stop()
                    status = .waitingForApp(name)
                }
                return
            }
            target = .application(bundleID: appBundleID)
        }

        let wantMic = recordMicrophone
        let chosenMicID = resolvedMicrophoneID
        let baseSettings = CaptureSettings(
            bufferSeconds: Double(clipSeconds),
            maxHeight: resolution.maxHeight,
            fps: fps,
            captureAudio: recordAudio,
            captureMicrophone: wantMic,
            microphoneID: chosenMicID,
            target: target,
            codec: codec,
            bitsPerPixel: videoQuality.bitsPerPixel
        )
        let previous = restartTask
        status = .starting
        restartTask = Task {
            await previous?.value
            var settings = baseSettings
            if wantMic {
                let granted = await ensureMicrophoneAccess()
                settings.captureMicrophone = granted
                microphonePermissionDenied = !granted
            } else {
                microphonePermissionDenied = false
            }
            do {
                try await recorder.start(settings)
                retryAttempt = 0
                status = .recording
            } catch ClipError.appNotRunning {
                status = .waitingForApp(selectedAppName)
            } catch {
                if CGPreflightScreenCaptureAccess() {
                    status = .failed(error.localizedDescription)
                    scheduleRetry()
                } else {
                    status = .needsPermission
                }
            }
        }
    }

    private func ensureMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func checkMicrophonePermissionAfterReturn() {
        refreshFullscreenShortcutAccess()
        guard recordMicrophone, microphonePermissionDenied,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        microphonePermissionDenied = false
        restartUnlessPaused()
    }

    private func refreshFullscreenShortcutAccess() {
        let granted = HotKey.canListenEvents
        hasFullscreenShortcutAccess = granted
        if granted && launched && hotKey?.hasFullscreenAccess != true {
            registerShortcut()
        }
    }

    func pause() {
        wakeTask?.cancel()
        wakeTask = nil
        retryTask?.cancel()
        retryTask = nil
        retryAttempt = 0
        let previous = restartTask
        restartTask = Task {
            await previous?.value
            await recorder.stop()
            status = .paused
        }
    }

    private func restartUnlessPaused() {
        if status != .paused { restart() }
    }

    /// Gives WindowServer and displays a moment to settle after sleep or unlock,
    /// coalescing multiple wake notifications into a single restart.
    private func scheduleWakeRestart() {
        guard status != .paused else { return }
        retryTask?.cancel()
        retryTask = nil
        wakeTask?.cancel()
        wakeTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, status != .paused else { return }
            Log.write("woke from sleep/lock, restarting capture")
            restart()
        }
    }

    private func scheduleRetry() {
        guard retryAttempt < Self.retryDelays.count else { return }
        let delay = Self.retryDelays[retryAttempt]
        retryAttempt += 1
        retryTask?.cancel()
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            if case .failed = status {
                Log.write("retrying capture (attempt \(retryAttempt))")
                restart(isRetry: true)
            }
        }
    }

    private func appLaunched(_ bundleID: String?) {
        refreshRunningApps()
        guard captureSource == .application,
              let bundleID, bundleID == appBundleID,
              status != .paused else { return }
        Task {
            // Give the app a moment to create its first window on the right display.
            try? await Task.sleep(for: .milliseconds(400))
            guard captureSource == .application, appBundleID == bundleID, status != .paused else { return }
            restart()
        }
    }

    private func appTerminated(_ bundleID: String?) {
        refreshRunningApps()
        guard captureSource == .application,
              let bundleID, bundleID == appBundleID,
              !Self.isAppRunning(bundleID),
              status != .paused else { return }
        let name = selectedAppName
        let previous = restartTask
        restartTask = Task {
            await previous?.value
            await recorder.stop()
            if captureSource == .application, appBundleID == bundleID, status != .paused {
                status = .waitingForApp(name)
            }
        }
    }

    private func audioDevicesChanged() {
        refreshMicrophones()
        if recordMicrophone && !microphoneID.isEmpty {
            restartUnlessPaused()
        }
    }

    private var recordedDisplay = ""

    private func screenParametersChanged() {
        refreshDisplays()
        let current = mainDisplaySignature()
        guard current != recordedDisplay else { return }
        Log.write("display changed (\(recordedDisplay) → \(current)), restarting capture")
        recordedDisplay = current
        restartUnlessPaused()
    }

    /// Which display is being recorded and at what size.
    private func mainDisplaySignature() -> String {
        let id = resolvedDisplayID ?? CGMainDisplayID()
        return "\(id):\(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id))"
    }

    // MARK: Displays, apps and microphones

    struct DisplayOption: Identifiable, Hashable {
        let id: UInt32
        let name: String
    }

    struct AppOption: Identifiable, Hashable {
        let id: String  // bundle identifier
        let name: String
    }

    struct MicrophoneOption: Identifiable, Hashable {
        let id: String  // AVCaptureDevice uniqueID
        let name: String
    }

    func refreshDevices() {
        refreshDisplays()
        refreshRunningApps()
        refreshMicrophones()
        checkMicrophonePermissionAfterReturn()
    }

    private func refreshDisplays() {
        availableDisplays = Self.displays()
    }

    private func refreshRunningApps() {
        runningApps = Self.runningApplications()
    }

    private func refreshMicrophones() {
        microphones = Self.availableMicrophones()
    }

    /// All connected displays, named like in System Settings.
    static func displays() -> [DisplayOption] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            return DisplayOption(id: number.uint32Value, name: screen.localizedName)
        }
    }

    /// All open regular applications (excluding Clipback itself), sorted by name.
    static func runningApplications() -> [AppOption] {
        let selfID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var result: [AppOption] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bundleID = app.bundleIdentifier, !bundleID.isEmpty, bundleID != selfID,
                  seen.insert(bundleID).inserted else { continue }
            result.append(AppOption(id: bundleID, name: app.localizedName ?? bundleID))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func isAppRunning(_ bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID && !$0.isTerminated }
    }

    /// All connected audio input devices, sorted by name.
    static func availableMicrophones() -> [MicrophoneOption] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        )
        return session.devices
            .map { MicrophoneOption(id: $0.uniqueID, name: $0.localizedName) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var savedDisplayName: String {
        defaults.string(forKey: "displayName") ?? "Display"
    }

    var selectedAppName: String {
        runningApps.first(where: { $0.id == appBundleID })?.name
            ?? defaults.string(forKey: "appName")
            ?? appBundleID
    }

    var savedMicrophoneName: String {
        defaults.string(forKey: "microphoneName") ?? "Microphone"
    }

    /// The chosen display if it's connected (matched by ID, then by name), else nil = main display.
    var resolvedDisplayID: UInt32? {
        guard displayID != 0 else { return nil }
        let all = Self.displays()
        if all.contains(where: { $0.id == displayID }) { return displayID }
        if let name = defaults.string(forKey: "displayName"), let match = all.first(where: { $0.name == name }) {
            return match.id
        }
        return nil
    }

    /// The chosen microphone if it's connected (matched by ID, then by name), else nil = system default.
    var resolvedMicrophoneID: String? {
        guard !microphoneID.isEmpty else { return nil }
        let all = Self.availableMicrophones()
        if all.contains(where: { $0.id == microphoneID }) { return microphoneID }
        if let name = defaults.string(forKey: "microphoneName"), let match = all.first(where: { $0.name == name }) {
            return match.id
        }
        return nil
    }

    private func captureStopped(_ error: Error) {
        // -3817: the user clicked "Stop" in the system's screen recording indicator.
        if (error as NSError).code == -3817 {
            status = .paused
            return
        }
        if captureSource == .application && !appBundleID.isEmpty && !Self.isAppRunning(appBundleID) {
            status = .waitingForApp(selectedAppName)
            return
        }
        status = .failed(error.localizedDescription)
        scheduleRetry()
    }

    // MARK: Clips

    func saveClip() {
        guard status == .recording, !isSaving else {
            NSSound.beep()
            return
        }
        do {
            try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        } catch {
            message = "Can't use the save folder: \(error.localizedDescription)"
            NSSound.beep()
            return
        }
        isSaving = true
        let url = saveFolder.appendingPathComponent(Self.fileName())
        recorder.saveClip(seconds: Double(clipSeconds), to: url) { [weak self] result in
            Task { @MainActor in self?.finishedSaving(result) }
        }
    }

    private func finishedSaving(_ result: Result<URL, Error>) {
        isSaving = false
        switch result {
        case .success(let url):
            message = nil
            Self.play(saveSound)
            clipHistory = [url.path] + clipHistory
            reloadClips()
            flashSaved = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                flashSaved = false
            }
        case .failure(let error):
            message = "Save failed: \(error.localizedDescription)"
            NSSound.beep()
        }
    }

    /// Paths of all clips Clipback saved, newest first. Independent of the current
    /// save folder, so changing the folder doesn't hide older clips.
    private var clipHistory: [String] {
        get { Self.isSnapshot ? [] : defaults.stringArray(forKey: "clipHistory") ?? [] }
        set {
            guard !Self.isSnapshot else { return }  // snapshots never touch the real history
            defaults.set(Array(newValue.prefix(1000)), forKey: "clipHistory")
        }
    }

    /// Rebuilds the clip list from the history plus any Clipback clips in the
    /// current folder. Clips that were deleted or moved away drop out.
    func reloadClips() {
        let fm = FileManager.default
        var paths = clipHistory
        var folders = [saveFolder]
        if defaults.object(forKey: "clipHistory") == nil {
            folders.append(Self.defaultFolder)  // first run of this version: pick up older clips
        }
        for folder in folders {
            let found = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])) ?? []
            paths += found.filter(Self.isClipFile).map(\.path)
        }

        var seen = Set<String>()
        var result: [Clip] = []
        for path in paths {
            let standardized = (path as NSString).standardizingPath
            guard seen.insert(standardized).inserted,
                  let attributes = try? fm.attributesOfItem(atPath: standardized),
                  (attributes[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            result.append(Clip(
                url: URL(fileURLWithPath: standardized),
                created: (attributes[.creationDate] as? Date) ?? .distantPast,
                bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0
            ))
        }
        result.sort { $0.created > $1.created }
        clips = result
        clipHistory = result.map(\.url.path)
    }

    private static func isClipFile(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "mp4" && url.lastPathComponent.hasPrefix("Clip ")
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Puts the clip file on the clipboard, so it can be pasted into Finder, Discord, Messages, …
    func copy(_ clip: Clip) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([clip.url as NSURL])
    }

    /// Moves the clip to the Trash (can be put back from there).
    func moveToTrash(_ clip: Clip) {
        do {
            try FileManager.default.trashItem(at: clip.url, resultingItemURL: nil)
        } catch {
            message = "Couldn't move to Trash: \(error.localizedDescription)"
            NSSound.beep()
        }
        reloadClips()
    }

    func openSaveFolder() {
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveFolder)
    }

    func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose where Clipback saves clips"
        panel.prompt = "Use This Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = saveFolder
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            saveFolder = url
        }
    }

    func resetSaveFolder() {
        saveFolder = Self.defaultFolder
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
    }

    func openPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestFullscreenShortcutAccess() {
        let granted = CGRequestListenEventAccess()
        hasFullscreenShortcutAccess = granted
        if granted {
            registerShortcut()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Updates

    private func scheduleUpdateChecks() {
        updateTask?.cancel()
        updateTask = nil
        guard launched, checkForUpdates, !Self.isSnapshot else { return }
        updateTask = Task { [weak self] in
            // Wait a few seconds after launch, then check once every 24 hours.
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                await self?.performUpdateCheck(manual: false)
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    func checkForUpdatesNow() {
        guard !isCheckingUpdates else { return }
        Task { await performUpdateCheck(manual: true) }
    }

    func openAvailableUpdate() {
        guard let url = availableUpdate?.url else { return }
        NSWorkspace.shared.open(url)
    }

    private func performUpdateCheck(manual: Bool) async {
        isCheckingUpdates = true
        if manual { updateStatusText = "Checking…" }
        let result = await UpdateChecker.check()
        isCheckingUpdates = false
        switch result {
        case .available(let info):
            availableUpdate = info
            updateStatusText = nil
            Log.write("update available: \(info.label) (\(info.id))")
            if manual || defaults.string(forKey: "notifiedUpdateID") != info.id {
                defaults.set(info.id, forKey: "notifiedUpdateID")
                UpdateNotifier.shared.notify(info)
            }
        case .upToDate:
            availableUpdate = nil
            if manual { updateStatusText = "Up to date" }
        case .failed(let reason):
            Log.write("update check failed: \(reason)")
            if manual { updateStatusText = "Couldn't check right now" }
        }
    }

    private static func fileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "Clip \(formatter.string(from: Date())).mp4"
    }

    // MARK: Settings helpers

    /// Registers the save shortcut, but never takes one that macOS uses.
    /// If the chosen one is taken, falls back to the first free preset.
    private func registerShortcut() {
        hotKey = nil
        if shortcut.isUsedByMacOS,
           let free = ShortcutPreset.allCases.first(where: { !$0.isUsedByMacOS }) {
            shortcut = free  // its didSet registers the free shortcut
            return
        }
        if shortcut.isUsedByMacOS {
            message = "All Clipback shortcuts are used by macOS on this Mac. Use the menu to save."
            return
        }
        hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
            self?.saveClip()
        }
        hasFullscreenShortcutAccess = hotKey?.hasFullscreenAccess ?? HotKey.canListenEvents
        if hotKey == nil {
            message = "Shortcut \(shortcut.label) is already used by another app. Pick another in Settings."
        } else if message?.hasPrefix("Shortcut") == true || message?.hasPrefix("All Clipback") == true {
            message = nil
        }
    }

    /// Shown under the shortcut picker in the settings.
    var shortcutNote: String? {
        if message?.hasPrefix("Shortcut") == true || message?.hasPrefix("All Clipback") == true {
            return message
        }
        return nil
    }

    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            message = "Launch at login: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: Display

    var statusText: String {
        switch status {
        case .starting: return "Starting…"
        case .recording:
            let mic = recordMicrophone && !microphonePermissionDenied
            var subject = ""
            if captureSource == .application && !appBundleID.isEmpty {
                subject = " \(selectedAppName)"
            }
            if mic { subject += " + mic" }
            return "● Recording\(subject) – keeps the last \(Self.lengthLabel(clipSeconds))"
        case .paused: return "Paused"
        case .needsApp: return "Choose an app in Settings"
        case .waitingForApp(let name): return "Waiting for \(name)…"
        case .needsPermission: return "Needs Screen Recording permission"
        case .failed(let message): return "Error: \(message)"
        }
    }

    /// Menu bar icon: the Clipback logo, dimmed while not recording,
    /// a checkmark right after saving, a warning sign on errors.
    var menuBarImage: NSImage {
        if flashSaved { return Self.savedIcon }
        switch status {
        case .recording: return Self.logoIcon
        case .starting, .paused, .needsApp, .waitingForApp: return Self.dimmedLogoIcon
        case .needsPermission, .failed: return Self.warningIcon
        }
    }

    private static let logoIcon = Logo.menuBarImage()
    private static let dimmedLogoIcon = Logo.menuBarImage(dimmed: true)
    private static let savedIcon = symbol("checkmark.circle.fill")
    private static let warningIcon = symbol("exclamationmark.circle")

    private static func symbol(_ name: String) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Clipback") ?? Logo.menuBarImage()
        image.isTemplate = true
        return image
    }

    /// "30 s", "1 min", "1.5 min", "5 min"
    static func lengthLabel(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        if seconds % 30 == 0 { return "\(seconds / 60).5 min" }
        return "\(seconds) s"
    }
}

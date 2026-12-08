import AVFoundation
import AVKit
import SwiftUI

/// The "Clips" window: all saved clips as a thumbnail grid, with a player on the right.
struct LibraryView: View {
    @ObservedObject var model: AppModel
    @State private var selection: Clip.ID?
    /// Plays only after the user picked a clip, not when the window opens.
    @State private var autoplay = false
    @State private var player = AVPlayer()
    @State private var shareAnchor = ViewBox()

    private var selectedClip: Clip? {
        model.clips.first { $0.id == selection }
    }

    var body: some View {
        HSplitView {
            grid
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            detail
                .frame(minWidth: 360, idealWidth: 420, maxWidth: 520, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minHeight: 420)
        .onAppear {
            model.reloadClips()
            if selection == nil { selection = model.clips.first?.id }
        }
        .onChange(of: model.clips) { _, clips in
            if let selection, !clips.contains(where: { $0.id == selection }) {
                autoplay = false
                self.selection = clips.first?.id
            }
        }
    }

    // MARK: Grid

    @ViewBuilder
    private var grid: some View {
        if model.clips.isEmpty {
            ContentUnavailableView(
                "No clips yet",
                systemImage: "film.stack",
                description: Text("Press \(model.shortcut.label) to save the last \(AppModel.lengthLabel(model.clipSeconds)).")
            )
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 14)], spacing: 16) {
                    ForEach(model.clips) { clip in
                        ClipCard(clip: clip, isSelected: clip.id == selection)
                            .overlay {
                                // Clicks, double-clicks, right-click menu and dragging are handled
                                // by AppKit directly: a native file drag is smooth, a SwiftUI one isn't.
                                ClipMouseHandler(
                                    url: clip.url,
                                    onSelect: {
                                        autoplay = true
                                        selection = clip.id
                                    },
                                    onOpen: { model.open(clip.url) },
                                    menuItems: [
                                        ("Open in QuickTime Player", { model.open(clip.url) }),
                                        ("Show in Finder", { model.reveal(clip.url) }),
                                        ("Copy", { model.copy(clip) }),
                                        ("-", {}),
                                        ("Move to Trash", { model.moveToTrash(clip) }),
                                    ]
                                )
                            }
                    }
                }
                .padding(16)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let clip = selectedClip {
            VStack(alignment: .leading, spacing: 14) {
                PlayerView(player: player, url: clip.url, autoplay: autoplay)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .topTrailing) {
                        Button {
                            FullScreenPlayer.show(player: player, on: shareAnchor.view?.window?.screen)
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Full screen (Esc to leave)")
                        .padding(10)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text(clip.dateText)
                        .font(.title3.weight(.semibold))
                    ClipMetaText(clip: clip)
                    Text(clip.folderText)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 8) {
                    Button { model.reveal(clip.url) } label: { Label("Finder", systemImage: "folder") }
                        .help("Show in Finder")
                    Button { model.open(clip.url) } label: { Label("Open", systemImage: "play.rectangle") }
                        .help("Open in QuickTime Player")
                    Button { share(clip) } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .background(AnchorView(box: shareAnchor))
                        .help("Share via AirDrop, Messages, Mail, …")
                    Button(role: .destructive) { model.moveToTrash(clip) } label: {
                        Label("Trash", systemImage: "trash")
                    }
                    .help("Move to Trash (can be put back from there)")
                }
                .labelStyle(.titleAndIcon)
                .fixedSize()

                Text("Tip: drag a clip from the list straight into Discord, Messages or Finder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(18)
        } else {
            ContentUnavailableView("Select a clip", systemImage: "play.rectangle")
        }
    }

    /// The system share menu, shown right under the Share button. Called directly
    /// (instead of SwiftUI's ShareLink, which first builds a preview of the video).
    private func share(_ clip: Clip) {
        guard let anchor = shareAnchor.view else { return }
        let picker = NSSharingServicePicker(items: [clip.url as NSURL])
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }
}

/// Holds a reference to an AppKit view, e.g. to anchor a popover.
final class ViewBox {
    weak var view: NSView?
}

struct AnchorView: NSViewRepresentable {
    let box: ViewBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        box.view = view
    }
}

// MARK: - Card

struct ClipCard: View {
    let clip: Clip
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ClipThumbnail(clip: clip)
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 3)
                }
            Text(clip.dateText)
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Text(clip.sizeText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

struct ClipThumbnail: View {
    let clip: Clip
    @State private var info: ThumbnailCache.Info?

    init(clip: Clip) {
        self.clip = clip
        _info = State(initialValue: ThumbnailCache.shared.cached(clip.url))
    }

    var body: some View {
        Color.black.opacity(0.85)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image = info?.image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else if info == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "film").foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let duration = info?.duration {
                    Text(Self.durationText(duration))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .task(id: clip.url) {
                if info == nil { info = await ThumbnailCache.shared.load(clip.url) }
            }
    }

    static func durationText(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "–:––" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// "0:30 · 47 MB", with the duration loaded in the background if needed.
struct ClipMetaText: View {
    let clip: Clip
    @State private var duration: Double?

    var body: some View {
        Text("\(ClipThumbnail.durationText(duration ?? ThumbnailCache.shared.cached(clip.url)?.duration)) · \(clip.sizeText)")
            .foregroundStyle(.secondary)
            .task(id: clip.url) { duration = await ThumbnailCache.shared.load(clip.url).duration }
    }
}

// MARK: - Mouse handling and drag

/// A transparent AppKit view over a clip card: click selects, double-click opens,
/// right-click shows a menu, and dragging starts a native file drag (to Finder,
/// Discord, Messages, …) with the thumbnail as drag image.
struct ClipMouseHandler: NSViewRepresentable {
    let url: URL
    let onSelect: () -> Void
    let onOpen: () -> Void
    /// Title and action; a title of "-" adds a separator.
    let menuItems: [(String, () -> Void)]

    func makeNSView(context: Context) -> MouseView { MouseView() }

    func updateNSView(_ view: MouseView, context: Context) {
        view.url = url
        view.onSelect = onSelect
        view.onOpen = onOpen
        view.menuItems = menuItems
    }

    final class MouseView: NSView, NSDraggingSource {
        var url: URL?
        var onSelect: () -> Void = {}
        var onOpen: () -> Void = {}
        var menuItems: [(String, () -> Void)] = []
        private var mouseDownEvent: NSEvent?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            onSelect()
            if event.clickCount == 2 { onOpen() }
        }

        override func mouseUp(with event: NSEvent) {
            mouseDownEvent = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let down = mouseDownEvent, let url else { return }
            let dx = event.locationInWindow.x - down.locationInWindow.x
            let dy = event.locationInWindow.y - down.locationInWindow.y
            guard dx * dx + dy * dy > 16 else { return }  // ignore tiny jitters
            mouseDownEvent = nil

            let image = ThumbnailCache.shared.cached(url)?.image ?? NSWorkspace.shared.icon(forFile: url.path)
            let width: CGFloat = 180
            let height = image.size.width > 0 ? width * image.size.height / image.size.width : width
            let point = convert(down.locationInWindow, from: nil)
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(
                NSRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height),
                contents: image
            )
            let session = beginDraggingSession(with: [item], event: down, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = true
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            onSelect()
            let menu = NSMenu()
            for (title, action) in menuItems {
                if title == "-" {
                    menu.addItem(.separator())
                } else {
                    menu.addItem(ClosureMenuItem(title: title, action: action))
                }
            }
            return menu
        }
    }
}

/// An NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

// MARK: - Thumbnails

/// Thumbnails and durations, loaded once per file and kept in memory.
final class ThumbnailCache: @unchecked Sendable {
    struct Info {
        let image: NSImage?
        let duration: Double?
    }

    static let shared = ThumbnailCache()
    private var cache: [URL: Info] = [:]
    private let lock = NSLock()

    func cached(_ url: URL) -> Info? {
        lock.lock(); defer { lock.unlock() }
        return cache[url]
    }

    func load(_ url: URL) async -> Info {
        if let hit = cached(url) { return hit }
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        let time = CMTime(seconds: min(1.5, (duration ?? 0) / 2), preferredTimescale: 600)
        var image: NSImage?
        if let result = try? await generator.image(at: time) {
            image = NSImage(cgImage: result.image, size: .zero)
        }
        let info = Info(image: image, duration: duration)
        store(info, for: url)
        return info
    }

    private func store(_ info: Info, for url: URL) {
        lock.lock(); defer { lock.unlock() }
        cache[url] = info
    }
}

// MARK: - Player

/// AppKit's video player with the standard controls (play, scrub, volume).
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    let url: URL
    let autoplay: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false  // our own full screen is much smoother
        view.showsSharingServiceButton = false
        view.allowsVideoFrameAnalysis = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        let current = (player.currentItem?.asset as? AVURLAsset)?.url
        guard current != url else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        if autoplay { player.play() } else { player.pause() }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
    }
}

// MARK: - Full screen

/// A plain black window covering one display, showing the same player. No macOS
/// full-screen animation or Space switch, so entering and leaving is instant.
@MainActor
enum FullScreenPlayer {
    private static var window: PlayerWindow?

    static func show(player: AVPlayer, on screen: NSScreen?) {
        guard window == nil, let screen = screen ?? NSScreen.main else { return }
        let playerView = AVPlayerView()
        playerView.controlsStyle = .floating
        playerView.showsFullScreenToggleButton = false
        playerView.allowsVideoFrameAnalysis = false
        playerView.player = player

        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill",
                                            accessibilityDescription: "Leave full screen")!,
                             target: nil, action: nil)
        close.isBordered = false
        close.symbolConfiguration = .init(pointSize: 26, weight: .regular)
        close.contentTintColor = NSColor.white.withAlphaComponent(0.8)
        close.toolTip = "Leave full screen (Esc)"
        close.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        playerView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(playerView)
        container.addSubview(close)
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: container.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            close.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
            close.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
        ])

        let newWindow = PlayerWindow(contentRect: screen.frame, styleMask: [.borderless],
                                     backing: .buffered, defer: false)
        newWindow.setFrame(screen.frame, display: false)
        newWindow.backgroundColor = .black
        newWindow.isReleasedWhenClosed = false
        newWindow.level = .mainMenu + 1  // above the menu bar and Dock
        newWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newWindow.contentView = container
        newWindow.onClose = { hide() }
        close.target = newWindow
        close.action = #selector(PlayerWindow.closePlayer)

        window = newWindow
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.makeFirstResponder(playerView)
    }

    static func hide() {
        window?.orderOut(nil)
        window = nil
    }
}

/// Borderless window that can take keyboard input and closes on Esc.
final class PlayerWindow: NSWindow {
    var onClose: () -> Void = {}

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) { onClose() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose() } else { super.keyDown(with: event) }  // 53 = Esc
    }

    @objc func closePlayer() { onClose() }
}

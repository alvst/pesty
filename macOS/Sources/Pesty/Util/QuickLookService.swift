import AppKit
@preconcurrency import QuickLookUI
import os.log

private let qlLog = Logger(subsystem: "com.alvst.pesty", category: "QuickLook")

@MainActor
final class QuickLookService: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = QuickLookService()

    private var previewItems: [PreviewItem] = []
    private var startIndexByClipID: [UUID: Int] = [:]
    private var orderedStartIndexes: [(index: Int, id: UUID)] = []
    private var indexObservation: NSKeyValueObservation?
    private var closeObservation: NSObjectProtocol?
    private var resizeObservation: NSObjectProtocol?
    private let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(AppIdentity.quickLookDirectoryName, isDirectory: true)

    /// Quick Look's own arrow keys moved its selection; the bar's highlight
    /// should follow.
    var onSelectionChange: ((UUID) -> Void)?
    /// The panel left the screen — by its own Space/Esc handling, its close
    /// button, or dismiss(). Focus restoration lives with AppController.
    var onPanelDidClose: (() -> Void)?

    private override init() {
        super.init()
        // A prior crash can leave plaintext previews behind. They are only
        // useful while a Quick Look panel is open.
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    var isVisible: Bool { QLPreviewPanel.shared()?.isVisible ?? false }

    func dismiss(notifyFocusOwner: Bool = true) {
        guard let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        qlLog.debug("dismiss()")
        panel.orderOut(nil)
        panelDidClose(notifyFocusOwner: notifyFocusOwner)
    }

    func toggle(items: [ClipItem], selectedID: UUID?) {
        guard let panel = QLPreviewPanel.shared() else {
            qlLog.debug("toggle: no shared panel")
            return
        }
        if panel.isVisible {
            dismiss()
            return
        }

        prepareTemporaryDirectory()
        var selectedIndex = 0
        var newItems: [PreviewItem] = []
        var newStartIndexes: [UUID: Int] = [:]
        for clip in items {
            let startIndex = newItems.count
            newItems.append(contentsOf: previewItems(for: clip))
            if startIndex < newItems.count { newStartIndexes[clip.id] = startIndex }
            if clip.id == selectedID, startIndex < newItems.count { selectedIndex = startIndex }
        }
        guard !newItems.isEmpty else {
            qlLog.debug("toggle: no previewable items")
            try? FileManager.default.removeItem(at: temporaryDirectory)
            return
        }

        previewItems = newItems
        startIndexByClipID = newStartIndexes
        orderedStartIndexes = newStartIndexes.map { (index: $0.value, id: $0.key) }
            .sorted { $0.index < $1.index }
        panel.dataSource = self
        panel.reloadData()
        panel.currentPreviewItemIndex = selectedIndex
        qlLog.debug("toggle: presenting \(newItems.count) items at \(selectedIndex), appActive=\(NSApp.isActive)")
        // A window can only become key while its app is active, and the bar
        // deliberately never activates this accessory app. Quick Look must
        // take focus to own Space/arrows — exactly like Finder's preview —
        // and AppController hands focus back when the panel closes.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        recenterPanel()
        observePanel(panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            qlLog.debug("post-present: visible=\(panel.isVisible) key=\(panel.isKeyWindow) appActive=\(NSApp.isActive)")
        }
    }

    func updateSelection(selectedID: UUID?) {
        guard let panel = QLPreviewPanel.shared(), panel.isVisible,
              let selectedID, let index = startIndexByClipID[selectedID],
              panel.currentPreviewItemIndex != index else { return }
        panel.currentPreviewItemIndex = index
    }

    private func observePanel(_ panel: QLPreviewPanel) {
        indexObservation = panel.observe(\.currentPreviewItemIndex, options: [.new]) { [weak self] _, change in
            guard let index = change.newValue, index >= 0 else { return }
            DispatchQueue.main.async {
                guard let self, let id = self.clipID(forPreviewIndex: index) else { return }
                self.onSelectionChange?(id)
            }
        }
        if resizeObservation == nil {
            // The panel resizes itself to each item's natural size, keeping a
            // corner anchored. Re-centering on every content resize keeps the
            // preview's center fixed instead; live user resizes are left alone.
            resizeObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: panel, queue: .main
            ) { _ in
                MainActor.assumeIsolated { QuickLookService.shared.recenterPanel() }
            }
        }
        if closeObservation == nil {
            // Space/Esc inside the panel close it without going through
            // dismiss(); willClose is the one signal common to every path.
            closeObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { _ in
                MainActor.assumeIsolated { QuickLookService.shared.panelDidClose() }
            }
        }
    }

    /// Centers the panel, and shrinks it first when the previewed item is
    /// larger than the screen — Quick Look sizes itself to the content, so a
    /// tall image otherwise runs off the bottom with no way to see the end of
    /// it. The bar occupies the bottom of the screen, so the usable area is
    /// the visible frame minus the bar and a breathing margin.
    private func recenterPanel() {
        guard let panel = QLPreviewPanel.shared(), panel.isVisible, !panel.inLiveResize,
              let screen = panel.screen ?? NSScreen.main else { return }

        var available = screen.visibleFrame.insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        let barHeight = CGFloat(Settings.shared.barHeight)
        if AppController.shared.isBarPresented, available.height > barHeight {
            available.origin.y += barHeight
            available.size.height -= barHeight
        }
        guard available.width > 0, available.height > 0 else { return }

        let frame = panel.frame
        // A tolerance keeps this from trading frame changes with Quick Look's
        // own layout over a fraction of a point.
        let oversize = frame.width > available.width + 1 || frame.height > available.height + 1
        guard oversize else {
            // setFrameOrigin alone can't re-trigger the resize notification
            // that called this, so the common path can't loop.
            panel.setFrameOrigin(NSPoint(x: available.midX - frame.width / 2,
                                         y: available.midY - frame.height / 2))
            return
        }

        let scale = min(available.width / frame.width, available.height / frame.height)
        let size = NSSize(width: (frame.width * scale).rounded(.down),
                          height: (frame.height * scale).rounded(.down))
        panel.setFrame(NSRect(x: available.midX - size.width / 2,
                              y: available.midY - size.height / 2,
                              width: size.width,
                              height: size.height),
                       display: true)
    }

    private static let screenMargin: CGFloat = 24

    private func panelDidClose(notifyFocusOwner: Bool = true) {
        guard !previewItems.isEmpty else { return }
        qlLog.debug("panel closed")
        indexObservation = nil
        previewItems = []
        startIndexByClipID = [:]
        orderedStartIndexes = []
        try? FileManager.default.removeItem(at: temporaryDirectory)
        if notifyFocusOwner { onPanelDidClose?() }
    }

    private func clipID(forPreviewIndex index: Int) -> UUID? {
        orderedStartIndexes.last { $0.index <= index }?.id
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int { previewItems.count }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        previewItems[index]
    }

    private func previewItems(for clip: ClipItem) -> [PreviewItem] {
        switch clip.type {
        case .file:
            let files = clip.fileURLs.compactMap(URL.init(string:)).filter(\.isFileURL)
            if !files.isEmpty { return files.map { PreviewItem(url: $0, title: $0.lastPathComponent) } }
        case .image:
            if let url = ClipboardStore.shared.imageURL(for: clip) {
                return [PreviewItem(url: url, title: clip.displayTitle)]
            }
        case .richText:
            if let data = clip.rtfData {
                return [PreviewItem(data: { data }, title: clip.displayTitle,
                                    fileExtension: "rtf", in: temporaryDirectory)]
            }
        case .color:
            let hex = clip.colorHex ?? "#000000"
            let html = "<!doctype html><html><body style=\"margin:0;background:\(hex);display:flex;height:100vh;align-items:center;justify-content:center;font:48px -apple-system;color:white;text-shadow:0 2px 8px #0008\">\(hex)</body></html>"
            return [PreviewItem(data: { Data(html.utf8) }, title: hex,
                                fileExtension: "html", in: temporaryDirectory)]
        case .text, .link:
            break
        }

        return [PreviewItem(data: { Data((clip.text ?? clip.displayTitle).utf8) },
                            title: clip.displayTitle, fileExtension: "txt",
                            in: temporaryDirectory)]
    }

    private func prepareTemporaryDirectory() {
        try? FileManager.default.removeItem(at: temporaryDirectory)
        try? FileManager.default.createDirectory(at: temporaryDirectory,
                                                  withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
    }

}

private final class PreviewItem: NSObject, QLPreviewItem {
    private let originalURL: URL?
    private let data: (() -> Data)?
    private let destinationURL: URL?
    private var writtenURL: URL?

    var previewItemURL: URL? {
        if let originalURL { return originalURL }
        if let writtenURL { return writtenURL }
        guard let data, let destinationURL else { return nil }
        do {
            try data().write(to: destinationURL, options: .atomic)
            writtenURL = destinationURL
            return destinationURL
        } catch { return nil }
    }
    let previewItemTitle: String?

    init(url: URL, title: String) {
        originalURL = url
        data = nil
        destinationURL = nil
        previewItemTitle = title
    }

    init(data: @escaping () -> Data, title: String, fileExtension: String, in directory: URL) {
        originalURL = nil
        self.data = data
        let safeTitle = String(title.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let filename = "\(safeTitle.isEmpty ? "Clip" : safeTitle)-\(UUID().uuidString).\(fileExtension)"
        destinationURL = directory.appendingPathComponent(filename)
        previewItemTitle = title
    }
}

import SwiftUI

final class VideoResultWindowController: NSWindowController, NSWindowDelegate {
    private let model: VideoCardModel
    private let onSaved: (URL, MediaExportFormat, Bool) -> Void
    private var savePanel: NSSavePanel?
    var onClose: (() -> Void)?

    init(url: URL, onSaved: @escaping (URL, MediaExportFormat, Bool) -> Void, onTextSaved: @escaping (URL) -> Void) {
        let model = VideoCardModel(url: url)
        self.model = model
        self.onSaved = onSaved
        let window = RecorderDocumentWindow(
            contentRect: CGRect(x: 0, y: 0, width: model.isGIF ? 620 : 960, height: model.isGIF ? 485 : 590),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.title = url.lastPathComponent
        window.representedURL = url
        window.contentMinSize = model.isGIF ? CGSize(width: 440, height: 320) : CGSize(width: 500, height: 500)
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: VideoCardView(m: model, onExport: { [weak self] format, compressed in
            self?.chooseExportLocation(format: format, compressed: compressed)
        }, onTextSaved: onTextSaved))
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.close()
        onClose?()
    }

    private func chooseExportLocation(format: MediaExportFormat, compressed: Bool) {
        guard let window, window.isVisible, savePanel == nil else { return }
        let panel = NSSavePanel()
        savePanel = panel
        panel.title = "导出 \(format.title)"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [format.contentType]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.directoryURL = model.url.deletingLastPathComponent()
        let stem = model.url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(stem)-\(compressed ? "压缩" : "导出").\(format.rawValue)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.savePanel = nil
            guard response == .OK, let destination = panel.url else { return }
            // 只有面板已确认替换的路径才允许覆盖；导出期间新出现的文件不覆盖。
            let replaceExisting = FileManager.default.fileExists(atPath: destination.path)
            Task { @MainActor in
                self.model.export(to: destination, format: format, compressed: compressed,
                                  replaceExisting: replaceExisting, onSaved: self.onSaved)
            }
        }
    }
}

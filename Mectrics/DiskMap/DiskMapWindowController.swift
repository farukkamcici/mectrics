import AppKit
import SwiftUI

@MainActor
final class DiskMapWindowController: NSObject, NSWindowDelegate {
    private let dock: DockPresence
    private let store = DiskMapStore()
    private var window: NSWindow?

    init(dock: DockPresence) {
        self.dock = dock
    }

    func show() {
        dock.windowDidOpen(self)
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 730),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.title = DiskMapView.title
            window.delegate = self
            let host = NSHostingController(rootView: DiskMapView(store: store).quietFocusRing())
            host.sizingOptions = []
            window.contentViewController = host
            // A hosting controller with no sizing options has no size of its own, and
            // installing it shrinks the window to it. Give the content its size back.
            window.setContentSize(NSSize(width: 780, height: 730))
            window.contentMinSize = NSSize(width: 680, height: 480)
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.clearInitialFocus()
        if !store.busy { store.refresh() }
        #if DEBUG
        scheduleSnapshotIfRequested()
        #endif
    }

    #if DEBUG
    /// Debug builds only: `-MectricsDiskMapSnapshot <png path>` writes the window's
    /// content to a PNG once a scan is on screen, then quits. Screenshots for review
    /// can then be made on a locked Mac or without Screen Recording permission.
    private func scheduleSnapshotIfRequested() {
        guard let path = UserDefaults.standard.string(forKey: "MectricsDiskMapSnapshot") else { return }
        Task { @MainActor [weak self] in
            while let self, self.store.report == nil || self.store.busy {
                try? await Task.sleep(for: .seconds(1))
            }
            try? await Task.sleep(for: .seconds(2))
            guard let view = self?.window?.contentView,
                  let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                NSLog("DiskMap snapshot: the window has no content to render")
                NSApp.terminate(nil)
                return
            }
            view.cacheDisplay(in: view.bounds, to: image)
            // The window draws its own background; put it under the content so a dark
            // snapshot is not white text on a transparent canvas.
            var background = NSColor.white.cgColor
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                background = NSColor.windowBackgroundColor.cgColor
            }
            let rect = CGRect(x: 0, y: 0, width: image.pixelsWide, height: image.pixelsHigh)
            guard let content = image.cgImage,
                  let context = CGContext(
                      data: nil, width: image.pixelsWide, height: image.pixelsHigh,
                      bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                NSApp.terminate(nil)
                return
            }
            context.setFillColor(background)
            context.fill(rect)
            context.draw(content, in: rect)
            if let composed = context.makeImage() {
                let output = NSBitmapImageRep(cgImage: composed)
                try? output.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            NSApp.terminate(nil)
        }
    }
    #endif

    func windowWillClose(_ notification: Notification) {
        store.cancel()
        dock.windowWillClose(self)
        window = nil
    }
}

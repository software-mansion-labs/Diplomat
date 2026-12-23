import SwiftUI
import AppKit

/// Snapshots of a view as a PNG, with nothing shown on screen.
@MainActor
public enum HeadlessRender {
    public struct PNG: Sendable {
        public let data: Data
        public let width: Int
        public let height: Int
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Through `ImageRenderer`: no window, but an AppKit control comes out as an empty
    /// placeholder box and a ScrollView blank. `isImageRendering` is set in `view`.
    public static func image(_ view: some View, scale: CGFloat = 2) throws -> PNG {
        var content = AnyView(view.environment(\.isImageRendering, true))
        // `ImageRenderer` follows no `NSApp.appearance`: the theme reaches it as the colour scheme.
        if let themed = NSApp.appearance {
            content = AnyView(content.environment(\.colorScheme, themed.name == .aqua ? .light : .dark))
        }
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        guard let cg = renderer.cgImage else { throw Failure(description: "nil cgImage") }
        return try png(NSBitmapImageRep(cgImage: cg))
    }

    /// Through a live window parked off-screen (`cacheDisplay`, so no screen-recording
    /// permission), which draws AppKit controls and window-level chrome. The window takes
    /// `size`, else the view's own. Needs a running app: `completion` comes once its runloop
    /// has laid the window out, about a second later.
    public static func window(_ view: some View, size: NSSize? = nil,
                              completion: @escaping @MainActor (Result<PNG, Error>) -> Void) {
        let hosting = NSHostingController(rootView: view)
        if size != nil { hosting.sizingOptions = [] }
        let window = OffscreenWindow(contentViewController: hosting)
        if let size { window.setContentSize(size) }
        // Ordered, so AppKit lays the window out and commits it, but parked off-screen:
        // `cacheDisplay` draws the hierarchy directly, so it never has to be visible.
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            completion(Result {
                guard let view = window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    throw Failure(description: "no contentView")
                }
                view.cacheDisplay(in: view.bounds, to: rep)
                return try png(rep)
            })
        }
    }

    private static func png(_ rep: NSBitmapImageRep) throws -> PNG {
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw Failure(description: "PNG encode failed")
        }
        return PNG(data: data, width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    /// A window AppKit will leave where it is put. The default drags an ordered window
    /// back onto the screen, which flashes it on the operator's display and leaves the
    /// snapshot's controls drawn differently depending on where it landed.
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            frameRect
        }
    }
}

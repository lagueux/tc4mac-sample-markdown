import Foundation
import TCPluginSDK

/// The viewer plugin: says how much it wants a file, and converts the ones
/// it takes. It never draws — Lister renders what comes back, which is what
/// gives the plugin find, print, copy and the window's appearance for free.
struct MarkdownViewer: ViewerPlugin {
    /// Markdown by extension; otherwise a fallback for a file that opens
    /// like one, so a README with no extension still renders.
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority {
        let ext = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown"].contains(ext) { return .preferred }
        let head = String(data: prefix.prefix(512), encoding: .utf8) ?? ""
        return head.hasPrefix("# ") ? .fallback : .decline
    }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        try Task.checkCancellation()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw PluginError.notFound(url.path(percentEncoded: false))
        }
        // Quick View renders the same converted page as Lister
        // (owner decision 2026-08-01) — conversion is cheap, and a
        // half-window preview deserves real formatting.
        //
        // PluginServer cancels this task when the host sends a `cancel`
        // frame, so `MarkdownRenderer.render` checks `Task.checkCancellation()`
        // and aborts cleanly with `PluginError.cancelled`. Keep-alive
        // progress frames are not available to `ViewerPlugin.render` in
        // SDK 3.0 because it does not receive `PluginHostServices`.
        return .html(try MarkdownRenderer.render(text))
    }
}

await PluginServer(
    id: "com.tc4mac.sample.markdown",
    displayName: "Markdown viewer (sample)",
    viewer: MarkdownViewer()
).run()

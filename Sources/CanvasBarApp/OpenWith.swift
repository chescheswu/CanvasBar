import AppKit
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 打开方式（可用 App 列表 / 用指定 App 打开）

public enum OpenWith {
    public struct AppOption: Identifiable, Hashable {
        public let url: URL
        public let name: String
        public let isDefault: Bool
        public var id: String { url.path }
    }

    private static var cache: [String: [AppOption]] = [:]
    private static var iconCache: [String: NSImage] = [:]

    public static func clearCache() {
        cache.removeAll()
        iconCache.removeAll()
    }

    public static func displayName(_ appURL: URL) -> String {
        var n = FileManager.default.displayName(atPath: appURL.path)
        if n.hasSuffix(".app") { n.removeLast(4) }
        return n
    }

    public static func menuIcon(_ appURL: URL) -> NSImage {
        if let c = iconCache[appURL.path] { return c }
        let src = NSWorkspace.shared.icon(forFile: appURL.path)
        let px = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return src }
        rep.size = NSSize(width: 16, height: 16)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        src.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: 16, height: 16))
        img.addRepresentation(rep)
        iconCache[appURL.path] = img
        return img
    }

    public static func apps(for fileURL: URL) -> [AppOption] {
        let key = fileURL.pathExtension.lowercased()
        if let c = cache[key] { return c }
        let ws = NSWorkspace.shared
        var seen = Set<String>()
        var out: [AppOption] = []
        if let d = ws.urlForApplication(toOpen: fileURL) {
            let n = displayName(d)
            seen.insert(n)
            out.append(AppOption(url: d, name: n, isDefault: true))
        }
        var rest: [AppOption] = []
        for u in ws.urlsForApplications(toOpen: fileURL) {
            let n = displayName(u)
            guard !seen.contains(n) else { continue }
            seen.insert(n)
            rest.append(AppOption(url: u, name: n, isDefault: false))
        }
        rest.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        out.append(contentsOf: rest)
        cache[key] = out
        return out
    }

    public static func open(_ fileURL: URL, with appURL: URL) {
        let appName = displayName(appURL)
        NSWorkspace.shared.open([fileURL], withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, err in
            if let err {
                log("打开方式失败（\(appName)）: \(err.localizedDescription)")
            }
        }
        log("打开方式: \(fileURL.lastPathComponent) ← \(appName)")
    }

    @MainActor
    public static func chooseAppAndOpen(_ fileURL: URL) {
        let p = NSOpenPanel()
        p.message = "选择用于打开「\(fileURL.lastPathComponent)」的应用"
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.allowedContentTypes = [.application]
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let app = p.url else { return }
        open(fileURL, with: app)
    }
}

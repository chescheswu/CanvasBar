import AppKit
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 菜单 UI（精简原生 NSMenu + SF Symbols + 文件单击直开 + Option 扩展菜单）

public final class ActionItem: NSMenuItem {
    public var run: (() -> Void)?
    @objc public func fire() { run?() }
}

public final class LazyMenu: NSMenu, NSMenuDelegate {
    private var populate: ((NSMenu) -> Void)?

    public init(title: String, populate: @escaping (NSMenu) -> Void) {
        self.populate = populate
        super.init(title: title)
        delegate = self
        autoenablesItems = false
    }

    required init(coder: NSCoder) { fatalError("unsupported") }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populate?(menu)
    }
}

@MainActor
public final class MenuController: NSObject {
    public static let shared = MenuController()

    private var statusItem: NSStatusItem?

    private override init() { super.init() }

    public func install() {
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = si.button {
            b.imagePosition = .imageLeading
            b.font = NSFont.menuBarFont(ofSize: 0)
        }
        si.menu = LazyMenu(title: "CanvasBar") { [weak self] m in self?.fillRoot(m) }
        statusItem = si
        updateLabel()

        AppState.shared.addObserver { [weak self] in
            self?.updateLabel()
        }
    }

    public func updateLabel() {
        guard let b = statusItem?.button else { return }
        let st = AppState.shared
        let symbolName: String
        if st.isSyncing {
            symbolName = "arrow.triangle.2.circlepath"
        } else if st.authState == .expired {
            symbolName = "exclamationmark.triangle.fill"
        } else {
            symbolName = "graduationcap.fill"
        }
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "CanvasBar") {
            img.isTemplate = true
            b.image = img
        }

        if st.isSyncing {
            b.title = "同步"
        } else if let d = st.nearestDays {
            let prefix = st.authState == .expired ? "! " : ""
            b.title = prefix + (d <= 0 ? "今天" : "\(d)d")
        } else {
            b.title = st.authState == .expired ? "!" : ""
        }
    }

    // MARK: 构造工具

    private func sfIcon(_ name: String) -> NSImage? {
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let configured = img.withSymbolConfiguration(cfg) ?? img
        configured.isTemplate = true
        return configured
    }

    private func addSectionHeader(_ m: NSMenu, _ title: String) {
        if #available(macOS 14.0, *) {
            m.addItem(NSMenuItem.sectionHeader(title: title))
        } else {
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.isEnabled = false
            m.addItem(it)
        }
    }

    private func info(_ title: String, icon: String? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        if let icon { it.image = sfIcon(icon) }
        return it
    }

    private func action(_ title: String, icon: String? = nil, key: String = "", _ run: @escaping () -> Void) -> ActionItem {
        let it = ActionItem(title: title, action: #selector(ActionItem.fire), keyEquivalent: key)
        it.target = it
        it.run = run
        if let icon { it.image = sfIcon(icon) }
        return it
    }

    private func submenuItem(_ title: String, icon: String? = nil, badgeCount: Int = 0, badgeText: String? = nil, build: @escaping (NSMenu) -> Void) -> NSMenuItem {
        var display = title
        if #available(macOS 14.0, *) {
            // badge set below
        } else {
            if badgeCount > 0 { display += " · \(badgeCount) 新" }
            if let badgeText { display += " (\(badgeText))" }
        }
        let it = NSMenuItem(title: MenuMetrics.fit(display), action: nil, keyEquivalent: "")
        if let icon { it.image = sfIcon(icon) }
        if #available(macOS 14.0, *) {
            if badgeCount > 0 {
                it.badge = NSMenuItemBadge(count: badgeCount)
            } else if let badgeText {
                it.badge = NSMenuItemBadge(string: badgeText)
            }
        }
        it.submenu = LazyMenu(title: title, populate: build)
        return it
    }

    private func header(_ m: NSMenu, _ text: String) {
        for line in MenuMetrics.wrap(text) { m.addItem(info(line)) }
    }

    private func openFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func fileSymbolName(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "ppt", "pptx", "key": return "rectangle.on.rectangle"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "zip", "tar", "gz", "7z", "rar": return "doc.zipper"
        case "webloc": return "link"
        case "doc", "docx", "txt", "md", "rtf": return "doc.text"
        case "py", "swift", "js", "ts", "html", "css", "json", "ipynb": return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "gif", "svg", "webp": return "photo"
        default: return "doc"
        }
    }

    // MARK: 根菜单

    private func fillRoot(_ m: NSMenu) {
        let st = AppState.shared

        // 顶部连接/同步状态行
        if st.isSyncing {
            let text = st.progress.isEmpty ? "正在同步…" : st.progress
            m.addItem(info(MenuMetrics.fit(text), icon: "arrow.triangle.2.circlepath"))
        } else if st.authState == .expired {
            m.addItem(action(MenuMetrics.fit("会话已过期，点击重新登录"), icon: "exclamationmark.triangle.fill") {
                if Cfg.useApiToken {
                    PreferencesWindowController.show(tab: 1)
                } else {
                    AuthManager.shared.showLogin()
                }
            })
        } else {
            let modeTag = st.authState == .tokenMode ? "Token" : "已连接"
            m.addItem(info(MenuMetrics.fit("\(st.lastSyncText) · \(modeTag)"), icon: "checkmark.circle"))
        }

        m.addItem(.separator())

        // DDL 区
        addSectionHeader(m, "最近 DDL")
        if st.upcomingSoon.isEmpty {
            m.addItem(info("暂无近期待办", icon: "checkmark.seal"))
        } else {
            for e in st.upcomingSoon.prefix(5) {
                let row = st.ddlText(for: e)
                m.addItem(submenuItem(row, icon: "calendar") { m2 in self.fillDdl(m2, e: e, row: row) })
            }
        }
        m.addItem(action("添加 Deadline…", icon: "plus.circle") { DdlUI.promptAdd() })
        if !st.ddlDone.isEmpty {
            m.addItem(action("恢复已忽略的 DDL（\(st.ddlDone.count)）", icon: "arrow.uturn.backward") { st.restoreDdlDone() })
        }

        m.addItem(.separator())

        // 课程区
        addSectionHeader(m, "课程")
        if st.courses.isEmpty {
            m.addItem(info("暂无课程（请先登录并同步）", icon: "book.closed"))
        } else {
            for c in st.courses {
                let unread = st.newFiles[c.id]?.count ?? 0
                let disabled = st.syncDisabled.contains(c.id)
                let icon = disabled ? "pause.circle" : "book.closed"
                let label = disabled ? "\(c.name)（已暂停）" : c.name
                m.addItem(submenuItem(label, icon: icon, badgeCount: unread) { m2 in
                    self.fillCourse(m2, c: c, row: label)
                })
            }
        }

        if st.newTotal > 0 {
            m.addItem(action("全部标为已读（\(st.newTotal)）", icon: "checkmark.circle") { st.clearAllNew() })
        }

        m.addItem(.separator())

        // 核心高频操作
        let syncItem = action(st.isSyncing ? "同步中…" : "立即同步", icon: "arrow.clockwise") {
            Task { await SyncEngine.shared.syncAll(userInitiated: true) }
        }
        syncItem.isEnabled = !st.isSyncing
        m.addItem(syncItem)

        m.addItem(action("打开同步库", icon: "folder") { self.openFolder(syncRoot) })

        m.addItem(action("偏好设置…", icon: "gearshape", key: ",") {
            PreferencesWindowController.show(tab: 0)
        })

        let updTitle = Updater.isBusy ? "更新进行中…" : "检查更新…"
        let updItem = action(updTitle, icon: "arrow.up.circle") { Updater.checkFromMenu() }
        updItem.isEnabled = !Updater.isBusy
        if let avail = st.availableUpdateVersion, !Updater.isBusy {
            if #available(macOS 14.0, *) {
                updItem.badge = NSMenuItemBadge(string: "v\(avail)")
            } else {
                updItem.title = "检查更新… (v\(avail) 可用)"
            }
        }
        m.addItem(updItem)

        if !st.progress.isEmpty && !st.isSyncing {
            m.addItem(.separator())
            m.addItem(info(MenuMetrics.fit(st.progress), icon: "info.circle"))
        }

        m.addItem(.separator())
        m.addItem(action("退出 CanvasBar", icon: "power", key: "q") { NSApp.terminate(nil) })
    }

    // MARK: DDL 子菜单

    private func fillDdl(_ m: NSMenu, e: UpcomingEvent, row: String) {
        let st = AppState.shared
        if MenuMetrics.truncated(row) {
            header(m, st.ddlFullText(for: e))
            m.addItem(.separator())
        }
        if let s = e.url, !s.isEmpty, let u = URL(string: s) {
            m.addItem(action("在 Canvas 打开", icon: "globe") { NSWorkspace.shared.open(u) })
        }
        m.addItem(action("标记为已提交（不再提醒）", icon: "checkmark.circle") { st.markDdlDone(e) })
        if st.isManualDdl(e) {
            m.addItem(.separator())
            m.addItem(action("删除此 Deadline", icon: "trash") { st.removeManualDdl(e) })
        }
    }

    // MARK: 课程子菜单

    private func fillCourse(_ m: NSMenu, c: CachedCourse, row: String) {
        let st = AppState.shared
        Task { await st.refreshCourse(c) }
        let unread = st.newFiles[c.id]?.count ?? 0
        if MenuMetrics.truncated(row) || unread > 0 {
            let title = unread > 0 ? "\(c.name)（\(unread) 项未读）" : c.name
            header(m, title)
            m.addItem(.separator())
        }

        m.addItem(action("在 Canvas 打开课程", icon: "globe") {
            if let u = URL(string: "\(Cfg.origin)/courses/\(c.id)") {
                NSWorkspace.shared.open(u)
                log("菜单打开 Canvas 课程页: \(c.name) → \(u.absoluteString)")
            }
        })
        m.addItem(action("打开课程文件夹", icon: "folder") {
            self.openFolder(c.url)
        })
        if !st.syncDisabled.contains(c.id) {
            let it = action("立即同步此课程", icon: "arrow.clockwise") {
                Task { await SyncEngine.shared.syncAll(only: [c.id], userInitiated: true) }
            }
            it.isEnabled = !st.isSyncing
            m.addItem(it)
        }
        if unread > 0 {
            m.addItem(action("将此课标为已读（\(unread)）", icon: "checkmark.circle") {
                st.clearNew(c.id)
            })
        }

        let extLinks = st.linksFor(c.id)
        if !extLinks.isEmpty {
            m.addItem(.separator())
            addSectionHeader(m, "外部链接")
            for l in extLinks {
                m.addItem(action(MenuMetrics.fit(l.title), icon: "link") {
                    if let u = URL(string: l.url) {
                        NSWorkspace.shared.open(u)
                        log("菜单打开外部链接: \(l.url)")
                    }
                })
            }
        }

        let nodes = st.menuNodes(for: c)
        m.addItem(.separator())
        if nodes.isEmpty {
            m.addItem(info("（暂无同步文件）"))
        } else {
            addNodes(m, nodes, course: c)
            m.addItem(.separator())
            m.addItem(info("点击直开 · 按住 ⌥ 打开方式 · 按住 ⌘ Finder 显示"))
        }

        m.addItem(.separator())
        if st.syncDisabled.contains(c.id) {
            m.addItem(action("恢复同步此课程", icon: "play.circle") {
                st.setSyncEnabled(c.id, true)
                st.progress = "已恢复同步：\(c.name)"
                log("用户恢复课程同步: \(c.name) [\(c.id)]")
            })
        } else {
            m.addItem(action("暂停同步此课程…", icon: "pause.circle") { CoursesUI.confirmClose(c) })
        }
    }

    // MARK: 文件树（单击直开 + Option 打开方式 + Command Finder）

    private func addNodes(_ m: NSMenu, _ nodes: [MenuNode], course: CachedCourse) {
        let st = AppState.shared
        for n in nodes {
            if n.isDir {
                m.addItem(submenuItem(n.name, icon: "folder") { m2 in
                    if MenuMetrics.truncated(n.name) {
                        self.header(m2, n.name)
                        m2.addItem(.separator())
                    }
                    self.addNodes(m2, n.children, course: course)
                    m2.addItem(.separator())
                    m2.addItem(self.action("在 Finder 中显示", icon: "magnifyingglass") {
                        st.revealNode(course, n)
                    })
                })
            } else {
                let isNew = st.isNewFile(course.id, n.name)
                let titleText = isNew ? "● \(n.name)" : n.name
                let sym = fileSymbolName(for: n.name)

                // 主菜单项：左键直接用默认 App 打开，同时仅清除该文件的未读标记
                let primary = action(MenuMetrics.fit(titleText), icon: sym) {
                    st.openNode(course, n)
                }
                primary.keyEquivalent = ""
                primary.keyEquivalentModifierMask = []
                m.addItem(primary)

                // Option 扩展项：打开方式 / Finder 显示
                let optAlt = NSMenuItem(title: MenuMetrics.fit("\(n.name) · 更多操作"), action: nil, keyEquivalent: "")
                optAlt.isAlternate = true
                optAlt.keyEquivalentModifierMask = [.option]
                optAlt.image = sfIcon(sym)
                optAlt.submenu = LazyMenu(title: n.name) { m2 in
                    self.fillFile(m2, course: course, n: n, row: n.name)
                }
                m.addItem(optAlt)

                // Command 扩展项：直接在 Finder 中显示
                let cmdAlt = action(MenuMetrics.fit("在 Finder 中显示「\(n.name)」"), icon: "magnifyingglass") {
                    st.revealNode(course, n)
                }
                cmdAlt.isAlternate = true
                cmdAlt.keyEquivalent = ""
                cmdAlt.keyEquivalentModifierMask = [.command]
                m.addItem(cmdAlt)
            }
        }
    }

    private func fillFile(_ m: NSMenu, course: CachedCourse, n: MenuNode, row: String) {
        let st = AppState.shared
        if MenuMetrics.truncated(row) {
            header(m, row)
            m.addItem(.separator())
        }

        let fileURL: URL? = {
            guard let p = n.path, FileManager.default.fileExists(atPath: p) else { return nil }
            return URL(fileURLWithPath: p)
        }()

        if let fileURL {
            let apps = OpenWith.apps(for: fileURL)
            let def = apps.first(where: { $0.isDefault }) ?? apps.first
            if let def {
                let it = action(MenuMetrics.fit("打开（\(def.name)）")) { st.openNode(course, n) }
                it.image = OpenWith.menuIcon(def.url)
                m.addItem(it)
            } else {
                m.addItem(action("打开", icon: "arrow.up.forward.app") { st.openNode(course, n) })
            }
            let others = apps.filter { $0.url != def?.url }
            if !others.isEmpty {
                m.addItem(.separator())
                addSectionHeader(m, "打开方式")
                for a in others.prefix(12) {
                    let it = action(MenuMetrics.fit(a.name)) { OpenWith.open(fileURL, with: a.url) }
                    it.image = OpenWith.menuIcon(a.url)
                    m.addItem(it)
                }
            }
            m.addItem(action("其他…（选择应用）", icon: "ellipsis.circle") { OpenWith.chooseAppAndOpen(fileURL) })
        } else {
            m.addItem(action("打开（查找已移动的文件）", icon: "arrow.up.forward.app") { st.openNode(course, n) })
        }

        m.addItem(.separator())
        m.addItem(action("在 Finder 中显示", icon: "magnifyingglass") { st.revealNode(course, n) })
    }
}

public enum CoursesUI {
    @MainActor
    public static func confirmClose(_ c: CachedCourse) {
        let a = NSAlert()
        a.messageText = "暂停「\(c.name)」的同步？"
        a.informativeText = "已同步的文件会原样保留在课程文件夹中（子菜单里仍可打开），但从现在起不再检查、下载该课程的新内容。可随时恢复。"
        a.addButton(withTitle: "暂停同步")
        a.addButton(withTitle: "取消")
        guard showTopAlert(a) == .alertFirstButtonReturn else { return }
        let st = AppState.shared
        st.setSyncEnabled(c.id, false)
        st.clearNew(c.id)
        st.progress = "已暂停同步：\(c.name)"
        log("用户关闭课程同步: \(c.name) [\(c.id)]")
    }
}

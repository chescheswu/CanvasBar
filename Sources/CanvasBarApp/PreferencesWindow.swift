import AppKit
import Foundation
#if canImport(CanvasBarCore)
import CanvasBarCore
#endif

// MARK: - 添加 / 编辑手动 DDL 对话框

public enum DdlUI {
    @MainActor
    public static func promptAdd(editing existing: ManualDdl? = nil, onDone: (() -> Void)? = nil) {
        let state = AppState.shared
        guard !state.courses.isEmpty else {
            let a = NSAlert()
            a.messageText = "还没有课程列表"
            a.informativeText = "请先「登录 Canvas」并同步一次，取得课程列表后再手动添加 Deadline。"
            a.addButton(withTitle: "好")
            showTopAlert(a)
            return
        }

        let alert = NSAlert()
        alert.messageText = existing == nil ? "添加 Deadline" : "编辑 Deadline"
        alert.informativeText = "选择课程并填写截止时间。手动 DDL 与 Canvas 同步的 DDL 一起参与菜单栏提醒与通知。"
        alert.addButton(withTitle: existing == nil ? "添加" : "保存")
        alert.addButton(withTitle: "取消")

        let W: CGFloat = 380
        let rowH: CGFloat = 26, gap: CGFloat = 10, labW: CGFloat = 64
        let H = rowH * 3 + gap * 2
        let container = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H))

        let titleField = NSTextField(frame: NSRect(x: 0, y: 0, width: W - labW, height: 24))
        titleField.placeholderString = "标题（如：Essay 初稿）"
        if let existing { titleField.stringValue = existing.title }

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: W - labW, height: 26), pullsDown: false)
        popup.addItems(withTitles: state.courses.map(\.name))
        if let existing, let idx = state.courses.firstIndex(where: { $0.id == existing.courseId }) {
            popup.selectItem(at: idx)
        }

        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: W - labW, height: 24))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.dateValue = existing.flatMap { DateFmt.parseISO($0.due) } ?? defaultDueDate()

        func addRow(_ i: Int, _ label: String, _ control: NSView) {
            let top = H - CGFloat(i) * (rowH + gap)
            let center = top - rowH / 2
            let lab = NSTextField(labelWithString: label)
            lab.font = .systemFont(ofSize: 12, weight: .medium)
            lab.alignment = .right
            lab.frame = NSRect(x: 0, y: center - 8, width: labW - 8, height: 16)
            var f = control.frame
            f.origin = NSPoint(x: labW, y: center - f.height / 2)
            control.frame = f
            container.addSubview(lab)
            container.addSubview(control)
        }
        addRow(0, "标题", titleField)
        addRow(1, "课程", popup)
        addRow(2, "截止时间", picker)

        alert.accessoryView = container
        alert.window.initialFirstResponder = titleField
        guard showTopAlert(alert) == .alertFirstButtonReturn else { return }

        var title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = "未命名 Deadline" }
        let idx = popup.indexOfSelectedItem
        guard idx >= 0, idx < state.courses.count else { return }
        let course = state.courses[idx]

        if let existing {
            state.updateManualDdl(uid: existing.uid, title: title, courseId: course.id, date: picker.dateValue)
            state.progress = "已更新 Deadline：\(course.name) · \(title)"
        } else {
            state.addManualDdl(title: title, courseId: course.id, date: picker.dateValue)
            state.progress = "已添加 Deadline：\(course.name) · \(title)"
        }
        onDone?()
    }

    public static func defaultDueDate() -> Date {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        var comp = cal.dateComponents([.year, .month, .day], from: tomorrow)
        comp.hour = 23
        comp.minute = 59
        return cal.date(from: comp) ?? tomorrow
    }
}

// MARK: - 独立轻量偏好设置窗（按需创建，关闭释放）

@MainActor
public final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: PreferencesWindowController?

    public static func show(tab: Int = 0) {
        if let existing = shared {
            existing.selectTab(tab)
            existing.refreshDynamicViews()
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let wc = PreferencesWindowController()
        shared = wc
        wc.selectTab(tab)
        wc.showWindow(nil)
        wc.window?.center()
        wc.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private let tabView = NSTabView()
    private var courseNameFields: [Int64: NSTextField] = [:]
    private var courseSyncChecks: [Int64: NSButton] = [:]
    private var ddlStack: NSStackView?
    private var authStatusLabel: NSTextField?
    private var tokenStatusLabel: NSTextField?

    // 控件引用
    private var originField: NSTextField?
    private var ssoUserField: NSTextField?
    private var ssoPassField: NSSecureTextField?
    private var tokenField: NSSecureTextField?
    private var authModeSeg: NSSegmentedControl?
    private var freqPopup: NSPopUpButton?

    private init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "CanvasBar 偏好设置"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 460))
        tabView.frame = NSRect(x: 16, y: 16, width: 548, height: 428)
        tabView.autoresizingMask = [.width, .height]
        root.addSubview(tabView)
        win.contentView = root

        buildGeneralTab()
        buildAccountTab()
        buildSyncCoursesTab()
        buildNotificationsDdlTab()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    public func windowWillClose(_ notification: Notification) {
        Self.shared = nil
    }

    public func selectTab(_ idx: Int) {
        if idx >= 0 && idx < tabView.numberOfTabViewItems {
            tabView.selectTabViewItem(at: idx)
        }
    }

    private func refreshDynamicViews() {
        updateAuthStatusLabels()
        rebuildDdlList()
    }

    // MARK: Tab 1 — 通用

    private func buildGeneralTab() {
        let item = NSTabViewItem(identifier: "general")
        item.label = "通用"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))
        let st = AppState.shared

        var y: CGFloat = 336

        let autoStart = NSButton(checkboxWithTitle: "开机自动启动 CanvasBar", target: self, action: #selector(toggleAutoStart(_:)))
        autoStart.state = st.autoStartOn ? .on : .off
        autoStart.frame = NSRect(x: 24, y: y, width: 320, height: 22)
        view.addSubview(autoStart)
        y -= 36

        let freqLabel = NSTextField(labelWithString: "自动同步频率：")
        freqLabel.frame = NSRect(x: 24, y: y + 2, width: 110, height: 20)
        view.addSubview(freqLabel)

        let popup = NSPopUpButton(frame: NSRect(x: 136, y: y, width: 200, height: 26), pullsDown: false)
        for preset in Cfg.syncIntervalPresets {
            popup.addItem(withTitle: preset.label)
        }
        if let idx = Cfg.syncIntervalPresets.firstIndex(where: { $0.minutes == Cfg.syncIntervalMinutes }) {
            popup.selectItem(at: idx)
        }
        popup.target = self
        popup.action = #selector(changeSyncFreq(_:))
        view.addSubview(popup)
        freqPopup = popup
        y -= 38

        let autoUpd = NSButton(checkboxWithTitle: "每日后台静默检查新版本（有更新时仅在菜单打角标）", target: self, action: #selector(toggleAutoUpdate(_:)))
        autoUpd.state = Cfg.autoCheckUpdates ? .on : .off
        autoUpd.frame = NSRect(x: 24, y: y, width: 440, height: 22)
        view.addSubview(autoUpd)
        y -= 44

        let btnSyncDir = NSButton(title: "打开同步库文件夹", target: self, action: #selector(openSyncDir))
        btnSyncDir.bezelStyle = .rounded
        btnSyncDir.frame = NSRect(x: 24, y: y, width: 150, height: 28)
        view.addSubview(btnSyncDir)

        let btnLog = NSButton(title: "查看运行日志", target: self, action: #selector(openLogFile))
        btnLog.bezelStyle = .rounded
        btnLog.frame = NSRect(x: 184, y: y, width: 130, height: 28)
        view.addSubview(btnLog)

        let btnUpd = NSButton(title: "立即检查更新…", target: self, action: #selector(checkUpdatesNow))
        btnUpd.bezelStyle = .rounded
        btnUpd.frame = NSRect(x: 324, y: y, width: 130, height: 28)
        view.addSubview(btnUpd)

        let verLabel = NSTextField(labelWithString: "CanvasBar v\(Updater.currentVersion) · 纯原生 URLSession 引擎 · 零常驻 WebKit")
        verLabel.font = .systemFont(ofSize: 11)
        verLabel.textColor = .secondaryLabelColor
        verLabel.frame = NSRect(x: 24, y: 20, width: 480, height: 18)
        view.addSubview(verLabel)

        item.view = view
        tabView.addTabViewItem(item)
    }

    // MARK: Tab 2 — 账号与站点

    private func buildAccountTab() {
        let item = NSTabViewItem(identifier: "account")
        item.label = "账号与站点"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))
        var y: CGFloat = 340

        let hostLab = NSTextField(labelWithString: "Canvas 域名：")
        hostLab.frame = NSRect(x: 24, y: y + 2, width: 96, height: 20)
        view.addSubview(hostLab)

        let oField = NSTextField(frame: NSRect(x: 122, y: y, width: 290, height: 24))
        oField.stringValue = Cfg.origin
        oField.placeholderString = Cfg.defaultOrigin
        view.addSubview(oField)
        originField = oField

        let saveOriginBtn = NSButton(title: "保存域名", target: self, action: #selector(saveOrigin))
        saveOriginBtn.bezelStyle = .rounded
        saveOriginBtn.frame = NSRect(x: 420, y: y - 2, width: 84, height: 28)
        view.addSubview(saveOriginBtn)
        y -= 40

        let modeLab = NSTextField(labelWithString: "认证方式：")
        modeLab.frame = NSRect(x: 24, y: y + 2, width: 96, height: 20)
        view.addSubview(modeLab)

        let seg = NSSegmentedControl(labels: ["SSO 网页登录（默认）", "Canvas Access Token"], trackingMode: .selectOne, target: self, action: #selector(changeAuthMode(_:)))
        seg.selectedSegment = Cfg.useApiToken ? 1 : 0
        seg.frame = NSRect(x: 122, y: y, width: 320, height: 24)
        view.addSubview(seg)
        authModeSeg = seg
        y -= 34

        // SSO 区域
        let ssoBox = NSBox(frame: NSRect(x: 24, y: 158, width: 480, height: 142))
        ssoBox.title = "SSO 登录与钥匙串自动填充"
        let ssoStatus = NSTextField(labelWithString: "")
        ssoStatus.font = .systemFont(ofSize: 11)
        ssoStatus.frame = NSRect(x: 14, y: 96, width: 320, height: 18)
        ssoBox.addSubview(ssoStatus)
        authStatusLabel = ssoStatus

        let loginBtn = NSButton(title: "打开登录窗…", target: self, action: #selector(openLoginWindow))
        loginBtn.bezelStyle = .rounded
        loginBtn.frame = NSRect(x: 344, y: 92, width: 116, height: 26)
        ssoBox.addSubview(loginBtn)

        let uLab = NSTextField(labelWithString: "账号：")
        uLab.frame = NSRect(x: 14, y: 60, width: 52, height: 20)
        ssoBox.addSubview(uLab)
        let uField = NSTextField(frame: NSRect(x: 68, y: 58, width: 392, height: 24))
        uField.placeholderString = "例：25123456d@connect.polyu.hk"
        if let v = LoginVault.cached { uField.stringValue = v.user }
        ssoBox.addSubview(uField)
        ssoUserField = uField

        let pLab = NSTextField(labelWithString: "密码：")
        pLab.frame = NSRect(x: 14, y: 26, width: 52, height: 20)
        ssoBox.addSubview(pLab)
        let pField = NSSecureTextField(frame: NSRect(x: 68, y: 24, width: 224, height: 24))
        pField.placeholderString = "仅存本机 macOS 钥匙串"
        ssoBox.addSubview(pField)
        ssoPassField = pField

        let saveVaultBtn = NSButton(title: "保存凭据", target: self, action: #selector(saveVaultCreds))
        saveVaultBtn.bezelStyle = .rounded
        saveVaultBtn.frame = NSRect(x: 300, y: 22, width: 82, height: 28)
        ssoBox.addSubview(saveVaultBtn)

        let clearVaultBtn = NSButton(title: "清除", target: self, action: #selector(clearVaultCreds))
        clearVaultBtn.bezelStyle = .rounded
        clearVaultBtn.frame = NSRect(x: 388, y: 22, width: 72, height: 28)
        ssoBox.addSubview(clearVaultBtn)
        view.addSubview(ssoBox)

        // Token 区域
        let tokBox = NSBox(frame: NSRect(x: 24, y: 22, width: 480, height: 124))
        tokBox.title = "Canvas Personal Access Token（可选，填一次永久免过期）"
        let tStatus = NSTextField(labelWithString: "")
        tStatus.font = .systemFont(ofSize: 11)
        tStatus.textColor = .secondaryLabelColor
        tStatus.frame = NSRect(x: 14, y: 76, width: 446, height: 18)
        tokBox.addSubview(tStatus)
        tokenStatusLabel = tStatus

        let tField = NSSecureTextField(frame: NSRect(x: 14, y: 44, width: 280, height: 24))
        tField.placeholderString = "在 Canvas → Account → Settings → + New Access Token 生成"
        tokBox.addSubview(tField)
        tokenField = tField

        let testSaveBtn = NSButton(title: "验证并保存", target: self, action: #selector(testAndSaveToken))
        testSaveBtn.bezelStyle = .rounded
        testSaveBtn.frame = NSRect(x: 302, y: 42, width: 92, height: 28)
        tokBox.addSubview(testSaveBtn)

        let clearTokBtn = NSButton(title: "清除", target: self, action: #selector(clearToken))
        clearTokBtn.bezelStyle = .rounded
        clearTokBtn.frame = NSRect(x: 400, y: 42, width: 60, height: 28)
        tokBox.addSubview(clearTokBtn)

        let tip = NSTextField(labelWithString: "提示：若学校禁用生成 Token，保持「SSO 网页登录」即可，Cookie 自动持久化。")
        tip.font = .systemFont(ofSize: 11)
        tip.textColor = .secondaryLabelColor
        tip.frame = NSRect(x: 14, y: 12, width: 450, height: 18)
        tokBox.addSubview(tip)
        view.addSubview(tokBox)

        updateAuthStatusLabels()
        item.view = view
        tabView.addTabViewItem(item)
    }

    private func updateAuthStatusLabels() {
        let st = AppState.shared
        let cookieCount = CookieVault.loadCookies().count
        let authDesc: String
        switch st.authState {
        case .connected: authDesc = "状态：已连接（本地 Cookie \(cookieCount) 条）"
        case .tokenMode: authDesc = "状态：Token 模式已连接"
        case .expired: authDesc = "状态：会话已过期，请点击「打开登录窗…」"
        case .unknown: authDesc = "状态：待验证（本地 Cookie \(cookieCount) 条）"
        }
        authStatusLabel?.stringValue = authDesc
        if Cfg.useApiToken {
            let has = !(TokenVault.get() ?? "").isEmpty
            tokenStatusLabel?.stringValue = has ? "当前已启用 Token 模式（钥匙串已保存 Token）" : "当前已启用 Token 模式，但尚未填入 Token"
        } else {
            tokenStatusLabel?.stringValue = "当前使用 SSO 模式；切换上方认证方式可启用 Token"
        }
    }

    // MARK: Tab 3 — 同步与课程

    private func buildSyncCoursesTab() {
        let item = NSTabViewItem(identifier: "courses")
        item.label = "同步与课程"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))
        let st = AppState.shared

        let catCheck = NSButton(checkboxWithTitle: "新课件按来源自动分目录（如 Module 名 / Assignments / Pages，不动旧文件）", target: self, action: #selector(toggleAutoCat(_:)))
        catCheck.state = Cfg.autoCategorize ? .on : .off
        catCheck.frame = NSRect(x: 20, y: 348, width: 490, height: 22)
        view.addSubview(catCheck)

        let vidCheck = NSButton(checkboxWithTitle: "跳过视频文件（生成 .webloc）", target: self, action: #selector(toggleSkipVideos(_:)))
        vidCheck.state = st.skipVideos ? .on : .off
        vidCheck.frame = NSRect(x: 20, y: 322, width: 220, height: 22)
        view.addSubview(vidCheck)

        let bigCheck = NSButton(checkboxWithTitle: "跳过 ≥\(bigFileLimitMB)MB 大文件", target: self, action: #selector(toggleSkipBig(_:)))
        bigCheck.state = st.skipBig ? .on : .off
        bigCheck.frame = NSRect(x: 250, y: 322, width: 220, height: 22)
        view.addSubview(bigCheck)

        let imgCheck = NSButton(checkboxWithTitle: "过滤 Files 区未引用装饰性小图（<500KB）", target: self, action: #selector(toggleFilterImages(_:)))
        imgCheck.state = Cfg.filterFilesSmallImages ? .on : .off
        imgCheck.frame = NSRect(x: 20, y: 296, width: 340, height: 22)
        view.addSubview(imgCheck)

        let scroll = NSScrollView(frame: NSRect(x: 20, y: 52, width: 484, height: 232))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let rowH: CGFloat = 32
        let totalH = max(228, CGFloat(st.courses.count) * rowH + 8)
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 464, height: totalH))
        courseNameFields.removeAll()
        courseSyncChecks.removeAll()

        for (i, c) in st.courses.enumerated() {
            let y = totalH - CGFloat(i + 1) * rowH - 2
            let chk = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleCourseSync(_:)))
            chk.tag = Int(c.id)
            chk.state = st.syncDisabled.contains(c.id) ? .off : .on
            chk.frame = NSRect(x: 8, y: y + 4, width: 22, height: 22)
            docView.addSubview(chk)
            courseSyncChecks[c.id] = chk

            let tf = NSTextField(frame: NSRect(x: 34, y: y + 4, width: 356, height: 22))
            tf.stringValue = c.name
            tf.tag = Int(c.id)
            docView.addSubview(tf)
            courseNameFields[c.id] = tf

            let rst = NSButton(title: "恢复", target: self, action: #selector(resetCourseName(_:)))
            rst.tag = Int(c.id)
            rst.bezelStyle = .rounded
            rst.frame = NSRect(x: 398, y: y + 2, width: 58, height: 24)
            docView.addSubview(rst)
        }
        scroll.documentView = docView
        view.addSubview(scroll)

        let saveNamesBtn = NSButton(title: "保存课程短名修改", target: self, action: #selector(saveCourseNames))
        saveNamesBtn.bezelStyle = .rounded
        saveNamesBtn.frame = NSRect(x: 20, y: 14, width: 150, height: 28)
        view.addSubview(saveNamesBtn)

        let tip = NSTextField(labelWithString: "勾选控制是否同步；修改短名仅影响菜单显示，不动已有本地文件夹。")
        tip.font = .systemFont(ofSize: 11)
        tip.textColor = .secondaryLabelColor
        tip.frame = NSRect(x: 180, y: 19, width: 324, height: 18)
        view.addSubview(tip)

        item.view = view
        tabView.addTabViewItem(item)
    }

    // MARK: Tab 4 — 提醒与 DDL

    private func buildNotificationsDdlTab() {
        let item = NSTabViewItem(identifier: "notify")
        item.label = "提醒与 DDL"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))

        let n1 = NSButton(checkboxWithTitle: "新课件下载完成时发送系统通知摘要", target: self, action: #selector(toggleNotifyNew(_:)))
        n1.state = Cfg.notifyNewFiles ? .on : .off
        n1.frame = NSRect(x: 20, y: 348, width: 420, height: 22)
        view.addSubview(n1)

        let n2 = NSButton(checkboxWithTitle: "DDL 临近提醒（提前 24 小时与 3 小时各提醒一次）", target: self, action: #selector(toggleNotifyDdl(_:)))
        n2.state = Cfg.notifyDdl ? .on : .off
        n2.frame = NSRect(x: 20, y: 322, width: 420, height: 22)
        view.addSubview(n2)

        let n3 = NSButton(checkboxWithTitle: "Canvas 会话过期且静默重登失败时提醒", target: self, action: #selector(toggleNotifyAuth(_:)))
        n3.state = Cfg.notifyAuthExpired ? .on : .off
        n3.frame = NSRect(x: 20, y: 296, width: 420, height: 22)
        view.addSubview(n3)

        let ddlHeader = NSTextField(labelWithString: "手动添加的 Deadline：")
        ddlHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        ddlHeader.frame = NSRect(x: 20, y: 262, width: 200, height: 18)
        view.addSubview(ddlHeader)

        let addBtn = NSButton(title: "＋ 新增 Deadline…", target: self, action: #selector(addManualDdlFromPrefs))
        addBtn.bezelStyle = .rounded
        addBtn.frame = NSRect(x: 364, y: 258, width: 140, height: 26)
        view.addSubview(addBtn)

        let scroll = NSScrollView(frame: NSRect(x: 20, y: 20, width: 484, height: 230))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        scroll.documentView = stack
        ddlStack = stack
        view.addSubview(scroll)

        rebuildDdlList()
        item.view = view
        tabView.addTabViewItem(item)
    }

    private func rebuildDdlList() {
        guard let stack = ddlStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let st = AppState.shared
        if st.manualDdl.isEmpty {
            let empty = NSTextField(labelWithString: "暂无手动添加的 Deadline，点击右上角「新增 Deadline…」添加。")
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
            return
        }
        for ddl in st.manualDdl {
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 452, height: 28))
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: 452).isActive = true
            row.heightAnchor.constraint(equalToConstant: 28).isActive = true

            let cName = st.courses.first { $0.id == ddl.courseId }?.name ?? "未指定课程"
            let dateStr = DateFmt.parseISO(ddl.due).map { DateFmt.formatFullDue($0) } ?? ddl.due
            let lab = NSTextField(labelWithString: "\(dateStr) · \(cName) · \(ddl.title)")
            lab.lineBreakMode = .byTruncatingTail
            lab.frame = NSRect(x: 0, y: 5, width: 332, height: 18)
            row.addSubview(lab)

            let editBtn = NSButton(title: "编辑", target: self, action: #selector(editDdlClicked(_:)))
            editBtn.identifier = NSUserInterfaceItemIdentifier(ddl.uid)
            editBtn.bezelStyle = .rounded
            editBtn.frame = NSRect(x: 338, y: 2, width: 52, height: 24)
            row.addSubview(editBtn)

            let delBtn = NSButton(title: "删除", target: self, action: #selector(deleteDdlClicked(_:)))
            delBtn.identifier = NSUserInterfaceItemIdentifier(ddl.uid)
            delBtn.bezelStyle = .rounded
            delBtn.frame = NSRect(x: 396, y: 2, width: 52, height: 24)
            row.addSubview(delBtn)

            stack.addArrangedSubview(row)
        }
    }

    // MARK: Actions

    @objc private func toggleAutoStart(_ sender: NSButton) {
        let on = sender.state == .on
        AppState.shared.autoStartOn = on
        AutoStart.set(on)
    }

    @objc private func changeSyncFreq(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < Cfg.syncIntervalPresets.count else { return }
        let preset = Cfg.syncIntervalPresets[idx]
        Cfg.save(syncIntervalMinutes: preset.minutes)
        AppState.shared.progress = "同步频率已设为：\(preset.label)"
        log("同步频率已改为 \(preset.minutes) 分钟")
    }

    @objc private func toggleAutoUpdate(_ sender: NSButton) {
        Cfg.setAutoCheckUpdates(sender.state == .on)
    }

    @objc private func openSyncDir() {
        try? FileManager.default.createDirectory(at: syncRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(syncRoot)
    }

    @objc private func openLogFile() { NSWorkspace.shared.open(logURL) }
    @objc private func checkUpdatesNow() { Updater.checkFromMenu() }

    @objc private func saveOrigin() {
        let v = originField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !v.isEmpty, v != Cfg.origin else { return }
        Cfg.save(origin: v)
        log("Canvas 域名已改为 \(Cfg.origin)")
        AppState.shared.progress = "域名已更新为 \(Cfg.host)，请重新登录"
    }

    @objc private func changeAuthMode(_ sender: NSSegmentedControl) {
        let useToken = sender.selectedSegment == 1
        Cfg.setUseApiToken(useToken)
        AppState.shared.authState = useToken ? .tokenMode : .unknown
        updateAuthStatusLabels()
    }

    @objc private func openLoginWindow() { AuthManager.shared.showLogin() }

    @objc private func saveVaultCreds() {
        let u = ssoUserField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let p = ssoPassField?.stringValue ?? ""
        guard !u.isEmpty, !p.isEmpty else { return }
        LoginVault.save(user: u, password: p)
        log("偏好设置: 钥匙串登录凭据已保存（\(u)）")
        let a = NSAlert()
        a.messageText = "已保存到钥匙串"
        a.informativeText = "下次打开 SSO 登录窗时会自动填入账号密码。"
        a.addButton(withTitle: "好")
        showTopAlert(a)
    }

    @objc private func clearVaultCreds() {
        LoginVault.clear()
        ssoUserField?.stringValue = ""
        ssoPassField?.stringValue = ""
        log("偏好设置: 已清除钥匙串登录凭据")
    }

    @objc private func testAndSaveToken() {
        let tok = tokenField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let origin = originField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? Cfg.origin
        tokenStatusLabel?.stringValue = "正在验证 Token…"
        Task { @MainActor in
            let res = await CanvasClient.shared.testToken(tok, origin: origin)
            if res.ok {
                TokenVault.save(tok)
                Cfg.setUseApiToken(true)
                self.authModeSeg?.selectedSegment = 1
                AppState.shared.authState = .tokenMode
                self.tokenStatusLabel?.stringValue = "✅ 验证成功（用户：\(res.userName ?? "已认证")），已保存并启用 Token"
                log("API Token 验证并保存成功")
            } else {
                self.tokenStatusLabel?.stringValue = "❌ \(res.error ?? "验证失败")"
            }
        }
    }

    @objc private func clearToken() {
        TokenVault.clear()
        tokenField?.stringValue = ""
        Cfg.setUseApiToken(false)
        authModeSeg?.selectedSegment = 0
        AppState.shared.authState = .unknown
        updateAuthStatusLabels()
        log("偏好设置: 已清除 API Token 并切回 SSO")
    }

    @objc private func toggleAutoCat(_ sender: NSButton) { Cfg.setAutoCategorize(sender.state == .on) }
    @objc private func toggleSkipVideos(_ sender: NSButton) { AppState.shared.setSkipVideos(sender.state == .on) }
    @objc private func toggleSkipBig(_ sender: NSButton) { AppState.shared.setSkipBig(sender.state == .on) }
    @objc private func toggleFilterImages(_ sender: NSButton) { Cfg.setFilterFilesSmallImages(sender.state == .on) }

    @objc private func toggleCourseSync(_ sender: NSButton) {
        let cid = Int64(sender.tag)
        AppState.shared.setSyncEnabled(cid, sender.state == .on)
    }

    @objc private func resetCourseName(_ sender: NSButton) {
        let cid = Int64(sender.tag)
        Cfg.setDisplayOverride(courseId: cid, name: nil)
        if let def = Cfg.displayOverride(for: cid) {
            courseNameFields[cid]?.stringValue = def
            AppState.shared.updateCourseDisplayName(courseId: cid, name: def)
        }
    }

    @objc private func saveCourseNames() {
        let st = AppState.shared
        for c in st.courses {
            if let tf = courseNameFields[c.id] {
                let val = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty && val != c.name {
                    st.updateCourseDisplayName(courseId: c.id, name: val)
                }
            }
        }
        AppState.shared.progress = "已保存课程短名修改"
    }

    @objc private func toggleNotifyNew(_ sender: NSButton) { Cfg.setNotifyNewFiles(sender.state == .on) }
    @objc private func toggleNotifyDdl(_ sender: NSButton) { Cfg.setNotifyDdl(sender.state == .on) }
    @objc private func toggleNotifyAuth(_ sender: NSButton) { Cfg.setNotifyAuthExpired(sender.state == .on) }

    @objc private func addManualDdlFromPrefs() {
        DdlUI.promptAdd { [weak self] in self?.rebuildDdlList() }
    }

    @objc private func editDdlClicked(_ sender: NSButton) {
        guard let uid = sender.identifier?.rawValue,
              let ddl = AppState.shared.manualDdl.first(where: { $0.uid == uid }) else { return }
        DdlUI.promptAdd(editing: ddl) { [weak self] in self?.rebuildDdlList() }
    }

    @objc private func deleteDdlClicked(_ sender: NSButton) {
        guard let uid = sender.identifier?.rawValue else { return }
        AppState.shared.removeManualDdl(uid: uid)
        rebuildDdlList()
    }
}

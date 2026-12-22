import AppKit
import SwiftUI
import WebKit
import UserNotifications

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    var state: AppState!
    var window: NSWindow?
    private var preparingTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            running.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }
        buildMenu()
        applyFallbackDockIconIfNeeded()
        #if ATLAS_PREVIEW
        state = AppState(fixture: true)
        state.outboxSendHook = { _ in }
        #else
        AtlasStorage.migrateLegacyDefaultsIfNeeded()
        state = AppState(fixture: false)
        #endif
        state.applySavedAppearance()
        let root = RootView(state: state)
        let host = NSHostingView(rootView: root)
        let mainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: max(1080, state.preferences.value.width),
                                                      height: max(680, state.preferences.value.height)),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
        #if ATLAS_PREVIEW
        mainWindow.title = "Atlas Desk"
        #else
        mainWindow.title = "Atlas Mail"
        #endif
        mainWindow.titleVisibility = .hidden
        mainWindow.titlebarAppearsTransparent = true
        mainWindow.isReleasedWhenClosed = false
        mainWindow.minSize = NSSize(width: 960, height: 620)
        mainWindow.contentView = host
        mainWindow.center()
        mainWindow.makeKeyAndOrderFront(nil)
        window = mainWindow
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
        NSApp.activate(ignoringOtherApps: true)
        state.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state else { return .terminateNow }
        guard !preparingTermination else { return .terminateLater }
        // Browser editing must be read before the synchronous shutdown snapshot.
        if state.composeControllers.isEmpty || state.composeControllers.contains(where: { $0.busy }) {
            return state.shutdown() ? .terminateNow : .terminateCancel
        }
        preparingTermination = true
        let composers = Array(state.composeControllers)
        for controller in composers { controller.model.editor.setEditingEnabled(false) }
        Task { @MainActor in
            for controller in composers {
                guard await controller.persistDraftFlushed() else {
                    for pending in composers { pending.model.editor.setEditingEnabled(true) }
                    preparingTermination = false
                    sender.reply(toApplicationShouldTerminate: false)
                    let alert = NSAlert()
                    alert.messageText = "草稿尚未保存，已取消退出。"
                    alert.informativeText = "请检查撰写窗口中的提示，保存后再退出。"
                    alert.runModal()
                    return
                }
            }
            preparingTermination = false
            sender.reply(toApplicationShouldTerminate: state.shutdown())
        }
        return .terminateLater
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let reminder = notification.request.content.userInfo[MailReminderPolicy.userInfoKey] != nil
        let isTest = notification.request.identifier.hasPrefix("mail-test-")
        let atlas = notification.request.identifier.hasPrefix("atlas-crm-")
        completionHandler((reminder || isTest || atlas) ? [.banner, .sound] : [])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler(); return
        }
        let userInfo = response.notification.request.content.userInfo
        if let key = userInfo[MailReminderPolicy.userInfoKey] as? String {
            Task { @MainActor [weak self] in
                if let self, self.state?.openMessageReminder(key) == true {
                    self.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                completionHandler()
            }
            return
        }
        if let key = userInfo[Notifier.messageKeyUserInfoKey] as? String {
            Task { @MainActor [weak self] in
                if let self {
                    _ = self.state?.openMessageFromNotification(key)
                    self.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                completionHandler()
            }
            return
        }
        Task { @MainActor [weak self] in
            self?.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            completionHandler()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let window else { return }
        state?.preferences.value.width = window.frame.width
        state?.preferences.value.height = window.frame.height
        state?.preferences.save()
    }

    private func applyFallbackDockIconIfNeeded() {
        guard Bundle.main.url(forResource: "Assets", withExtension: "car") == nil,
              let iconURL = Bundle.main.url(forResource: "MailLite", withExtension: "icns"),
              let icon = NSImage(contentsOf: iconURL) else { return }
        // Assigning a custom dockTile.contentView suppresses the system unread badgeLabel.
        // Set applicationIconImage instead so macOS still renders the native red badge.
        NSApp.dockTile.contentView = nil
        NSApp.applicationIconImage = icon
        NSApp.dockTile.display()
    }

    // MARK: Menu

    private func item(_ title: String, _ action: Selector, _ key: String = "", _ mask: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mask
        item.target = self
        return item
    }

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Atlas Mail", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item("设置…", #selector(openSettings), ",", [.command]))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Atlas Mail", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "显示全部", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Atlas Mail", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "文件")
        file.addItem(item("新建邮件", #selector(newMessage), "n"))
        file.addItem(item("本机草稿", #selector(openDrafts), "d", [.command, .shift]))
        file.addItem(.separator())
        file.addItem(item("关闭窗口", #selector(NSWindow.performClose(_:)), "w"))
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let mailItem = NSMenuItem()
        let mail = NSMenu(title: "邮件")
        mail.addItem(item("所有收件箱", #selector(allInbox), "i", [.command, .shift]))
        mail.addItem(item("所有已发送", #selector(allSent), "s", [.command, .shift]))
        mail.addItem(item("未读", #selector(showUnread), "u", [.command, .option]))
        mail.addItem(item("发件箱", #selector(openOutbox), "o", [.command, .shift]))
        mail.addItem(.separator())
        mail.addItem(item("回复", #selector(reply), "r"))
        mail.addItem(item("回复全部", #selector(replyAll), "r", [.command, .shift]))
        mail.addItem(item("转发", #selector(forward), "f", [.command, .shift]))
        mail.addItem(.separator())
        mail.addItem(item("归档", #selector(archive), "a", [.control, .command]))
        mail.addItem(item("删除", #selector(deleteMail), "\u{8}", [.command]))
        mail.addItem(item("标记为未读", #selector(markUnread), "u", [.command, .shift]))
        mail.addItem(item("标记重要/清除", #selector(toggleFlag), "l", [.command, .shift]))
        mail.addItem(.separator())
        mail.addItem(item("刷新", #selector(refreshMail), "r", [.command, .option]))
        mail.addItem(item("搜索", #selector(focusSearch), "f"))
        mailItem.submenu = mail
        main.addItem(mailItem)

        let viewItem = NSMenuItem()
        let view = NSMenu(title: "显示")
        view.addItem(item("下一条", #selector(nextMail), "]"))
        view.addItem(item("上一条", #selector(previousMail), "["))
        view.addItem(item("全选邮件", #selector(selectAllMail), "a", [.command, .option]))
        viewItem.submenu = view
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(item("关闭阅读器", #selector(closeReader), "\u{1b}", []))
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let state else { return false }
        switch menuItem.action {
        case #selector(reply), #selector(replyAll), #selector(forward), #selector(archive),
             #selector(deleteMail), #selector(markUnread), #selector(toggleFlag):
            return !state.selectedMessages().isEmpty || state.activeMessage() != nil
        case #selector(closeReader): return state.activeKey != nil
        case #selector(nextMail), #selector(previousMail): return !state.rows.isEmpty
        default: return true
        }
    }

    @objc private func newMessage() { state.composeNew() }
    @objc private func openDrafts() { state.showDraftsWindow() }
    @objc private func openSettings() { state.showSettings() }
    @objc private func allInbox() { state.showAllInbox() }
    @objc private func allSent() { state.showAllSent() }
    @objc private func showUnread() { state.select(Scope(kind: .unread)) }
    @objc private func openOutbox() { state.showOutbox() }
    @objc private func reply() { state.replyActive() }
    @objc private func replyAll() {
        guard let message = state.activeMessage() else { return }
        state.open(message)
        Task { @MainActor in
            for _ in 0..<40 {
                if let detail = state.detail, detail.message.key == message.key {
                    state.composeReply(detail, mode: .replyAll); return
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }
    @objc private func forward() { state.forwardActive() }
    @objc private func archive() { state.archiveSelection() }
    @objc private func deleteMail() { state.deleteSelection() }
    @objc private func markUnread() { state.markReadSelection(true) }
    @objc private func toggleFlag() { state.flagSelection() }
    @objc private func refreshMail() { state.refresh() }
    @objc private func focusSearch() { state.searchFocusToken += 1 }
    @objc private func nextMail() { state.nextMessage(1) }
    @objc private func previousMail() { state.nextMessage(-1) }
    @objc private func selectAllMail() { state.selectAllRows() }
    @objc private func closeReader() { state.closeReader() }
}

#if !ATLAS_PREVIEW
if MailMCPStdioBridge.runIfRequested() { Darwin.exit(0) }
#endif

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    app.run()
}

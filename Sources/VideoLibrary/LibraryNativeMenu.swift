import AppKit

@MainActor
final class LibraryNativeMenu: NSObject {
    private static let shared = LibraryNativeMenu()
    private static let headings = ["文件", "编辑", "显示", "语言", "窗口", "帮助"]
    private static let actions = [
        "undo:": "撤销", "redo:": "重做", "cut:": "剪切", "copy:": "复制", "paste:": "粘贴",
        "pasteAsPlainText:": "粘贴并匹配样式", "delete:": "删除", "selectAll:": "全选",
        "performClose:": "关闭窗口", "performMiniaturize:": "最小化", "miniaturize:": "最小化",
        "performZoom:": "缩放", "arrangeInFront:": "全部置于顶层", "hideOtherApplications:": "隐藏其他应用",
        "unhideAllApplications:": "显示全部", "showSettingsWindow:": "设置…",
    ]
    private var installed = false
    private var queued = false
    private var refreshing = false
    private let accessibilityTitles = NSMapTable<NSMenuItem, NSString>.weakToStrongObjects()

    static func schedule() {
        shared.installObservers()
        shared.queue()
    }

    private func installObservers() {
        guard !installed else { return }
        installed = true
        for event in [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification,
                      NSMenu.didChangeItemNotification, NSMenu.didBeginTrackingNotification,
                      NSMenu.didEndTrackingNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuChanged(_:)), name: event, object: nil)
        }
    }

    @objc private func menuChanged(_ notification: Notification) {
        guard !refreshing else { return }
        if notification.name == NSMenu.didBeginTrackingNotification, let menu = notification.object as? NSMenu,
           menu !== NSApp.servicesMenu {
            relabelItems(in: menu)
        }
        queue()
    }

    private func queue() {
        guard !queued, !refreshing else { return }
        queued = true
        RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.queued = false
                self.refresh()
            }
        }
    }

    private func refresh() {
        guard !refreshing, let menu = NSApp.mainMenu else { return }
        refreshing = true
        defer { refreshing = false }
        let window = NSApp.windowsMenu
        let help = NSApp.helpMenu
        var languageItem: NSMenuItem?
        var windowItem: NSMenuItem?
        for top in menu.items {
            guard let submenu = top.submenu else { continue }
            let selectors = Set(submenu.items.compactMap { $0.action.map(NSStringFromSelector) })
            let heading = Self.heading(for: top, window: window, help: help, selectors: selectors)
            if let heading {
                let text = VLStatus(heading)
                setTitle(text, on: top)
                if submenu.title != text { submenu.title = text }
                if heading == "语言" { languageItem = top }
                if heading == "窗口" { windowItem = top }
            }
            relabelItems(in: submenu)
        }
        if let languageItem, let windowItem, menu.index(of: languageItem) != menu.index(of: windowItem) - 1 {
            menu.removeItem(languageItem)
            menu.insertItem(languageItem, at: menu.index(of: windowItem))
        }
    }

    private func relabelItems(in menu: NSMenu) {
        for item in menu.items {
            guard let action = item.action.map(NSStringFromSelector) else { continue }
            let title: String?
            if action == "hide:" { title = VL("隐藏 \(LibraryAppMetadata.name)") }
            else if action == "terminate:" { title = VL("退出 \(LibraryAppMetadata.name)") }
            else { title = Self.actions[action].map(VLStatus) }
            if let title { setTitle(title, on: item) }
        }
    }

    private func setTitle(_ title: String, on item: NSMenuItem) {
        if item.title != title {
            item.title = title
            accessibilityTitles.removeObject(forKey: item)
        }
        guard (accessibilityTitles.object(forKey: item) as String?) != title else { return }
        accessibilityTitles.setObject(title as NSString, forKey: item)
        item.setAccessibilityTitle(title)
        item.setAccessibilityLabel(title)
        if item.accessibilityTitle() != title {
            _ = item.accessibilitySetOverrideValue(title, forAttribute: .title)
        }
    }

    private static func heading(for item: NSMenuItem, window: NSMenu?, help: NSMenu?, selectors: Set<String>) -> String? {
        if let window, item.submenu === window { return "窗口" }
        if let help, item.submenu === help { return "帮助" }
        if selectors.contains("cut:") || selectors.contains("paste:") { return "编辑" }
        if selectors.contains("performClose:") || selectors.contains("newDocument:") { return "文件" }
        if selectors.contains("toggleFullScreen:") || selectors.contains("toggleToolbarShown:") { return "显示" }
        return headings.first { key in
            LibraryLanguage.allCases.contains { $0.text(LibraryMessage(key: key)) == item.title }
        }
    }
}

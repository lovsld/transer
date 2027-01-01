import XCTest
import AppKit
@testable import NotchDrop

/// S4 A4：状态栏菜单要有「设置…」并持有窗口控制器；应用是 LSUIElement、
/// 没有主菜单，没有 Edit 菜单时 ⌘V 粘不进设置页的密钥字段——必须装一个
/// 最小主菜单（Edit：剪切/拷贝/粘贴/全选）。
/// 键盘投递本身是 AppKit 菜单机制，测试钉住菜单结构；不做手工点击。
final class S4SettingsMenuTests: XCTestCase {
    override func tearDown() {
        NSApplication.shared.mainMenu = nil
        super.tearDown()
    }

    /// 状态栏菜单必须含「设置…」，且点击触发注入的闭包（窗口控制器由
    /// main.swift 持有，重复点击复用同一窗口，不叠窗）。
    func testStatusMenuHasSettingsItemThatFiresClosure() {
        var kbFired = false
        var settingsFired = false
        KnowledgeBaseMenu.install(openKB: { kbFired = true },
                                  openSettings: { settingsFired = true })
        let menu = KnowledgeBaseMenu.installedMenu
        XCTAssertNotNil(menu, "install must expose the built menu for inspection")
        let titles = menu?.items.map { $0.title } ?? []
        XCTAssertTrue(titles.contains("打开知识库…"), "menu: \(titles)")
        XCTAssertTrue(titles.contains("设置…"), "status menu must offer settings: \(titles)")
        XCTAssertTrue(titles.contains("退出 NotchDrop"), "menu: \(titles)")
        guard let settingsItem = menu?.items.first(where: { $0.title == "设置…" }),
              let target = settingsItem.target else {
            return XCTFail("the settings item needs a live target")
        }
        NSApplication.shared.sendAction(settingsItem.action!, to: target, from: nil)
        XCTAssertTrue(settingsFired, "the settings item must fire the settings closure")
        XCTAssertFalse(kbFired, "settings must not open the knowledge base")
    }

    /// 最小主菜单：Edit 菜单里必须有 paste:（⌘V）——否则设置页密钥字段
    /// 粘不了贴板内容（LSUIElement 无主菜单的已知坑）。
    func testMainMenuProvidesPasteShortcut() {
        KnowledgeBaseMenu.installMainMenu()
        let edit = NSApplication.shared.mainMenu?.items.first(where: { $0.title == "Edit" })?.submenu
        XCTAssertNotNil(edit, "a minimal main menu with an Edit menu is required")
        let paste = edit?.items.first(where: { $0.action == Selector(("paste:")) })
        XCTAssertNotNil(paste, "Edit menu must carry paste:")
        XCTAssertEqual(paste?.keyEquivalent, "v")
        let copy = edit?.items.first(where: { $0.action == Selector(("copy:")) })
        XCTAssertNotNil(copy, "Edit menu must carry copy: (key fields are secure but copy aids debugging)")
    }
}
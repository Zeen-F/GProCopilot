import XCTest
import AppKit
import SwiftUI
@testable import GProCopilot

final class CrosshairStyleIconTests: XCTestCase {
    // MARK: - 文案映射

    func testCrosshairCatalogCoversEveryOsdStyle() {
        let options = ControlOptionCatalog.Game.crosshair
        XCTAssertEqual(options.map(\.value), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(options.map(\.label), [
            "关", "准星一", "准星二", "准星三", "准星四", "准星五",
        ])
    }

    // MARK: - 图标生成

    func testEveryStyleProducesRetinaNonTemplateImage() {
        for index in 1...5 {
            guard let image = CrosshairStyleIcon.image(for: index) else {
                XCTFail("样式 \(index) 未生成图标")
                continue
            }
            XCTAssertEqual(image.size, NSSize(width: 16, height: 16), "样式 \(index) 逻辑尺寸")
            XCTAssertFalse(image.isTemplate, "样式 \(index) 必须按原色渲染")
            guard let rep = image.representations.first else {
                XCTFail("样式 \(index) 缺少位图")
                continue
            }
            XCTAssertEqual(rep.pixelsWide, 32, "样式 \(index) @2x 宽度")
            XCTAssertEqual(rep.pixelsHigh, 32, "样式 \(index) @2x 高度")
        }
    }

    func testOffAndOutOfRangeHaveNoIcon() {
        for index in [0, -1, 6, 99] {
            XCTAssertNil(CrosshairStyleIcon.image(for: index), "索引 \(index) 不应有图标")
        }
    }

    func testIconsAreCachedPerStyle() {
        XCTAssertTrue(CrosshairStyleIcon.image(for: 3) === CrosshairStyleIcon.image(for: 3))
        XCTAssertFalse(CrosshairStyleIcon.image(for: 4) === CrosshairStyleIcon.image(for: 5))
    }

    // MARK: - SwiftUI 桥接

    @MainActor
    func testPickerBridgesColoredIconsIntoCapsuleAndMenu() throws {
        var selection = 4
        let picker = CrosshairPicker(
            title: "准星样式",
            options: ControlOptionCatalog.Game.crosshair,
            selection: Binding(get: { selection }, set: { selection = $0 }),
            isEnabled: true
        )
        let host = NSHostingView(rootView: picker)
        host.frame = NSRect(x: 0, y: 0, width: AppControlWidth.selector + 160, height: 60)
        let window = NSWindow(contentRect: host.frame,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let popup = try XCTUnwrap(findPopUpButton(in: host))
        XCTAssertEqual(popup.numberOfItems, ControlOptionCatalog.Game.crosshair.count)
        XCTAssertEqual(popup.frame.width, AppControlWidth.selector, "胶囊宽度必须与其它 Picker 一致")
        XCTAssertEqual(popup.frame.height, 24, "胶囊高度必须与其它 Picker 一致")
        XCTAssertEqual(popup.selectedTag(), 4)
        XCTAssertEqual(popup.titleOfSelectedItem, "准星四")
        XCTAssertEqual(popup.accessibilityLabel(), "准星样式")
        XCTAssertEqual(popup.accessibilityValue() as? String, "准星四")

        XCTAssertNil(popup.item(at: 0)?.image, "「关」不显示准星图标")
        for index in 1...5 {
            let image = try XCTUnwrap(popup.item(at: index)?.image, "样式 \(index) 缺少菜单图标")
            XCTAssertFalse(image.isTemplate, "样式 \(index) 菜单图标必须保留原色")
        }

        popup.selectItem(withTag: 2)
        _ = NSApp.sendAction(try XCTUnwrap(popup.action), to: popup.target, from: popup)
        XCTAssertEqual(selection, 2, "下拉选择应回写 binding")
        XCTAssertEqual(popup.titleOfSelectedItem, "准星二")
    }

    @MainActor
    func testPickerDisablesPopUpWhenBusinessStateDisallows() throws {
        var selection = 1
        let host = hostedPicker(selection: Binding(get: { selection }, set: { selection = $0 }),
                                isEnabled: false)
        let popup = try XCTUnwrap(findPopUpButton(in: host))
        XCTAssertFalse(popup.isEnabled, "isEnabled=false 时底层 NSPopUpButton 必须禁用")
    }

    @MainActor
    func testPickerDisablesPopUpWhenAncestorIsDisabled() throws {
        var selection = 1
        let host = hostedPicker(selection: Binding(get: { selection }, set: { selection = $0 }),
                                disabled: true)
        let popup = try XCTUnwrap(findPopUpButton(in: host))
        XCTAssertFalse(popup.isEnabled, "祖先 .disabled(true) 时底层 NSPopUpButton 必须禁用")
    }

    @MainActor
    func testUnknownSelectionFallsBackWithoutBlankState() throws {
        var selection = 9
        let host = hostedPicker(selection: Binding(get: { selection }, set: { selection = $0 }))
        let popup = try XCTUnwrap(findPopUpButton(in: host))
        XCTAssertEqual(popup.numberOfItems, ControlOptionCatalog.Game.crosshair.count + 1)
        XCTAssertEqual(popup.selectedTag(), 9, "未知固件值应保持选中")
        XCTAssertEqual(popup.titleOfSelectedItem, "固件值 (9)")
        XCTAssertNil(popup.item(at: 6)?.image, "未知固件值不显示准星图标")

        var negative = -1
        let negativeHost = hostedPicker(selection: Binding(get: { negative }, set: { negative = $0 }))
        let negativePopup = try XCTUnwrap(findPopUpButton(in: negativeHost))
        XCTAssertEqual(negativePopup.selectedTag(), -1)
        XCTAssertEqual(negativePopup.titleOfSelectedItem, "—")
    }

    @MainActor
    private func hostedPicker(selection: Binding<Int>,
                              isEnabled: Bool = true,
                              disabled: Bool = false) -> NSView {
        let picker = CrosshairPicker(
            title: "准星样式",
            options: ControlOptionCatalog.Game.crosshair,
            selection: selection,
            isEnabled: isEnabled
        )
        let host = NSHostingView(rootView: picker.disabled(disabled))
        host.frame = NSRect(x: 0, y: 0, width: AppControlWidth.selector + 160, height: 60)
        let window = NSWindow(contentRect: host.frame,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func findPopUpButton(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton { return popup }
        for subview in view.subviews {
            if let found = findPopUpButton(in: subview) { return found }
        }
        return nil
    }
}

import XCTest
import ExecRemote

final class ToolPermissionsTests: XCTestCase {
    func testChangingOnePermissionPreservesOtherRows() {
        let original = ToolPermissions(disabled: ["shell"], ask: ["edit_file"], autoApprove: false)
        var permissions = original
        permissions[.terminal] = .ask
        XCTAssertEqual(permissions.ask, ["shell", "edit_file"])
        XCTAssertTrue(permissions.disabled.isEmpty)
        permissions[.terminal] = .allow
        XCTAssertEqual(permissions.ask, ["edit_file"])
        permissions[.terminal] = .off
        XCTAssertEqual(permissions, original)
    }

    func testLegacySnapshotVersusExplicitEmptyAsk() {
        func permissions(auto: Bool, ask: RemoteJSON) -> ToolPermissions {
            ToolPermissions(snapshot: .object([
                "metadata": .object(["askTools": ask]),
                "configuration": .object(["settings": .object(["autoApprove": .bool(auto)])])
            ]))
        }
        XCTAssertEqual(permissions(auto: false, ask: .null).ask, ["edit_file", "generate_image", "take_screenshot", "shell"])
        XCTAssertEqual(permissions(auto: true, ask: .null).ask, [])
        XCTAssertEqual(permissions(auto: false, ask: .array([])).ask, [])
        XCTAssertEqual(permissions(auto: true, ask: .array([.string("inspect_file"), .string("annotate_screen")])).ask, ["show_file"])
    }

    func testMixedWireNamesSurviveUnrelatedEditsUntilRowIsSet() {
        var permissions = ToolPermissions(disabled: ["search_text", "annotate_screen", "future_tool"],
                                          ask: ["inspect_media", "search_text", "web_search", "wait"], autoApprove: true)
        XCTAssertTrue(permissions.isMixed(.readFiles))
        XCTAssertTrue(permissions.isMixed(.web))
        permissions[.images] = .ask
        XCTAssertEqual(permissions.patch, .object([
            "disabledTools": .array([.string("future_tool"), .string("search_text")]),
            "askTools": .array([.string("generate_image"), .string("inspect_media"), .string("web_search")])
        ]))
        permissions[.readFiles] = .ask
        permissions[.web] = .off
        XCTAssertFalse(permissions.isMixed(.readFiles))
        XCTAssertFalse(permissions.isMixed(.web))
        XCTAssertEqual(permissions.ask, ["list_files", "read_file", "search_text", "inspect_media", "generate_image"])
        XCTAssertEqual(permissions.disabled, ["future_tool", "web_search", "fetch_content"])
    }

    func testCreationCarriesHostDefaultsAndExplicitEmptyAskWithoutChangingSettings() {
        let settings: RemoteJSON = .object(["autoApprove": .bool(false), "effort": .null])
        var draft = RemoteSessionCreation.ToolSelection(library: .object([
            "settings": settings, "defaultDisabledTools": .array([.string("annotate_screen"), .string("shell")]),
            "defaultAskTools": .array([.string("fetch_content"), .string("annotate_screen")])
        ]))
        func body() -> RemoteJSON {
            RemoteSessionCreation.body(workspace: nil, model: .null, effort: "", settings: settings, tools: draft)
        }
        XCTAssertTrue(draft.permissions.isMixed(.web))
        XCTAssertEqual(body()["askTools"], .array([.string("fetch_content")]))
        XCTAssertEqual(body()["disabledTools"], .array([.string("shell")]))
        draft.permissions[.web] = .allow
        draft.permissions[.terminal] = .allow
        XCTAssertEqual(body()["askTools"], .array([]))
        XCTAssertEqual(body()["disabledTools"], .array([]))
        XCTAssertEqual(body()["settings"], settings)
        draft.permissions = draft.defaults
        XCTAssertEqual(body()["askTools"], .array([.string("fetch_content")]))
        draft = .init(library: .object(["settings": settings]))
        XCTAssertEqual(body()["askTools"], .null)
        draft.setEnabled("shell", true)
        XCTAssertEqual(draft.permissions[.terminal], .ask)
        XCTAssertEqual(body()["askTools"], .array(["edit_file", "generate_image", "shell", "take_screenshot"].map(RemoteJSON.string)))
    }
}

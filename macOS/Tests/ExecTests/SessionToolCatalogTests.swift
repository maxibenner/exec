struct SessionToolCatalogTests {
    func capabilitiesAndMixedSettings() throws {
        try expect(ToolCapability.allCases == [.readFiles, .editFiles, .web, .previews, .images, .screen, .terminal])
        try expect(Set(SessionTool.names).count == SessionTool.names.count)
        try expect(ToolCapability.previews.tools == ["show_file"] && !SessionTool.names.contains("annotate_screen"))
        var permissions = ToolPermissions(disabled: ["read_file", "annotate_screen", "future"],
                                          ask: ["fetch_content", "inspect_file", "other"], autoApprove: true)
        try expect(permissions.isMixed(.readFiles) && permissions.isMixed(.web) && permissions[.previews] == .ask)
        permissions[.terminal] = .ask
        try expect(permissions.disabled == ["read_file", "future"])
        try expect(permissions.ask == ["show_file", "fetch_content", "other", "shell"])
        for preset in PermissionPreset.allCases {
            let restored = permissions.restoring(ToolPermissions(preset))
            try expect(restored.disabled == ToolPermissions(preset).disabled.union(["future"]))
            try expect(restored.ask == ToolPermissions(preset).ask.union(["other"]))
        }
    }
}

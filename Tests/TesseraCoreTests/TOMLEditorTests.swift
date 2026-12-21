import Testing
@testable import TesseraCore

@Suite struct TOMLEditorTests {
    let doc = """
    # header comment
    mod = "alt"
    mouse-follows-focus = false   # keep me

    [gaps]
    outer = 15
    # note
    inner = 15

    [keys]
    # bindings
    "cmd-1..9" = "workspace $1"   # cmd
    "alt-f" = "layout monocle"

    [[rules]]
    app = "X"
    """

    @Test func replacesKeepingComments() throws {
        let out = TOMLEditor.set("mouse-follows-focus", .bool(true), table: nil, in: doc)
        #expect(out.contains("mouse-follows-focus = true  # keep me"))
        #expect(out.contains("# header comment"))
        let t = try TOML.parse(out)
        #expect(t["mouse-follows-focus"] == .bool(true))
    }

    @Test func addsToExistingAndNewTables() throws {
        var out = TOMLEditor.set("outer", .double(20), table: "gaps", in: doc)
        out = TOMLEditor.set("terminal", .string("open -na Ghostty"), table: nil, in: out)
        out = TOMLEditor.set("width", .double(4.5), table: "borders", in: out)
        out = TOMLEditor.set("active-color", .string("#ffffff"), table: "borders", in: out)
        let t = try TOML.parse(out)
        #expect(t["gaps"]?.table?["outer"] == .int(20))
        #expect(t["terminal"] == .string("open -na Ghostty"))
        #expect(t["borders"]?.table?["width"] == .double(4.5))
        #expect(t["borders"]?.table?["active-color"] == .string("#ffffff"))
        #expect(t["rules"]?.array?.count == 1)          // [[rules]] untouched
        #expect(out.contains("# note"))
    }

    @Test func replacesTableBindings() throws {
        let out = TOMLEditor.replaceTable("keys", with: [("ctrl-1..9", .string("workspace $1")), ("alt-g", .string("layout grid"))], in: doc)
        let keys = try TOML.parse(out)["keys"]?.table
        #expect(keys == ["ctrl-1..9": .string("workspace $1"), "alt-g": .string("layout grid")])
        #expect(out.contains("# bindings"))
        let added = TOMLEditor.replaceTable("keys", with: [("alt-x", .string("close"))], in: "mod = \"alt\"\n")
        #expect(try TOML.parse(added)["keys"]?.table?["alt-x"] == .string("close"))
    }

    @Test func removes() throws {
        let out = TOMLEditor.remove("inner", table: "gaps", in: doc)
        #expect(try TOML.parse(out)["gaps"]?.table?["inner"] == nil)
        #expect(try TOML.parse(out)["gaps"]?.table?["outer"] == .int(15))
    }

    @Test func templateRoundTrips() throws {
        let out = TOMLEditor.set("enabled", .bool(true), table: "borders", in: Settings.template)
        let s = try Settings.parse(out)
        #expect(s.borders.enabled && s.warnings.isEmpty)
    }
}

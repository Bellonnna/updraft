import XCTest
@testable import CUA

final class OutlineTests: XCTestCase {
    private func state(_ elements: [UIElementInfo], version: UInt64 = 2, pid: pid_t = 9,
                       title: String = "Doc", window: UInt64? = nil, truncated: Bool = false) -> AppState {
        AppState(app: .init(pid: pid, bundleID: nil, name: "Editor"), windowTitle: title,
                 stateVersion: version, elements: elements, truncated: truncated, windowID: window)
    }

    func testLabelsUseArrayOffsetsAndRespectHierarchy() {
        let items: [UIElementInfo] = [
            .init(index: 3, role: "AXStaticText", title: "Name", value: "ignored"),
            .init(index: 6, role: "AXTextField"),
            .init(index: 9, role: "AXButton", title: "Keep"),
            .init(index: 10, role: "AXStaticText", title: "Orphan"),
            .init(index: 11, role: "AXGroup", title: "Details"),
            .init(index: 12, role: "AXCheckBox", depth: 1),
            .init(index: 13, role: "AXStaticText", title: " ", value: "Remember", depth: 1),
            .init(index: 14, role: "AXButton"),
            .init(index: 15, role: "AXStaticText", value: "Save", depth: 1)
        ]
        XCTAssertEqual(Outline.labelSources(items), [1: 0, 5: 6, 7: 8])
        XCTAssertEqual(Outline.describe(state(items), since: nil), """
        Editor pid=9 v=2 Doc
        [6] AXTextField "Name"
        [9] AXButton "Keep"
        [11] AXGroup "Details"
          [12] AXCheckBox "Remember"
        [14] AXButton "Save"
        """)
    }

    func testUntitledRowShowsAllItsCaptions() {
        let items: [UIElementInfo] = [
            .init(index: 0, role: "AXRow"),
            .init(index: 1, role: "AXGroup", identifier: "HistoryRecordCell", actions: ["AXPress"], depth: 1),
            .init(index: -1, role: "AXStaticText", value: "\u{200E}12\u{200E}×\u{200E}34", depth: 2),
            .init(index: -1, role: "AXStaticText", value: "\u{200E}408", depth: 2),
            .init(index: 2, role: "AXButton", title: "Keep", depth: 1),
        ]
        XCTAssertEqual(Outline.joinedSources(items), [1: [2, 3]])
        XCTAssertEqual(Outline.describe(state(items), since: nil), """
        Editor pid=9 v=2 Doc
        [0] AXRow
          [1] AXGroup "12×34 408" "HistoryRecordCell"
          [2] AXButton "Keep"
        """)
    }

    func testSelectorUsesSameDescriptionFallbackAsOutline() {
        let selector = UISelector(role: "AXCheckBox", titleContains: "粗体", valueContains: "1")
        for title: String? in [nil, "", "  \n"] {
            let control = UIElementInfo(index: 18, role: "AXCheckBox", title: title, value: "1", desc: "粗体")
            XCTAssertTrue(selector.matches(control))
            XCTAssertEqual(Outline.describe(state([control]), since: nil),
                           "Editor pid=9 v=2 Doc\n[18] AXCheckBox \"粗体\" \"1\"")
        }
        let named = UIElementInfo(index: 19, role: "AXCheckBox", title: "Bold", value: "1", desc: "粗体")
        XCTAssertFalse(selector.matches(named))
        XCTAssertTrue(UISelector(titleContains: "bold", descriptionContains: "粗体").matches(named))
        XCTAssertFalse(UISelector(descriptionContains: "Bold").matches(named))
    }

    func testOnlyUntitledInertLayoutsAreFlattened() {
        let items: [UIElementInfo] = [
            .init(index: 0, role: "AXGroup", title: "Main"),
            .init(index: 1, role: "AXSplitGroup", depth: 1),
            .init(index: 2, role: "AXGroup", depth: 2),
            .init(index: 3, role: "AXButton", title: "OK", enabled: false, focused: true, depth: 3),
            .init(index: 4, role: "AXGroup", actions: ["AXPress"], depth: 1),
            .init(index: 5, role: "AXButton", title: "Cancel", depth: 2),
            .init(index: 6, role: "AXButton", title: "Exit")
        ]
        XCTAssertEqual(Outline.describe(state(items, truncated: true), since: nil), """
        Editor pid=9 v=2 Doc
        [0] AXGroup "Main"
          [3] AXButton "OK" * disabled
          [4] AXGroup
            [5] AXButton "Cancel"
        [6] AXButton "Exit"
        …
        """)
    }

    func testLinksAndSecureFields() {
        let items: [UIElementInfo] = [
            .init(index: 0, role: "AXLink", title: "Home", value: "ignored", url: "https://example.com"),
            .init(index: 1, role: "AXLink", title: "Read\nDocs", value: "https://example.com/docs"),
            .init(index: 2, role: "AXSecureTextField", value: "secret"),
            .init(index: 3, role: "AXTextField", subrole: "AXSecureTextField", value: "secret")
        ]
        XCTAssertEqual(Outline.describe(state(items), since: nil), """
        Editor pid=9 v=2 Doc
        [0] AXLink [Home](https://example.com)
        [1] AXLink [Read Docs](https://example.com/docs)
        [2] AXSecureTextField
        [3] AXTextField
        """)
        let old = state(Array(items.prefix(3)))
        XCTAssertEqual(Outline.describe(state(items), since: old), "Editor pid=9 v=2 Doc\n+ [3] AXTextField")
        XCTAssertEqual(Outline.describe(old, since: state(items)), "Editor pid=9 v=2 Doc\n- [3] AXTextField")
        var edited = items
        edited[3] = .init(index: 3, role: "AXTextField", subrole: "AXSecureTextField", value: "updated")
        XCTAssertEqual(Outline.describe(state(edited), since: state(items)), "Editor pid=9 v=2 Doc")
    }

    func testFoldRequiresFiveConsecutiveUntitledSiblings() {
        var items = (0..<5).map { UIElementInfo(index: $0, role: "AXRow", depth: $0 == 0 ? 0 : 1) }
        items.append(.init(index: 5, role: "AXRow", title: "Named", depth: 1))
        items += (6...10).map { UIElementInfo(index: $0, role: "AXRow", depth: 1) }
        items.append(.init(index: 11, role: "AXButton", depth: 1))
        XCTAssertEqual(Outline.describe(state(items), since: nil), """
        Editor pid=9 v=2 Doc
        [0] AXRow
          [1] AXRow
          [2] AXRow
          [3] AXRow
          [4] AXRow
          [5] AXRow "Named"
          [6] AXRow …×5
          [11] AXButton
        """)
    }

    func testDeltaMatchesReindexedAndDuplicateElements() {
        let old = (0..<8).map { UIElementInfo(index: $0, role: "AXTextField", value: "\($0)",
                                             identifier: $0 >= 2 ? "id\($0)" : nil) }
        var new = [UIElementInfo(index: 0, role: "AXTextField", value: "new")]
        for (i, e) in old.dropLast().enumerated() {
            new.append(.init(index: i + 1, role: e.role, value: i == 2 ? "updated" : e.value,
                             identifier: e.identifier, focused: true))
        }
        XCTAssertEqual(Outline.describe(state(new), since: state(old, version: 1)), """
        Editor pid=9 v=2 Doc
        + [0] AXTextField "new"
        ~ [3] AXTextField "id2" "updated" *
        - [7] AXTextField "id7" "7"
        """)
    }

    func testDeltaThresholdIsStrictlyAboveFortyPercent() {
        let old = (0..<5).map { UIElementInfo(index: $0, role: "AXButton", title: "Item\($0)") }
        var new = old
        for i in 0..<3 {
            new[i] = .init(index: i, role: old[i].role, title: old[i].title, value: "1")
            let result = Outline.describe(state(new), since: state(old))
            if i == 2 {
                XCTAssertEqual(result, Outline.describe(state(new), since: nil))
            } else {
                XCTAssertEqual(result.split(separator: "\n").filter { $0.hasPrefix("~ ") }.count, i + 1)
            }
        }
    }

    func testWindowIdentityAndProcessFallback() {
        let items = [UIElementInfo(index: 1, role: "AXButton", title: "OK")]
        let current = state(items, window: 1)
        let full = Outline.describe(current, since: nil)
        for old in [state(items, pid: 10, window: 1), state(items, window: 2), state(items, title: "Other")] {
            XCTAssertEqual(Outline.describe(current, since: old), full)
        }
        for old in [state(items, title: "Other", window: 1), state(items)] {
            XCTAssertEqual(Outline.describe(current, since: old), "Editor pid=9 v=2 Doc")
        }
    }
}

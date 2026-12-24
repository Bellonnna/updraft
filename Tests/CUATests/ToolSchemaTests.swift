import CoreGraphics
import Testing
@testable import CUA

/// The act schema is read by many different models; these are the shapes they actually send.
@Suite struct ToolSchemaTests {
    @Test func flatStepsAreTheDocumentedForm() throws {
        let steps = try CUAToolSchema.steps([
            ["type": "type_text", "value": "hi"],
            ["type": "press_key", "value": "cmd+s", "expect": ["type": "window_title_contains", "value": "已存储"]],
        ])
        #expect(steps.count == 2)
        guard case .typeText("hi") = steps[0].action else { Issue.record("\(steps[0].action)"); return }
        guard case .pressKey("cmd+s") = steps[1].action else { Issue.record("\(steps[1].action)"); return }
        guard case .windowTitleContains("已存储") = steps[1].expect else { Issue.record("\(steps[1].expect)"); return }
    }

    @Test func nestedAndStringActionFormsStillParse() throws {
        let steps = try CUAToolSchema.steps([
            ["action": ["type": "type_text", "value": "a"], "timeout_ms": 900],
            ["action": "press_key", "key": "cmd+b"],
        ])
        guard case .typeText("a") = steps[0].action else { Issue.record("\(steps[0].action)"); return }
        #expect(steps[0].timeoutMs == 900)
        guard case .pressKey("cmd+b") = steps[1].action else { Issue.record("\(steps[1].action)"); return }
    }

    @Test func payloadAliases() throws {
        let a = try CUAToolSchema.action(["type": "press_key", "key": "cmd+left"])
        guard case .pressKey("cmd+left") = a else { Issue.record("\(a)"); return }
        let b = try CUAToolSchema.action(["type": "type_text", "text": "x"])
        guard case .typeText("x") = b else { Issue.record("\(b)"); return }
    }

    @Test func clickOnAnElementBecomesPress() throws {
        let a = try CUAToolSchema.action(["type": "click", "selector": ["role": "AXTextArea"]])
        guard case .press(.selector(let s)) = a else { Issue.record("\(a)"); return }
        #expect(s.role == "AXTextArea")
        // Selector keys placed directly on the step are accepted too.
        let b = try CUAToolSchema.action(["type": "click", "role": "AXButton", "title_contains": "保存"])
        guard case .press(.selector(let t)) = b else { Issue.record("\(b)"); return }
        #expect(t.titleContains == "保存")
        // Coordinates, right clicks and double clicks stay real clicks.
        let c = try CUAToolSchema.action(["type": "click", "x": 10, "y": 20])
        guard case .click = c else { Issue.record("\(c)"); return }
        let d = try CUAToolSchema.action(["type": "click", "selector": ["role": "AXCell"], "count": 2, "x": 1, "y": 2])
        guard case .click(_, _, 2) = d else { Issue.record("\(d)"); return }
    }

    @Test func clickWithoutTargetOrPointIsAnError() {
        #expect(throws: CUAToolSchema.BadArgs.self) { try CUAToolSchema.action(["type": "click"]) }
        #expect(throws: CUAToolSchema.BadArgs.self) { try CUAToolSchema.steps([["value": "x"]]) }
    }

    @Test func hoverSupportsCoordinatesAndSelectors() throws {
        let point = try CUAToolSchema.action(["type": "hover", "x": -25.5, "y": 90])
        guard case .hover(let position, 400) = point else { Issue.record("\(point)"); return }
        #expect(position == CGPoint(x: -25.5, y: 90))
        for ms in [0, 10000] {
            let action = try CUAToolSchema.action(["type": "hover", "selector": ["role": "AXButton"], "dwell_ms": ms])
            guard case .hoverAt(.selector(let target), let dwell) = action else { Issue.record("\(action)"); return }
            #expect(target.role == "AXButton")
            #expect(dwell == ms)
        }
        let invalid: [Any] = [-1, 10001, 1.5, true, "400"]
        for value in invalid {
            #expect(throws: CUAToolSchema.BadArgs.self) {
                try CUAToolSchema.action(["type": "hover", "x": 1, "y": 2, "dwell_ms": value])
            }
        }
        #expect(throws: CUAToolSchema.BadArgs.self) {
            try CUAToolSchema.action(["type": "hover", "x": 1, "y": 2, "selector": ["role": "AXButton"]])
        }
    }

    @Test func dragAcceptsCoordinateAndSelectorOrigins() throws {
        let base: [String: Any] = ["type": "drag", "to_x": 45, "to_y": -30]
        let selector = ["role": "AXSlider", "identifier": "volume"]
        let origins: [[String: Any]] = [["from": selector], ["from": ["selector": selector]], ["selector": selector]]
        for origin in origins {
            let action = try CUAToolSchema.action(base.merging(origin) { _, new in new })
            guard case .dragFrom(.selector(let target), let end) = action else { Issue.record("\(action)"); return }
            #expect(target.role == "AXSlider")
            #expect(target.identifier == "volume")
            #expect(end == CGPoint(x: 45, y: -30))
        }
        let coordinates: [[String: Any]] = [["x": 1, "y": 2], ["from": ["x": 1, "y": 2]]]
        for origin in coordinates {
            let action = try CUAToolSchema.action(base.merging(origin) { _, new in new })
            guard case .drag(let start, let end) = action else { Issue.record("\(action)"); return }
            #expect(start == CGPoint(x: 1, y: 2))
            #expect(end == CGPoint(x: 45, y: -30))
        }
        #expect(throws: CUAToolSchema.BadArgs.self) {
            try CUAToolSchema.action(["type": "drag", "from": selector, "x": 1, "y": 2, "to_x": 3, "to_y": 4])
        }
    }

    @Test func schemaAdvertisesFlatSteps() {
        let act = CUAToolSchema.tools.first { $0["name"] as? String == "act" }!
        let items = ((act["inputSchema"] as! [String: Any])["properties"] as! [String: Any])["steps"] as! [String: Any]
        let item = items["items"] as! [String: Any]
        #expect(item["required"] == nil)   // check-only steps may omit type
        #expect((item["properties"] as! [String: Any])["action"] == nil)
        let fields = item["properties"] as! [String: Any]
        let types = fields["type"] as! [String: Any]
        for name in ["select_text", "hover", "drag"] { #expect((types["enum"] as! [String]).contains(name)) }
        let dwell = fields["dwell_ms"] as! [String: Any]
        #expect(dwell["type"] as? String == "integer")
        #expect(dwell["default"] as? Int == 400)
        #expect(dwell["minimum"] as? Int == 0)
        #expect(dwell["maximum"] as? Int == 10000)
        let from = fields["from"] as! [String: Any]
        #expect((from["properties"] as? [String: Any])?["role"] != nil)
        for key in ["occurrence", "before", "after", "prefix", "suffix"] { #expect(fields[key] != nil) }
    }

    @Test func selectTextDefaultsAndRejectsInvalidTargets() throws {
        let base: [String: Any] = ["type": "select_text", "value": "two"]
        guard case .selectText(nil, "two", nil, false, false, nil, nil) = try CUAToolSchema.action(base) else {
            Issue.record("Expected a unique match in focused editor")
            return
        }
        let bad: [[String: Any]] = [["index": 1], ["selector": [:]], ["occurrence": 0],
                                    ["occurrence": 1.5], ["occurrence": true], ["value": ""],
                                    ["before": "true"], ["before": true, "after": true],
                                    ["prefix": 1], ["suffix": false]]
        for args in bad {
            #expect(throws: CUAToolSchema.BadArgs.self) {
                try CUAToolSchema.action(base.merging(args) { _, updated in updated })
            }
        }
    }
}

@Suite struct ReturnStateTests {
    @Test func defaultsOnAndCanBeDisabled() {
        #expect(CUAToolSchema.returnState([:]))
        #expect(!CUAToolSchema.returnState(["return_state": false]))
    }

    @Test func checkOnlyStepsFoldIntoPreviousExpect() throws {
        let steps = try CUAToolSchema.steps([
            ["type": "type_text", "value": "hi"],
            ["type": "value_equals", "selector": ["role": "AXTextArea"], "value": "hi"],
            ["type": "press_key", "value": "cmd+b"],
            ["expect": ["type": "exists", "selector": ["role": "AXCheckBox", "title_contains": "粗体"]]],
            ["type": "press_key", "value": "cmd+s"],
            ["type": "check", "expect": ["type": "window_title_contains", "value": "a.rtf"], "timeout_ms": 3000],
        ])
        #expect(steps.count == 3)
        guard case .valueEquals(_, "hi") = steps[0].expect else { Issue.record("\(steps[0].expect)"); return }
        guard case .exists = steps[1].expect else { Issue.record("\(steps[1].expect)"); return }
        guard case .windowTitleContains("a.rtf") = steps[2].expect else { Issue.record("\(steps[2].expect)"); return }
        #expect(steps[2].timeoutMs == 3000)
        #expect(throws: CUAToolSchema.BadArgs.self) {
            try CUAToolSchema.steps([["type": "check", "expect": ["type": "exists", "selector": ["role": "AXButton"]]]])
        }
        let act = CUAToolSchema.tools.first { ($0["name"] as? String) == "act" }?["inputSchema"] as? [String: Any]
        let items = ((act?["properties"] as? [String: Any])?["steps"] as? [String: Any])?["items"] as? [String: Any]
        #expect(items?["required"] == nil, "type must not be required")
    }

    @Test func indexMayBeANumericStringOrElementIndex() throws {
        for step: [String: Any] in [["type": "press", "index": "4", "version": "77"],
                                    ["type": "press", "element_index": 4, "state_version": 77]] {
            let a = try CUAToolSchema.action(step)
            guard case .press(.ref(let r)) = a else { Issue.record("\(a)"); continue }
            #expect(r.index == 4 && r.stateVersion == 77)
        }
        #expect(throws: (any Error).self) { try CUAToolSchema.action(["type": "press", "index": true, "version": 1]) }
        #expect(throws: (any Error).self) { try CUAToolSchema.action(["type": "press", "index": 4]) }
    }

    @Test func missingVersionIsFilledFromTheLastRead() throws {
        let raw = #"[{"type":"press","index":3},{"type":"drag","from":{"element_index":"5"},"x":1,"y":2},{"type":"press","index":2,"version":9}]"#
        let filled = CUAToolSchema.fillVersion(raw, version: 41) as? [[String: Any]]
        #expect(CUAToolSchema.integer(filled?[0]["version"]) == 41)
        #expect(CUAToolSchema.integer((filled?[1]["from"] as? [String: Any])?["version"]) == 41)
        #expect(CUAToolSchema.integer(filled?[2]["version"]) == 9)
        // Without a prior read nothing is invented and the step still fails closed.
        #expect(CUAToolSchema.fillVersion(raw, version: nil) as? String == raw)
        let steps = try CUAToolSchema.steps(CUAToolSchema.fillVersion(["type": "press", "index": 3], version: 41))
        guard case .press(.ref(let r)) = steps[0].action else { Issue.record("\(steps[0].action)"); return }
        #expect(r.stateVersion == 41)
    }

    @Test func keyPartsJoin() throws {
        let a = try CUAToolSchema.action(["type": "press_key", "keys": ["cmd", "shift", "z"]])
        guard case .pressKey("cmd+shift+z") = a else { Issue.record("\(a)"); return }
    }
}

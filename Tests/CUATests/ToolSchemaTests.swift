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

    @Test func schemaAdvertisesFlatSteps() {
        let act = CUAToolSchema.tools.first { $0["name"] as? String == "act" }!
        let items = ((act["inputSchema"] as! [String: Any])["properties"] as! [String: Any])["steps"] as! [String: Any]
        let item = items["items"] as! [String: Any]
        #expect(item["required"] == nil)   // check-only steps may omit type
        #expect((item["properties"] as! [String: Any])["action"] == nil)
        let fields = item["properties"] as! [String: Any]
        let types = fields["type"] as! [String: Any]
        #expect((types["enum"] as! [String]).contains("select_text"))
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
}

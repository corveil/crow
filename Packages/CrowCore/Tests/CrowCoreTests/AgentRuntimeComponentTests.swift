import Foundation
import Testing
@testable import CrowCore

/// Components (crow#1638): the `component` item a `show_component` call
/// shows, its caps, and the `components` capability that came after v1.
extension AgentRuntimeContractTests {
    static func componentItems(_ name: String) throws -> [AgentRuntimeItem] {
        try events(name).compactMap { event in
            if case .itemUpserted(let item) = event.body, item.kind == .component { return item }
            return nil
        }
    }

    /// One component per successful call, beside it, named for its tool use;
    /// a refused call shows none; an update keeps the key and gets its own id.
    @Test func componentScenarioShowsOneComponentPerSuccessfulCall() throws {
        let events = try Self.events("component")
        let components = try Self.componentItems("component")
        #expect(components.map(\.itemID) == [
            AgentRuntimeID.component(toolUseID: "toolu_01ShowQueue1"),
            AgentRuntimeID.component(toolUseID: "toolu_01ShowQueue3"),
        ])
        #expect(Set(components.compactMap(\.component?.key)) == ["ci-queue:acme/api"])
        #expect(components.allSatisfy { $0.status == .completed && $0.component != nil })

        // Each comes right after its call's final snapshot, in the call's turn.
        for component in components {
            let callID = String(component.itemID.dropLast("#component".count))
            let index = try #require(events.firstIndex { event in
                if case .itemUpserted(let item) = event.body { return item.itemID == component.itemID }
                return false
            })
            guard case .itemUpserted(let call) = events[index - 1].body else {
                Issue.record("\(component.itemID) does not follow its call")
                continue
            }
            #expect(call.itemID == callID && call.toolName == "mcp__crow_session_view__show_component")
            #expect(call.status == .completed && call.isError == false)
            #expect(call.turnID == component.turnID)
        }

        // The refused call stays a failed tool call and shows nothing.
        let refused = AgentRuntimeID.item(native: "toolu_01ShowWeb2")
        let last = events.compactMap { event -> AgentRuntimeItem? in
            if case .itemUpserted(let item) = event.body, item.itemID == refused { return item }
            return nil
        }.last
        #expect(last?.status == .failed && last?.isError == true)

        // The spec as the sidecar checked it: an empty button list is left out.
        let first = try #require(components.first?.component)
        #expect(first.rows.map(\.id) == ["pr-201", "pr-203", "pr-208"])
        #expect(first.rows.map(\.status) == [.running, .ok, .warn])
        #expect(first.rows[2].buttons == nil)
        #expect(first.buttons == [.init(label: "Stop the queue", message: "Stop the CI queue.")])
        #expect(components.last?.component?.rows[1].buttons?.map(\.label) == ["Release"])
    }

    /// `AgentRuntimeComponentLimits` and schema.json state the same caps.
    @Test func componentLimitsMatchTheSchema() throws {
        let validator = try Self.validator()
        func bound(_ definition: String, _ field: String, _ keyword: String) -> Int? {
            guard case .object(let properties) = validator.definition(definition)["properties"],
                  case .number(let n) = properties[field]?[keyword] else { return nil }
            return Int(n)
        }
        typealias L = AgentRuntimeComponentLimits
        #expect(bound("component", "key", "maxLength") == L.maxKeyLength)
        #expect(bound("component", "title", "maxLength") == L.maxTitleLength)
        #expect(bound("component", "rows", "maxItems") == L.maxRows)
        #expect(bound("component", "buttons", "maxItems") == L.maxButtons)
        #expect(bound("component_row", "id", "maxLength") == L.maxRowIDLength)
        #expect(bound("component_row", "text", "maxLength") == L.maxRowTextLength)
        #expect(bound("component_row", "buttons", "maxItems") == L.maxButtons)
        #expect(bound("component_button", "label", "maxLength") == L.maxButtonLabelLength)
        #expect(bound("component_button", "message", "maxLength") == L.maxButtonMessageLength)
    }

    /// The schema refuses what the sidecar's check refuses.
    @Test func theSchemaRejectsAComponentOverItsCaps() throws {
        let validator = try Self.validator()
        func errors(_ json: String) throws -> [String] {
            validator.errors(try Self.json(json), against: "component")
        }
        let long = String(repeating: "x", count: AgentRuntimeComponentLimits.maxRowTextLength + 1)
        let button = #"{"label":"Go","message":"Go."}"#
        #expect(try errors(#"{"key":"k","title":"T","rows":[]}"#).isEmpty)
        #expect(!(try errors(#"{"key":"k","title":"T","rows":[{"id":"a","text":"\#(long)"}]}"#)).isEmpty)
        #expect(!(try errors(#"{"key":"k","title":"T","rows":[{"id":"a","text":"t","color":"red"}]}"#)).isEmpty)
        #expect(!(try errors(#"{"key":"k","title":"   ","rows":[]}"#)).isEmpty)
        #expect(!(try errors(#"{"key":"k","title":"T","rows":[],"buttons":[]}"#)).isEmpty)
        let five = Array(repeating: button, count: 5).joined(separator: ",")
        #expect(!(try errors(#"{"key":"k","title":"T","rows":[],"buttons":[\#(five)]}"#)).isEmpty)
    }

    /// Readers are tolerant: a status this build doesn't know survives a
    /// round trip, and a component with no buttons and no rows decodes.
    @Test func aComponentDecodesTolerantly() throws {
        let json = #"{"key":"k","title":"T","rows":[{"id":"a","text":"t","status":"blocked"}]}"#
        let result = try Self.roundTrip(AgentRuntimeComponent.self, Data(json.utf8))
        #expect(result.value.rows.first?.status == .unknown("blocked"))
        #expect(result.value.buttons == nil && result.value.rows.first?.buttons == nil)
        #expect(result.original == result.reencoded)
    }

    @Test func claudeShowsComponents() {
        #expect(AgentRuntimeCapabilities.claude.showsComponents)
        #expect(AgentRuntimeID.component(toolUseID: "toolu_1") == "item:claude:toolu_1#component")
    }
}

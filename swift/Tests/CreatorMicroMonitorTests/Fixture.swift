import Foundation
@testable import CreatorMicroMonitor

enum Fixture {
    static let actions = Data("""
        {"smartActions":{
            "SA_1":{"type":"API","name":"Preview","payload":{"id":"local.test"}},
            "SA_2":{"type":"API","name":"Other","payload":{"id":"local.other"}},
            "SA_3":{"type":"CMD_STEP","name":"Opaque","payload":{"cmd":"never run this"}}
        }}
        """.utf8)

    static func keymap(shared: Bool = false, wrongShape: Bool = false) -> Data {
        let second = shared ? "SA_1" : "SA_2"
        let row = wrongShape ? "[]" : #"["SA_1","\#(second)"]"#
        return Data("""
            {"activeProfileId":0,"profiles":[{"id":21,"name":"Example","layers":[
                {"name":"First","id":8,"layout":{"keymap":[\(row),
                ["SA_3","KC_NONE","KC_NONE","KC_NONE"],["A","B","C","D"],
                ["A","B","C"]]}},
                {"name":"Second","id":3,"layout":{"keymap":[["SA_2","SA_1"],
                ["KV_OAI_AG02","KC_NONE","KC_NONE","KC_NONE"],["A","B","C","D"],
                ["A","B","C"]]}}
            ]}]}
            """.utf8)
    }

    static func layout(shared: Bool = false) throws -> InputLayout {
        try InputLayout(keymap: keymap(shared: shared), actions: actions)
    }
    static let first = LayerPosition(profile: 0, layer: 1)
    static let second = LayerPosition(profile: 0, layer: 2)
    static let down = PadEvent.edge(route: "SA_1", down: true)
    static let up = PadEvent.edge(route: "SA_1", down: false)

    static func session(shared: Bool = false) throws -> MonitorSession {
        var session = MonitorSession()
        session.attach(1, cache: .success(try layout(shared: shared)))
        session.receive(.layer(first), connection: 1, at: 0)
        return session
    }
}

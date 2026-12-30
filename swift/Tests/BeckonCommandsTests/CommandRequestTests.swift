import BeckonCommands
import Foundation
import Testing

struct CommandRequestTests {
    @Test func roundTripsOnlyIntendedFields() throws {
        let environment = ["TERMINAL_A": "block:fixture-1"]
        for arguments in [
            ["agents"], ["status"],
            ["bind", "--profile", "0", "--layer", "4", "--first-free", "--here", "--dry-run"],
            ["release", "--layer", "3", "--key", "2", "--here", "--expect", String(repeating: "b", count: 64)],
            ["release", "--layer", "3", "--key", "2", "--agent", "fixture-id"],
        ] {
            let request = try CommandRequest(arguments: arguments, terminalEnvironment: environment)
            let wire = try request.encoded()
            #expect(try CommandRequest(data: wire) == request)
            if !arguments.contains("--here") {
                #expect(!String(decoding: wire, as: UTF8.self).contains("block:fixture-1"))
            }
        }
    }

    @Test func terminalIdentityIsExplicitAndUnambiguous() throws {
        let args = ["bind", "--layer", "1", "--key", "1", "--here"]
        let env = ["ORCA_TERMINAL_HANDLE": "term_fixture"]
        let valid = ["--expect", String(repeating: "a", count: 64)]
        for args in [args + ["--expect", "truncated"], args + valid + valid,
                     Array(args.dropLast()) + ["--agent", "abc"] + valid] {
            #expect(throws: CommandRequest.Problem.self) {
                _ = try CommandRequest(arguments: args, terminalEnvironment: env)
            }
        }
        #expect(try CommandRequest(arguments: args, terminalEnvironment: env).change?.destination == .terminal(variable: "ORCA_TERMINAL_HANDLE", handle: "term_fixture"))
        for environment in [[:], ["REX_BLOCK": "block:one", "ORCA_TERMINAL_HANDLE": "term_two"],
                            ["REX_BLOCK": "arbitrary\ninput"], ["REX_BLOCK": ""]] {
            #expect(throws: CommandRequest.Problem.self) {
                _ = try CommandRequest(arguments: args, terminalEnvironment: environment)
            }
        }
    }

    @Test func refusesConflictingAndUnsafeRequestsBeforeIPC() {
        let args = ["--layer", "1", "--key", "2", "--agent", "abc"]
        for input in [
            [], ["run"], ["status", "--here"], ["agents", "--layer", "1"], ["bind"], ["bind"] + args + args,
            ["bind"] + args + ["--first-free"], ["release"] + args + ["--layer", "2"],
            ["bind"] + args + ["--url", "https://example.invalid"],
            ["release", "--layer", "1", "--first-free", "--agent", "agent"],
            ["bind", "--layer", "1", "--key", "0", "--agent", "abc"],
            ["bind", "--layer", "1", "--key", "11", "--agent", "abc"],
            ["bind", "--layer", "7", "--key", "1", "--agent", "abc"],
            ["bind"] + args + ["--profile", "-1"], ["bind"] + args + ["--profile", "65536"],
            ["bind"] + args + ["--dry-run", "--dry-run"], ["bind"] + args + ["--here"],
            ["bind", "--layer", "1", "--key", "1", "--terminal", "term_id"],
        ] {
            #expect(throws: CommandRequest.Problem.self) {
                _ = try CommandRequest(arguments: input, terminalEnvironment: [:])
            }
        }
    }

    @Test func serverRevalidatesAllOptions() {
        for input in [
            #"["future","agents"]"#, #"["beckon.commands.v1","run"]"#, #"{"version":1,"command":"bind"}"#,
            #"["beckon.commands.v1","bind","--layer","2","--key","3","--here"]"#,
            #"["beckon.commands.v1","bind","--layer","2","--key","7","--agent","abc"]"#,
            #"["beckon.commands.v1","status","--here"]"#, String(repeating: "x", count: 16_385),
        ] {
            #expect(throws: CommandRequest.Problem.self) { _ = try CommandRequest(data: Data(input.utf8)) }
        }
    }
}

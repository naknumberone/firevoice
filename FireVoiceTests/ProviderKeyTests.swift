import Foundation
import Testing
import os

@testable import FireVoice

struct ProviderKeyTests {
    @Test func simultaneousReadsAndLaterDictationsShareOneReadPerProvider() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        async let first = keys.read(for: "openai")
        async let second = keys.read(for: "openai")
        let pair = try await (first, second)
        #expect(pair.0 == "first")
        #expect(pair.1 == "first")
        #expect(try await keys.read(for: "soniox") == "other")
        #expect(try await keys.read(for: "openai") == "first")
        #expect(backend.state.withLock { $0.reads } == ["openai": 1, "soniox": 1])
    }

    @Test func savingReplacingAndRemovingCannotReuseAnOldKey() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.save("  replacement\n", for: "openai")
        #expect(try await keys.read(for: "openai") == "replacement")
        #expect(backend.state.withLock { $0.items["openai"] } == "replacement")
        #expect(backend.state.withLock { $0.reads.isEmpty })
        backend.state.withLock { $0.denyWrites = true }
        await #expect(throws: TestKeychain.Denied.self) {
            try await keys.save("unsaved", for: "openai")
        }
        #expect(try await keys.read(for: "openai") == "replacement")
        backend.state.withLock { $0.denyWrites = false }
        try await keys.save("", for: "openai")
        #expect(try await keys.read(for: "openai") == "")
        #expect(backend.state.withLock { $0.items["openai"] } == nil)
        #expect(try await keys.read(for: "soniox") == "other")
    }

    @Test func deniedReadCanBeRetried() async throws {
        let backend = TestKeychain()
        backend.state.withLock { $0.denyReads = true }
        let keys = backend.makeStore()
        await #expect(throws: TestKeychain.Denied.self) { try await keys.read(for: "openai") }
        backend.state.withLock { $0.denyReads = false }
        #expect(try await keys.read(for: "openai") == "first")
        #expect(backend.state.withLock { $0.reads["openai"] } == 2)
    }
}

struct TestKeychain: Sendable {
    struct Denied: Error {}
    struct State {
        var items = ["openai": "first", "soniox": "other"]
        var reads: [String: Int] = [:]
        var denyReads = false
        var denyWrites = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func makeStore() -> ProviderKey {
        ProviderKey(
            readItem: { id in
                try state.withLock {
                    $0.reads[id, default: 0] += 1
                    if $0.denyReads { throw Denied() }
                    return $0.items[id] ?? ""
                }
            },
            writeItem: { key, id in
                try state.withLock {
                    if $0.denyWrites { throw Denied() }
                    $0.items[id] = key.isEmpty ? nil : key
                }
            })
    }
}

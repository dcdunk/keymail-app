import XCTest
import Security
@testable import Email

/// Tests must never read, change or delete anything in the Mac's real Keychain.
final class FakeKeychainTests: XCTestCase {
    /// Asks the Mac's Keychain whether an entry exists, under any service name. Attributes only, never the value.
    func inRealKeychain(_ account: String) -> OSStatus {
        SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrAccount: account] as CFDictionary, nil)
    }

    func testEntriesStayInMemory() {
        let a = "fake-keychain-\(UUID().uuidString)"
        XCTAssertTrue(Keychain.set("one", for: a))
        XCTAssertEqual(inRealKeychain(a), errSecItemNotFound, "saved in memory, not in the Mac's Keychain")
        XCTAssertEqual(Keychain.get(a), "one")
        Keychain.set("two", for: a)
        XCTAssertEqual(Keychain.get(a), "two")
        Keychain.delete(a)
        XCTAssertNil(Keychain.get(a))
    }

    func testTheRealEncryptionKeyIsNeverLookedUp() {
        XCTAssertNil(CacheKey.legacyKey)
        if case .missing = CacheKey.lookup(Keychain.service) {} else { XCTFail("tests must not see the app's key") }
    }

    /// Every Keychain call goes through Storage.swift, where the fake steps in.
    func testNoOtherFileCallsTheKeychainDirectly() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for f in files where f.lastPathComponent != "Storage.swift" {
            XCTAssertFalse(try String(contentsOf: f, encoding: .utf8).contains("SecItem"), "\(f.lastPathComponent) bypasses the fake Keychain")
        }
    }
}

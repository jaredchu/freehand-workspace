import Foundation
import XCTest
@testable import ScheduleHelper

final class ExecutionKeychainTests: XCTestCase {
    private final class Items: ExecutionKeyItems {
        var values = [UUID: Data]()
        var inserts = 0
        var reads = [UUID]()
        var deny = false
        var ambiguous = false
        var refuseInsert = false

        func insertNew(_ data: Data, slot: UUID) throws {
            inserts += 1
            guard !refuseInsert, values[slot] == nil else { throw HelperExecutionKeys.Failure.unavailable }
            values[slot] = data
            if ambiguous { throw HelperExecutionKeys.Failure.unavailable }
        }

        func fetch(_ slot: UUID) throws -> Data {
            reads.append(slot)
            guard !deny, let data = values[slot] else { throw HelperExecutionKeys.Failure.unavailable }
            return data
        }
    }

    func testProvisionConfirmsFreshSlotAndReopensWithoutInsertion() throws {
        let items = Items(), first = HelperExecutionKeys(items: items)
        let binding = try first.provision()
        XCTAssertEqual(items.reads, [binding.slot])
        let data = try JSONEncoder().encode(binding)
        let stored = try XCTUnwrap(items.values[binding.slot])
        XCTAssertEqual(stored.count, 32)
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertEqual(Set(fields.keys), ["slot", "fingerprint"])
        XCTAssertTrue(fields["slot"] == binding.slot.uuidString)
        let fingerprint = try XCTUnwrap(Data(base64Encoded: fields["fingerprint"] ?? ""))
        XCTAssertEqual(fingerprint.count, 32)
        XCTAssertFalse(fingerprint == stored)
        let second = HelperExecutionKeys(items: items)
        let recovered = try JSONDecoder().decode(HelperExecutionKeys.Binding.self, from: data)
        let key = try second.read(recovered)
        XCTAssertEqual(key.bitCount, 256)
        XCTAssertTrue(try key == first.read(binding))
        XCTAssertEqual(items.inserts, 1)
        let other = try second.provision()
        XCTAssertNotEqual(other.slot, binding.slot)
        XCTAssertTrue(try key != second.read(other))
    }

    func testFailedReadNeverProvisionsOrReplaces() throws {
        let items = Items(), provider = HelperExecutionKeys(items: items)
        let binding = try provider.provision()
        let original = try XCTUnwrap(items.values[binding.slot])
        items.deny = true
        XCTAssertThrowsError(try provider.read(binding))
        items.deny = false
        for value: Data? in [nil, Data(), Data(repeating: 1, count: 31),
                             Data(repeating: 1, count: 33), Data(repeating: 1, count: 32)] {
            items.values[binding.slot] = value
            XCTAssertThrowsError(try provider.read(binding))
            XCTAssertTrue(items.values[binding.slot] == value)
        }
        items.values[binding.slot] = original
        XCTAssertNoThrow(try provider.read(binding))
        XCTAssertEqual(items.inserts, 1)
        XCTAssertEqual(Set(items.reads), [binding.slot])
    }

    func testCopiedBytesDoNotAuthorizeSlotSubstitution() throws {
        let items = Items(), provider = HelperExecutionKeys(items: items)
        let binding = try provider.provision()
        let other = UUID()
        items.values[other] = items.values[binding.slot]
        let json = String(decoding: try JSONEncoder().encode(binding), as: UTF8.self)
        let changed = json.replacingOccurrences(of: binding.slot.uuidString, with: other.uuidString)
        let substituted = try JSONDecoder().decode(HelperExecutionKeys.Binding.self, from: Data(changed.utf8))
        XCTAssertEqual(substituted.slot, other)
        XCTAssertThrowsError(try provider.read(substituted))
        XCTAssertEqual(items.inserts, 1)
    }

    func testRefusalAmbiguousWriteAndFailedReadbackDoNotRetryOrRemove() {
        for mode in 0...2 {
            let items = Items()
            items.refuseInsert = mode == 0
            items.ambiguous = mode == 1
            items.deny = mode == 2
            XCTAssertThrowsError(try HelperExecutionKeys(items: items).provision()) { error in
                guard case HelperExecutionKeys.Failure.unconfirmed(let slot) = error else { return XCTFail() }
                XCTAssertEqual(items.values[slot]?.count, mode == 0 ? nil : 32)
                XCTAssertEqual(items.reads, mode == 2 ? [slot] : [])
            }
            XCTAssertEqual(items.inserts, 1)
        }
    }
}

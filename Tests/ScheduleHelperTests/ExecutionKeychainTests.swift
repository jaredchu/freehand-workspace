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
        var readback: Data?
        var onEvent: ((String) -> Void)?

        func insertNew(_ data: Data, slot: UUID) throws {
            inserts += 1
            onEvent?("insert")
            guard !refuseInsert, values[slot] == nil else { throw HelperExecutionKeys.Failure.unavailable }
            values[slot] = data
            if ambiguous { throw HelperExecutionKeys.Failure.unavailable }
        }

        func fetch(_ slot: UUID) throws -> Data {
            reads.append(slot)
            onEvent?("read")
            guard !deny, let data = values[slot] else { throw HelperExecutionKeys.Failure.unavailable }
            return readback ?? data
        }
    }

    /// Models the store contract in memory. It is not evidence that any real
    /// backend is atomic, durable or protected from rollback.
    private final class Store: ExecutionKeyEnrollmentStore {
        enum Fault { case beforeCommit, afterCommit }
        struct Lost: Error {}

        var record: HelperExecutionKeys.Binding?
        var published = false
        var deny = false
        var reserveFault: Fault?
        var publishFault: Fault?
        var events = [String]()
        /// Runs before the named operation takes effect.
        var hook: ((String) -> Void)?

        func note(_ event: String) {
            events.append(event)
            let current = hook
            current?(event)
        }

        func reserve(_ candidate: HelperExecutionKeys.Binding) throws -> Bool {
            note("reserve")
            if reserveFault == .beforeCommit { throw Lost() }
            guard record == nil else { return false }
            record = candidate
            if reserveFault == .afterCommit { throw Lost() }
            return true
        }

        func publish(_ reservation: HelperExecutionKeys.Binding) throws {
            note("publish")
            if publishFault == .beforeCommit { throw Lost() }
            guard !published, record == reservation else { throw Lost() }
            published = true
            if publishFault == .afterCommit { throw Lost() }
        }

        func fetch() throws -> HelperExecutionKeys.Enrollment {
            note("fetch")
            guard !deny else { throw HelperExecutionKeys.Failure.unavailable }
            guard let record else { return .missing }
            return published ? .published(record) : .pending(record.slot)
        }
    }

    /// Both fakes share one ordered event list.
    private func fixture() -> (Items, Store) {
        let items = Items(), store = Store()
        items.onEvent = { [weak store] in store?.note($0) }
        return (items, store)
    }

    private func provider(_ items: Items, _ store: Store) -> EnrolledExecutionKeys {
        EnrolledExecutionKeys(keys: HelperExecutionKeys(items: items), store: store)
    }

    private func failure(_ work: () throws -> Void) -> HelperExecutionKeys.Failure? {
        do {
            try work()
            return nil
        } catch {
            XCTAssertTrue(error is HelperExecutionKeys.Failure)
            return error as? HelperExecutionKeys.Failure
        }
    }

    private func binding(_ slot: UUID, fingerprint: Data) throws -> HelperExecutionKeys.Binding {
        let fields = ["slot": slot.uuidString, "fingerprint": fingerprint.base64EncodedString()]
        return try JSONDecoder().decode(HelperExecutionKeys.Binding.self, from: JSONEncoder().encode(fields))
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

    func testEnrollmentPublishesLastAndFreshProviderReopensWithoutWriting() throws {
        let (items, store) = fixture()
        try provider(items, store).enroll()
        XCTAssertEqual(store.events, ["reserve", "insert", "read", "publish"])
        let record = try XCTUnwrap(store.record)
        XCTAssertEqual(Array(items.values.keys), [record.slot])

        store.events = []
        let key = try provider(items, store).read()
        XCTAssertEqual(store.events, ["fetch", "read"])
        XCTAssertEqual(key.bitCount, 256)
        XCTAssertTrue(try key == HelperExecutionKeys(items: items).read(record))
        XCTAssertTrue(try key == provider(items, store).read())
        XCTAssertEqual(store.record, record)
        XCTAssertEqual(items.inserts, 1)
    }

    func testMissingPendingAndDeniedEnrollmentNeverReachKeys() throws {
        let (items, store) = fixture()
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .notEnrolled)
        XCTAssertEqual(store.events, ["fetch"])
        XCTAssertNil(store.record)

        try provider(items, store).enroll()
        let record = try XCTUnwrap(store.record)
        store.events = []
        // The matching key exists, but an unpublished record must not use it.
        store.published = false
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .pending(record.slot))
        store.published = true
        store.deny = true
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .unavailable)
        XCTAssertEqual(store.events, ["fetch", "fetch"])

        store.deny = false
        XCTAssertNoThrow(try provider(items, store).read())
        XCTAssertEqual(store.record, record)
        XCTAssertEqual(items.inserts, 1)
    }

    func testIncorrectBindingOrKeyFailsWithoutReplacement() throws {
        let (items, store) = fixture()
        try provider(items, store).enroll()
        let record = try XCTUnwrap(store.record)
        let original = try XCTUnwrap(items.values[record.slot])
        store.events = []

        // A malformed fingerprint is refused before the key is fetched.
        let short = try binding(record.slot, fingerprint: Data(repeating: 1, count: 31))
        store.record = short
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .invalidBinding)
        XCTAssertEqual(store.events, ["fetch"])
        XCTAssertEqual(store.record, short)

        let wrong = try binding(record.slot, fingerprint: Data(repeating: 1, count: 32))
        store.record = wrong
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .invalidBinding)
        XCTAssertEqual(store.record, wrong)

        // A valid binding from another enrollment names no key here.
        let (otherItems, otherStore) = fixture()
        try provider(otherItems, otherStore).enroll()
        store.record = otherStore.record
        XCTAssertEqual(failure { _ = try provider(items, store).read() }, .unavailable)
        XCTAssertEqual(store.record, otherStore.record)

        store.record = record
        for value: Data? in [nil, Data(), Data(repeating: 1, count: 31), Data(repeating: 1, count: 32)] {
            items.values[record.slot] = value
            XCTAssertEqual(failure { _ = try provider(items, store).read() },
                           value == nil ? .unavailable : .invalidBinding)
            XCTAssertTrue(items.values[record.slot] == value)
        }
        items.values[record.slot] = original
        XCTAssertNoThrow(try provider(items, store).read())
        XCTAssertEqual(store.record, record)
        XCTAssertEqual(items.inserts, 1)
        XCTAssertTrue(Set(store.events).isSubset(of: ["fetch", "read"]))
    }

    func testCompetingAndDuplicateEnrollmentsNeverWriteSecondKey() throws {
        let refused: HelperExecutionKeys.Failure? = .alreadyReserved
        // A competitor runs to completion at each step of the first enrollment.
        for stage in ["reserve", "insert", "read", "publish"] {
            let (items, store) = fixture()
            var competitor: HelperExecutionKeys.Failure?
            var competed = false
            store.hook = { event in
                guard event == stage else { return }
                store.hook = nil
                competed = true
                competitor = self.failure { try self.provider(items, store).enroll() }
            }
            let first = failure { try provider(items, store).enroll() }
            XCTAssertTrue(competed)
            // Entering before the first reservation commits, the competitor wins.
            XCTAssertEqual(first, stage == "reserve" ? refused : nil)
            XCTAssertEqual(competitor, stage == "reserve" ? nil : refused)
            XCTAssertEqual(store.events.filter { $0 == "publish" }.count, 1)
            let record = try XCTUnwrap(store.record)
            XCTAssertEqual(Array(items.values.keys), [record.slot])

            XCTAssertEqual(failure { try provider(items, store).enroll() }, refused)
            XCTAssertEqual(store.events.last, "reserve")
            XCTAssertEqual(store.record, record)
            XCTAssertEqual(items.inserts, 1)
            XCTAssertNoThrow(try provider(items, store).read())
        }
    }

    func testUncertainReservationNeverWritesKey() throws {
        for fault in [Store.Fault.beforeCommit, .afterCommit] {
            let (items, store) = fixture()
            store.reserveFault = fault
            let error = failure { try provider(items, store).enroll() }
            guard case .unconfirmed(let slot)? = error else { return XCTFail("Expected uncertainty") }
            XCTAssertEqual(store.events, ["reserve"])
            XCTAssertEqual(items.inserts, 0)

            store.reserveFault = nil
            XCTAssertEqual(store.record?.slot, fault == .afterCommit ? slot : nil)
            XCTAssertEqual(failure { _ = try provider(items, store).read() },
                           fault == .afterCommit ? .pending(slot) : .notEnrolled)
            if fault == .afterCommit {
                XCTAssertEqual(failure { try provider(items, store).enroll() }, .alreadyReserved)
            }
            XCTAssertEqual(items.inserts, 0)
        }
    }

    func testFailedKeyWriteOrReadbackStaysPendingWithoutRetryOrRemoval() throws {
        for mode in 0...3 {
            let (items, store) = fixture()
            items.refuseInsert = mode == 0
            items.ambiguous = mode == 1
            items.deny = mode == 2
            items.readback = mode == 3 ? Data(repeating: 1, count: 32) : nil
            let error = failure { try provider(items, store).enroll() }
            let record = try XCTUnwrap(store.record)
            XCTAssertEqual(error, .unconfirmed(record.slot))
            XCTAssertEqual(store.events, mode < 2 ? ["reserve", "insert"] : ["reserve", "insert", "read"])
            XCTAssertEqual(items.values[record.slot]?.count, mode == 0 ? nil : 32)

            // Even with access restored, nothing resumes, replaces or removes it.
            items.refuseInsert = false
            items.ambiguous = false
            items.deny = false
            items.readback = nil
            let kept = items.values
            XCTAssertEqual(failure { _ = try provider(items, store).read() }, .pending(record.slot))
            XCTAssertEqual(failure { try provider(items, store).enroll() }, .alreadyReserved)
            XCTAssertFalse(store.published)
            XCTAssertEqual(store.record, record)
            XCTAssertTrue(items.values == kept)
            XCTAssertEqual(items.inserts, 1)
        }
    }

    func testUncertainPublicationIsReportedWhetherOrNotItCommitted() throws {
        for fault in [Store.Fault.beforeCommit, .afterCommit] {
            let (items, store) = fixture()
            store.publishFault = fault
            let error = failure { try provider(items, store).enroll() }
            let record = try XCTUnwrap(store.record)
            XCTAssertEqual(error, .unconfirmed(record.slot))
            XCTAssertEqual(store.events, ["reserve", "insert", "read", "publish"])

            store.publishFault = nil
            store.events = []
            if fault == .beforeCommit {
                XCTAssertEqual(failure { _ = try provider(items, store).read() }, .pending(record.slot))
                XCTAssertEqual(store.events, ["fetch"])
            } else {
                // The exact published state can be reconciled by reading only.
                XCTAssertTrue(try provider(items, store).read() == HelperExecutionKeys(items: items).read(record))
                XCTAssertEqual(store.events, ["fetch", "read", "read"])
            }
            XCTAssertEqual(failure { try provider(items, store).enroll() }, .alreadyReserved)
            XCTAssertEqual(store.published, fault == .afterCommit)
            XCTAssertEqual(store.record, record)
            XCTAssertEqual(Array(items.values.keys), [record.slot])
            XCTAssertEqual(items.inserts, 1)
        }
    }
}

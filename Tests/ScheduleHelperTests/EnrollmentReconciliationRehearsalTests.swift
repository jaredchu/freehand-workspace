import Foundation
import XCTest
@testable import ScheduleHelper

// Synthetic rehearsal of the FW-022 "Proposed owner reconciliation" table.
// Everything here is in memory and local to this file. Host facts are supplied
// by the fixture: nothing shows real attestation, durability, Keychain policy,
// process exclusion or the behavior of any product admission gate.

/// What the synthetic host approved, or verified about the reading helper.
private struct Identity: Equatable {
    var attempt = UUID()
    var namespace = UUID()
    var role = "helper"
    var user: UInt32 = 501
}

/// Links an approved attempt to the slot the helper generated for it.
private struct Receipt {
    let identity: Identity
    let slot: UUID
}

/// Trusted inputs. There is no field for a slot reported by an error.
private struct HostFacts {
    let approved: Identity
    var reader: Identity
    var receipt: Receipt?
    var receiptPrecededWrites: Bool
    var writersExcluded = true
}

private struct ItemPolicy: Equatable {
    enum Accessibility { case whenUnlockedThisDeviceOnly, afterFirstUnlockThisDeviceOnly, whenUnlocked }

    var group = "TEAM.example.helper"
    var synchronizable = false
    /// Nil when the item did not return its class.
    var accessibility: Accessibility? = .whenUnlockedThisDeviceOnly

    static let expected = ItemPolicy()
}

private enum Status: Equatable {
    enum Reason {
        case writerUnresolved, wrongContext, receiptMissing, receiptLate
        case bindingUnreadable, slotMismatch, itemPolicy, keyUnverified
    }

    /// Storage only. Not an enablement, a grant or a reason to release a hold.
    case storageConfirmed
    case pending
    case bindingAbsent
    case unknown(Reason)
}

private struct Report {
    let attempt: UUID
    let status: Status
}

/// The inspector's only access to storage. No writes, and no key bytes returned.
private struct ReadOnlyView {
    let readBinding: () throws -> (HelperExecutionKeys.Enrollment, ItemPolicy)
    let readKeyPolicy: (UUID) throws -> ItemPolicy
    let verifyKey: (HelperExecutionKeys.Binding) throws -> Void
}

private struct Inspector {
    let facts: HostFacts
    let view: ReadOnlyView

    func inspect() -> Report {
        Report(attempt: facts.approved.attempt, status: status())
    }

    private func status() -> Status {
        // Settle every host fact before touching storage.
        guard facts.writersExcluded else { return .unknown(.writerUnresolved) }
        guard facts.reader == facts.approved else { return .unknown(.wrongContext) }
        guard let receipt = facts.receipt else { return .unknown(.receiptMissing) }
        guard receipt.identity == facts.approved else { return .unknown(.wrongContext) }
        guard facts.receiptPrecededWrites else { return .unknown(.receiptLate) }

        let enrollment: HelperExecutionKeys.Enrollment, policy: ItemPolicy
        do {
            (enrollment, policy) = try view.readBinding()
        } catch {
            return .unknown(.bindingUnreadable)
        }
        switch enrollment {
        case .missing:
            return .bindingAbsent
        case .pending(let slot):
            guard slot == receipt.slot else { return .unknown(.slotMismatch) }
            guard policy == .expected else { return .unknown(.itemPolicy) }
            return .pending
        case .published(let binding):
            guard binding.slot == receipt.slot else { return .unknown(.slotMismatch) }
            guard policy == .expected else { return .unknown(.itemPolicy) }
            do {
                guard try view.readKeyPolicy(binding.slot) == .expected else { return .unknown(.itemPolicy) }
                try view.verifyKey(binding)
            } catch {
                return .unknown(.keyUnverified)
            }
            return .storageConfirmed
        }
    }
}

/// Binding record and key items sharing one ordered event list.
private final class FakeStorage: ExecutionKeyItems, ExecutionKeyEnrollmentStore {
    enum Event { case receipt, reserve, insert, publish, binding, keyPolicy, key }
    /// Where the synthetic enrollment ends. Only `clean` returns normally.
    enum Ending { case clean, reserveLost, keyRefused, beforePublish, publishReplyLost }
    struct Denied: Error {}

    struct State: Equatable {
        var record: HelperExecutionKeys.Binding?
        var published = false
        var keys = [UUID: Data]()
    }

    let ending: Ending
    var state = State()
    var bindingPolicy = ItemPolicy.expected
    var keyPolicy = ItemPolicy.expected
    var denied = Set<Event>()
    var events = [Event]()
    /// Runs with the candidate slot before the reservation takes effect.
    var beforeReserve: ((UUID) -> Void)?

    init(ending: Ending) { self.ending = ending }

    private func note(_ event: Event) throws {
        events.append(event)
        if denied.contains(event) { throw Denied() }
    }

    func reserve(_ candidate: HelperExecutionKeys.Binding) throws -> Bool {
        beforeReserve?(candidate.slot)
        try note(.reserve)
        if ending == .reserveLost { throw Denied() }
        guard state.record == nil else { return false }
        state.record = candidate
        return true
    }

    func insertNew(_ data: Data, slot: UUID) throws {
        try note(.insert)
        guard ending != .keyRefused, state.keys[slot] == nil else { throw Denied() }
        state.keys[slot] = data
    }

    func publish(_ reservation: HelperExecutionKeys.Binding) throws {
        try note(.publish)
        guard ending != .beforePublish, !state.published, state.record == reservation else { throw Denied() }
        state.published = true
        if ending == .publishReplyLost { throw Denied() }
    }

    func fetch() throws -> HelperExecutionKeys.Enrollment {
        try note(.binding)
        guard let record = state.record else { return .missing }
        return state.published ? .published(record) : .pending(record.slot)
    }

    func fetchKeyPolicy(_ slot: UUID) throws -> ItemPolicy {
        try note(.keyPolicy)
        guard state.keys[slot] != nil else { throw Denied() }
        return keyPolicy
    }

    func fetch(_ slot: UUID) throws -> Data {
        try note(.key)
        guard let data = state.keys[slot] else { throw Denied() }
        return data
    }
}

/// Lets the real key check run without a working insertion path.
private struct FetchOnlyItems: ExecutionKeyItems {
    let storage: FakeStorage

    func insertNew(_ data: Data, slot: UUID) throws {
        XCTFail("Inspection attempted a key insertion")
        throw FakeStorage.Denied()
    }

    func fetch(_ slot: UUID) throws -> Data { try storage.fetch(slot) }
}

/// Fixture gate, not the product's. Holds are fixed: nothing here can release one.
private final class AdmissionGate {
    private let holds: Set<UUID>
    private let grants: Set<UUID>
    private(set) var dispatched = [UUID]()

    init(holds: Set<UUID>, grants: Set<UUID>) {
        self.holds = holds
        self.grants = grants
    }

    func admit(_ namespace: UUID) -> Bool {
        guard grants.contains(namespace), !holds.contains(namespace) else { return false }
        dispatched.append(namespace)
        return true
    }
}

private struct Fixture {
    enum ReceiptTiming { case beforeWrite, never, fromErrorSlot }

    let storage: FakeStorage
    let gate: AdmissionGate
    let errorSlot: UUID?
    var facts: HostFacts

    /// Runs the real offline enrollment against the fake, then keeps its trace
    /// only to establish whether the receipt came before the first write.
    init(_ ending: FakeStorage.Ending, receipt timing: ReceiptTiming = .beforeWrite) throws {
        let identity = Identity(), storage = FakeStorage(ending: ending)
        var receipt: Receipt?
        if timing == .beforeWrite {
            storage.beforeReserve = { [unowned storage] slot in
                storage.events.append(.receipt)
                receipt = Receipt(identity: identity, slot: slot)
            }
        }
        var errorSlot: UUID?
        do {
            try EnrolledExecutionKeys(keys: HelperExecutionKeys(items: storage), store: storage).enroll()
        } catch HelperExecutionKeys.Failure.unconfirmed(let slot) {
            errorSlot = slot
        }
        storage.beforeReserve = nil
        if timing == .fromErrorSlot {
            let slot = try XCTUnwrap(errorSlot)
            storage.events.append(.receipt)
            receipt = Receipt(identity: identity, slot: slot)
        }
        let firstWrite = try XCTUnwrap(storage.events.firstIndex(of: .reserve))
        let preceded = storage.events.firstIndex(of: .receipt).map { $0 < firstWrite } ?? false

        self.storage = storage
        self.errorSlot = errorSlot
        // A grant is present so that only the hold keeps this namespace closed.
        gate = AdmissionGate(holds: [identity.namespace], grants: [identity.namespace])
        facts = HostFacts(approved: identity, reader: identity, receipt: receipt,
                          receiptPrecededWrites: preceded)
    }

    var view: ReadOnlyView {
        let storage = self.storage
        return ReadOnlyView(
            readBinding: { (try storage.fetch(), storage.bindingPolicy) },
            readKeyPolicy: { try storage.fetchKeyPolicy($0) },
            verifyKey: { _ = try HelperExecutionKeys(items: FetchOnlyItems(storage: storage)).read($0) })
    }
}

final class EnrollmentReconciliationRehearsalTests: XCTestCase {
    private let allReads: [FakeStorage.Event] = [.binding, .keyPolicy, .key]

    /// Inspects once. Every status must leave storage unchanged and the hold on.
    private func check(_ fixture: Fixture, _ expected: Status, reads: [FakeStorage.Event],
                       line: UInt = #line) {
        let storage = fixture.storage, before = storage.state
        let namespace = fixture.facts.approved.namespace
        XCTAssertFalse(fixture.gate.admit(namespace), line: line)
        storage.events = []
        let report = Inspector(facts: fixture.facts, view: fixture.view).inspect()
        XCTAssertEqual(report.status, expected, line: line)
        XCTAssertEqual(report.attempt, fixture.facts.approved.attempt, line: line)
        // The exact list also excludes reserve, insert and publish.
        XCTAssertEqual(storage.events, reads, line: line)
        XCTAssertTrue(storage.state == before, "Inspection changed storage", line: line)
        XCTAssertFalse(fixture.gate.admit(namespace), line: line)
        XCTAssertTrue(fixture.gate.dispatched.isEmpty, line: line)
    }

    private func binding(_ slot: UUID, fingerprint: Data) throws -> HelperExecutionKeys.Binding {
        let fields = ["slot": slot.uuidString, "fingerprint": fingerprint.base64EncodedString()]
        return try JSONDecoder().decode(HelperExecutionKeys.Binding.self, from: JSONEncoder().encode(fields))
    }

    private var unexpectedPolicies: [ItemPolicy] {
        [ItemPolicy(group: "TEAM.example.helper.other"),
         ItemPolicy(synchronizable: true),
         ItemPolicy(accessibility: .afterFirstUnlockThisDeviceOnly),
         ItemPolicy(accessibility: .whenUnlocked),
         ItemPolicy(accessibility: nil)]
    }

    func testFixtureGateIsClosedByTheHoldAlone() {
        let held = UUID(), open = UUID()
        let gate = AdmissionGate(holds: [held], grants: [held, open])
        XCTAssertFalse(gate.admit(held))
        XCTAssertTrue(gate.admit(open))
        XCTAssertFalse(gate.admit(UUID()))
        XCTAssertEqual(gate.dispatched, [open])
    }

    func testExactPublicationConfirmsStorageWithoutAdmission() throws {
        for ending in [FakeStorage.Ending.clean, .publishReplyLost] {
            let fixture = try Fixture(ending)
            XCTAssertTrue(fixture.facts.receiptPrecededWrites)
            XCTAssertEqual(fixture.errorSlot == nil, ending == .clean)
            XCTAssertEqual(fixture.storage.state.record?.slot, fixture.facts.receipt?.slot)
            check(fixture, .storageConfirmed, reads: allReads)
            // Repeating the inspection neither advances nor releases anything.
            check(fixture, .storageConfirmed, reads: allReads)
        }
    }

    func testLostReplyWithoutPreWriteReceiptStaysUnknown() throws {
        for timing in [Fixture.ReceiptTiming.never, .fromErrorSlot] {
            let fixture = try Fixture(.publishReplyLost, receipt: timing)
            let storage = fixture.storage
            // The enrollment is complete and readable, and the error names its
            // exact slot. Neither fact supplies the missing correlation.
            XCTAssertEqual(fixture.errorSlot, storage.state.record?.slot)
            XCTAssertNoThrow(try EnrolledExecutionKeys(
                keys: HelperExecutionKeys(items: storage), store: storage).read())
            XCTAssertFalse(fixture.facts.receiptPrecededWrites)
            check(fixture, .unknown(timing == .never ? .receiptMissing : .receiptLate), reads: [])
        }
    }

    func testWrongContextStopsBeforeAnyRead() throws {
        let changes: [(inout Identity) -> Void] = [
            { $0.attempt = UUID() },
            { $0.namespace = UUID() },
            { $0.role = "workspace" },
            { $0.user += 1 }
        ]
        for change in changes {
            var fixture = try Fixture(.publishReplyLost)
            let receipt = try XCTUnwrap(fixture.facts.receipt)
            var wrong = fixture.facts.approved
            change(&wrong)

            fixture.facts.reader = wrong
            check(fixture, .unknown(.wrongContext), reads: [])

            fixture.facts.reader = fixture.facts.approved
            fixture.facts.receipt = Receipt(identity: wrong, slot: receipt.slot)
            check(fixture, .unknown(.wrongContext), reads: [])

            fixture.facts.receipt = receipt
            check(fixture, .storageConfirmed, reads: allReads)
        }
    }

    func testUnresolvedWriterStopsBeforeAnyRead() throws {
        for ending in [FakeStorage.Ending.beforePublish, .publishReplyLost] {
            var fixture = try Fixture(ending)
            fixture.facts.writersExcluded = false
            check(fixture, .unknown(.writerUnresolved), reads: [])
        }
    }

    func testPendingNeverProbesTheKeyEvenWhenItExists() throws {
        for ending in [FakeStorage.Ending.keyRefused, .beforePublish] {
            let fixture = try Fixture(ending)
            XCTAssertEqual(fixture.storage.state.keys.count, ending == .keyRefused ? 0 : 1)
            check(fixture, .pending, reads: [.binding])

            fixture.storage.bindingPolicy.synchronizable = true
            check(fixture, .unknown(.itemPolicy), reads: [.binding])

            fixture.storage.bindingPolicy = .expected
            fixture.storage.state.record = try Fixture(.beforePublish).storage.state.record
            check(fixture, .unknown(.slotMismatch), reads: [.binding])
        }
    }

    func testAbsentBindingIsNotTreatedAsNewEnrollment() throws {
        // The reservation reply was lost and no record is visible.
        let lost = try Fixture(.reserveLost)
        XCTAssertEqual(lost.errorSlot, lost.facts.receipt?.slot)
        XCTAssertTrue(lost.facts.receiptPrecededWrites)
        check(lost, .bindingAbsent, reads: [.binding])

        // A once-published record is gone while its key remains.
        let removed = try Fixture(.clean)
        removed.storage.state.record = nil
        XCTAssertEqual(removed.storage.state.keys.count, 1)
        check(removed, .bindingAbsent, reads: [.binding])
    }

    func testUnusableBindingNeverFetchesKeyBytes() throws {
        let fixture = try Fixture(.publishReplyLost)
        let storage = fixture.storage
        let record = try XCTUnwrap(storage.state.record)

        // The store reports denied and malformed records alike, by throwing.
        storage.denied = [.binding]
        check(fixture, .unknown(.bindingUnreadable), reads: [.binding])
        storage.denied = []

        // Another complete enrollment, with its own matching key available.
        let other = try Fixture(.clean).storage.state
        storage.state.record = other.record
        storage.state.keys.merge(other.keys) { current, _ in current }
        check(fixture, .unknown(.slotMismatch), reads: [.binding])

        // The real key check refuses a malformed fingerprint before fetching.
        storage.state.record = try binding(record.slot, fingerprint: Data(repeating: 1, count: 31))
        check(fixture, .unknown(.keyUnverified), reads: [.binding, .keyPolicy])

        storage.state.record = record
        for policy in unexpectedPolicies {
            storage.bindingPolicy = policy
            check(fixture, .unknown(.itemPolicy), reads: [.binding])
        }
        storage.bindingPolicy = .expected
        check(fixture, .storageConfirmed, reads: allReads)
    }

    func testUnusableKeyKeepsTheHoldWithoutReplacement() throws {
        let fixture = try Fixture(.publishReplyLost)
        let storage = fixture.storage
        let record = try XCTUnwrap(storage.state.record)
        let original = try XCTUnwrap(storage.state.keys[record.slot])

        for policy in unexpectedPolicies {
            storage.keyPolicy = policy
            check(fixture, .unknown(.itemPolicy), reads: [.binding, .keyPolicy])
        }
        storage.keyPolicy = .expected

        storage.denied = [.keyPolicy]
        check(fixture, .unknown(.keyUnverified), reads: [.binding, .keyPolicy])
        storage.denied = [.key]
        check(fixture, .unknown(.keyUnverified), reads: allReads)
        storage.denied = []

        storage.state.keys[record.slot] = nil
        check(fixture, .unknown(.keyUnverified), reads: [.binding, .keyPolicy])
        for count in [0, 31, 32, 33] {
            storage.state.keys[record.slot] = Data(repeating: 1, count: count)
            check(fixture, .unknown(.keyUnverified), reads: allReads)
        }

        storage.state.keys[record.slot] = original
        storage.state.record = try binding(record.slot, fingerprint: Data(repeating: 1, count: 32))
        check(fixture, .unknown(.keyUnverified), reads: allReads)

        storage.state.record = record
        check(fixture, .storageConfirmed, reads: allReads)
    }
}

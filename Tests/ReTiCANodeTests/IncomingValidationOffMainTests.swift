import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCAInterfaces

// An incoming propagation batch (a peer's sync, a client's upload, one packet) has its stamps
// validated away from the reducer (`PropagationIntakeValidator`), and the reducer is handed the
// finished value (`LXMFServiceNode.Action.intakeValidated`).
//
// Before, the arrival's own reduce validated every entry: one 256 KB workblock each, 17 ms in a
// Release build and 66 to 99 ms in Debug, on the main thread. A peer's sync of some 19,000 entries
// held a propagation node's window for 31 minutes that way. Now the arrival takes the batch in hand,
// the work runs on another thread, and the entries are stored when it is done. That opens a gap that
// did not exist: between a container arriving and its entries being stored, anything can happen.
// These scenarios are about that gap, and about the change storing, answering and costing what one
// step did.
//
// What a person sees, and what every scenario asserts: a message a peer or a client hands this node
// is stored once, passed on to the other peers and reported to the host; one with no valid stamp is
// not; a message for this device is shown once; a client's packet is proved when it was accepted and
// answered with the error when it was not.
//
// SCENARIO MATRIX (a row on each side of every boundary; the test that holds the cell)
//
//  path       a peer's sync (Resource)      `aPeersSyncIsValidatedAwayFromTheReducer` (the regression),
//                                           `aPeersSyncCostsAndStoresWhatOneStepDid`
//             a client's upload (Resource,  `aClientsUploadIsStoredAndGoesToEveryPeer`
//             no peer)
//             one packet                    `aPacketIsProvedOnlyOnceItsEntryIsValidated`,
//                                           `aPacketWithAnInvalidStampIsAnsweredOnceItIsValidated`,
//                                           `aPacketIsRefusedWholeWhenAnyEntryIsInvalid`
//             an entry for this device      `aMessageForThisDeviceInASyncIsShownOnceItIsValidated`,
//                                           `aMessageForThisDeviceInAPacketIsShownAndProved`
//             never taken in hand           `whatIsRefusedAtTheDoorIsNeverInHand`: node mode off, a
//                                           link to another destination, a container that does not
//                                           parse, several entries on a link with no validated key
//  outcome    all stored, all refused,      `aPeersSyncCostsAndStoresWhatOneStepDid`, one argument
//             mixed, too short, repeated    each: equal to `PropagationStore.ingest` over the same
//             in the batch                  container, in what is stored, reported and derived
//             all held                      `aSyncOfEntriesAlreadyHeldIsAnsweredInTheArrival`,
//                                           `aReplayedPacketIsProvedInTheArrival`
//             held under another stamp      `aStoredMessageUnderAnotherStampIsJudgedForItsVerdictOnly`
//                                           (a packet). In a Resource such an entry is skipped
//                                           unvalidated, as before (the regression's cost guard
//                                           argument `shortAndRepeated` carries one)
//             over the byte cap             `aSyncOverTheStorageLimitEvictsAsOneStepDid` (the oldest
//                                           go; the batch's own entries go)
//             under the byte cap            every other scenario
//  the gap    none (validated in place)     every older suite (the test default), and
//                                           `inPlaceABatchIsWholeWithinTheArrivalsSend`
//             held, then released           every scenario here that names a gate
//             another batch arrives,        `aSecondPeersOverlappingSyncWaitsAndIsNotValidatedAgain`
//             ids overlapping
//             an offer names ids in hand    `anOfferOfEntriesInHandIsNotWantedAgain`,
//                                           `anEntryOfferedWhileInHandAndThenRefusedWasNotAskedFor`
//             an entry is purged            `anEntryPurgedInTheGapDoesNotComeBackAsHandled`
//             an entry is stored by         `anEntryPutBackByALaunchInTheGapIsNotStoredTwice`
//             another route
//             an eviction in the gap        none: only an insert evicts, and between a batch's start
//                                           and its result the only inserts are a launch's restore
//                                           (the row above); the batch's own eviction is the byte cap
//                                           row
//             node mode goes off            `aBatchInHandIsStillAppliedAfterNodeModeGoesOff`
//             the packet's link closes      `aPacketWhoseLinkClosesInTheGapIsStillStored`
//             the clock moves               `anEntryKeepsTheTimeItsContainerArrived`
//             the result comes late,        `aResultNobodyIsWaitingForChangesNothing`
//             twice, for another batch,
//             or with the wrong count
//             a client asks `/get`          none: `/get` reads the store, and the regression asserts
//                                           the store holds nothing of the batch until its result
//             the process ends              none: not modelled. `State.intake` is not persisted, so
//                                           the batches in hand are gone (see the limits below)
//  cost       above 0                       everything above
//             0 (nothing is validated)      `atCostZeroNoWorkblockIsDerivedAnywhere`
//  where it   live (another thread)         `liveTheValidationIsNotPartOfTheArrival`; which thread it
//  runs                                     is cannot be asserted in a test process (see that test)
//                                           and is checked by the lane's Release bench
//             test default (in place)       every other suite, unchanged
//  level      PropagationIntake,            `PropagationIntakeTests` (ReTiCATests): `make` and
//             PropagationStore              `insert(admitted:)` against `ingest`
//             LXMFServiceNode               everything here
//             PropagationNode (`PNNode`)    not changed by this work: `ingestContainer` still
//                                           validates in its reducer (none)
//             world                         none: a world runs the test default, which validates in
//                                           place, so no world scenario has a gap of any width
//
// THE REPORT (`LXMFServiceNode.IntakeReport`, one per batch applied, for the host's trace). What a
// person sees is a line that says what became of every entry of a batch; each scenario above also
// asserts its batch's report, and these hold the cells:
//
//  reported   a batch taken in hand         `aBatchIsReportedOnceWithWhatBecameOfEveryEntry` (the
//                                           regression: one entry of each kind, every count exact)
//             answered in the arrival       `aSyncOfEntriesAlreadyHeldIsAnsweredInTheArrival`,
//                                           `aReplayedPacketIsProvedInTheArrival`
//             never taken in hand           `onlyABatchTakenInHandIsReported` (no report)
//             a result that does not fit,   `aResultNobodyIsWaitingForChangesNothing` (no report for
//             a stray result                the dropped batch or the strays)
//             live / in place               `liveTheValidationIsNotPartOfTheArrival`,
//                                           `inPlaceABatchIsWholeWithinTheArrivalsSend`
//  path and   a peer's sync / an upload /   the regression; `aClientsUploadIsStoredAndGoesToEveryPeer`
//  source     a packet                      (no source); `aPacketIsProvedOnlyOnceItsEntryIsValidated`
//  an entry   stored, held, own, too        `aPeersSyncCostsAndStoresWhatOneStepDid`: every entry of
//  is placed  short, under cost, repeated   every mix is in exactly one count
//  once       held by the time it is        `anEntryPutBackByALaunchInTheGapIsNotStoredTwice`;
//             applied; purged in the gap    `anEntryPurgedInTheGapDoesNotComeBackAsHandled`
//             unjudged, discarded           `aPacketIsRefusedWholeWhenAnyEntryIsInvalid` (the refusal
//             (a refused packet)            first, and second)
//             stored and evicted by its     `aSyncOverTheStorageLimitEvictsAsOneStepDid`: in `evicted`
//             own batch (exception)         only
//             held or own, and refusing     `aStoredMessageUnderAnotherStampIsJudgedForItsVerdictOnly`,
//             its packet (exception)        `aMessageForThisDeviceInAPacketIsShownAndProved`: in two
//  a refused  13 or more / 8 to 13 /        `refusedStampsAreCountedByWhatTheyAreWorth` (real stamps
//  stamp's    under 8, and the highest      at cost 16, with flexibility 0 and 3);
//  value                                    `refusedValuesFallIntoTheirBands` (both sides of 13 and 8)
//  accepted   cost, cost less flexibility,  the regression (4); the row above (16, 13);
//  cost       0                             `atCostZeroNoWorkblockIsDerivedAnywhere` (0, and the one
//                                           refusal cost 0 has: no destination hash)
//  times      nothing ahead / a batch       `anEntryKeepsTheTimeItsContainerArrived` (waited 0 and
//             ahead; still in hand          595 s, validating 600 s, 1 and 0 still in hand)
//  cost of    workblocks                    the regression and the outcome family: the reducer derives
//  reporting                                none while applying, and `validated` is the validator's
//                                           count; per batch, `aSecondPeersOverlappingSyncWaits...`
//  level      LXStamper, PropagationStore,  `PropagationIntakeTests`: `assessPnStamp` and `assess` give
//             PropagationIntake             `validatePnStamp`'s and `admit`'s verdicts with the reason
//             the app's line                `SendTraceTests` in the app (the format, pinned)
//
// The cost guard: `aPeersSyncCostsAndStoresWhatOneStepDid` counts the workblocks derived for each
// batch and requires the count `PropagationStore.ingest` derives for the same container, none of
// them inside the reducer; the packet scenarios pin one per judged entry (the packet path derived
// two for an accepted entry before); the overlap scenario pins that an entry two peers send is
// validated once.
//
// What these do not model: a real link (containers are handed to the reducer as the endpoint's
// delegate actions), how long a validation takes (the gate makes the gap as wide as the scenario
// says, which no real thread would), and the process ending with batches in hand. The peers are
// rows of the peer table, not nodes: what a peer does with an offer answer is not played out.
// A report's times are the test clock's, so `validating` here is the gap the scenario made and not
// a measurement. Nothing here says WHY the owner's node refused some 19,000 entries: the report is
// the instrument, and the answer is in the lines a running node writes.

// MARK: - Harness

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
/// An unidentified client's link to our propagation destination.
private let clientLink = Data(repeating: 0xCC, count: 16)
/// The sync links of two peers in the table, each identified and with a validated peering key.
private let syncLinkA = Data(repeating: 0x5A, count: 16)
private let syncLinkB = Data(repeating: 0x5B, count: 16)
/// The cost the node under test accepts stamps at (flexibility 0), low so a fixture's stamp is a
/// few hashes away.
private let cost: Double = 4

/// What the node sends and tells its host, as these tests look for it.
private enum Out: Equatable, Sendable {
    case closeLink(Data), prove(link: Data, packet: Data), sendOverLink(link: Data, data: Data)
    case response(link: Data, data: Data)
    /// The content of a message the node's client delivered.
    case delivered(Data)
    case stored([Data]), purged([Data]), peersChanged
    /// What the node told its host became of one batch.
    case report(LXMFServiceNode.IntakeReport)
}

private struct Recorded: Reducer {
    typealias State = LXMFServiceNode.State
    typealias Action = LXMFServiceNode.Action
    let log: LockIsolated<[Out]>
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            let out: Out?
            switch action {
            case let .client(.endpoint(.closeLink(link))): out = .closeLink(link)
            case let .client(.endpoint(.provePacketOverLink(link, packet))): out = .prove(link: link, packet: packet)
            case let .client(.endpoint(.sendOverLink(link, data))): out = .sendOverLink(link: link, data: data)
            case let .client(.endpoint(.sendResponseOverLink(link, _, data))): out = .response(link: link, data: data)
            case let .client(.delegate(.messageReceived(message, _, _))): out = .delivered(message.content)
            case let .delegate(.messagesStored(entries)): out = .stored(entries.map(\.transientId))
            case let .delegate(.messagesPurged(ids)): out = .purged(ids)
            case .delegate(.peersChanged): out = .peersChanged
            case let .delegate(.incomingBatchHandled(report)): out = .report(report)
            default: out = nil
            }
            if let out { log.withValue { $0.append(out) } }
            return .none
        }
        LXMFServiceNode()
    }
}

private func propagationHash(_ identity: Identity) -> Data {
    Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
}

private let peerA = Identity(), peerB = Identity()
private let peerAHash = propagationHash(peerA), peerBHash = propagationHash(peerB)
private let asksFour = PNAnnounce(timebase: 1, nodeState: true, perTransferLimit: 256, perSyncLimit: 10240,
                                  targetStampCost: cost, stampCostFlexibility: 0, peeringCost: 8)

/// A node in node mode that accepts stamps worth `cost`, with our delivery destination registered,
/// a client's link, and two peers in the table whose sync links are identified and validated.
private func nodeState(_ ours: Identity = Identity(), cost: Double = cost, flexibility: Double = 0, limit: Int? = nil,
                       holding held: [Stamped] = []) -> LXMFServiceNode.State {
    var s = LXMFServiceNode.State(identity: ours, endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false),
                                  storageLimitBytes: limit ?? LXMFServiceNode.State.defaultStorageLimitBytes,
                                  targetStampCost: cost, stampCostFlexibility: flexibility,
                                  peering: .init(peeringCost: 8))
    if !held.isEmpty {
        let (added, _) = s.pn.store.ingest(container: container(held.map(\.bytes)), now: t0.addingTimeInterval(-60))
        precondition(added.count == held.count)
    }
    s.nodeModeEnabled = true
    let served = propagationHash(ours)
    s.client.propagationDestinationHash = served
    s.client.deliveryDestinationHash = LXMessage.deliveryHash(identityHash: ours.hash)
    s.client.linkDestinations[clientLink] = served
    for (link, peer) in [(syncLinkA, peerA), (syncLinkB, peerB)] {
        s.client.linkDestinations[link] = served
        s.clientIdentities[link] = peer
        s.validatedOfferLinks.insert(link)
        _ = s.peering.peer(propagationHash(peer), announce: asksFour, now: t0)
    }
    return s
}

private final class Harness: @unchecked Sendable {
    let log = LockIsolated<[Out]>([])
    let now = LockIsolated(t0)
    let clock = TestClock()

    var stored: [Data] { log.value.flatMap { if case let .stored(ids) = $0 { return ids }; return [] } }
    var purged: [Data] { log.value.flatMap { if case let .purged(ids) = $0 { return ids }; return [] } }
    var closes: [Data] { log.value.compactMap { if case let .closeLink(link) = $0 { return link }; return nil } }
    var proofs: [Data] { log.value.compactMap { if case let .prove(_, packet) = $0 { return packet }; return nil } }
    var errors: [Data] { log.value.compactMap { if case let .sendOverLink(_, data) = $0 { return data }; return nil } }
    var responses: [Data] { log.value.compactMap { if case let .response(_, data) = $0 { return data }; return nil } }
    var delivered: [Data] { log.value.compactMap { if case let .delivered(content) = $0 { return content }; return nil } }
    var reports: [LXMFServiceNode.IntakeReport] {
        log.value.compactMap { if case let .report(report) = $0 { return report }; return nil }
    }
}

/// The entries a report places: every entry of a container is in exactly one of these, but for the
/// two exceptions `IntakeReport` states.
private func accounted(_ report: LXMFServiceNode.IntakeReport) -> Int {
    report.held + report.own + report.stored + report.tooShort + report.underCost.count
        + report.repeated + report.unjudged + report.discarded
}

/// `validator` nil is the test default: validated in place, within the arrival's `store.send`.
@MainActor
private func makeStore(_ state: LXMFServiceNode.State, _ h: Harness,
                       validator: PropagationIntakeValidator? = nil) -> TestStoreOf<Recorded> {
    let store = TestStore(initialState: state) { Recorded(log: h.log) } withDependencies: {
        $0.continuousClock = h.clock
        $0.date = DateGenerator { h.now.value }
        $0.transportDate = DateGenerator { h.now.value }
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        if let validator { $0.propagationIntakeValidator = validator }
    }
    store.exhaustivity = .off
    return store
}

/// A store that is not a `TestStore`: its `send` returns once the action and everything delivered
/// without a task of its own is reduced, and nothing waits for an effect. `validator` nil is the
/// test default here too.
@MainActor
private func plainStore(_ state: LXMFServiceNode.State, _ h: Harness,
                        validator: PropagationIntakeValidator? = nil) -> StoreOf<Recorded> {
    Store(initialState: state) { Recorded(log: h.log) } withDependencies: {
        $0.continuousClock = h.clock
        $0.date = DateGenerator { h.now.value }
        $0.transportDate = DateGenerator { h.now.value }
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        if let validator { $0.propagationIntakeValidator = validator }
    }
}

@MainActor
private func send(_ store: TestStoreOf<Recorded>, _ action: LXMFServiceNode.Action) async {
    await store.send(action)
    await store.skipReceivedActions(strict: false)
}

private func container(_ entries: [Data]) -> Data {
    LXMFPropagation.container(timestamp: 1_700_000_000, entries: entries)
}

/// A container arriving as a Resource on `link`.
@MainActor
private func resource(_ store: TestStoreOf<Recorded>, _ link: Data, _ entries: [Data]) async {
    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: link, data: container(entries))))))
}

/// A container arriving as one packet on the client's link.
@MainActor
private func packet(_ store: TestStoreOf<Recorded>, _ entries: [Data], hash: Data = Data(repeating: 0x9A, count: 32)) async {
    await send(store, .client(.endpoint(.delegate(.linkDataReceived(linkID: clientLink, data: container(entries),
                                                                    packetHash: hash)))))
}

/// Finish the oldest held validation and let the node act on it.
@MainActor
private func release(_ gate: IntakeGate, _ store: TestStoreOf<Recorded>) async {
    gate.release()
    await store.skipReceivedActions(strict: false)
}

/// The stamp workblocks derived in `body`'s own task: inside the reducer, and inside a validator
/// that validates in place. A held validation's are the gate's (`IntakeGate.workblocks`).
@MainActor
private func counted(_ body: @MainActor () async -> Void) async -> Int {
    let counter = LXStamper.WorkblockCounter()
    await LXStamper.$workblockCounter.withValue(counter) { await body() }
    return counter.count
}

// MARK: Entries

/// A propagation entry for somebody else, `lxmf_data ‖ stamp`.
private struct Stamped: Sendable {
    var bytes: Data
    var tid: Data
    /// The stamp's value at the PN workblock.
    var value: Double
}

private let fixtures = LockIsolated<[String: Stamped]>([:])

/// An entry whose stamp is worth at least `cost` (`valid`), or less (not), found by counting up
/// from zero so the same label always gives the same bytes; `other` takes the second such stamp, for
/// the same message under another stamp. Made once per process. Derives a workblock: make the
/// entries before counting.
private func stamped(_ label: String, valid: Bool = true, other: Bool = false, size: Int = 160) -> Stamped {
    let key = "\(label)|\(valid)|\(other)|\(size)"
    if let made = fixtures.value[key] { return made }
    var core = Data(repeating: 0xD7, count: 16) + Data(label.utf8)
    core += Data(repeating: 0x5E, count: max(0, size - core.count))
    let tid = LXMFPropagation.transientId(lxmfData: core)
    let workblock = LXStamper.stampWorkblock(material: tid, expandRounds: LXStamper.workblockExpandRoundsPN)
    var n: UInt64 = 0, toSkip = other ? 1 : 0
    while true {
        var stamp = Data(repeating: 0, count: LXStamper.stampSize - 8)
        withUnsafeBytes(of: n.bigEndian) { stamp.append(contentsOf: $0) }
        n += 1
        guard LXStamper.stampValid(stamp: stamp, targetCost: cost, workblock: workblock) == valid else { continue }
        // LXMF 1.3.2's order checks the stamp over the transient ID itself first, which takes no
        // workblock, and reports a short stamp at the higher of the two values. So a valid stamp here
        // must fail that check (it passes through its workblock only, one workblock each), and an
        // invalid one must be worth no more there than at its workblock (its `value` is what is reported).
        let plain = NetworkStamp.value(stamp: stamp, material: tid)
        guard valid ? plain < cost : plain <= LXStamper.stampValue(workblock: workblock, stamp: stamp) else { continue }
        if toSkip > 0 { toSkip -= 1; continue }
        let made = Stamped(bytes: core + stamp, tid: tid, value: LXStamper.stampValue(workblock: workblock, stamp: stamp))
        fixtures.withValue { $0[key] = made }
        return made
    }
}

/// A message for this device as a propagation node would hold it, with a valid stamp (`entry`) and
/// with one that is not (`invalid`).
private struct Own: Sendable {
    var entry: Data
    var invalid: Data
    var tid: Data
    var content: Data
}

private func own(_ ours: Identity, _ text: String) async throws -> Own {
    let content = Data(text.utf8)
    let message = LXMessage.create(source: Identity(), destinationHash: LXMessage.deliveryHash(identityHash: ours.hash),
                                   timestamp: 1_700_000_000, title: Data("t".utf8), content: content)
    // Valid through its workblock only: the tests here count workblocks (`legacyOnlyPack`).
    let (packed, tid) = try #require(await legacyOnlyPack(message: message, recipientIdentity: ours,
                                                          timestamp: 1_700_000_000, stampCost: cost))
    let entry = try #require(LXMFPropagation.parseContainer(packed)?.entries.first)
    let core = Data(entry.dropLast(LXStamper.stampSize))
    let badTail = try #require((0...255).lazy.map { Data(repeating: UInt8($0), count: LXStamper.stampSize) }
        .first { LXStamper.validatePnStamp(transientData: core + $0, targetCost: cost) == nil })
    return Own(entry: entry, invalid: core + badTail, tid: tid, content: content)
}

/// What a client's packet is answered with when a stamp in it is invalid.
private let invalidStampError = MsgPack.encode(.array([.uint(LXMFPropagation.errorInvalidStamp)]))

private func handled(_ store: TestStoreOf<Recorded>, _ peer: Data) -> Set<Data> {
    store.state.peering.peers[peer]?.handled ?? []
}

private func unhandled(_ store: TestStoreOf<Recorded>, _ peer: Data) -> Set<Data> {
    store.state.peering.peers[peer]?.unhandled ?? []
}

/// Waits in real time for something another thread is finishing, at most a minute.
@MainActor
private func eventually(within limit: Duration = .seconds(60), _ done: () -> Bool) async -> Bool {
    let start = ContinuousClock.now
    while !done() {
        if ContinuousClock.now - start > limit { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

// MARK: - The regression

/// The regression. Before: `resourceReceived` validated every entry of a peer's sync inside its own
/// reduce, one 256 KB workblock each (17 ms in Release, 66 to 99 ms in Debug), so a sync of some
/// 19,000 entries held a propagation node's main thread for 31 minutes. Now the arrival derives
/// nothing: the batch is in hand (`intake`), its entries are with the validator, and the store is
/// as it was. When the validator is done the reducer is handed the result, derives nothing again,
/// and the entries that passed are stored and reported to the host as before.
@MainActor @Test func aPeersSyncIsValidatedAwayFromTheReducer() async {
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    let entries = [stamped("one"), stamped("two"), stamped("bad", valid: false), stamped("three")]

    let inArrival = await counted { await resource(store, syncLinkA, entries.map(\.bytes)) }
    #expect(inArrival == 0, "no workblock is derived inside the reduce of the arrival action")
    #expect(gate.started.count == 1, "the batch is with the validator")
    #expect(gate.started.first?.items.map(\.entry) == entries.map(\.bytes))
    #expect(store.state.pn.store.count == 0, "nothing is stored until it is validated")
    #expect(h.stored.isEmpty)

    let inApply = await counted { await release(gate, store) }
    #expect(inApply == 0, "the reducer is handed a finished value")
    #expect(gate.workblocks == 4, "one workblock per entry, where the validator runs")
    let good = [entries[0].tid, entries[1].tid, entries[3].tid]
    #expect(store.state.pn.store.transientIds == good)
    #expect(h.stored == good, "the host is told to persist the three that passed")
    #expect(store.state.peering.peers[peerAHash]?.handled == Set(good))
    #expect(store.state.peering.peers[peerBHash]?.unhandled == Set(good))
    #expect(store.state.intake.isEmpty, "nothing stays in hand")
}

// MARK: - What a batch leaves, and what it costs

/// What a peer's sync carries, by what becomes of its entries.
enum IntakeMix: String, CaseIterable, Sendable {
    case allStored, allRefused, mixed, shortAndRepeated

    /// The workblocks one step derived for it, and one step still derives.
    var workblocks: Int {
        switch self {
        case .allStored, .allRefused, .shortAndRepeated: 3
        case .mixed: 4
        }
    }
}

private func sync(_ mix: IntakeMix) -> (held: [Stamped], entries: [Data]) {
    let a = stamped("a"), b = stamped("b"), c = stamped("c")
    switch mix {
    case .allStored:
        return ([], [a.bytes, b.bytes, c.bytes])
    case .allRefused:
        return ([], ["a", "b", "c"].map { stamped($0, valid: false).bytes })
    case .mixed:
        return ([], [a.bytes, stamped("b", valid: false).bytes, c.bytes, stamped("d", valid: false).bytes])
    case .shortAndRepeated:
        // Too short to carry a stamp (no workblock); b (one, stored); b again (none: an id just
        // admitted); a refused entry twice (one each: a refusal is not remembered); a, held and
        // byte-identical (none); a under an invalid stamp (none: a held id is skipped unjudged);
        // b under another valid stamp (none).
        let refused = stamped("c", valid: false).bytes
        return ([a], [Data(repeating: 0x33, count: 100), b.bytes, b.bytes, refused, refused, a.bytes,
                      stamped("a", valid: false).bytes, stamped("b", other: true).bytes])
    }
}

/// The cost guard, and the outcome family. A peer's sync, validated away from the reducer, leaves
/// the store `PropagationStore.ingest` leaves when it takes the same container in one step (the
/// same entries, times and order), tells the host the same, and derives the same number of
/// workblocks: one per entry judged, none of them in the reducer. `ingest` is the code the arrival
/// ran before and is unchanged.
@MainActor @Test(arguments: IntakeMix.allCases)
func aPeersSyncCostsAndStoresWhatOneStepDid(_ mix: IntakeMix) async {
    let (held, entries) = sync(mix)
    let initial = nodeState(holding: held)
    var twin = initial.pn.store
    let inOneStep = LXStamper.WorkblockCounter()
    let expected = LXStamper.$workblockCounter.withValue(inOneStep) {
        twin.ingest(container: container(entries), now: t0)
    }
    #expect(inOneStep.count == mix.workblocks, "what one step costs, as the fixture says")

    let gate = IntakeGate(), h = Harness()
    let store = makeStore(initial, h, validator: gate.validator)
    let inReducer = await counted {
        await resource(store, syncLinkA, entries)
        await release(gate, store)
    }
    #expect(inReducer == 0, "the reducer derives nothing")
    #expect(gate.workblocks == inOneStep.count, "the validator derives what one step derived, no more")
    #expect(store.state.pn.store == twin, "the same entries, with the same times, in the same order")
    #expect(h.stored == expected.added)
    #expect(h.purged == expected.evicted)
    let identicalHeld = held.filter { entries.contains($0.bytes) }.map(\.tid)
    #expect(handled(store, peerAHash) == Set(expected.added + identicalHeld), "the sender has handled what it sent")
    #expect(unhandled(store, peerBHash) == Set(expected.added), "the other peer is owed what is new")
    #expect(store.state.intake.isEmpty && gate.waiting == 0 && gate.started.count == 1)

    // Its report places every entry once and counts the workblocks it cost.
    #expect(h.reports.count == 1, "one report for the batch")
    if let report = h.reports.first {
        #expect(report.entries == entries.count && accounted(report) == entries.count, "every entry is placed once")
        #expect(report.validated == inOneStep.count && report.stored == expected.added.count)
        #expect(report.evicted == 0 && !report.rejected && report.source == peerAHash)
    }
}

/// Over the storage limit, the same: the oldest entries are evicted and reported, whether they
/// were held before (a limit of three entries) or came in this very batch (a limit of one).
@MainActor @Test(arguments: [3 * 192, 300])
func aSyncOverTheStorageLimitEvictsAsOneStepDid(_ limit: Int) async {
    let held = limit == 300 ? [stamped("a")] : [stamped("a"), stamped("b")]
    let batch = [stamped("c"), stamped("d"), stamped("e")]
    let initial = nodeState(limit: limit, holding: held)
    var twin = initial.pn.store
    let expected = twin.ingest(container: container(batch.map(\.bytes)), now: t0)
    #expect(Array(expected.evicted.prefix(held.count)) == held.map(\.tid), "the oldest go first")
    #expect((limit == 300) == (expected.added == [batch[2].tid]), "the small limit evicts the batch's own entries too")

    let gate = IntakeGate(), h = Harness()
    let store = makeStore(initial, h, validator: gate.validator)
    await resource(store, syncLinkA, batch.map(\.bytes))
    #expect(h.purged.isEmpty && store.state.pn.store.count == held.count, "nothing is evicted before the batch is stored")
    await release(gate, store)
    #expect(store.state.pn.store == twin)
    #expect(h.stored == expected.added)
    #expect(h.purged == expected.evicted, "the host deletes the evicted rows")
    #expect(handled(store, peerAHash) == Set(expected.added), "an evicted id is in no peer's set")
    #expect(unhandled(store, peerBHash) == Set(expected.added))
    #expect(gate.workblocks == 3)

    #expect(h.reports.count == 1)
    if let report = h.reports.first {
        #expect(report.stored == expected.added.count && report.evicted == expected.evicted.count)
        // An entry stored and evicted again by its own batch is in `evicted` and in no other count.
        let ownEvicted = expected.evicted.count - held.count
        #expect((limit == 300) == (ownEvicted == 2))
        #expect(report.entries == 3 && accounted(report) == 3 - ownEvicted && report.validated == 3)
    }
}

/// A sync of nothing but entries the store holds asks the validator for nothing and is done within
/// the arrival, as before: no workblock, nothing stored again, and the sender has handled them.
@MainActor @Test func aSyncOfEntriesAlreadyHeldIsAnsweredInTheArrival() async {
    let held = [stamped("a"), stamped("b"), stamped("c")]
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(holding: held), h, validator: gate.validator)
    let derived = await counted { await resource(store, syncLinkA, held.map(\.bytes)) }
    #expect(derived == 0)
    #expect(gate.started.isEmpty, "nothing to validate, so nothing is handed over")
    #expect(store.state.intake.isEmpty, "and nothing is in hand")
    #expect(handled(store, peerAHash) == Set(held.map(\.tid)))
    #expect(h.stored.isEmpty && store.state.pn.store.count == 3)
    #expect(h.reports == [.init(path: .resource, source: peerAHash, bytes: container(held.map(\.bytes)).count,
                                entries: 3, held: 3, acceptedCost: cost)],
            "reported all the same: three held, nothing validated")
}

/// The test default validates in place: the batch is whole when the arrival's `send` returns, so
/// every older suite sees what it saw, and the workblocks are derived within that `send`.
///
/// A plain `Store`, and nothing awaited between the send and the expectations: an effect that
/// needs a task of its own (the live validator) has not started by then, so this tells the two
/// apart where a `TestStore`'s awaited send would let either finish.
@MainActor @Test func inPlaceABatchIsWholeWithinTheArrivalsSend() async {
    let entries = [stamped("a"), stamped("b", valid: false), stamped("c")]
    let h = Harness()
    let store = plainStore(nodeState(), h)
    let workblocks = LXStamper.WorkblockCounter()
    LXStamper.$workblockCounter.withValue(workblocks) {
        _ = store.send(.client(.endpoint(.delegate(.resourceReceived(
            linkID: syncLinkA, data: container(entries.map(\.bytes)))))))
    }
    #expect(workblocks.count == 3)
    #expect(h.stored == [entries[0].tid, entries[2].tid])
    #expect(store.withState { $0.intake.isEmpty })
    #expect(h.reports.map(\.stored) == [2] && h.reports.map(\.validated) == [3], "and reported within it")
}

// MARK: - The other paths

/// A client's upload (a Resource on a link with no peer behind it) goes the same way: nothing until
/// it is validated, then stored and owed to every peer. A Resource is not proved here.
@MainActor @Test func aClientsUploadIsStoredAndGoesToEveryPeer() async {
    let entry = stamped("upload")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    let inArrival = await counted { await resource(store, clientLink, [entry.bytes]) }
    #expect(inArrival == 0 && gate.started.count == 1 && h.stored.isEmpty)
    await release(gate, store)
    #expect(h.stored == [entry.tid] && gate.workblocks == 1)
    #expect(unhandled(store, peerAHash) == [entry.tid] && unhandled(store, peerBHash) == [entry.tid])
    #expect(h.proofs.isEmpty && h.closes.isEmpty && h.errors.isEmpty)
    #expect(h.reports.map(\.path) == [.resource] && h.reports.map(\.source) == [nil], "reported as from no peer")
}

/// What the arrival refuses before looking at a stamp never reaches the validator, and costs no
/// workblock: with node mode off, on a link that does not end on the propagation destination, a
/// container that does not parse, and several entries on a link with no validated peering key
/// (that one is torn down, as before).
@MainActor @Test func whatIsRefusedAtTheDoorIsNeverInHand() async {
    let entries = [stamped("a").bytes, stamped("b").bytes]
    let elsewhere = Data(repeating: 0xE1, count: 16)
    var off = nodeState()
    off.nodeModeEnabled = false
    let arrivals: [(String, LXMFServiceNode.State, LXMFServiceNode.Action, [Data])] = [
        ("node mode off, a sync", off,
         .client(.endpoint(.delegate(.resourceReceived(linkID: syncLinkA, data: container(entries))))), []),
        ("node mode off, a packet", off,
         .client(.endpoint(.delegate(.linkDataReceived(linkID: clientLink, data: container([entries[0]]),
                                                       packetHash: Data(repeating: 1, count: 32))))), []),
        ("another destination's link", nodeState(),
         .client(.endpoint(.delegate(.resourceReceived(linkID: elsewhere, data: container([entries[0]]))))), []),
        ("a sync that does not parse", nodeState(),
         .client(.endpoint(.delegate(.resourceReceived(linkID: syncLinkA, data: Data([0xFF, 0x00]))))), []),
        ("a packet that does not parse", nodeState(),
         .client(.endpoint(.delegate(.linkDataReceived(linkID: clientLink, data: Data([0xFF, 0x00]),
                                                       packetHash: Data(repeating: 1, count: 32))))), []),
        ("several entries, no validated key", nodeState(),
         .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: container(entries))))), [clientLink]),
    ]
    for (name, state, action, closes) in arrivals {
        let gate = IntakeGate(), h = Harness()
        let store = makeStore(state, h, validator: gate.validator)
        let derived = await counted { await send(store, action) }
        #expect(derived == 0 && gate.started.isEmpty && store.state.intake.isEmpty, "\(name)")
        #expect(h.closes == closes && h.proofs.isEmpty && h.errors.isEmpty && h.stored.isEmpty, "\(name)")
    }
}

/// A client's packet is proved only once its entry is validated, and then stored and owed to every
/// peer. The cost: one workblock for the entry. Before, the packet path derived two (a pass over the
/// packet for the verdict, then the store's own).
@MainActor @Test func aPacketIsProvedOnlyOnceItsEntryIsValidated() async {
    let entry = stamped("packet")
    let hash = Data(repeating: 0x71, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    let inArrival = await counted { await packet(store, [entry.bytes], hash: hash) }
    #expect(inArrival == 0 && gate.started.count == 1)
    #expect(h.proofs.isEmpty, "no proof before the stamp is known to be valid")
    #expect(h.stored.isEmpty && store.state.pn.store.count == 0)

    let inApply = await counted { await release(gate, store) }
    #expect(inApply == 0)
    #expect(gate.workblocks == 1, "validated once")
    #expect(h.proofs == [hash], "proved, once")
    #expect(h.stored == [entry.tid])
    #expect(unhandled(store, peerAHash) == [entry.tid] && unhandled(store, peerBHash) == [entry.tid])
    #expect(h.errors.isEmpty && h.closes.isEmpty && store.state.intake.isEmpty)
    #expect(h.reports == [.init(path: .packet, bytes: container([entry.bytes]).count, entries: 1, validated: 1,
                                stored: 1, acceptedCost: cost)])
}

/// A packet whose stamp is invalid is answered with the error and a teardown of its link, once the
/// validator has said so; it is never proved and nothing of it is stored.
@MainActor @Test func aPacketWithAnInvalidStampIsAnsweredOnceItIsValidated() async {
    let entry = stamped("packet", valid: false)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await packet(store, [entry.bytes])
    #expect(h.errors.isEmpty && h.closes.isEmpty, "not judged yet")
    let inApply = await counted { await release(gate, store) }
    #expect(inApply == 0 && gate.workblocks == 1)
    #expect(h.errors == [invalidStampError])
    #expect(h.closes == [clientLink])
    #expect(h.proofs.isEmpty && h.stored.isEmpty && store.state.pn.store.count == 0)
    #expect(store.state.intake.isEmpty)
    #expect(h.reports == [.init(path: .packet, bytes: container([entry.bytes]).count, entries: 1, validated: 1,
                                underCost: .init(below8: 1, highest: entry.value), rejected: true, acceptedCost: cost)],
            "the report says what refused it, and what that stamp was worth")
}

/// A packet is all or nothing: one invalid stamp refuses it whole, valid entries included, and the
/// validator stops at the first refusal (two workblocks when the invalid entry is second, one when
/// it is first), as the pass over the packet did before.
@MainActor @Test func aPacketIsRefusedWholeWhenAnyEntryIsInvalid() async {
    let good = stamped("good"), bad = stamped("bad", valid: false)
    for (entries, workblocks) in [([good.bytes, bad.bytes], 2), ([bad.bytes, good.bytes], 1)] {
        let gate = IntakeGate(), h = Harness()
        let store = makeStore(nodeState(), h, validator: gate.validator)
        await packet(store, entries)
        await release(gate, store)
        #expect(gate.workblocks == workblocks)
        #expect(h.errors == [invalidStampError] && h.closes == [clientLink] && h.proofs.isEmpty)
        #expect(h.stored.isEmpty && store.state.pn.store.count == 0, "the valid entry is not stored either")
        // The valid entry is reported discarded when it was validated before the refusal, and not
        // looked at when it came behind it.
        #expect(h.reports == [.init(path: .packet, bytes: container(entries).count, entries: 2, validated: workblocks,
                                    underCost: .init(below8: 1, highest: bad.value),
                                    unjudged: workblocks == 1 ? 1 : 0, discarded: workblocks == 2 ? 1 : 0,
                                    rejected: true, acceptedCost: cost)])
    }
}

/// A replay of a packet whose entry is stored is proved within the arrival and costs no workblock,
/// as before: the store holding those very bytes is the verdict.
@MainActor @Test func aReplayedPacketIsProvedInTheArrival() async {
    let entry = stamped("packet")
    let first = Data(repeating: 0x71, count: 32), second = Data(repeating: 0x72, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await packet(store, [entry.bytes], hash: first)
    await release(gate, store)
    #expect(h.proofs == [first])

    let inReplay = await counted { await packet(store, [entry.bytes], hash: second) }
    #expect(inReplay == 0)
    #expect(h.proofs == [first, second], "proved at once")
    #expect(gate.started.count == 1 && gate.workblocks == 1, "the validator is not asked again")
    #expect(h.stored == [entry.tid] && store.state.intake.isEmpty)
    #expect(h.reports.map(\.stored) == [1, 0] && h.reports.map(\.held) == [0, 1], "the replay is reported as held")
    #expect(h.reports.map(\.validated) == [1, 0])
}

/// A packet carrying a stored message under ANOTHER stamp is not proved on the strength of the
/// stored one: that stamp is validated for its verdict alone (one workblock). Invalid, the packet
/// is answered with the error; valid, it is proved, and the store keeps the entry it had.
@MainActor @Test func aStoredMessageUnderAnotherStampIsJudgedForItsVerdictOnly() async {
    let held = stamped("x")
    for (other, valid) in [(stamped("x", valid: false), false), (stamped("x", other: true), true)] {
        #expect(other.tid == held.tid && other.bytes != held.bytes)
        let gate = IntakeGate(), h = Harness()
        let store = makeStore(nodeState(holding: [held]), h, validator: gate.validator)
        let hash = Data(repeating: 0x73, count: 32)
        await packet(store, [other.bytes], hash: hash)
        #expect(gate.started.first?.items == [.init(entry: other.bytes, wanted: false, decisive: true)])
        #expect(h.proofs.isEmpty && h.errors.isEmpty)
        await release(gate, store)
        #expect(gate.workblocks == 1)
        #expect(h.proofs == (valid ? [hash] : []))
        #expect(h.errors == (valid ? [] : [invalidStampError]))
        #expect(h.closes == (valid ? [] : [clientLink]))
        #expect(h.stored.isEmpty, "nothing is stored again")
        #expect(store.state.pn.store.entries(forTransientIds: [held.tid]).map(\.lxmfData) == [held.bytes])
        // Reported as held; and when its other stamp refused the packet, as that refusal too: the
        // one entry is in two counts (the exception `IntakeReport` states).
        #expect(h.reports == [.init(path: .packet, bytes: container([other.bytes]).count, entries: 1, held: 1,
                                    validated: 1,
                                    underCost: valid ? .init() : .init(below8: 1, highest: other.value),
                                    rejected: !valid, acceptedCost: cost)])
        #expect(h.reports.map(accounted) == [valid ? 1 : 2])
    }
}

// MARK: - A message for this device

/// A message for this device that a peer syncs here is shown once its stamp is validated, not
/// before; it is not stored, and the sender's handled set does not keep its id. Beside it, a
/// message for somebody else is stored as usual. A second copy of the container costs nothing and
/// shows nothing. One with an invalid stamp is not shown.
@MainActor @Test func aMessageForThisDeviceInASyncIsShownOnceItIsValidated() async throws {
    let ours = Identity()
    let mine = try await own(ours, "for this device"), foreign = stamped("foreign")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(ours), h, validator: gate.validator)

    let inArrival = await counted { await resource(store, syncLinkA, [mine.entry, foreign.bytes]) }
    #expect(inArrival == 0)
    #expect(gate.started.first?.items == [.init(entry: mine.entry, own: true), .init(entry: foreign.bytes)])
    #expect(h.delivered.isEmpty, "not shown before its stamp is validated")

    let inApply = await counted { await release(gate, store) }
    #expect(inApply == 0 && gate.workblocks == 2)
    #expect(h.delivered == [mine.content])
    #expect(store.state.pn.store.transientIds == [foreign.tid], "the one for this device is not stored")
    #expect(h.stored == [foreign.tid])
    #expect(handled(store, peerAHash) == [foreign.tid], "the id of the one never stored is not kept")
    #expect(unhandled(store, peerBHash) == [foreign.tid], "and it is not passed on")
    #expect(store.state.client.router.downloadedTransientIds.contains(mine.tid))

    let inReplay = await counted { await resource(store, syncLinkA, [mine.entry, foreign.bytes]) }
    #expect(inReplay == 0 && gate.started.count == 1, "a second copy asks for no validation")
    #expect(h.delivered == [mine.content], "and is not shown again")

    let other = try await own(ours, "with an invalid stamp")
    await resource(store, syncLinkA, [other.invalid])
    await release(gate, store)
    #expect(gate.workblocks == 3)
    #expect(h.delivered == [mine.content], "an invalid stamp is not shown")
    #expect(!store.state.client.router.downloadedTransientIds.contains(other.tid))
    #expect(store.state.intake.isEmpty)

    // The three batches as reported: shown now, known already, refused.
    #expect(h.reports.map(\.own) == [1, 1, 0])
    #expect(h.reports.map(\.stored) == [1, 0, 0] && h.reports.map(\.held) == [0, 1, 0])
    #expect(h.reports.map(\.validated) == [2, 0, 1] && h.reports.map(\.underCost.count) == [0, 0, 1])
    #expect(h.reports.map(accounted) == [2, 2, 1])
}

/// The same in a client's packet: shown and proved once validated, never stored; a replay is proved
/// within the arrival without a workblock and shown no second time; an invalid stamp is answered
/// with the error and not shown.
@MainActor @Test func aMessageForThisDeviceInAPacketIsShownAndProved() async throws {
    let ours = Identity()
    let mine = try await own(ours, "for this device")
    let first = Data(repeating: 0x71, count: 32), second = Data(repeating: 0x72, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(ours), h, validator: gate.validator)

    await packet(store, [mine.entry], hash: first)
    #expect(gate.started.first?.items == [.init(entry: mine.entry, own: true, decisive: true)])
    #expect(h.delivered.isEmpty && h.proofs.isEmpty)
    await release(gate, store)
    #expect(h.delivered == [mine.content] && h.proofs == [first] && gate.workblocks == 1)
    #expect(store.state.pn.store.count == 0 && h.stored.isEmpty)

    let inReplay = await counted { await packet(store, [mine.entry], hash: second) }
    #expect(inReplay == 0 && gate.started.count == 1)
    #expect(h.proofs == [first, second] && h.delivered == [mine.content])

    await packet(store, [mine.invalid], hash: Data(repeating: 0x73, count: 32))
    await release(gate, store)
    #expect(gate.workblocks == 2)
    #expect(h.errors == [invalidStampError] && h.closes == [clientLink])
    #expect(h.proofs == [first, second] && h.delivered == [mine.content])

    // As reported: shown now; known already; and the message already shown, under a stamp that
    // refused its packet, which is in `own` and in `underCost` both (the stated exception).
    #expect(h.reports.map(\.own) == [1, 1, 1] && h.reports.map(\.validated) == [1, 0, 1])
    #expect(h.reports.map(\.rejected) == [false, false, true] && h.reports.map(\.underCost.count) == [0, 0, 1])
    #expect(h.reports.map(accounted) == [1, 1, 2])
}

// MARK: - The gap

/// Two peers send overlapping syncs. The second waits while the first is validated (one batch at a
/// time), and when its turn comes the entries the first one stored are not validated again: four
/// distinct entries, four workblocks. Stores and peer sets end as they do when each sync is handled
/// in one step.
@MainActor @Test func aSecondPeersOverlappingSyncWaitsAndIsNotValidatedAgain() async {
    let e = (1...4).map { stamped("overlap \($0)") }
    let fromA = [e[0], e[1], e[2]].map(\.bytes), fromB = [e[1], e[2], e[3]].map(\.bytes)

    let inPlace = Harness()
    let oneStep = makeStore(nodeState(), inPlace)
    await resource(oneStep, syncLinkA, fromA)
    await resource(oneStep, syncLinkB, fromB)

    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await resource(store, syncLinkA, fromA)
    await resource(store, syncLinkB, fromB)
    #expect(gate.started.count == 1, "the second batch waits")
    #expect(store.state.intake.count == 2 && store.state.intake.batches.map(\.isValidating) == [true, false])

    await release(gate, store)
    #expect(h.stored == [e[0], e[1], e[2]].map(\.tid))
    #expect(gate.started.count == 2, "then it is started, against the store the first one left")
    #expect(gate.started.last?.items.map(\.entry) == [e[3].bytes], "only the entry not yet held is validated")
    await release(gate, store)

    #expect(gate.workblocks == 4, "an entry two peers sent is validated once")
    #expect(h.stored == e.map(\.tid) && h.stored == inPlace.stored)
    #expect(store.state.pn.store == oneStep.state.pn.store)
    for peer in [peerAHash, peerBHash] {
        #expect(handled(store, peer) == handled(oneStep, peer))
        #expect(unhandled(store, peer) == unhandled(oneStep, peer))
    }
    #expect(handled(store, peerBHash) == Set([e[1], e[2], e[3]].map(\.tid)), "B has handled what it sent")
    #expect(unhandled(store, peerBHash) == [e[0].tid] && unhandled(store, peerAHash) == [e[3].tid])
    #expect(store.state.intake.isEmpty)

    // One report per batch, each naming its peer; the second counts the shared entries as held,
    // and the two together count every workblock derived. Validated in place, the same counts.
    #expect(h.reports.map(\.source) == [peerAHash, peerBHash])
    #expect(h.reports.map(\.validated) == [3, 1] && h.reports.map(\.held) == [0, 2] && h.reports.map(\.stored) == [3, 1])
    #expect(h.reports.map(\.stillInHand) == [1, 0], "the first was applied with the second still waiting")
    #expect(h.reports.map(\.validated).reduce(0, +) == gate.workblocks)
    #expect(inPlace.reports.map(\.validated) == [3, 1] && inPlace.reports.map(\.held) == [0, 2])
}

@MainActor
private func offer(_ store: TestStoreOf<Recorded>, _ link: Data, key: Data, _ ids: [Data]) async {
    let request = MsgPack.encode(.array([.bin(key), .array(ids.map { .bin($0) })]))
    await send(store, .client(.endpoint(.delegate(.requestReceived(
        linkID: link, requestID: Data([0x0F]), pathHash: Crypto.truncatedHash(Data("/offer".utf8)), data: request)))))
}

/// A peer offers ids while entries with those ids are in hand, being validated or waiting: they
/// count as held and are not asked for a second time; an id this node has nowhere is still wanted.
/// A message for this device is never stored, so its id is answered as it always was (wanted).
///
/// Reference postpones the whole offer while it validates (`ERROR_THROTTLED`), an answer this node
/// does not send.
@MainActor @Test func anOfferOfEntriesInHandIsNotWantedAgain() async throws {
    let ours = Identity()
    let key = try #require(await LXStamper.generatePeeringKey(peeringId: ours.hash + peerB.hash, targetCost: 8))
    let validating = stamped("validating"), waiting = stamped("waiting"), nowhere = stamped("nowhere")
    let mine = try await own(ours, "for this device")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(ours), h, validator: gate.validator)
    await resource(store, syncLinkA, [validating.bytes, mine.entry])
    await packet(store, [waiting.bytes])
    #expect(store.state.intake.batches.map(\.isValidating) == [true, false])

    await offer(store, syncLinkB, key: key, [validating.tid, waiting.tid, nowhere.tid])
    #expect(h.responses.last == MsgPack.encode(.array([.bin(nowhere.tid)])), "only the one not in hand")
    await offer(store, syncLinkB, key: key, [validating.tid, waiting.tid])
    #expect(h.responses.last == MsgPack.encode(.bool(false)), "nothing wanted")
    await offer(store, syncLinkB, key: key, [mine.tid])
    #expect(h.responses.last == MsgPack.encode(.bool(true)), "one for this device is not counted as held")

    await release(gate, store)
    await release(gate, store)
    #expect(Set(h.stored) == [validating.tid, waiting.tid])
    await offer(store, syncLinkB, key: key, [validating.tid, waiting.tid, nowhere.tid])
    #expect(h.responses.last == MsgPack.encode(.array([.bin(nowhere.tid)])), "the same answer once they are stored")
    #expect(h.responses.count == 4)
}

/// What counting an entry in hand as held costs, pinned so it stays a decision: an id offered
/// while its entry is being validated is answered "not wanted", and when that entry is then
/// refused (this copy's stamp was invalid) the node holds nothing under the id, although the
/// offering peer was told it need not send its copy. Before the entry arrived, and after it is
/// refused, the same offer is answered "wanted".
@MainActor @Test func anEntryOfferedWhileInHandAndThenRefusedWasNotAskedFor() async throws {
    let ours = Identity()
    let key = try #require(await LXStamper.generatePeeringKey(peeringId: ours.hash + peerB.hash, targetCost: 8))
    let refused = stamped("refused", valid: false)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(ours), h, validator: gate.validator)
    await offer(store, syncLinkB, key: key, [refused.tid])
    #expect(h.responses.last == MsgPack.encode(.bool(true)), "before it arrives: wanted")
    await resource(store, syncLinkA, [refused.bytes])
    await offer(store, syncLinkB, key: key, [refused.tid])
    #expect(h.responses.last == MsgPack.encode(.bool(false)), "in hand: counted as held")
    await release(gate, store)
    #expect(store.state.pn.store.count == 0, "refused")
    await offer(store, syncLinkB, key: key, [refused.tid])
    #expect(h.responses.last == MsgPack.encode(.bool(true)), "after the refusal: wanted again")
}

/// An entry the store held when the batch was started (a byte-identical copy came with it) is
/// purged while the batch is validated. It does not come back as handled for the sender: nothing
/// would take the id out of that peer's set again.
@MainActor @Test func anEntryPurgedInTheGapDoesNotComeBackAsHandled() async {
    let held = stamped("held"), fresh = stamped("fresh")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(holding: [held]), h, validator: gate.validator)
    await resource(store, syncLinkA, [held.bytes, fresh.bytes])
    #expect(gate.started.first?.items.map(\.entry) == [fresh.bytes])

    await send(store, .pn(.messagesDelivered(transientIds: [held.tid])))
    #expect(h.purged == [held.tid] && store.state.pn.store.count == 0)

    await release(gate, store)
    #expect(store.state.pn.store.transientIds == [fresh.tid])
    #expect(handled(store, peerAHash) == [fresh.tid], "the purged id is not marked handled")
    #expect(unhandled(store, peerBHash) == [fresh.tid])
    #expect(h.reports.map(\.held) == [1] && h.reports.map(\.stored) == [1],
            "reported as held: it was, when the batch was started, and it was not validated")
}

/// An entry of the batch joins the store by another route while the batch is validated (a launch
/// putting back an entry it had persisted). The validated copy is not stored a second time and the
/// host is not told to persist it again; the sender has handled it, as it has any validated id.
@MainActor @Test func anEntryPutBackByALaunchInTheGapIsNotStoredTwice() async throws {
    let entry = stamped("put back"), fresh = stamped("fresh")
    let earlier = t0.addingTimeInterval(-3600)
    let persisted = try #require(PropagationStore.admit(lxmfData: entry.bytes, receivedAt: earlier, targetStampCost: cost))
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await resource(store, syncLinkA, [entry.bytes, fresh.bytes])
    #expect(gate.started.first?.items.count == 2)

    await send(store, .restoreBackfilled(PropagationStore.Restoration([persisted]), refused: []))
    #expect(store.state.pn.store.count == 1)

    await release(gate, store)
    #expect(store.state.pn.store.transientIds == [entry.tid, fresh.tid])
    #expect(store.state.pn.store.entries(forTransientIds: [entry.tid]).map(\.receivedAt) == [earlier],
            "the entry that was put back stays as it was")
    #expect(h.stored == [fresh.tid], "only the new one is persisted")
    #expect(handled(store, peerAHash) == [entry.tid, fresh.tid])
    #expect(unhandled(store, peerBHash) == [fresh.tid])
    #expect(h.reports.map(\.held) == [1] && h.reports.map(\.stored) == [1] && h.reports.map(\.validated) == [2],
            "reported as held by the time the batch was applied, though it was validated")
    #expect(h.reports.map(accounted) == [2])
}

/// Node mode goes off while a batch is in hand. The batch is still applied: the peer that sent it
/// was told the transfer arrived and has marked those entries handled, so dropping them here would
/// lose them. A packet in hand is stored and proved the same way. What arrives after the switch is
/// not taken, as before.
@MainActor @Test func aBatchInHandIsStillAppliedAfterNodeModeGoesOff() async {
    let synced = stamped("synced"), sent = stamped("sent"), late = stamped("late")
    let hash = Data(repeating: 0x71, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await resource(store, syncLinkA, [synced.bytes])
    await packet(store, [sent.bytes], hash: hash)

    await send(store, .setNodeMode(false))
    await resource(store, syncLinkA, [late.bytes])
    #expect(store.state.intake.count == 2, "what arrives after the switch is not taken in hand")

    await release(gate, store)
    await release(gate, store)
    #expect(h.stored == [synced.tid, sent.tid])
    #expect(h.proofs == [hash])
    #expect(store.state.pn.store.transientIds == [synced.tid, sent.tid])
    #expect(store.state.intake.isEmpty && gate.started.count == 2)
    #expect(h.reports.map(\.path) == [.resource, .packet], "the two in hand are reported, the late one is not")
}

/// A client's link closes while its packet is validated. The entry is still stored and passed on
/// (the node has it); the proof is handed to the endpoint, which has no such link any more.
@MainActor @Test func aPacketWhoseLinkClosesInTheGapIsStillStored() async {
    let entry = stamped("packet")
    let hash = Data(repeating: 0x71, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await packet(store, [entry.bytes], hash: hash)
    #expect(gate.started.count == 1 && h.stored.isEmpty && h.proofs.isEmpty, "in hand")
    await send(store, .client(.endpoint(.delegate(.linkClosed(linkID: clientLink, reason: .initiatorClosed)))))
    #expect(store.state.intake.count == 1, "the close does not take it out of hand")
    await release(gate, store)
    #expect(h.stored == [entry.tid])
    #expect(unhandled(store, peerAHash) == [entry.tid] && unhandled(store, peerBHash) == [entry.tid])
    #expect(h.proofs == [hash], "the proof is still handed to the endpoint")
    #expect(store.state.intake.isEmpty && h.errors.isEmpty)
    #expect(h.reports.map(\.stored) == [1])
}

/// Each stored entry keeps the time its container ARRIVED, however long the validation took, and
/// batches are applied in the order they arrived, so the store's oldest-first order (what an
/// eviction follows) is the order of arrival.
@MainActor @Test func anEntryKeepsTheTimeItsContainerArrived() async {
    let first = stamped("first"), second = stamped("second")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await resource(store, syncLinkA, [first.bytes])
    h.now.setValue(t0.addingTimeInterval(5))
    await packet(store, [second.bytes])
    h.now.setValue(t0.addingTimeInterval(600))
    #expect(h.stored.isEmpty && gate.started.count == 1, "one is being validated, the other waits")
    await release(gate, store)
    h.now.setValue(t0.addingTimeInterval(1200))
    await release(gate, store)
    #expect(h.stored == [first.tid, second.tid])
    #expect(store.state.pn.store.entries(forTransientIds: [first.tid, second.tid]).map(\.receivedAt)
            == [t0, t0.addingTimeInterval(5)])
    #expect(store.state.pn.store.transientIds == [first.tid, second.tid])

    // The reports time both parts: the first batch was started as it arrived and applied 600 s
    // later with the second still in hand; the second waited 595 s for it, then took 600 s itself.
    #expect(h.reports.map(\.waited) == [0, 595] && h.reports.map(\.validating) == [600, 600])
    #expect(h.reports.map(\.stillInHand) == [1, 0])
}

/// A result nobody is waiting for changes nothing: one for a batch that is not the one being
/// validated, one for a batch that does not exist, and a second one for a batch already applied.
/// A result with the wrong number of outcomes costs its own batch (nothing of it is stored) and
/// not the batches behind it; the real result arriving afterwards is one of the late ones.
@MainActor @Test func aResultNobodyIsWaitingForChangesNothing() async throws {
    let a = stamped("a"), b = stamped("b"), c = stamped("c")
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(), h, validator: gate.validator)
    await resource(store, syncLinkA, [a.bytes])
    await resource(store, syncLinkB, [b.bytes])
    await resource(store, clientLink, [c.bytes])
    let forA = PropagationIntake.make(try #require(gate.started.first))
    let ids = store.state.intake.batches.map(\.id)
    try #require(ids.count == 3)

    let stray = await counted {
        await send(store, .intakeValidated(batch: ids[1], forA))
        await send(store, .intakeValidated(batch: 9_999, forA))
    }
    #expect(stray == 0 && store.state.intake.count == 3 && h.stored.isEmpty, "not the batch being validated")

    await release(gate, store)
    #expect(h.stored == [a.tid] && gate.started.count == 2)
    await send(store, .intakeValidated(batch: ids[0], forA))
    #expect(h.stored == [a.tid] && store.state.intake.count == 2, "a second result for an applied batch")

    await send(store, .intakeValidated(batch: ids[1], PropagationIntake.Result(outcomes: [], rejected: false)))
    #expect(h.stored == [a.tid], "a result that does not fit its batch stores nothing of it")
    #expect(store.state.intake.count == 1 && gate.started.count == 3, "and the batch behind it is started")

    await release(gate, store)
    #expect(h.stored == [a.tid], "the real result for the dropped batch comes late and is ignored")
    await release(gate, store)
    #expect(h.stored == [a.tid, c.tid])
    #expect(store.state.intake.isEmpty && gate.waiting == 0)
    #expect(h.reports.map(\.source) == [peerAHash, nil],
            "each applied batch is reported once; the dropped one (from the other peer) and the stray results are not")
}

// MARK: - Cost 0, and live

/// At cost 0 nothing is validated: the batch still goes round by the validator (admitting an entry
/// is a hash each), and no workblock is derived anywhere. A packet is proved once it is applied.
@MainActor @Test func atCostZeroNoWorkblockIsDerivedAnywhere() async {
    let entries = [stamped("a"), stamped("b", valid: false), stamped("c")], sent = stamped("d", valid: false)
    // Too short to name a destination: the one thing refused at cost 0.
    let synced = entries.map(\.bytes) + [Data(repeating: 0x33, count: 10)]
    let hash = Data(repeating: 0x71, count: 32)
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(cost: 0), h, validator: gate.validator)
    let inReducer = await counted {
        await resource(store, syncLinkA, synced)
        #expect(h.stored.isEmpty && gate.started.count == 1, "in hand until the validator answers")
        await release(gate, store)
        await packet(store, [sent.bytes], hash: hash)
        #expect(h.proofs.isEmpty)
        #expect(gate.started.count == 2)
        await release(gate, store)
    }
    #expect(inReducer == 0 && gate.workblocks == 0)
    #expect(h.stored.count == 4 && h.proofs == [hash] && h.errors.isEmpty)
    #expect(store.state.intake.isEmpty)
    #expect(h.reports == [
        .init(path: .resource, source: peerAHash, bytes: container(synced).count, entries: 4, stored: 3, tooShort: 1),
        .init(path: .packet, bytes: container([sent.bytes]).count, entries: 1, stored: 1),
    ], "reported with nothing validated and an accepted cost of 0")
}

/// Live, the validation is not part of the arrival: none of it has run when the action returns, it
/// runs once in the effect's own task, and the entries are stored after it.
///
/// Which THREAD ran it is not asserted here. A `TestStore` anywhere in the test process turns on
/// the main serial executor (`uncheckedUseMainSerialExecutor`), which sends every job, `@concurrent`
/// ones included, to the main thread, and tests run in parallel in one process. The thread is
/// checked where no test hook exists: the lane's Release bench binds the same counter around a
/// live node and reports `onMainThread`.
@MainActor @Test func liveTheValidationIsNotPartOfTheArrival() async {
    let entries = [stamped("a"), stamped("b", valid: false), stamped("c")]
    let h = Harness()
    let store = plainStore(nodeState(), h, validator: .offMain)
    let batches = PropagationIntake.Counter(), workblocks = LXStamper.WorkblockCounter()
    PropagationIntake.$counter.withValue(batches) {
        LXStamper.$workblockCounter.withValue(workblocks) {
            _ = store.send(.client(.endpoint(.delegate(.resourceReceived(
                linkID: syncLinkA, data: container(entries.map(\.bytes)))))))
        }
    }
    #expect(batches.count == 0 && workblocks.count == 0, "nothing was validated inside the action")
    #expect(h.stored.isEmpty && store.withState { $0.intake.count } == 1)
    let stored = await eventually { h.stored.count == 2 }
    #expect(stored, "the entries are stored once the other thread is done")
    #expect(batches.count == 1 && workblocks.count == 3, "validated once, after the action returned")
    #expect(h.stored == [entries[0].tid, entries[2].tid])
    #expect(store.withState { $0.intake.isEmpty })
    let reported = await eventually { h.reports.count == 1 }
    #expect(reported && h.reports.map(\.validated) == [3] && h.reports.map(\.stored) == [2], "and reported")
}

// MARK: - The report

/// The regression for the report. A propagation node validated a peer's sync of some 19,000 entries
/// and stored 348 of them, and nothing said what became of the others: a refused entry leaves no
/// trace. Now the host is told once per batch, when it is applied, what became of every entry: here
/// one of each kind in one sync (too short, new, the same id again, under the cost twice, held and
/// byte-identical, held under another stamp, for this device, for this device under an invalid
/// stamp), with what the refused stamps were worth, what the batch cost and how long it took.
/// Counting costs no workblock.
@MainActor @Test func aBatchIsReportedOnceWithWhatBecameOfEveryEntry() async throws {
    let ours = Identity()
    let a = stamped("a"), b = stamped("b"), c = stamped("c", valid: false)
    let mine = try await own(ours, "for this device"), other = try await own(ours, "with an invalid stamp")
    guard case let .underCost(otherValue) = LXStamper.assessPnStamp(transientData: other.invalid, targetCost: cost) else {
        Issue.record("the fixture's stamp is under the cost")
        return
    }
    let entries = [Data(repeating: 0x33, count: 100), b.bytes, b.bytes, c.bytes, c.bytes, a.bytes,
                   stamped("a", valid: false).bytes, mine.entry, other.invalid]
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(ours, holding: [a]), h, validator: gate.validator)

    await resource(store, syncLinkA, entries)
    #expect(h.reports.isEmpty, "nothing is reported before the batch is applied")
    h.now.setValue(t0.addingTimeInterval(7))
    let inApply = await counted { await release(gate, store) }

    let expected = LXMFServiceNode.IntakeReport(
        path: .resource, source: peerAHash, bytes: container(entries).count, entries: 9, held: 2, own: 1,
        validated: 5, stored: 1, evicted: 0, tooShort: 1,
        underCost: .init(atLeast13: 0, from8To13: 0, below8: 3, highest: max(c.value, otherValue)),
        repeated: 1, unjudged: 0, discarded: 0, rejected: false, acceptedCost: cost,
        waited: 0, validating: 7, stillInHand: 0)
    #expect(h.reports == [expected], "once, with every count")
    #expect(expected.refused == 4 && accounted(expected) == 9, "four refused, and every entry placed once")
    #expect(gate.workblocks == expected.validated && inApply == 0, "the count is the validator's; counting costs none")
    #expect(h.stored == [b.tid] && h.delivered == [mine.content], "and the batch did what the counts say")
}

/// What is refused before it is taken in hand has no report: with node mode off, on a link that
/// does not end on the propagation destination, and a container that does not parse (a sync, a
/// packet). The batch that IS taken in hand afterwards has one.
@MainActor @Test func onlyABatchTakenInHandIsReported() async {
    let entry = stamped("a")
    var off = nodeState()
    off.nodeModeEnabled = false
    let quiet = Harness()
    let offStore = makeStore(off, quiet)
    await resource(offStore, syncLinkA, [entry.bytes])
    await packet(offStore, [entry.bytes])
    #expect(quiet.reports.isEmpty && quiet.stored.isEmpty, "node mode off: not taken, not reported")

    let h = Harness()
    let store = makeStore(nodeState(), h)
    await send(store, .client(.endpoint(.delegate(.resourceReceived(
        linkID: Data(repeating: 0xE1, count: 16), data: container([entry.bytes]))))))
    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: syncLinkA, data: Data([0xFF, 0x00]))))))
    await send(store, .client(.endpoint(.delegate(.linkDataReceived(linkID: clientLink, data: Data([0xFF, 0x00]),
                                                                    packetHash: Data(repeating: 1, count: 32))))))
    #expect(h.reports.isEmpty && h.stored.isEmpty, "refused at the door: nothing to report")
    await resource(store, syncLinkA, [entry.bytes])
    #expect(h.reports.map(\.entries) == [1] && h.reports.map(\.stored) == [1], "the one taken in hand is reported")
}

/// An entry whose stamp is worth at least `low` and less than `high` at the PN workblock, found by
/// counting up from zero. Made once per process; a value of 13 or more is some 8,000 hashes of the
/// workblock away.
private func worth(_ label: String, atLeast low: Double, under high: Double) -> Stamped {
    let key = "\(label)|worth \(low)..<\(high)"
    if let made = fixtures.value[key] { return made }
    var core = Data(repeating: 0xD7, count: 16) + Data(label.utf8)
    core += Data(repeating: 0x5E, count: max(0, 160 - core.count))
    let tid = LXMFPropagation.transientId(lxmfData: core)
    let workblock = LXStamper.stampWorkblock(material: tid, expandRounds: LXStamper.workblockExpandRoundsPN)
    var n: UInt64 = 0
    while true {
        var stamp = Data(repeating: 0, count: LXStamper.stampSize - 8)
        withUnsafeBytes(of: n.bigEndian) { stamp.append(contentsOf: $0) }
        n += 1
        let value = LXStamper.stampValue(workblock: workblock, stamp: stamp)
        guard value >= low, value < high else { continue }
        let made = Stamped(bytes: core + stamp, tid: tid, value: value)
        fixtures.withValue { $0[key] = made }
        return made
    }
}

/// The owner's node, at its settings: it accepts stamps worth 16 and allows no flexibility, and a
/// peer syncs it entries stamped for less. Each is validated and refused, and the report sorts them
/// by what they were worth: 13 or more (what a node at reference's default flexibility of 3 takes),
/// 8 to 13, less than 8, and the highest. The same sync at flexibility 3: the one worth 13 or more
/// is stored, and the report says the node accepted at 13.
@MainActor @Test(arguments: [0.0, 3.0])
func refusedStampsAreCountedByWhatTheyAreWorth(_ flexibility: Double) async {
    let nearly = worth("nearly", atLeast: 13, under: 16), some = worth("some", atLeast: 8, under: 13)
    let none = worth("none", atLeast: 0, under: 8)
    let entries = [none, nearly, some].map(\.bytes)
    let lenient = flexibility >= 3
    let gate = IntakeGate(), h = Harness()
    let store = makeStore(nodeState(cost: 16, flexibility: flexibility), h, validator: gate.validator)
    await resource(store, syncLinkA, entries)
    await release(gate, store)

    #expect(h.reports == [.init(
        path: .resource, source: peerAHash, bytes: container(entries).count, entries: 3, validated: 3,
        stored: lenient ? 1 : 0,
        underCost: .init(atLeast13: lenient ? 0 : 1, from8To13: 1, below8: 1, highest: lenient ? some.value : nearly.value),
        acceptedCost: 16 - flexibility)])
    #expect(h.stored == (lenient ? [nearly.tid] : []), "what is stored is what the store's own rule takes")
    #expect(gate.workblocks == 3, "each was validated, stored or not")
}

/// The bands, on both sides of each edge: 13 and 8 belong to the band above them, the grid step
/// below each to the band below. The highest is the highest noted, in any order, and nil only
/// when nothing was noted.
@Test func refusedValuesFallIntoTheirBands() {
    typealias UnderCost = LXMFServiceNode.IntakeReport.UnderCost
    let step = 1.0 / 256
    var one = UnderCost()
    #expect(one.count == 0 && one.highest == nil)
    one.note(0)
    #expect(one == UnderCost(below8: 1, highest: 0), "a stamp worth nothing is the highest of one")

    var all = UnderCost()
    for value in [8 - step, 16 - step, 13, 13 - step, 8, 0] { all.note(value) }
    #expect(all == UnderCost(atLeast13: 2, from8To13: 2, below8: 2, highest: 16 - step))
    #expect(all.count == 6)
}

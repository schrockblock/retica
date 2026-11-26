import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport

/// Decide after the load. Wraps `LXMFNode`'s reducer: an action whose decision reads a destination's
/// rows (`LXMFNode.loadDependencies`) runs only once those rows are in state.
///
/// In normal mode (and during the full-table load) a destination's rows are in state only once it is
/// in the working set and its load has returned (`Transport.State.rowsLoaded(for:)`). Deciding before
/// that would send to a stored contact without its ratchet or stamp cost, wait on a network path
/// request for a path the store holds, and show a stored contact's message as unverified. So such an
/// action is held in `LXMFNode.State.heldForLoad`, the destination is joined to the working set
/// (which loads it by key), and when the load lands the held actions run through the node, in order,
/// inside the reduce of that `.destinationsLoaded`, after the node has applied the loaded rows.
///
/// - A queue that exists takes every later action for its destination, so order is kept.
/// - A propagation-node change that is held counts as made (`LXMFNode.pendingPropagationNode`): a
///   sync or propagated send after it is queued behind it and waits for the new node's rows, and
///   when the change is released the router takes it before the work behind it runs.
/// - In full-table mode with no load running every destination's rows are loaded: nothing is held.
/// - At most `LXMFNode.heldInboundLimit` inbound messages are held; one more goes to the node at
///   once, as it would without the gate. Nothing is dropped. Such a message can overtake its own
///   sender's held ones, and is delivered unvalidated when that sender is unknown to state.
/// - The sender of an inbound message joins the working set (and stays in it for the session)
///   whether or not the message proves to be from them: the source hash is read before any
///   signature is checked, so a forged source joins too. The cost is one row load per forged
///   sender; the set is not shrunk during a session.
/// - A held path request is dropped when the load brought a usable path (`reachableLearned`): the
///   destination needs no network request.
/// - `.cancelOutbound` for a held send removes the send and reports the cancel at once (`cancelHeld`).
///   `.cancelDeliveryStamps` is not gated: a held send is not searching yet, and runs after the
///   load as a send made after the cancel-all would.
/// - A removal from the working set that crosses an in-flight load loses: the load re-adds the
///   destination and releases its queue.
///
/// The node never sees a held action until it is released; a parent sees it once, when it is sent.
struct LoadGate<Base: Reducer<LXMFNode.State, LXMFNode.Action>>: Reducer {
    let base: Base

    init(@ReducerBuilder<LXMFNode.State, LXMFNode.Action> _ base: () -> Base) {
        self.base = base()
    }

    func reduce(into state: inout LXMFNode.State, action: LXMFNode.Action) -> Effect<LXMFNode.Action> {
        if case let .endpoint(.transport(.destinationsLoaded(requested, _))) = action {
            return release(&state, loaded: action, requested: requested)
        }
        if case let .cancelOutbound(messageHash) = action, !state.heldForLoad.isEmpty {
            return cancelHeld(&state, messageHash: messageHash, cancel: action)
        }
        // An action that reads two destinations (a propagated send: recipient and node) joins the
        // first one with a queue, so it keeps its place behind earlier work for it (a held node
        // change above all), else the first not loaded. Released, it passes through the gate again
        // (`release`), so it waits there for the other one if that is still unloaded.
        let dependencies = LXMFNode.loadDependencies(of: action, in: state)
        guard let hash = dependencies.first(where: { state.heldForLoad[$0] != nil })
                ?? dependencies.first(where: { !state.endpoint.transport.rowsLoaded(for: $0) })
        else {
            return base.reduce(into: &state, action: action)
        }
        let queued = state.heldForLoad[hash] != nil
        if Self.isInbound(action), Self.heldInboundCount(state) >= LXMFNode.heldInboundLimit {
            return base.reduce(into: &state, action: action)
        }
        var held = state.heldForLoad
        held[hash, default: []].append(action)
        state.heldForLoad = held
        guard !queued else { return .none }
        // A new queue: join the destination to the working set, which loads it by key (in normal
        // mode, and during the full-table load, whose pages would come too late).
        return base.reduce(into: &state, action: .endpoint(.transport(.addToWorkingSet([hash]))))
    }

    /// `.cancelOutbound` for a message whose send is held: the held send is taken out of its queue,
    /// so it never runs, and the cancel is reported now, once.
    ///
    /// Not by queueing the cancel behind the send. Both would then run in the release's one reduce,
    /// and the cancel's `.cancel(id:)` acts when it is built (86ee622), before the stamp search the
    /// replayed send starts has registered its id: the search would run on to its end, minutes of
    /// CPU at a high cost, for a message already reported cancelled.
    ///
    /// The cancel still runs through the node as today (the router remembers the hash as
    /// cancelled, which a later re-send clears). The node and its router report `.deliveryCancelled`
    /// themselves when they hold anything for the message (an earlier attempt of the same message),
    /// and say nothing for one whose outcome is already in (`LXMFNode.cancelIsReported`). Otherwise
    /// nothing below the gate knows the message, so the gate reports it.
    ///
    /// Only `.sendMessage` and `.router(.send)` are matched: `.send` and `.sendViaPropagation` build
    /// their message, and so its hash, only when they run, so no caller holds that hash while they
    /// are held. Their queue stays (perhaps empty) until its load lands, so later actions for the
    /// destination keep their order.
    private func cancelHeld(_ state: inout LXMFNode.State, messageHash: Data,
                            cancel: LXMFNode.Action) -> Effect<LXMFNode.Action> {
        var held = state.heldForLoad
        var found = false
        for (destination, queue) in held where queue.contains(where: { Self.heldMessageHash($0) == messageHash }) {
            held[destination] = queue.filter { Self.heldMessageHash($0) != messageHash }
            found = true
        }
        guard found else { return base.reduce(into: &state, action: cancel) }
        state.heldForLoad = held
        let reportedBelow = LXMFNode.cancelIsReported(state, messageHash: messageHash)
        let cancelled = base.reduce(into: &state, action: cancel)
        guard !reportedBelow else { return cancelled }
        return .merge(cancelled, .send(.delegate(.deliveryCancelled(messageHash: messageHash))))
    }

    /// The message a held send carries, when its hash is known before it runs.
    private static func heldMessageHash(_ action: LXMFNode.Action) -> Data? {
        switch action {
        case let .sendMessage(message, _): return message.hash
        case let .router(.send(message, _)): return message.hash
        default: return nil
        }
    }

    /// The load lands: the node applies it first, then each answered queue runs through the node, in
    /// hash byte order and in order within a queue, with every effect merged.
    private func release(_ state: inout LXMFNode.State, loaded: LXMFNode.Action,
                         requested: Set<Data>) -> Effect<LXMFNode.Action> {
        let applied = base.reduce(into: &state, action: loaded)
        guard !state.heldForLoad.isEmpty else { return applied }
        var effects = [applied]
        for hash in requested.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            guard state.heldForLoad[hash] != nil else { continue }
            var held = state.heldForLoad
            let queue = held.removeValue(forKey: hash) ?? []
            state.heldForLoad = held
            for action in queue {
                if Self.isPathRequest(action), state.endpoint.transport.reachableLearned(hash) != nil { continue }
                // Through the gate again: an action reading a second destination still unloaded
                // (a propagated send's node) waits for it now.
                effects.append(reduce(into: &state, action: action))
                // The node change reaches the router through an effect, after this reduce, but the
                // work released after it here (a propagated send) reads the router's node now: the
                // router takes the change at once. The effect's copy then finds it made (a no-op).
                if case let .setPropagationNode(node) = action {
                    effects.append(base.reduce(into: &state, action: .router(.setOutboundPropagationNode(node))))
                }
            }
        }
        return .merge(effects)
    }

    private static func isInbound(_ action: LXMFNode.Action) -> Bool {
        if case .router(.received) = action { return true }
        return false
    }

    private static func heldInboundCount(_ state: LXMFNode.State) -> Int {
        state.heldForLoad.values.reduce(0) { count, queue in count + queue.filter(isInbound).count }
    }

    /// Any of the four forms of a path request the gate holds.
    private static func isPathRequest(_ action: LXMFNode.Action) -> Bool {
        switch action {
        case .endpoint(.requestPath), .endpoint(.requestPathOn),
             .endpoint(.transport(.requestPath)), .endpoint(.transport(.requestPathOn)):
            return true
        default:
            return false
        }
    }
}

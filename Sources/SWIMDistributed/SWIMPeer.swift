//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Cluster Membership open source project
//
// Copyright (c) 2020-2026 Apple Inc. and the Swift Cluster Membership project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Cluster Membership project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import ClusterMembership
import Distributed
import Logging
import SWIMCore

/// Maps a SWIM network `Address` (or `NodeID`) to a concrete `DistributedActorSystem.ActorID`
/// without requiring prior cluster membership (avoids the bootstrap chicken-and-egg problem)
public protocol SWIMPeerAddressMapper<ActorID>: Sendable {
    associatedtype ActorID: Sendable & Hashable & Codable

    /// Derive the well-known `SWIMPeer` `ActorID` residing at `address`
    func actorID(for address: SWIMCore.Address) throws -> ActorID
}

/// Resolvable `@oneway` distributed protocol modeling the four SWIM + Lifeguard wire datagrams
///
/// SE-0575 (`@oneway` + `nowait`):
/// - Every SWIM message is fire-and-forget (`Void`, non-throwing) correlated by `sequenceNumber`
/// - Calling `try nowait peer.ping(...)` invokes `DistributedOnewayActorSystem.remoteCallOneway`
///   synchronously in FIFO order without allocating a `Task` or waiting for a network reply
@available(SwiftStdlib 6.5, *)
@Resolvable
public protocol SWIMPeerProtocol: DistributedActor
where ActorSystem: DistributedOnewayActorSystem<any Codable> {

    /// SWIM 3.1: direct failure-detection probe
    @oneway
    distributed func ping(_ message: SWIMCore.Ping)

    /// SWIM 3.1 / Lifeguard IV.A: indirect failure-detection probe request
    @oneway
    distributed func pingRequest(_ message: SWIMCore.PingRequest)

    /// SWIM 3.1: direct or relayed probe acknowledgement
    @oneway
    distributed func ack(_ message: SWIMCore.Ack)

    /// Lifeguard IV.A: negative acknowledgement from an intermediary whose ping timed out
    @oneway
    distributed func nack(_ message: SWIMCore.Nack)
}

/// Generic `distributed actor` shell wrapping the pure `SWIMCore.StateMachine` over any
/// `DistributedOnewayActorSystem<any Codable>`
///
/// Design highlights enabled by SE-0575:
/// - Zero `Task { await ... }` wrappers for actor calls: outbound messages use `try nowait`,
///   and local timer deliveries use `nowait self.onTimerFired(id)`
/// - Every incoming `@oneway` handler runs synchronously in one reentrancy-free actor turn
/// - No `pendingPings` continuation dictionary and no `TaskGroup` races; all probe/relay/suspicion
///   state lives inside the deterministic `SWIMCore.StateMachine`
@available(SwiftStdlib 6.5, *)
public distributed actor SWIMPeer<
    ActorSystem: DistributedOnewayActorSystem<any Codable>,
    AddressMapper: SWIMPeerAddressMapper<ActorSystem.ActorID>
>: SWIMPeerProtocol {

    private var stateMachine: SWIMCore.StateMachine
    private let addressMapper: AddressMapper
    private var resolvedPeers: [SWIMCore.Address: any SWIMPeerProtocol<ActorSystem>] = [:]
    private var timers: [SWIMCore.TimerID: (generation: UInt64, task: Task<Void, Never>)] = [:]
    private var nextTimerGeneration: UInt64 = 1
    private let clockOrigin: ContinuousClock.Instant = .now
    private let log: Logger
    private let eventsContinuation: AsyncStream<SWIMCore.MemberStatusChangedEvent>.Continuation

    /// Stream of membership status change events emitted by this SWIM peer
    public nonisolated let membershipEvents: AsyncStream<SWIMCore.MemberStatusChangedEvent>

    public init(
        myself: SWIMCore.NodeID,
        configuration: SWIMCore.Configuration = .init(),
        addressMapper: AddressMapper,
        actorSystem: ActorSystem,
        logger: Logger = Logger(label: "swim.distributed")
    ) {
        self.actorSystem = actorSystem
        self.stateMachine = SWIMCore.StateMachine(myself: myself, configuration: configuration)
        self.addressMapper = addressMapper
        self.log = logger
        let (stream, continuation) = AsyncStream<SWIMCore.MemberStatusChangedEvent>.makeStream()
        self.membershipEvents = stream
        self.eventsContinuation = continuation
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Local control API (callable via `await` or local `nowait` without `Task {}`)

    public func start() {
        self.step(.start)
    }

    public func monitor(_ address: SWIMCore.Address) {
        self.step(.monitor(address))
    }

    public func confirmDead(_ node: SWIMCore.NodeID) {
        self.step(.confirmDead(node))
    }

    public func shutdown() {
        self.step(.shutdown)
        self.cleanupAllTimers()
        self.resolvedPeers.removeAll()
        self.eventsContinuation.finish()
    }

    public func members() -> [SWIMCore.Member] {
        self.stateMachine.members
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Incoming SE-0575 @oneway distributed handlers (synchronous, reentrancy-free)

    @oneway
    public distributed func ping(_ message: SWIMCore.Ping) {
        self.log.trace(
            "[swim] <<< ping",
            metadata: [
                "swim/from": "\(message.from)",
                "swim/seq": "\(message.sequenceNumber)",
                "swim/gossip/count": "\(message.gossip.count)",
            ]
        )
        self.step(.received(.ping(message)))
    }

    @oneway
    public distributed func pingRequest(_ message: SWIMCore.PingRequest) {
        self.log.trace(
            "[swim] <<< pingRequest",
            metadata: [
                "swim/from": "\(message.from)",
                "swim/target": "\(message.target)",
                "swim/seq": "\(message.sequenceNumber)",
                "swim/budgetNs": "\(message.budgetNanoseconds)",
            ]
        )
        self.step(.received(.pingRequest(message)))
    }

    @oneway
    public distributed func ack(_ message: SWIMCore.Ack) {
        self.log.trace(
            "[swim] <<< ack",
            metadata: [
                "swim/from": "\(message.from)",
                "swim/target": "\(message.target)",
                "swim/via": "\(message.via.map(String.init(describing:)) ?? "direct")",
                "swim/incarnation": "\(message.incarnation)",
                "swim/seq": "\(message.sequenceNumber)",
            ]
        )
        self.step(.received(.ack(message)))
    }

    @oneway
    public distributed func nack(_ message: SWIMCore.Nack) {
        self.log.trace(
            "[swim] <<< nack",
            metadata: [
                "swim/from": "\(message.from)",
                "swim/target": "\(message.target)",
                "swim/seq": "\(message.sequenceNumber)",
            ]
        )
        self.step(.received(.nack(message)))
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Synchronous effect interpreter

    private func onTimerFired(_ id: SWIMCore.TimerID, generation: UInt64) {
        // Ignore stale timer callbacks that raced with a re-arm or cancellation
        guard self.timers[id]?.generation == generation else { return }
        self.timers.removeValue(forKey: id)
        self.step(.timerFired(id))
    }

    private func step(_ input: SWIMCore.Input) {
        let now = self.currentInstant()
        let effects = self.stateMachine.handle(input, now: now)
        for effect in effects {
            self.interpret(effect)
        }
    }

    private func interpret(_ effect: SWIMCore.Effect) {
        switch effect {
        case .send(let message, to: let destination):
            do {
                let peer = try self.peer(at: destination.address)
                // SE-0575: synchronous fire-and-forget `try nowait` invokes `remoteCallOneway` directly,
                // preserving FIFO order with zero `Task` allocation and zero reply round-trip
                switch message {
                case .ping(let ping):
                    try nowait peer.ping(ping)
                case .pingRequest(let req):
                    try nowait peer.pingRequest(req)
                case .ack(let ack):
                    try nowait peer.ack(ack)
                case .nack(let nack):
                    try nowait peer.nack(nack)
                }
            } catch {
                // Local encoding or transport hand-off error is treated as a dropped datagram;
                // SWIMCore's own probe timers handle failure detection uniformly
                self.log.debug(
                    "[swim] oneway send hand-off failed (treating as dropped datagram)",
                    metadata: ["swim/destination": "\(destination)", "error": "\(error)"]
                )
            }

        case .schedule(let id, after: let delay):
            self.timers[id]?.task.cancel()
            let generation = self.nextTimerGeneration
            self.nextTimerGeneration &+= 1
            let task = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                // Local SE-0575 `nowait`: enqueues directly on actor without suspending or throwing
                nowait self.onTimerFired(id, generation: generation)
            }
            self.timers[id] = (generation: generation, task: task)

        case .cancel(let id):
            self.timers.removeValue(forKey: id)?.task.cancel()

        case .membershipChanged(let event):
            self.log.debug(
                "[swim] membership changed",
                metadata: [
                    "swim/member": "\(event.member.node)",
                    "swim/previousStatus": "\(event.previousStatus.map(String.init(describing:)) ?? "nil")",
                    "swim/status": "\(event.member.status)",
                ]
            )
            self.eventsContinuation.yield(event)

        case .observed(let observation):
            self.logObservation(observation)

        case .selfDeclaredDead:
            self.log.warning("[swim] self declared dead; stopping all timers", metadata: ["swim/self": "\(self.stateMachine.myself)"])
            self.cleanupAllTimers()
            self.eventsContinuation.finish()
        }
    }

    private func logObservation(_ observation: SWIMCore.Observation) {
        switch observation {
        case .probeStarted(let target, let seq, let period):
            self.log.trace("[swim] probe started", metadata: ["swim/target": "\(target)", "swim/seq": "\(seq)", "swim/period": "\(period)"])
        case .probeEscalatedToIndirect(let target, let intermediaries, let budgetNs):
            self.log.debug("[swim] probe escalated to indirect", metadata: ["swim/target": "\(target)", "swim/intermediaries": "\(intermediaries.count)", "swim/budgetNs": "\(budgetNs)"])
        case .probeSucceeded(let target, let via, let newLHM):
            self.log.trace("[swim] probe succeeded", metadata: ["swim/target": "\(target)", "swim/via": "\(via.map(String.init(describing:)) ?? "direct")", "swim/lhm": "\(newLHM)"])
        case .probeFailed(let target, let missedNacks, let newLHM):
            self.log.debug("[swim] probe failed", metadata: ["swim/target": "\(target)", "swim/missedNacks": "\(missedNacks)", "swim/lhm": "\(newLHM)"])
        case .lhmAdjusted(let event, let oldValue, let newValue):
            self.log.debug("[swim] LHM adjusted", metadata: ["swim/lhm/event": "\(event)", "swim/lhm/old": "\(oldValue)", "swim/lhm/new": "\(newValue)"])
        case .refutedSelf(let status, let newIncarnation):
            self.log.debug("[swim] refuted rumor about self", metadata: ["swim/status": "\(status)", "swim/incarnation": "\(newIncarnation)"])
        case .relayStarted(let origin, let target, let localSeq):
            self.log.trace("[swim] relay started", metadata: ["swim/origin": "\(origin)", "swim/target": "\(target)", "swim/localSeq": "\(localSeq)"])
        case .relayAckForwarded(let origin, let target, let originSeq):
            self.log.trace("[swim] relay ack forwarded", metadata: ["swim/origin": "\(origin)", "swim/target": "\(target)", "swim/originSeq": "\(originSeq)"])
        case .relayNackSent(let origin, let target, let originSeq):
            self.log.trace("[swim] relay nack sent", metadata: ["swim/origin": "\(origin)", "swim/target": "\(target)", "swim/originSeq": "\(originSeq)"])
        case .suspicionTimerScheduled(let node, let inc, let confirmations, let timeoutNs):
            self.log.debug("[swim] suspicion timer scheduled", metadata: ["swim/node": "\(node)", "swim/incarnation": "\(inc)", "swim/confirmations": "\(confirmations)", "swim/timeoutNs": "\(timeoutNs)"])
        case .memberRetiredForNewUID(let old, let new):
            self.log.debug("[swim] retired old UID on direct contact", metadata: ["swim/old": "\(old)", "swim/new": "\(new)"])
        case .droppedMessage(let reason):
            self.log.trace("[swim] dropped message", metadata: ["swim/reason": "\(reason)"])
        }
    }

    private func peer(at address: SWIMCore.Address) throws -> any SWIMPeerProtocol<ActorSystem> {
        if let cached = self.resolvedPeers[address] {
            return cached
        }
        let id = try self.addressMapper.actorID(for: address)
        let resolved = try $SWIMPeerProtocol.resolve(id: id, using: self.actorSystem)
        self.resolvedPeers[address] = resolved
        return resolved
    }

    private func cleanupAllTimers() {
        for (_, entry) in self.timers {
            entry.task.cancel()
        }
        self.timers.removeAll()
    }

    private func currentInstant() -> SWIMCore.Instant {
        let elapsed = self.clockOrigin.duration(to: .now)
        let (seconds, attoseconds) = elapsed.components
        let secNs = UInt64(max(0, seconds)) * 1_000_000_000
        let attoNs = UInt64(max(0, attoseconds) / 1_000_000_000)
        return SWIMCore.Instant(nanoseconds: secNs + attoNs)
    }
}

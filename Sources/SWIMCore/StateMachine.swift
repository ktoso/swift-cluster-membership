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

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
#error("Unsupported platform")
#endif

extension SWIMCore {
    /// Deterministic SplitMix64 PRNG embedded inside `StateMachine` so the entire state machine
    /// is `Hashable`, `Equatable`, and 100% reproducible in discrete-event simulations and model checkers
    public struct DeterministicRNG: RandomNumberGenerator, Hashable, Sendable {
        public var state: UInt64

        public init(seed: UInt64) {
            self.state = seed
        }

        public mutating func next() -> UInt64 {
            self.state &+= 0x9e3779b97f4a7c15
            var z = self.state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
    }

    /// Pure, deterministic SWIM (Das et al. 2002) + Lifeguard (Dadgar et al. 2017) state machine
    ///
    /// All state transitions occur through `handle(_:now:) -> [Effect]`.
    /// No wall-clock reads, no ambient RNG, no logging, no metrics, and no I/O happen inside this type.
    public struct StateMachine: Hashable, Sendable {
        public let myself: NodeID
        public let configuration: Configuration

        public private(set) var incarnation: Incarnation = 0
        public private(set) var protocolPeriod: UInt64 = 0
        public private(set) var localHealthMultiplier: Int = 0
        public private(set) var isSelfDead: Bool = false
        public private(set) var isStarted: Bool = false

        private var rng: DeterministicRNG
        private var nextSeq: SequenceNumber = 1

        /// Known non-dead members (including `myself` until `isSelfDead`)
        private var _members: [NodeID: Member] = [:]

        /// Round-robin probe list excluding `myself` and `.dead` members (SWIM 4.3)
        private var probeList: [NodeID] = []
        private var probeIndex: Int = 0

        /// Active probe for the current protocol period (at most one at a time, SWIM 3.1)
        private var activeProbe: ActiveProbe?

        /// In-flight `pingRequest` relays where this node acts as intermediary (SWIM 3.1, Lifeguard IV.A)
        private var pendingRelays: [SequenceNumber: PendingRelay] = [:]

        /// Pending initial contact-point join attempts (`Address` without known UID)
        private var pendingContactPoints: [Address: SequenceNumber] = [:]

        /// Indexed gossip buffer: at most one active rumor per `NodeID` (SWIM 4.1)
        private var gossipBuffer: [NodeID: GossipItem] = [:]

        /// Confirmed-dead UIDs mapped to their expiration `Instant` (prevents stale `.alive` resurrection)
        private var tombstones: [UInt64: Instant] = [:]

        // ==== -----------------------------------------------------------------------
        // MARK: Internal state structs

        private struct ActiveProbe: Hashable, Sendable {
            enum Phase: Hashable, Sendable {
                case direct
                /// Indirect phase: maps each relay's `sequenceNumber` to the intermediary `NodeID`
                case indirect(relays: [SequenceNumber: NodeID], nackedBy: Set<NodeID>)
            }

            let target: NodeID
            let directSequenceNumber: SequenceNumber
            let periodStartedAt: Instant
            var phase: Phase
        }

        private struct PendingRelay: Hashable, Sendable {
            let origin: NodeID
            let originSequenceNumber: SequenceNumber
            let target: NodeID
            let remainingAfterNackNanoseconds: UInt64
            var nackSent: Bool
        }

        private struct GossipItem: Hashable, Sendable {
            var rumor: Rumor
            var timesGossiped: Int
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Initialization & read-only queries

        public init(
            myself: NodeID,
            configuration: Configuration = .init(),
            randomSeed: UInt64 = 0x517cc1b727220a95
        ) {
            self.myself = myself
            self.configuration = configuration
            self.rng = DeterministicRNG(seed: randomSeed)

            let selfMember = Member(node: myself, status: .alive(incarnation: 0), protocolPeriod: 0)
            self._members[myself] = selfMember
            self.enqueueGossip(rumor: Rumor(node: myself, status: .alive(incarnation: 0)))
        }

        /// Deterministically sorted snapshot of all known non-dead members
        public var members: [Member] {
            self._members.values.sorted { $0.node < $1.node }
        }

        public var memberCount: Int {
            self._members.count
        }

        public func member(for node: NodeID) -> Member? {
            self._members[node]
        }

        public func status(of node: NodeID) -> Status? {
            if node == self.myself {
                return self.isSelfDead ? .dead : .alive(incarnation: self.incarnation)
            }
            return self._members[node]?.status
        }

        public func hasTombstone(_ node: NodeID) -> Bool {
            self.tombstones[node.uid] != nil
        }

        /// Dynamic protocol period scaled by `(1 + LHM)` (Lifeguard IV.A: LHA-Probe)
        public var dynamicProbeInterval: Duration {
            let ns = self.configuration.probeInterval.clampedNanoseconds
            let scaled = ns.multipliedReportingOverflow(by: UInt64(1 + self.localHealthMultiplier))
            return .nanoseconds(Int64(min(scaled.overflow ? UInt64(Int64.max) : scaled.partialValue, UInt64(Int64.max))))
        }

        /// Dynamic direct ping timeout scaled by `(1 + LHM)` (Lifeguard IV.A: LHA-Probe)
        public var dynamicPingTimeout: Duration {
            let ns = self.configuration.pingTimeout.clampedNanoseconds
            let scaled = ns.multipliedReportingOverflow(by: UInt64(1 + self.localHealthMultiplier))
            return .nanoseconds(Int64(min(scaled.overflow ? UInt64(Int64.max) : scaled.partialValue, UInt64(Int64.max))))
        }

        /// Lifeguard IV.B & V.C: LHA-Suspicion timeout with logarithmic cluster-size scaling:
        /// - `Min = alpha * max(1, ceil(log10(N))) * probeInterval`
        /// - `Max = beta * Min`
        /// - `T(C) = max(Min, Max - (Max - Min) * log(C + 1) / log(K + 1))`
        /// where `C = max(0, suspectedByCount - 1)` counts *additional* independent confirmations
        public func suspicionTimeout(suspectedByCount: Int) -> Duration {
            let n = max(1, self._members.count)
            let logScale = max(1.0, ceil(log10(Double(n))))
            let baseIntervalNs = Double(self.configuration.probeInterval.clampedNanoseconds)
            let minNs = self.configuration.suspicionMinMultiplier * logScale * baseIntervalNs
            let maxNs = self.configuration.suspicionMaxFactor * minNs

            let maxConfirmations = max(1, self.configuration.maxIndependentSuspicions - 1)
            let confirmations = min(max(0, suspectedByCount - 1), maxConfirmations)

            let decay = log2(Double(confirmations + 1)) / log2(Double(maxConfirmations + 1))
            let timeoutNs = max(minNs, maxNs - (maxNs - minNs) * decay)
            return .nanoseconds(Int64(min(round(timeoutNs), Double(Int64.max))))
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Main state transition entry point

        /// Pure transition function: `(State, Input, Instant) -> (State', [Effect])`
        public mutating func handle(_ input: Input, now: Instant) -> [Effect] {
            var effects: [Effect] = []

            switch input {
            case .start:
                guard !self.isStarted, !self.isSelfDead else { return [] }
                self.isStarted = true
                effects.append(
                    .membershipChanged(
                        MemberStatusChangedEvent(
                            previousStatus: nil,
                            member: Member(
                                node: self.myself,
                                status: .alive(incarnation: self.incarnation),
                                protocolPeriod: self.protocolPeriod
                            )
                        )
                    )
                )
                effects.append(.schedule(.protocolPeriod, after: self.dynamicProbeInterval))
                effects.append(.schedule(.tombstoneCleanup, after: self.configuration.tombstoneCleanupInterval))

            case .shutdown:
                self.markSelfDead(effects: &effects)

            case .monitor(let address):
                guard !self.isSelfDead, address != self.myself.address else { return [] }
                guard !self._members.keys.contains(where: { $0.address == address }) else { return [] }
                self.sendJoinPing(to: address, effects: &effects)

            case .confirmDead(let node):
                if node == self.myself {
                    self.markSelfDead(effects: &effects)
                } else if self._members[node] != nil {
                    self.applyStatus(node: node, incoming: .dead, now: now, effects: &effects)
                }

            case .timerFired(let timerID):
                self.handleTimerFired(timerID, now: now, effects: &effects)

            case .received(let message):
                self.handleWireMessage(message, now: now, effects: &effects)
            }

            return effects
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Timer handlers

        private mutating func handleTimerFired(_ timerID: TimerID, now: Instant, effects: inout [Effect]) {
            if self.isSelfDead { return }

            switch timerID {
            case .protocolPeriod:
                // P1 / P9: finalize any unacknowledged probe from the ending period before starting the next
                if let probe = self.activeProbe {
                    self.finalizeFailedProbe(probe, now: now, effects: &effects)
                }

                self.protocolPeriod &+= 1

                // SWIM 3.1 / 4.3: select next round-robin peer and send direct ping
                if let target = self.nextPeerToPing() {
                    let seq = self.allocateSequenceNumber()
                    let gossip = self.makeGossipPayload(to: target)
                    self.activeProbe = ActiveProbe(
                        target: target,
                        directSequenceNumber: seq,
                        periodStartedAt: now,
                        phase: .direct
                    )
                    effects.append(.observed(.probeStarted(target: target, sequenceNumber: seq, period: self.protocolPeriod)))
                    effects.append(
                        .send(
                            .ping(Ping(sequenceNumber: seq, from: self.myself, gossip: gossip)),
                            to: .member(target)
                        )
                    )
                    effects.append(.schedule(.directProbeTimeout(seq), after: self.dynamicPingTimeout))
                }

                // Always schedule next protocol period (Lifeguard IV.A: scaled by 1 + LHM)
                effects.append(.schedule(.protocolPeriod, after: self.dynamicProbeInterval))

            case .directProbeTimeout(let seq):
                // P4 / P5: direct ping timed out -> escalate to indirect `pingRequest`s WITHOUT suspecting
                // or incrementing LHM yet (SWIM 3.1, Lifeguard IV.A)
                guard var probe = self.activeProbe,
                    probe.directSequenceNumber == seq,
                    case .direct = probe.phase
                else {
                    return  // stale timer
                }

                let intermediaries = self.selectIndirectProbePeers(excluding: probe.target)
                let periodNs = self.dynamicProbeInterval.clampedNanoseconds
                let pingTimeoutNs = self.dynamicPingTimeout.clampedNanoseconds
                // Remaining budget in this protocol period for the indirect round (Lifeguard IV.A)
                let budgetNs = periodNs > pingTimeoutNs ? (periodNs - pingTimeoutNs) : pingTimeoutNs

                var relayMap: [SequenceNumber: NodeID] = [:]
                for peer in intermediaries {
                    let relaySeq = self.allocateSequenceNumber()
                    relayMap[relaySeq] = peer
                    // Lifeguard IV.C (Buddy System): build gossip payload for the actual recipient `peer`
                    let gossip = self.makeGossipPayload(to: peer)
                    effects.append(
                        .send(
                            .pingRequest(
                                PingRequest(
                                    sequenceNumber: relaySeq,
                                    from: self.myself,
                                    target: probe.target,
                                    budgetNanoseconds: budgetNs,
                                    gossip: gossip
                                )
                            ),
                            to: .member(peer)
                        )
                    )
                }

                probe.phase = .indirect(relays: relayMap, nackedBy: [])
                self.activeProbe = probe
                effects.append(
                    .observed(
                        .probeEscalatedToIndirect(
                            target: probe.target,
                            intermediaries: intermediaries,
                            budgetNanoseconds: budgetNs
                        )
                    )
                )

            case .relayNack(let localSeq):
                // R3: intermediary's ping to target reached 80% of budget -> send `.nack` to origin, never adjust own LHM (Lifeguard IV.A)
                // Keep the relay entry until `.relayExpire` so a late `.ack` from target can still be forwarded
                guard var relay = self.pendingRelays[localSeq], !relay.nackSent else {
                    return  // stale timer
                }
                relay.nackSent = true
                self.pendingRelays[localSeq] = relay
                effects.append(
                    .observed(
                        .relayNackSent(
                            origin: relay.origin,
                            target: relay.target,
                            originSequenceNumber: relay.originSequenceNumber
                        )
                    )
                )
                effects.append(
                    .send(
                        .nack(
                            Nack(
                                sequenceNumber: relay.originSequenceNumber,
                                from: self.myself,
                                target: relay.target
                            )
                        ),
                        to: .member(relay.origin)
                    )
                )
                if relay.remainingAfterNackNanoseconds > 0 {
                    effects.append(
                        .schedule(
                            .relayExpire(localSeq),
                            after: .nanoseconds(Int64(min(relay.remainingAfterNackNanoseconds, UInt64(Int64.max))))
                        )
                    )
                } else {
                    self.pendingRelays.removeValue(forKey: localSeq)
                }

            case .relayExpire(let localSeq):
                self.pendingRelays.removeValue(forKey: localSeq)

            case .suspicion(let node, let inc):
                // S4: suspicion timer expired -> promote to `.unreachable` (if enabled) or `.dead` (SWIM 4.2)
                guard let member = self._members[node],
                    case .suspect(let currentInc, _) = member.status,
                    currentInc == inc
                else {
                    return  // stale timer (already refuted, superseded, or dead)
                }
                let escalated: Status = self.configuration.unreachability == .enabled
                    ? .unreachable(incarnation: currentInc)
                    : .dead
                self.applyStatus(node: node, incoming: escalated, now: now, effects: &effects)

            case .joinRetry(let address):
                guard self.pendingContactPoints[address] != nil else { return }
                if self._members.keys.contains(where: { $0.address == address }) {
                    self.pendingContactPoints.removeValue(forKey: address)
                    return
                }
                self.sendJoinPing(to: address, effects: &effects)

            case .tombstoneCleanup:
                self.tombstones = self.tombstones.filter { now < $0.value }
                effects.append(.schedule(.tombstoneCleanup, after: self.configuration.tombstoneCleanupInterval))
            }
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Wire message handlers

        private mutating func handleWireMessage(_ message: WireMessage, now: Instant, effects: inout [Effect]) {
            if self.isSelfDead { return }

            switch message {
            case .ping(let ping):
                self.processGossip(ping.gossip, now: now, effects: &effects)
                if self.isSelfDead { return }

                // Direct evidence that `ping.from` is alive at its address
                self.recordDirectContact(from: ping.from, incarnation: nil, now: now, effects: &effects)

                let replyGossip = self.makeGossipPayload(to: ping.from)
                effects.append(
                    .send(
                        .ack(
                            Ack(
                                sequenceNumber: ping.sequenceNumber,
                                from: self.myself,
                                target: self.myself,
                                incarnation: self.incarnation,
                                via: nil,
                                gossip: replyGossip
                            )
                        ),
                        to: .member(ping.from)
                    )
                )

            case .pingRequest(let req):
                // R1: process piggybacked gossip, then probe `req.target` on behalf of `req.from` (SWIM 3.1, Lifeguard IV.A)
                self.processGossip(req.gossip, now: now, effects: &effects)
                if self.isSelfDead { return }
                guard req.target != self.myself else {
                    effects.append(.observed(.droppedMessage(reason: "pingRequest targeting self")))
                    return
                }
                // Deduplicate duplicate `(origin, originSeq)` relays
                guard !self.pendingRelays.values.contains(where: {
                    $0.origin == req.from && $0.originSequenceNumber == req.sequenceNumber
                }) else {
                    return
                }

                let localSeq = self.allocateSequenceNumber()
                let relayTimeoutNs = UInt64(
                    Double(req.budgetNanoseconds) * self.configuration.indirectPingTimeoutMultiplier
                )
                let remainingNs = req.budgetNanoseconds > relayTimeoutNs ? (req.budgetNanoseconds - relayTimeoutNs) : 0
                self.pendingRelays[localSeq] = PendingRelay(
                    origin: req.from,
                    originSequenceNumber: req.sequenceNumber,
                    target: req.target,
                    remainingAfterNackNanoseconds: remainingNs,
                    nackSent: false
                )
                let relayTimeout = Duration.nanoseconds(Int64(min(relayTimeoutNs, UInt64(Int64.max))))

                effects.append(
                    .observed(.relayStarted(origin: req.from, target: req.target, localSequenceNumber: localSeq))
                )
                effects.append(
                    .send(
                        .ping(
                            Ping(
                                sequenceNumber: localSeq,
                                from: self.myself,
                                gossip: self.makeGossipPayload(to: req.target)
                            )
                        ),
                        to: .member(req.target)
                    )
                )
                effects.append(.schedule(.relayNack(localSeq), after: relayTimeout))

            case .ack(let ack):
                // Always process piggybacked gossip first so refutations converge immediately
                self.processGossip(ack.gossip, now: now, effects: &effects)
                if self.isSelfDead { return }

                // R2: check if this ack completes an intermediary relay (even if `.nack` was already sent!)
                if let relay = self.pendingRelays.removeValue(forKey: ack.sequenceNumber) {
                    effects.append(.cancel(.relayNack(ack.sequenceNumber)))
                    effects.append(.cancel(.relayExpire(ack.sequenceNumber)))
                    // Apply ack's alive incarnation locally too
                    self.recordDirectContact(from: ack.target, incarnation: ack.incarnation, now: now, effects: &effects)
                    effects.append(
                        .observed(
                            .relayAckForwarded(
                                origin: relay.origin,
                                target: ack.target,
                                originSequenceNumber: relay.originSequenceNumber
                            )
                        )
                    )
                    effects.append(
                        .send(
                            .ack(
                                Ack(
                                    sequenceNumber: relay.originSequenceNumber,
                                    from: self.myself,
                                    target: ack.target,
                                    incarnation: ack.incarnation,
                                    via: self.myself,
                                    gossip: ack.gossip
                                )
                            ),
                            to: .member(relay.origin)
                        )
                    )
                    return
                }

                // Check if this ack completes a pending initial contact-point join
                if let joinAddr = self.pendingContactPoints.first(where: { $0.value == ack.sequenceNumber })?.key {
                    self.pendingContactPoints.removeValue(forKey: joinAddr)
                    effects.append(.cancel(.joinRetry(joinAddr)))
                    self.recordDirectContact(from: ack.target, incarnation: ack.incarnation, now: now, effects: &effects)
                    return
                }

                // P3 / P3b / P6 / P7: check if this ack completes our active direct or indirect probe
                guard let probe = self.activeProbe else {
                    effects.append(.observed(.droppedMessage(reason: "unmatched ack seq=\(ack.sequenceNumber)")))
                    return
                }

                let matchedDirect = (ack.sequenceNumber == probe.directSequenceNumber)
                    && (ack.target.address == probe.target.address)

                var matchedIndirect = false
                if case .indirect(let relays, _) = probe.phase,
                    relays[ack.sequenceNumber] != nil,
                    ack.target.address == probe.target.address
                {
                    matchedIndirect = true
                }

                guard matchedDirect || matchedIndirect else {
                    effects.append(.observed(.droppedMessage(reason: "ack seq=\(ack.sequenceNumber) did not match active probe")))
                    return
                }

                // Complete the active probe!
                self.activeProbe = nil
                effects.append(.cancel(.directProbeTimeout(probe.directSequenceNumber)))

                // P3b: if `ack.target` has a new UID on the probed address, retire old UID and add new one
                self.recordDirectContact(from: ack.target, incarnation: ack.incarnation, now: now, effects: &effects)

                // Lifeguard IV.A: any successful probe (direct or indirect) decrements LHM by 1
                self.adjustLHM(.successfulProbe, effects: &effects)
                effects.append(
                    .observed(.probeSucceeded(target: ack.target, via: ack.via, newLHM: self.localHealthMultiplier))
                )

            case .nack(let nack):
                // P8: record nack from intermediary for our active indirect probe (Lifeguard IV.A)
                guard var probe = self.activeProbe,
                    case .indirect(let relays, var nackedBy) = probe.phase,
                    let expectedPeer = relays[nack.sequenceNumber],
                    expectedPeer == nack.from
                else {
                    effects.append(.observed(.droppedMessage(reason: "unmatched nack seq=\(nack.sequenceNumber)")))
                    return
                }
                nackedBy.insert(expectedPeer)
                probe.phase = .indirect(relays: relays, nackedBy: nackedBy)
                self.activeProbe = probe
            }
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Probe failure, suspicion, gossip & membership helpers

        private mutating func finalizeFailedProbe(_ probe: ActiveProbe, now: Instant, effects: inout [Effect]) {
            self.activeProbe = nil
            effects.append(.cancel(.directProbeTimeout(probe.directSequenceNumber)))

            // Lifeguard IV.A: count missed nacks from indirect intermediaries
            let missedNacks: Int
            switch probe.phase {
            case .direct:
                missedNacks = 0
            case .indirect(let relays, let nackedBy):
                missedNacks = max(0, relays.count - nackedBy.count)
            }

            // Lifeguard IV.A: failed probe (+1) plus missed nacks (+1 per missing nack)
            self.adjustLHM(.failedProbe, effects: &effects)
            if missedNacks > 0 {
                self.adjustLHM(.probeWithMissedNack(count: missedNacks), effects: &effects)
            }
            effects.append(
                .observed(
                    .probeFailed(
                        target: probe.target,
                        missedNacks: missedNacks,
                        newLHM: self.localHealthMultiplier
                    )
                )
            )

            // SWIM 4.2: mark target `.suspect` at its last known incarnation now that the full period failed
            guard let member = self._members[probe.target],
                let inc = member.status.incarnation
            else {
                return
            }
            self.applyStatus(
                node: probe.target,
                incoming: .suspect(incarnation: inc, suspectedBy: [self.myself]),
                now: now,
                effects: &effects
            )
        }

        private mutating func processGossip(_ rumors: [Rumor], now: Instant, effects: inout [Effect]) {
            for rumor in rumors {
                if self.isSelfDead { return }
                if rumor.node == self.myself {
                    self.handleSelfRumor(rumor.status, now: now, effects: &effects)
                } else {
                    self.handlePeerRumor(rumor, now: now, effects: &effects)
                }
            }
        }

        /// SWIM 4.2 / Lifeguard IV.A: refute `.suspect` or `.unreachable` at our current incarnation
        /// by incrementing `incarnation`, gossiping `.alive(incarnation)`, and incrementing LHM
        private mutating func handleSelfRumor(_ status: Status, now: Instant, effects: inout [Effect]) {
            switch status {
            case .alive:
                break
            case .suspect(let inc, _):
                if inc == self.incarnation {
                    self.adjustLHM(.refutingSuspectAboutSelf, effects: &effects)
                    self.incarnation &+= 1
                    let selfMember = Member(
                        node: self.myself,
                        status: .alive(incarnation: self.incarnation),
                        protocolPeriod: self.protocolPeriod
                    )
                    self._members[self.myself] = selfMember
                    self.enqueueGossip(rumor: Rumor(node: self.myself, status: selfMember.status))
                    effects.append(.observed(.refutedSelf(status: status, newIncarnation: self.incarnation)))
                }
            case .unreachable(let inc):
                if self.configuration.unreachability == .enabled, inc == self.incarnation {
                    self.adjustLHM(.refutingSuspectAboutSelf, effects: &effects)
                    self.incarnation &+= 1
                    let selfMember = Member(
                        node: self.myself,
                        status: .alive(incarnation: self.incarnation),
                        protocolPeriod: self.protocolPeriod
                    )
                    self._members[self.myself] = selfMember
                    self.enqueueGossip(rumor: Rumor(node: self.myself, status: selfMember.status))
                    effects.append(.observed(.refutedSelf(status: status, newIncarnation: self.incarnation)))
                }
            case .dead:
                self.markSelfDead(effects: &effects)
            }
        }

        private mutating func handlePeerRumor(_ rumor: Rumor, now: Instant, effects: inout [Effect]) {
            if self.hasTombstone(rumor.node) { return }

            if self._members[rumor.node] == nil {
                // Direct-evidence rule (F3): ignore third-party gossip about a different UID on an occupied address
                if rumor.node.address == self.myself.address
                    || self._members.keys.contains(where: { $0.address == rumor.node.address && $0.uid != rumor.node.uid })
                {
                    effects.append(.observed(.droppedMessage(reason: "gossip about different UID on occupied address")))
                    return
                }
            }

            self.applyStatus(node: rumor.node, incoming: rumor.status, now: now, effects: &effects)
        }

        /// Direct evidence from a peer (`ping` or `ack`): allows retiring an older UID at the same address
        private mutating func recordDirectContact(
            from peer: NodeID,
            incarnation: Incarnation?,
            now: Instant,
            effects: inout [Effect]
        ) {
            guard peer != self.myself, !self.hasTombstone(peer) else { return }
            if peer.address == self.myself.address { return }

            // If another UID occupied `peer.address`, retire it now on direct evidence
            if let oldUID = self._members.keys.sorted().first(where: { $0.address == peer.address && $0.uid != peer.uid }) {
                effects.append(.observed(.memberRetiredForNewUID(old: oldUID, new: peer)))
                self.applyStatus(node: oldUID, incoming: .dead, now: now, effects: &effects)
            }

            if let inc = incarnation {
                self.applyStatus(node: peer, incoming: .alive(incarnation: inc), now: now, effects: &effects)
            } else if self._members[peer] == nil {
                self.applyStatus(node: peer, incoming: .alive(incarnation: 0), now: now, effects: &effects)
            }
        }

        private mutating func applyStatus(
            node: NodeID,
            incoming rawIncoming: Status,
            now: Instant,
            effects: inout [Effect]
        ) {
            guard node != self.myself else { return }
            if self.hasTombstone(node) { return }

            // Normalize `.unreachable -> .dead` when unreachability is disabled
            var incoming = rawIncoming
            if case .unreachable = incoming, self.configuration.unreachability == .disabled {
                incoming = .dead
            }

            let previousMember = self._members[node]
            let previousStatus = previousMember?.status

            // Never-seen node arriving already `.dead`: tombstone & gossip without adding to `_members`
            if previousMember == nil, incoming.isDead {
                self.tombstones[node.uid] = now.advanced(by: self.configuration.tombstoneTTL)
                self.enqueueGossip(rumor: Rumor(node: node, status: .dead))
                return
            }

            let mergedStatus: Status
            if let prev = previousStatus {
                let (m, didAdvance) = prev.merged(
                    with: incoming,
                    maxIndependentSuspicions: self.configuration.maxIndependentSuspicions
                )
                guard didAdvance else { return }
                mergedStatus = m
            } else {
                // First time learning about this node: cap any incoming suspicion set
                let (m, _) = Status.alive(incarnation: 0).merged(
                    with: incoming,
                    maxIndependentSuspicions: self.configuration.maxIndependentSuspicions
                )
                mergedStatus = incoming.isAlive ? incoming : m
            }

            // Cancel old suspicion timer if we are leaving a `.suspect(oldInc, _)` state
            if case .suspect(let oldInc, _)? = previousStatus {
                if case .suspect(let newInc, _) = mergedStatus, newInc == oldInc {
                    // same suspicion incarnation; timer will be rescheduled below (S2)
                } else {
                    effects.append(.cancel(.suspicion(node, oldInc)))
                }
            }

            if mergedStatus.isDead {
                self._members.removeValue(forKey: node)
                self.removeFromProbeList(node)
                self.tombstones[node.uid] = now.advanced(by: self.configuration.tombstoneTTL)

                // P10: abort active probe if its target was just confirmed dead
                if let probe = self.activeProbe, probe.target == node {
                    self.activeProbe = nil
                    effects.append(.cancel(.directProbeTimeout(probe.directSequenceNumber)))
                }

                let deadMember = Member(node: node, status: .dead, protocolPeriod: self.protocolPeriod)
                self.enqueueGossip(rumor: Rumor(node: node, status: .dead))
                effects.append(.membershipChanged(MemberStatusChangedEvent(previousStatus: previousStatus, member: deadMember)))
                return
            }

            // Determine `suspicionStartedAt` and schedule/reschedule LHA-Suspicion timer (S1 / S2, Lifeguard IV.B)
            let suspicionStartedAt: Instant?
            if case .suspect(let inc, let suspectedBy) = mergedStatus {
                let started: Instant
                if case .suspect(let prevInc, _)? = previousStatus, prevInc == inc, let prevStart = previousMember?.suspicionStartedAt {
                    started = prevStart
                } else {
                    started = now
                }
                suspicionStartedAt = started

                let timeout = self.suspicionTimeout(suspectedByCount: suspectedBy.count)
                let deadline = started.advanced(by: timeout)
                let remainingNs = deadline.nanoseconds > now.nanoseconds ? (deadline.nanoseconds - now.nanoseconds) : 0
                effects.append(
                    .observed(
                        .suspicionTimerScheduled(
                            node: node,
                            incarnation: inc,
                            confirmations: max(0, suspectedBy.count - 1),
                            timeoutNanoseconds: timeout.clampedNanoseconds
                        )
                    )
                )
                effects.append(
                    .schedule(
                        .suspicion(node, inc),
                        after: .nanoseconds(Int64(min(remainingNs, UInt64(Int64.max))))
                    )
                )
            } else {
                suspicionStartedAt = nil
            }

            let newMember = Member(
                node: node,
                status: mergedStatus,
                protocolPeriod: previousMember?.protocolPeriod ?? self.protocolPeriod,
                suspicionStartedAt: suspicionStartedAt
            )
            self._members[node] = newMember

            if previousMember == nil {
                // SWIM 4.3: insert newly joined member at a uniformly random position in the probe list
                self.insertIntoProbeListRandomly(node)
                // Re-enqueue existing members so the newcomer learns the cluster state
                for existing in self.members {
                    self.enqueueGossip(rumor: Rumor(node: existing.node, status: existing.status))
                }
            } else {
                // SWIM 4.1: enqueue only the changed member so fresh updates stay prioritized
                self.enqueueGossip(rumor: Rumor(node: node, status: mergedStatus))
            }

            effects.append(.membershipChanged(MemberStatusChangedEvent(previousStatus: previousStatus, member: newMember)))
        }

        private mutating func markSelfDead(effects: inout [Effect]) {
            guard !self.isSelfDead else { return }
            let prev = self._members[self.myself]?.status ?? .alive(incarnation: self.incarnation)
            self.isSelfDead = true
            self._members.removeValue(forKey: self.myself)

            if let probe = self.activeProbe {
                self.activeProbe = nil
                effects.append(.cancel(.directProbeTimeout(probe.directSequenceNumber)))
            }
            for seq in self.pendingRelays.keys.sorted() {
                effects.append(.cancel(.relayNack(seq)))
                effects.append(.cancel(.relayExpire(seq)))
            }
            self.pendingRelays.removeAll()
            for addr in self.pendingContactPoints.keys.sorted() {
                effects.append(.cancel(.joinRetry(addr)))
            }
            self.pendingContactPoints.removeAll()
            effects.append(.cancel(.protocolPeriod))
            effects.append(.cancel(.tombstoneCleanup))

            let deadSelf = Member(node: self.myself, status: .dead, protocolPeriod: self.protocolPeriod)
            effects.append(.membershipChanged(MemberStatusChangedEvent(previousStatus: prev, member: deadSelf)))
            effects.append(.selfDeclaredDead)
        }

        private mutating func sendJoinPing(to address: Address, effects: inout [Effect]) {
            let seq = self.allocateSequenceNumber()
            self.pendingContactPoints[address] = seq
            let gossip = self.makeGossipPayload(to: nil)
            effects.append(
                .send(
                    .ping(Ping(sequenceNumber: seq, from: self.myself, gossip: gossip)),
                    to: .contactPoint(address)
                )
            )
            effects.append(.schedule(.joinRetry(address), after: self.configuration.joinRetryInterval))
        }

        private mutating func adjustLHM(_ event: LHModifierEvent, effects: inout [Effect]) {
            let old = self.localHealthMultiplier
            let delta: Int
            switch event {
            case .successfulProbe: delta = -1
            case .failedProbe, .refutingSuspectAboutSelf: delta = 1
            case .probeWithMissedNack(let count): delta = count
            }
            let clamped = min(max(0, old + delta), self.configuration.maxLocalHealthMultiplier)
            self.localHealthMultiplier = clamped
            if clamped != old {
                effects.append(.observed(.lhmAdjusted(event: event, oldValue: old, newValue: clamped)))
            }
        }

        private mutating func allocateSequenceNumber() -> SequenceNumber {
            let seq = self.nextSeq
            self.nextSeq &+= 1
            if self.nextSeq == 0 { self.nextSeq = 1 }
            return seq
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Round-robin probe list with wraparound shuffle (SWIM 4.3)

        private mutating func insertIntoProbeListRandomly(_ node: NodeID) {
            let insertIndex = Int.random(in: 0...self.probeList.count, using: &self.rng)
            self.probeList.insert(node, at: insertIndex)
            if insertIndex < self.probeIndex {
                self.probeIndex += 1
            }
        }

        private mutating func removeFromProbeList(_ node: NodeID) {
            guard let idx = self.probeList.firstIndex(of: node) else { return }
            self.probeList.remove(at: idx)
            if idx < self.probeIndex {
                self.probeIndex -= 1
            }
            if self.probeIndex >= self.probeList.count {
                self.probeIndex = 0
            }
        }

        private mutating func nextPeerToPing() -> NodeID? {
            guard !self.probeList.isEmpty else { return nil }
            let target = self.probeList[self.probeIndex]
            self.probeIndex = (self.probeIndex + 1) % self.probeList.count

            // SWIM 4.3: on completing a full traversal, reshuffle to a random reordering
            if self.probeIndex == 0, self.probeList.count > 1 {
                self.probeList.shuffle(using: &self.rng)
                if self.probeList[0] == target {
                    let swapIdx = Int.random(in: 1..<self.probeList.count, using: &self.rng)
                    self.probeList.swapAt(0, swapIdx)
                }
            }
            return target
        }

        private mutating func selectIndirectProbePeers(excluding target: NodeID) -> [NodeID] {
            // Sort deterministically by NodeID before shuffling with embedded RNG
            var candidates = self._members.values
                .filter { $0.node != self.myself && $0.node != target && ($0.status.isAlive || $0.status.isSuspect) }
                .map(\.node)
                .sorted()
            candidates.shuffle(using: &self.rng)
            return Array(candidates.prefix(self.configuration.indirectProbeCount))
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Piggybacked gossip dissemination & Buddy System (SWIM 4.1, Lifeguard IV.C)

        private mutating func enqueueGossip(rumor: Rumor) {
            self.gossipBuffer[rumor.node] = GossipItem(rumor: rumor, timesGossiped: 0)
        }

        private func gossipTransmissionLimit() -> Int {
            let n = self._members.count
            guard n > 1 else { return 0 }
            return Int(ceil(self.configuration.gossipMultiplier * log2(Double(n + 1))))
        }

        private mutating func makeGossipPayload(to recipient: NodeID?) -> [Rumor] {
            let cap = self.configuration.maxGossipEntriesPerMessage
            guard cap > 0 else { return [] }

            var payload: [Rumor] = []
            var buddyNode: NodeID?

            // Lifeguard IV.C (Buddy System): always inform a `.suspect` (or `.unreachable`) recipient
            // about its own status so it can refute promptly even if dissemination finished
            if let recipient = recipient,
                let member = self._members[recipient],
                member.status.isSuspect || member.status.isUnreachable
            {
                payload.append(Rumor(node: member.node, status: member.status))
                buddyNode = recipient
            }

            let limit = self.gossipTransmissionLimit()
            // Deterministically pick least-gossiped rumors (tie-break by NodeID)
            let sortedItems = self.gossipBuffer.values.sorted {
                if $0.timesGossiped != $1.timesGossiped {
                    return $0.timesGossiped < $1.timesGossiped
                }
                return $0.rumor.node < $1.rumor.node
            }

            for item in sortedItems {
                if payload.count >= cap { break }
                if item.rumor.node != buddyNode {
                    payload.append(item.rumor)
                }
                let updatedCount = item.timesGossiped + 1
                if updatedCount < limit {
                    self.gossipBuffer[item.rumor.node] = GossipItem(rumor: item.rumor, timesGossiped: updatedCount)
                } else {
                    self.gossipBuffer.removeValue(forKey: item.rumor.node)
                }
            }

            if payload.isEmpty, !self.isSelfDead {
                payload.append(Rumor(node: self.myself, status: .alive(incarnation: self.incarnation)))
            }
            return payload
        }

        // ==== -----------------------------------------------------------------------
        // MARK: Model-checking invariant verifier

        /// Checks core SWIM + Lifeguard invariants; returns empty array iff all invariants hold
        public func invariantViolations() -> [String] {
            var violations: [String] = []

            if self.localHealthMultiplier < 0 || self.localHealthMultiplier > self.configuration.maxLocalHealthMultiplier {
                violations.append("LHM \(self.localHealthMultiplier) out of [0, \(self.configuration.maxLocalHealthMultiplier)]")
            }

            for (node, member) in self._members {
                if member.status.isDead {
                    violations.append("Dead member \(node) present in _members")
                }
                if self.hasTombstone(node) {
                    violations.append("Tombstoned member \(node) present in _members")
                }
                if case .suspect(_, let suspectedBy) = member.status {
                    if member.suspicionStartedAt == nil {
                        violations.append("Suspect member \(node) missing suspicionStartedAt")
                    }
                    if suspectedBy.count > self.configuration.maxIndependentSuspicions {
                        violations.append("Suspect member \(node) exceeded maxIndependentSuspicions")
                    }
                }
            }

            let expectedProbeSet = Set(self._members.keys.filter { $0 != self.myself })
            let actualProbeSet = Set(self.probeList)
            if actualProbeSet.count != self.probeList.count {
                violations.append("Duplicate entries in probeList")
            }
            if actualProbeSet != expectedProbeSet {
                violations.append("probeList \(actualProbeSet) != non-self members \(expectedProbeSet)")
            }
            if !self.probeList.isEmpty && (self.probeIndex < 0 || self.probeIndex >= self.probeList.count) {
                violations.append("probeIndex \(self.probeIndex) out of bounds for count \(self.probeList.count)")
            }

            if self.isSelfDead && self._members[self.myself] != nil {
                violations.append("Self is dead yet still in _members")
            }
            if !self.isSelfDead, let selfMember = self._members[self.myself],
                selfMember.status != .alive(incarnation: self.incarnation)
            {
                violations.append("Self member status \(selfMember.status) out of sync with incarnation \(self.incarnation)")
            }

            return violations
        }
    }
}

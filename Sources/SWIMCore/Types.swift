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

/// Namespace for the pure, deterministic SWIM + Lifeguard state machine
/// Has zero runtime/IO/logging/metrics dependencies beyond `ClusterMembership`
public enum SWIMCore {}

extension SWIMCore {
    public typealias Incarnation = UInt64
    public typealias SequenceNumber = UInt64

    /// Network endpoint without a process incarnation UID, used for initial contact points
    public struct Address: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
        public var `protocol`: String
        public var host: String
        public var port: Int

        public init(protocol: String = "udp", host: String, port: Int) {
            self.protocol = `protocol`
            self.host = host
            self.port = port
        }

        public init(_ node: ClusterMembership.Node) {
            self.protocol = node.protocol
            self.host = node.host
            self.port = node.port
        }

        public var description: String {
            "\(self.protocol)://\(self.host):\(self.port)"
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.protocol, lhs.host, lhs.port) < (rhs.protocol, rhs.host, rhs.port)
        }
    }

    /// Unique process-incarnation identity (endpoint + non-optional UID)
    /// SWIM 4.2: a restarted process at the same address must carry a fresh UID so stale `.dead`
    /// rumors for the previous incarnation never poison the new one
    public struct NodeID: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
        public var address: Address
        public var uid: UInt64

        public init(address: Address, uid: UInt64) {
            self.address = address
            self.uid = uid
        }

        public init(protocol: String = "udp", host: String, port: Int, uid: UInt64) {
            self.address = Address(protocol: `protocol`, host: host, port: port)
            self.uid = uid
        }

        public init?(node: ClusterMembership.Node) {
            guard let uid = node.uid else { return nil }
            self.address = Address(node)
            self.uid = uid
        }

        public var clusterNode: ClusterMembership.Node {
            ClusterMembership.Node(
                protocol: self.address.protocol,
                host: self.address.host,
                port: self.address.port,
                uid: self.uid
            )
        }

        public var description: String {
            "\(self.address)#\(self.uid)"
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.address, lhs.uid) < (rhs.address, rhs.uid)
        }
    }

    /// Driver-supplied monotonic timestamp in nanoseconds (epoch-agnostic, Equatable/Hashable for simulation)
    public struct Instant: Hashable, Comparable, Sendable, CustomStringConvertible {
        public var nanoseconds: UInt64

        public init(nanoseconds: UInt64) {
            self.nanoseconds = nanoseconds
        }

        public static let zero = Instant(nanoseconds: 0)

        public func advanced(by duration: Duration) -> Instant {
            let ns = duration.clampedNanoseconds
            let (sum, overflow) = self.nanoseconds.addingReportingOverflow(ns)
            return Instant(nanoseconds: overflow ? .max : sum)
        }

        public var description: String {
            "\(self.nanoseconds)ns"
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.nanoseconds < rhs.nanoseconds
        }
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Status join-semilattice (SWIM 4.2 + Lifeguard IV.B)

    /// Member status forming a join-semilattice (partial order, intentionally NOT `Comparable`):
    /// - SWIM 4.2: `alive(i) < suspect(i) < unreachable(i) < alive(i+1) < ... < dead`
    /// - Lifeguard IV.B: two `.suspect(i, S1)` and `.suspect(i, S2)` at the same incarnation are
    ///   ordered by subset inclusion on `suspectedBy` and merge by bounded union
    public enum Status: Hashable, Codable, Sendable {
        case alive(incarnation: Incarnation)
        case suspect(incarnation: Incarnation, suspectedBy: Set<NodeID>)
        case unreachable(incarnation: Incarnation)
        case dead

        public var incarnation: Incarnation? {
            switch self {
            case .alive(let inc), .suspect(let inc, _), .unreachable(let inc):
                return inc
            case .dead:
                return nil
            }
        }

        public var isAlive: Bool {
            if case .alive = self { return true }
            return false
        }

        public var isSuspect: Bool {
            if case .suspect = self { return true }
            return false
        }

        public var isUnreachable: Bool {
            if case .unreachable = self { return true }
            return false
        }

        public var isDead: Bool {
            if case .dead = self { return true }
            return false
        }

        private var orderKey: (UInt64, UInt8)? {
            switch self {
            case .alive(let inc): return (inc, 0)
            case .suspect(let inc, _): return (inc, 1)
            case .unreachable(let inc): return (inc, 2)
            case .dead: return nil
            }
        }

        /// Returns `true` if `self` already contains all information in `other` (i.e. `other ⊑ self`)
        /// Two same-incarnation `.suspect` statuses with non-nested `suspectedBy` sets are incomparable
        public func supersedes(_ other: Status) -> Bool {
            switch (self, other) {
            case (.dead, _):
                return true
            case (_, .dead):
                return false
            case (.suspect(let lhsInc, let lhsBy), .suspect(let rhsInc, let rhsBy)) where lhsInc == rhsInc:
                return rhsBy.isSubset(of: lhsBy)
            default:
                guard let lhsKey = self.orderKey, let rhsKey = other.orderKey else { return false }
                return lhsKey >= rhsKey
            }
        }

        /// Least upper bound in the SWIM 4.2 + Lifeguard IV.B join-semilattice
        /// Taking the smallest `maxIndependentSuspicions` nodes under `NodeID` order makes `merged`
        /// idempotent, commutative, and associative
        public func merged(
            with incoming: Status,
            maxIndependentSuspicions: Int
        ) -> (status: Status, didAdvance: Bool) {
            func cap(_ set: Set<NodeID>) -> Set<NodeID> {
                guard set.count > maxIndependentSuspicions else { return set }
                return Set(set.sorted().prefix(maxIndependentSuspicions))
            }

            switch (self, incoming) {
            case (.dead, _):
                return (.dead, false)
            case (_, .dead):
                return (.dead, true)
            case (.suspect(let lhsInc, let lhsBy), .suspect(let rhsInc, let rhsBy)) where lhsInc == rhsInc:
                // Lifeguard IV.B: once saturated at maxIndependentSuspicions, ignore extra confirmations to avoid churn
                if lhsBy.count >= maxIndependentSuspicions {
                    return (self, false)
                }
                let mergedSet = cap(lhsBy.union(rhsBy))
                let mergedStatus: Status = .suspect(incarnation: lhsInc, suspectedBy: mergedSet)
                return (mergedStatus, mergedSet != lhsBy)
            default:
                guard let lhsKey = self.orderKey, let rhsKey = incoming.orderKey else {
                    return (.dead, !self.isDead)
                }
                if rhsKey > lhsKey {
                    let normalized: Status
                    if case .suspect(let inc, let by) = incoming {
                        normalized = .suspect(incarnation: inc, suspectedBy: cap(by))
                    } else {
                        normalized = incoming
                    }
                    return (normalized, true)
                } else {
                    return (self, false)
                }
            }
        }
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Wire messages (pure fire-and-forget datagrams, no `.timeout`)

    /// Wire-only membership rumor carried in piggybacked gossip (SWIM 4.1)
    public struct Rumor: Hashable, Codable, Sendable {
        public var node: NodeID
        public var status: Status

        public init(node: NodeID, status: Status) {
            self.node = node
            self.status = status
        }
    }

    /// Direct failure-detection probe (SWIM 3.1)
    public struct Ping: Hashable, Codable, Sendable {
        public var sequenceNumber: SequenceNumber
        public var from: NodeID
        public var gossip: [Rumor]

        public init(sequenceNumber: SequenceNumber, from: NodeID, gossip: [Rumor]) {
            self.sequenceNumber = sequenceNumber
            self.from = from
            self.gossip = gossip
        }
    }

    /// Indirect probe request asking a peer to probe `target` on our behalf (SWIM 3.1, Lifeguard IV.A)
    public struct PingRequest: Hashable, Codable, Sendable {
        public var sequenceNumber: SequenceNumber
        public var from: NodeID
        public var target: NodeID
        /// Remaining indirect probe budget so the intermediary scales its nack timer accurately (Lifeguard IV.A)
        public var budgetNanoseconds: UInt64
        public var gossip: [Rumor]

        public init(
            sequenceNumber: SequenceNumber,
            from: NodeID,
            target: NodeID,
            budgetNanoseconds: UInt64,
            gossip: [Rumor]
        ) {
            self.sequenceNumber = sequenceNumber
            self.from = from
            self.target = target
            self.budgetNanoseconds = budgetNanoseconds
            self.gossip = gossip
        }
    }

    /// Probe acknowledgement, either direct (`via == nil`) or relayed through an intermediary (`via != nil`)
    public struct Ack: Hashable, Codable, Sendable {
        public var sequenceNumber: SequenceNumber
        public var from: NodeID
        public var target: NodeID
        public var incarnation: Incarnation
        public var via: NodeID?
        public var gossip: [Rumor]

        public init(
            sequenceNumber: SequenceNumber,
            from: NodeID,
            target: NodeID,
            incarnation: Incarnation,
            via: NodeID? = nil,
            gossip: [Rumor]
        ) {
            self.sequenceNumber = sequenceNumber
            self.from = from
            self.target = target
            self.incarnation = incarnation
            self.via = via
            self.gossip = gossip
        }
    }

    /// Negative acknowledgement from a `pingRequest` intermediary whose probe to `target` timed out (Lifeguard IV.A)
    public struct Nack: Hashable, Codable, Sendable {
        public var sequenceNumber: SequenceNumber
        public var from: NodeID
        public var target: NodeID

        public init(sequenceNumber: SequenceNumber, from: NodeID, target: NodeID) {
            self.sequenceNumber = sequenceNumber
            self.from = from
            self.target = target
        }
    }

    /// All four SWIM + Lifeguard wire messages (fire-and-forget; ideal for SE-0575 `@oneway`)
    public enum WireMessage: Hashable, Codable, Sendable {
        case ping(Ping)
        case pingRequest(PingRequest)
        case ack(Ack)
        case nack(Nack)
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Member snapshot, timers, inputs, effects, observations

    public struct Member: Hashable, Sendable {
        public let node: NodeID
        public var status: Status
        public var protocolPeriod: UInt64
        public var suspicionStartedAt: Instant?

        public init(
            node: NodeID,
            status: Status,
            protocolPeriod: UInt64,
            suspicionStartedAt: Instant? = nil
        ) {
            self.node = node
            self.status = status
            self.protocolPeriod = protocolPeriod
            self.suspicionStartedAt = suspicionStartedAt
        }
    }

    public struct MemberStatusChangedEvent: Hashable, Sendable {
        public let previousStatus: Status?
        public let member: Member

        public init(previousStatus: Status?, member: Member) {
            self.previousStatus = previousStatus
            self.member = member
        }
    }

    public enum LHModifierEvent: Hashable, Sendable {
        case successfulProbe
        case failedProbe
        case refutingSuspectAboutSelf
        case probeWithMissedNack(count: Int)
    }

    public enum TimerID: Hashable, Sendable {
        case protocolPeriod
        case directProbeTimeout(SequenceNumber)
        case relayNack(SequenceNumber)
        case relayExpire(SequenceNumber)
        case suspicion(NodeID, Incarnation)
        case joinRetry(Address)
        case tombstoneCleanup
    }

    public enum Destination: Hashable, Sendable {
        case member(NodeID)
        case contactPoint(Address)

        public var address: Address {
            switch self {
            case .member(let node): return node.address
            case .contactPoint(let addr): return addr
            }
        }
    }

    public enum Input: Hashable, Sendable {
        case start
        case shutdown
        case received(WireMessage)
        case timerFired(TimerID)
        case monitor(Address)
        case confirmDead(NodeID)
    }

    /// Structured trace/debug observability events emitted as pure data so drivers can log/record metrics
    public enum Observation: Hashable, Sendable {
        case probeStarted(target: NodeID, sequenceNumber: SequenceNumber, period: UInt64)
        case probeEscalatedToIndirect(target: NodeID, intermediaries: [NodeID], budgetNanoseconds: UInt64)
        case probeSucceeded(target: NodeID, via: NodeID?, newLHM: Int)
        case probeFailed(target: NodeID, missedNacks: Int, newLHM: Int)
        case lhmAdjusted(event: LHModifierEvent, oldValue: Int, newValue: Int)
        case refutedSelf(status: Status, newIncarnation: Incarnation)
        case relayStarted(origin: NodeID, target: NodeID, localSequenceNumber: SequenceNumber)
        case relayAckForwarded(origin: NodeID, target: NodeID, originSequenceNumber: SequenceNumber)
        case relayNackSent(origin: NodeID, target: NodeID, originSequenceNumber: SequenceNumber)
        case suspicionTimerScheduled(node: NodeID, incarnation: Incarnation, confirmations: Int, timeoutNanoseconds: UInt64)
        case memberRetiredForNewUID(old: NodeID, new: NodeID)
        case droppedMessage(reason: String)
    }

    public enum Effect: Hashable, Sendable {
        case send(WireMessage, to: Destination)
        case schedule(TimerID, after: Duration)
        case cancel(TimerID)
        case membershipChanged(MemberStatusChangedEvent)
        case observed(Observation)
        case selfDeclaredDead
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Pure value configuration (no Logger, no Metrics, no closures)

    public enum UnreachabilityMode: Hashable, Sendable {
        case disabled
        case enabled
    }

    public struct Configuration: Hashable, Sendable {
        /// Base protocol period `T` (SWIM 3.1)
        public var probeInterval: Duration = .seconds(1)
        /// Base direct ping timeout (must be < `probeInterval`)
        public var pingTimeout: Duration = .milliseconds(300)
        /// Number of indirect probe intermediaries `k` (SWIM 3.1)
        public var indirectProbeCount: Int = 3
        /// Fraction of indirect probe budget after which an intermediary sends a `.nack` (Lifeguard IV.A)
        public var indirectPingTimeoutMultiplier: Double = 0.8
        /// Maximum Local Health Multiplier `S` (Lifeguard IV.A; 0 disables LHM scaling)
        public var maxLocalHealthMultiplier: Int = 8

        /// Lifeguard IV.B & V.C: `Min = alpha * max(1, ceil(log10(N))) * probeInterval`
        public var suspicionMinMultiplier: Double = 4.0
        /// Lifeguard IV.B & V.C: `Max = beta * Min`
        public var suspicionMaxFactor: Double = 6.0
        /// Total suspectors tracked (originator + `K` additional independent confirmations; Lifeguard IV.B)
        public var maxIndependentSuspicions: Int = 4

        /// Maximum piggybacked rumors per wire message (SWIM 4.1)
        public var maxGossipEntriesPerMessage: Int = 12
        /// Dissemination multiplier `lambda` in `lambda * ceil(log2(N + 1))` (SWIM 4.1)
        public var gossipMultiplier: Double = 3.0

        public var unreachability: UnreachabilityMode = .disabled
        public var tombstoneTTL: Duration = .seconds(4 * 3600)
        public var tombstoneCleanupInterval: Duration = .seconds(5 * 60)
        public var joinRetryInterval: Duration = .seconds(5)

        public init() {}
    }
}

extension Duration {
    internal var clampedNanoseconds: UInt64 {
        let (seconds, attoseconds) = self.components
        if seconds < 0 { return 0 }
        let secNs = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if secNs.overflow { return .max }
        let attoNs = UInt64(max(0, attoseconds) / 1_000_000_000)
        let (total, overflow) = secNs.partialValue.addingReportingOverflow(attoNs)
        return overflow ? .max : total
    }
}

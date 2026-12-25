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

import SWIMCore
import Testing

@Suite
struct SWIMCoreTests {
    let n1 = SWIMCore.NodeID(host: "127.0.0.1", port: 7001, uid: 1001)
    let n2 = SWIMCore.NodeID(host: "127.0.0.1", port: 7002, uid: 1002)
    let n3 = SWIMCore.NodeID(host: "127.0.0.1", port: 7003, uid: 1003)
    let n4 = SWIMCore.NodeID(host: "127.0.0.1", port: 7004, uid: 1004)
    let n5 = SWIMCore.NodeID(host: "127.0.0.1", port: 7005, uid: 1005)

    // ==== -----------------------------------------------------------------------
    // MARK: Status join-semilattice (SWIM 4.2 + Lifeguard IV.B)

    @Test
    func test_status_supersedesAndMerged_semilatticeLaws() {
        let s1: SWIMCore.Status = .suspect(incarnation: 1, suspectedBy: [self.n2])
        let s2: SWIMCore.Status = .suspect(incarnation: 1, suspectedBy: [self.n3])
        let s3: SWIMCore.Status = .suspect(incarnation: 1, suspectedBy: [self.n4])

        // incomparable sets do not supersede each other
        #expect(!s1.supersedes(s2))
        #expect(!s2.supersedes(s1))

        // idempotence, commutativity, associativity
        let (m12, adv12) = s1.merged(with: s2, maxIndependentSuspicions: 4)
        let (m21, adv21) = s2.merged(with: s1, maxIndependentSuspicions: 4)
        #expect(adv12 && adv21)
        #expect(m12 == m21)
        #expect(m12.supersedes(s1) && m12.supersedes(s2))

        let (idem, advIdem) = m12.merged(with: m12, maxIndependentSuspicions: 4)
        #expect(idem == m12)
        #expect(!advIdem)

        let (left, _) = m12.merged(with: s3, maxIndependentSuspicions: 4)
        let (m23, _) = s2.merged(with: s3, maxIndependentSuspicions: 4)
        let (right, _) = s1.merged(with: m23, maxIndependentSuspicions: 4)
        #expect(left == right)
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Direct -> Indirect probe lifecycle (SWIM 3.1 + Lifeguard IV.A)

    @Test
    func test_directTimeout_escalatesWithoutSuspecting_andIndirectAckDecrementsLHM() {
        var sm = SWIMCore.StateMachine(myself: self.n1, randomSeed: 42)
        let t0 = SWIMCore.Instant.zero
        _ = sm.handle(.start, now: t0)
        // introduce n2 and n3 via direct pings
        _ = sm.handle(.received(.ping(SWIMCore.Ping(sequenceNumber: 1, from: self.n2, gossip: []))), now: t0)
        _ = sm.handle(.received(.ping(SWIMCore.Ping(sequenceNumber: 1, from: self.n3, gossip: []))), now: t0)

        // trigger a protocol period tick -> sends direct ping
        let t1 = t0.advanced(by: .seconds(1))
        let tickEffects = sm.handle(.timerFired(.protocolPeriod), now: t1)

        var pingSeq: SWIMCore.SequenceNumber?
        var pingTarget: SWIMCore.NodeID?
        for effect in tickEffects {
            if case .send(.ping(let ping), to: .member(let target)) = effect {
                pingSeq = ping.sequenceNumber
                pingTarget = target
            }
        }
        guard let seq = pingSeq, let target = pingTarget else {
            Issue.record("Expected direct ping effect")
            return
        }

        // direct ping times out -> must escalate to pingRequest WITHOUT suspecting or bumping LHM
        let t2 = t1.advanced(by: .milliseconds(300))
        let timeoutEffects = sm.handle(.timerFired(.directProbeTimeout(seq)), now: t2)
        #expect(sm.status(of: target)?.isAlive == true, "SWIM 3.1: must not suspect on direct timeout")
        #expect(sm.localHealthMultiplier == 0, "Lifeguard IV.A: must not increment LHM on direct timeout")

        var relaySeq: SWIMCore.SequenceNumber?
        var intermediary: SWIMCore.NodeID?
        for effect in timeoutEffects {
            if case .send(.pingRequest(let req), to: .member(let peer)) = effect {
                relaySeq = req.sequenceNumber
                intermediary = peer
            }
        }
        guard let rSeq = relaySeq, let via = intermediary else {
            Issue.record("Expected pingRequest effect")
            return
        }

        // indirect ack arrives -> probe succeeds, target stays alive, LHM stays 0 (net -1 if > 0)
        let t3 = t2.advanced(by: .milliseconds(50))
        let ackEffects = sm.handle(
            .received(
                .ack(
                    SWIMCore.Ack(
                        sequenceNumber: rSeq,
                        from: via,
                        target: target,
                        incarnation: 0,
                        via: via,
                        gossip: []
                    )
                )
            ),
            now: t3
        )
        #expect(sm.status(of: target)?.isAlive == true)
        #expect(ackEffects.contains(.observed(.probeSucceeded(target: target, via: via, newLHM: 0))))
        #expect(sm.invariantViolations().isEmpty)
    }

    @Test
    func test_intermediary_sendsNackAt80PercentAndStillForwardsLateAck() {
        var sm = SWIMCore.StateMachine(myself: self.n2, randomSeed: 11)
        let t0 = SWIMCore.Instant.zero
        _ = sm.handle(.start, now: t0)

        let req = SWIMCore.PingRequest(
            sequenceNumber: 99,
            from: self.n1,
            target: self.n3,
            budgetNanoseconds: 500_000_000,
            gossip: []
        )
        let relayEffects = sm.handle(.received(.pingRequest(req)), now: t0)

        var localSeq: SWIMCore.SequenceNumber?
        for effect in relayEffects {
            if case .send(.ping(let ping), to: .member(self.n3)) = effect {
                localSeq = ping.sequenceNumber
            }
        }
        guard let lSeq = localSeq else {
            Issue.record("Expected relayed ping to n3")
            return
        }

        // At 80% of budget (400ms), intermediary sends `.nack` to origin and arms `.relayExpire`
        let t1 = t0.advanced(by: .milliseconds(400))
        let nackEffects = sm.handle(.timerFired(.relayNack(lSeq)), now: t1)
        let sentNack = nackEffects.contains {
            if case .send(.nack(let n), to: .member(self.n1)) = $0 {
                return n.sequenceNumber == 99 && n.target == self.n3
            }
            return false
        }
        #expect(sentNack)
        #expect(nackEffects.contains(.schedule(.relayExpire(lSeq), after: .milliseconds(100))))

        // Target responds 50ms later (within remaining 20% budget) -> intermediary STILL forwards `.ack`!
        let t2 = t1.advanced(by: .milliseconds(50))
        let forwardEffects = sm.handle(
            .received(.ack(SWIMCore.Ack(sequenceNumber: lSeq, from: self.n3, target: self.n3, incarnation: 0, via: nil, gossip: []))),
            now: t2
        )
        let forwardedAck = forwardEffects.contains {
            if case .send(.ack(let a), to: .member(self.n1)) = $0 {
                return a.sequenceNumber == 99 && a.target == self.n3 && a.via == self.n2
            }
            return false
        }
        #expect(forwardedAck)
        #expect(forwardEffects.contains(.cancel(.relayExpire(lSeq))))
        #expect(sm.localHealthMultiplier == 0, "Lifeguard IV.A: intermediary must not adjust own LHM")
    }

    @Test
    func test_lateDirectAckDuringIndirectPhase_andIndirectAckDecrementsNonZeroLHM() {
        var sm = SWIMCore.StateMachine(myself: self.n1, randomSeed: 42)
        let t0 = SWIMCore.Instant.zero
        _ = sm.handle(.start, now: t0)
        _ = sm.handle(.received(.ping(SWIMCore.Ping(sequenceNumber: 1, from: self.n2, gossip: []))), now: t0)
        _ = sm.handle(.received(.ping(SWIMCore.Ping(sequenceNumber: 1, from: self.n3, gossip: []))), now: t0)

        // Raise LHM to 2 via a failed probe with 1 missed nack
        let t1 = t0.advanced(by: .seconds(1))
        let tick1 = sm.handle(.timerFired(.protocolPeriod), now: t1)
        guard case .send(.ping(let p1), to: .member(_))? = tick1.first(where: {
            if case .send(.ping, to: _) = $0 { return true }
            return false
        }) else {
            Issue.record("Expected first ping")
            return
        }
        _ = sm.handle(.timerFired(.directProbeTimeout(p1.sequenceNumber)), now: t1.advanced(by: .milliseconds(300)))

        // Period ends with no ack and 1 missed nack -> LHM becomes +1 (failed) + 1 (missed nack) = 2
        let t2 = t1.advanced(by: .seconds(1))
        let tick2 = sm.handle(.timerFired(.protocolPeriod), now: t2)
        #expect(sm.localHealthMultiplier == 2)

        // Second probe starts -> direct timeout -> LATE direct ack arrives during indirect phase -> LHM drops 2 -> 1!
        guard case .send(.ping(let p2), to: .member(let target2))? = tick2.first(where: {
            if case .send(.ping, to: _) = $0 { return true }
            return false
        }) else {
            Issue.record("Expected second ping")
            return
        }
        let t3 = t2.advanced(by: .milliseconds(900))
        _ = sm.handle(.timerFired(.directProbeTimeout(p2.sequenceNumber)), now: t3)

        let lateAckEffects = sm.handle(
            .received(.ack(SWIMCore.Ack(sequenceNumber: p2.sequenceNumber, from: target2, target: target2, incarnation: 0, via: nil, gossip: []))),
            now: t3.advanced(by: .milliseconds(50))
        )
        #expect(sm.localHealthMultiplier == 1, "SWIM 3.1 / Lifeguard IV.A: late direct ack must succeed and decrement LHM")
        #expect(lateAckEffects.contains(.observed(.probeSucceeded(target: target2, via: nil, newLHM: 1))))
        #expect(sm.invariantViolations().isEmpty)
    }

    @Test
    func test_suspicionTimeout_scalesLogarithmicallyWithClusterSizeAndConfirmations() {
        var config = SWIMCore.Configuration()
        config.probeInterval = .seconds(1)
        config.suspicionMinMultiplier = 4.0
        config.suspicionMaxFactor = 6.0
        config.maxIndependentSuspicions = 4

        var sm = SWIMCore.StateMachine(myself: self.n1, configuration: config, randomSeed: 7)
        let smallMax = sm.suspicionTimeout(suspectedByCount: 1)
        let smallMin = sm.suspicionTimeout(suspectedByCount: 4)
        #expect(smallMax == .seconds(24))
        #expect(smallMin == .seconds(4))
        #expect(sm.suspicionTimeout(suspectedByCount: 2) < smallMax)

        // add 15 peers -> N = 16 -> ceil(log10(16)) = 2 -> timeouts double
        for i in 1...15 {
            let peer = SWIMCore.NodeID(host: "10.0.0.1", port: 8000 + i, uid: UInt64(2000 + i))
            _ = sm.handle(.received(.ping(SWIMCore.Ping(sequenceNumber: 1, from: peer, gossip: []))), now: .zero)
        }
        #expect(sm.suspicionTimeout(suspectedByCount: 1) == .seconds(48))
        #expect(sm.suspicionTimeout(suspectedByCount: 4) == .seconds(8))
    }

    // ==== -----------------------------------------------------------------------
    // MARK: Deterministic multi-node discrete-event simulator

    private struct DiscreteEventSimulator {
        struct ScheduledEvent {
            let time: SWIMCore.Instant
            let order: UInt64
            let targetAddress: SWIMCore.Address
            let input: SWIMCore.Input
        }

        var nodes: [SWIMCore.Address: SWIMCore.StateMachine] = [:]
        var crashed: Set<SWIMCore.Address> = []
        /// Dropped directed links `(from, to)` for testing asymmetric partitions & indirect probing
        var droppedLinks: Set<DirectedLink> = []
        var now: SWIMCore.Instant = .zero
        var networkLatency: Duration = .milliseconds(10)

        private var events: [ScheduledEvent] = []
        private var armedTimers: [TimerKey: UInt64] = [:]
        private var nextOrder: UInt64 = 1

        struct DirectedLink: Hashable {
            let from: SWIMCore.Address
            let to: SWIMCore.Address
        }

        struct TimerKey: Hashable {
            let address: SWIMCore.Address
            let timerID: SWIMCore.TimerID
        }

        mutating func addNode(_ nodeID: SWIMCore.NodeID, config: SWIMCore.Configuration = .init(), seed: UInt64) {
            self.nodes[nodeID.address] = SWIMCore.StateMachine(myself: nodeID, configuration: config, randomSeed: seed)
            self.crashed.remove(nodeID.address)
            self.deliver(.start, to: nodeID.address)
        }

        mutating func crash(_ address: SWIMCore.Address) {
            self.crashed.insert(address)
        }

        mutating func deliver(_ input: SWIMCore.Input, to address: SWIMCore.Address) {
            guard !self.crashed.contains(address), var sm = self.nodes[address] else { return }
            let effects = sm.handle(input, now: self.now)
            self.nodes[address] = sm

            let violations = sm.invariantViolations()
            #expect(violations.isEmpty, "Invariant violation on \(address): \(violations)")

            for effect in effects {
                switch effect {
                case .send(let message, to: let dest):
                    guard !self.droppedLinks.contains(DirectedLink(from: address, to: dest.address)) else {
                        continue
                    }
                    self.scheduleEvent(
                        at: self.now.advanced(by: self.networkLatency),
                        address: dest.address,
                        input: .received(message)
                    )
                case .schedule(let timerID, after: let delay):
                    let key = TimerKey(address: address, timerID: timerID)
                    let token = self.scheduleEvent(
                        at: self.now.advanced(by: delay),
                        address: address,
                        input: .timerFired(timerID)
                    )
                    self.armedTimers[key] = token
                case .cancel(let timerID):
                    self.armedTimers.removeValue(forKey: TimerKey(address: address, timerID: timerID))
                case .membershipChanged, .observed, .selfDeclaredDead:
                    break
                }
            }
        }

        @discardableResult
        private mutating func scheduleEvent(
            at time: SWIMCore.Instant,
            address: SWIMCore.Address,
            input: SWIMCore.Input
        ) -> UInt64 {
            let order = self.nextOrder
            self.nextOrder += 1
            self.events.append(ScheduledEvent(time: time, order: order, targetAddress: address, input: input))
            return order
        }

        mutating func run(until endTime: SWIMCore.Instant) {
            while !self.events.isEmpty {
                // pop earliest event deterministically
                var minIdx = 0
                for i in 1..<self.events.count {
                    let a = self.events[i]
                    let b = self.events[minIdx]
                    if a.time < b.time || (a.time == b.time && a.order < b.order) {
                        minIdx = i
                    }
                }
                if self.events[minIdx].time > endTime { break }
                let ev = self.events.remove(at: minIdx)

                // ignore cancelled or superseded timers
                if case .timerFired(let timerID) = ev.input {
                    let key = TimerKey(address: ev.targetAddress, timerID: timerID)
                    guard self.armedTimers[key] == ev.order else { continue }
                    self.armedTimers.removeValue(forKey: key)
                }

                self.now = ev.time
                self.deliver(ev.input, to: ev.targetAddress)
            }
            self.now = endTime
        }
    }

    @Test
    func test_simulator_5NodeCluster_joinCrashAndRestartWithNewUID() {
        var config = SWIMCore.Configuration()
        config.probeInterval = .milliseconds(200)
        config.pingTimeout = .milliseconds(60)
        config.suspicionMinMultiplier = 2.0
        config.suspicionMaxFactor = 3.0

        var sim = DiscreteEventSimulator()
        let all = [self.n1, self.n2, self.n3, self.n4, self.n5]
        for (idx, node) in all.enumerated() {
            sim.addNode(node, config: config, seed: UInt64(100 + idx))
        }
        // chain-join: n2->n1, n3->n2, n4->n3, n5->n4
        for idx in 1..<all.count {
            sim.deliver(.monitor(all[idx - 1].address), to: all[idx].address)
        }

        // 1) All 5 nodes converge to full membership with zero false suspicions
        sim.run(until: SWIMCore.Instant.zero.advanced(by: .seconds(5)))
        for node in all {
            let sm = sim.nodes[node.address]!
            #expect(sm.memberCount == 5, "\(node) expected 5 members, got \(sm.memberCount)")
            #expect(sm.members.allSatisfy { $0.status.isAlive })
        }

        // 2) Crash n5 -> all 4 survivors converge to 4 members and tombstone n5
        sim.crash(self.n5.address)
        sim.run(until: sim.now.advanced(by: .seconds(10)))
        for survivor in [self.n1, self.n2, self.n3, self.n4] {
            let sm = sim.nodes[survivor.address]!
            #expect(sm.memberCount == 4, "\(survivor) expected 4 members after n5 crash, got \(sm.memberCount)")
            #expect(sm.hasTombstone(self.n5))
        }

        // 3) Restart n5 on the same host/port with a fresh UID -> all 5 nodes converge again
        let n5Restarted = SWIMCore.NodeID(address: self.n5.address, uid: 9999)
        sim.addNode(n5Restarted, config: config, seed: 555)
        sim.deliver(.monitor(self.n1.address), to: n5Restarted.address)
        sim.run(until: sim.now.advanced(by: .seconds(5)))
        for node in [self.n1, self.n2, self.n3, self.n4, n5Restarted] {
            let sm = sim.nodes[node.address]!
            #expect(sm.memberCount == 5, "\(node) expected 5 members after restart, got \(sm.memberCount)")
            #expect(sm.member(for: n5Restarted)?.status.isAlive == true)
        }
    }

    @Test
    func test_simulator_asymmetricLinkDrop_indirectProbePreventsFalseSuspicion() {
        var config = SWIMCore.Configuration()
        config.probeInterval = .milliseconds(200)
        config.pingTimeout = .milliseconds(60)

        var sim = DiscreteEventSimulator()
        for (idx, node) in [self.n1, self.n2, self.n3].enumerated() {
            sim.addNode(node, config: config, seed: UInt64(200 + idx))
        }
        sim.deliver(.monitor(self.n1.address), to: self.n2.address)
        sim.deliver(.monitor(self.n1.address), to: self.n3.address)
        sim.run(until: SWIMCore.Instant.zero.advanced(by: .seconds(3)))

        // Break direct link n1 <-> n2; n3 can still reach both!
        sim.droppedLinks.insert(.init(from: self.n1.address, to: self.n2.address))
        sim.droppedLinks.insert(.init(from: self.n2.address, to: self.n1.address))

        sim.run(until: sim.now.advanced(by: .seconds(6)))

        // Thanks to indirect probing via n3, neither n1 nor n2 is ever falsely suspected or declared dead
        #expect(sim.nodes[self.n1.address]!.member(for: self.n2)?.status.isAlive == true)
        #expect(sim.nodes[self.n2.address]!.member(for: self.n1)?.status.isAlive == true)
        #expect(sim.nodes[self.n1.address]!.memberCount == 3)
    }

    @Test
    func test_simulator_isBitForBitDeterministic() {
        func runOnce() -> [SWIMCore.StateMachine] {
            var config = SWIMCore.Configuration()
            config.probeInterval = .milliseconds(200)
            config.pingTimeout = .milliseconds(60)
            var sim = DiscreteEventSimulator()
            for (idx, node) in [self.n1, self.n2, self.n3].enumerated() {
                sim.addNode(node, config: config, seed: UInt64(777 + idx))
            }
            sim.deliver(.monitor(self.n1.address), to: self.n2.address)
            sim.deliver(.monitor(self.n2.address), to: self.n3.address)
            sim.run(until: SWIMCore.Instant.zero.advanced(by: .seconds(4)))
            return [self.n1, self.n2, self.n3].map { sim.nodes[$0.address]! }
        }

        #expect(runOnce() == runOnce())
    }
}

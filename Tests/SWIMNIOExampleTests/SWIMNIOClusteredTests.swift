//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Cluster Membership open source project
//
// Copyright (c) 2018-2019 Apple Inc. and the Swift Cluster Membership project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Cluster Membership project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import ClusterMembership
import Logging
import NIO
import SWIM
import SWIMTestKit
import Testing

@testable import SWIMNIOExample

@Suite(.serialized)
struct SWIMNIOClusteredTests {

    // ==== ------------------------------------------------------------------------------------------------------------
    // MARK: White box tests // TODO: implement more of the tests in terms of inspecting events

    // ==== ------------------------------------------------------------------------------------------------------------
    // MARK: Black box tests, we let the nodes run and inspect their state via logs
    @Test
    func test_real_peers_2_connect() async throws {
        try await withRealClusteredTestScope { cluster in
            let (firstHandler, _) = try await cluster.makeClusterNode()

            let (secondHandler, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [firstHandler.shell.node]
            }

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: #""swim/members/count": 2"#)
            try await cluster.capturedLogs(of: secondHandler.shell.node)
                .log(grep: #""swim/members/count": 2"#)
        }
    }

    @Test
    func test_real_garbageDatagram_shouldNotStopInboundProcessing() async throws {
        try await withRealClusteredTestScope { cluster in
            let (first, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
            }

            // a single malformed datagram must not terminate the node's inbound processing
            let client = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .bind(host: "127.0.0.1", port: 0).get()
            let garbage = client.allocator.buffer(string: "this is definitely not a SWIM message")
            try await client.writeAndFlush(
                AddressedEnvelope(
                    remoteAddress: try SocketAddress(ipAddress: "127.0.0.1", port: first.shell.node.port),
                    data: garbage
                )
            ).get()
            try await client.close().get()
            try await Task.sleep(for: .milliseconds(300))

            let (_, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.initialContactPoints = [first.shell.node]
            }

            try await cluster.capturedLogs(of: first.shell.node)
                .log(grep: #""swim/members/count": 2"#, within: .seconds(10))
        }
    }

    @Test
    func test_real_unreachableContactPoint_retryingMonitorTaskShouldStayTracked() async throws {
        try await withRealClusteredTestScope { cluster in
            let unreachable = Node(protocol: "udp", host: "127.0.0.1", port: 59_998, uid: nil)
            let (service, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [unreachable]
            }

            // the initial attempt takes ~1s to time out, then waits 5s before re-attempting; wait until the re-attempt
            try await Task.sleep(for: .seconds(7))

            // the retry's task must still be tracked, so that shutting down the shell can cancel it
            #expect(await service.shell.monitoringTasks.count == 1)
            await service.shell.receiveShutdown()
            #expect(await service.shell.monitoringTasks.isEmpty)
        }
    }

    @Test
    func test_real_peers_5_crashTwoNodesAndRestartWithNewUID() async throws {
        try await withRealClusteredTestScope { cluster in
            let configure: @Sendable (inout SWIMNIO.Settings) -> Void = { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.pingTimeout = .milliseconds(80)
                settings.swim.lifeguard.suspicionTimeoutMin = .seconds(1)
                settings.swim.lifeguard.suspicionTimeoutMax = .seconds(3)
            }

            let (n1, _) = try await cluster.makeClusterNode { settings in
                configure(&settings)
            }
            let (n2, _) = try await cluster.makeClusterNode { settings in
                configure(&settings)
                settings.swim.initialContactPoints = [n1.shell.node]
            }
            let (n3, _) = try await cluster.makeClusterNode { settings in
                configure(&settings)
                settings.swim.initialContactPoints = [n2.shell.node]
            }
            let (n4, ch4) = try await cluster.makeClusterNode { settings in
                configure(&settings)
                settings.swim.initialContactPoints = [n3.shell.node]
            }
            let (n5, ch5) = try await cluster.makeClusterNode { settings in
                configure(&settings)
                settings.swim.initialContactPoints = [n4.shell.node]
            }

            // 1) All 5 nodes converge to full membership
            for node in [n1, n2, n3, n4, n5] {
                try await cluster.capturedLogs(of: node.shell.node)
                    .log(grep: #""swim/members/count": 5"#, within: .seconds(15))
            }

            // 2) Abruptly crash n4 and n5 (close their UDP sockets without graceful shutdown)
            try await ch4.close().get()
            try await ch5.close().get()

            // 3) All 3 survivors detect both crashes and converge down to 3 members
            for survivor in [n1, n2, n3] {
                try await cluster.capturedLogs(of: survivor.shell.node)
                    .log(grep: #""swim/members/count": 3"#, within: .seconds(20))
            }

            // 4) Bring up a replacement node and rejoin -> all 4 live nodes converge to 4
            let (n5Replacement, _) = try await cluster.makeClusterNode { settings in
                configure(&settings)
                settings.swim.initialContactPoints = [n1.shell.node]
            }

            for node in [n1, n2, n3, n5Replacement] {
                try await cluster.capturedLogs(of: node.shell.node)
                    .log(grep: #""swim/members/count": 4"#, within: .seconds(15))
            }
        }
    }

    @Test
    func test_real_peers_2_connect_first_terminates() async throws {
        try await withRealClusteredTestScope { cluster in
            let (firstHandler, firstChannel) = try await cluster.makeClusterNode { settings in
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }

            let (secondHandler, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [firstHandler.shell.node]

                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: #""swim/members/count": 2"#)

            // close first channel
            firstHandler.log.warning("Stopping \(firstHandler.shell.node)...")
            secondHandler.log.warning("Stopping \(firstHandler.shell.node)...")
            try await firstChannel.close().get()

            // we should get back down to a 1 node cluster
            // TODO: add same tests but embedded
            try await cluster.capturedLogs(of: secondHandler.shell.node)
                .log(grep: #""swim/suspects/count": 1"#, within: .seconds(20))
        }
    }

    @Test
    func test_real_peers_2_connect_peerCountNeverExceeds2() async throws {
        try await withRealClusteredTestScope { cluster in
            let (firstHandler, _) = try await cluster.makeClusterNode { settings in
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }

            let (secondHandler, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [firstHandler.shell.node]

                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: #""swim/members/count": 2"#)

            try await Task.sleep(for: .seconds(5))

            do {
                let found = try await cluster.capturedLogs(of: secondHandler.shell.node)
                    .log(grep: #""swim/members/count": 3"#, within: .seconds(5))
                Issue.record("Found unexpected members count: 3! Log message: \(found)")
                return
            } catch {
                ()  // good!
            }
        }
    }

    @Test
    func test_real_peers_5_connect() async throws {
        try await withRealClusteredTestScope { cluster in
            let (first, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
            }
            let (second, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.initialContactPoints = [first.shell.node]
            }
            let (third, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.initialContactPoints = [second.shell.node]
            }
            let (fourth, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.initialContactPoints = [third.shell.node]
            }
            let (fifth, _) = try await cluster.makeClusterNode { settings in
                settings.swim.probeInterval = .milliseconds(200)
                settings.swim.initialContactPoints = [fourth.shell.node]
            }

            for handler in [first, second, third, fourth, fifth] {
                do {
                    try await cluster.capturedLogs(of: handler.shell.node)
                        .log(
                            grep: #""swim/members/count": 5"#,
                            within: .seconds(5)
                        )
                } catch {
                    throw TestError("Failed to find expected logs on \(handler.shell.node)", error: error)
                }
            }
        }
    }

    @Test
    func test_real_peers_5_connect_butSlowly() async throws {
        try await withRealClusteredTestScope { cluster in
            let (first, _) = try await cluster.makeClusterNode { settings in
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (second, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [first.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            // we sleep in order to ensure we exhaust the "gossip at most ... times" logic
            try await Task.sleep(for: .seconds(4))
            let (third, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [second.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (fourth, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [third.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            // after joining two more, we sleep again to make sure they all exhaust their gossip message counts
            try await Task.sleep(for: .seconds(2))
            let (fifth, _) = try await cluster.makeClusterNode { settings in
                // we connect fir the first, they should exchange all information
                settings.swim.initialContactPoints = [
                    first.shell.node,
                    fourth.shell.node,
                ]
            }

            for handler in [first, second, third, fourth, fifth] {
                do {
                    try await cluster.capturedLogs(of: handler.shell.node)
                        .log(
                            grep: #""swim/members/count": 5"#,
                            within: .seconds(5)
                        )
                } catch {
                    throw TestError("Failed to find expected logs on \(handler.shell.node)", error: error)
                }
            }
        }
    }

    @Test
    func test_real_peers_5_then1Dies_becomesSuspect() async throws {
        try await withRealClusteredTestScope { cluster in
            let (first, firstChannel) = try await cluster.makeClusterNode { settings in
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (second, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [first.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (third, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [second.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (fourth, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [third.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }
            let (fifth, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [fourth.shell.node]
                settings.swim.pingTimeout = .milliseconds(100)
                settings.swim.probeInterval = .milliseconds(500)
            }

            for handler in [first, second, third, fourth, fifth] {
                do {
                    try await cluster.capturedLogs(of: handler.shell.node)
                        .log(
                            grep: #""swim/members/count": 5"#,
                            within: .seconds(20)
                        )
                } catch {
                    throw TestError("Failed to find expected logs on \(handler.shell.node)", error: error)
                }
            }

            try await firstChannel.close().get()

            // The first node is shut down; it won't emit further logs.
            for handler in [second, third, fourth, fifth] {
                do {
                    try await cluster.capturedLogs(of: handler.shell.node)
                        .log(
                            grep: #""swim/suspects/count": 1"#,
                            within: .seconds(10)
                        )
                } catch {
                    throw TestError("Failed to find expected logs on \(handler.shell.node)", error: error)
                }
            }
        }
    }

    // ==== ----------------------------------------------------------------------------------------------------------------
    // MARK: nack tests
    @Test
    func test_real_pingRequestsGetSent_nacksArriveBack() async throws {
        try await withRealClusteredTestScope { cluster in
            let (firstHandler, _) = try await cluster.makeClusterNode()
            let (secondHandler, _) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [firstHandler.shell.node]
            }
            let (thirdHandler, thirdChannel) = try await cluster.makeClusterNode { settings in
                settings.swim.initialContactPoints = [firstHandler.shell.node, secondHandler.shell.node]
            }

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: #""swim/members/count": 3"#)
            try await cluster.capturedLogs(of: secondHandler.shell.node)
                .log(grep: #""swim/members/count": 3"#)
            try await cluster.capturedLogs(of: thirdHandler.shell.node)
                .log(grep: #""swim/members/count": 3"#)

            try await thirdChannel.close().get()

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: "Read successful: response/nack")
            try await cluster.capturedLogs(of: secondHandler.shell.node)
                .log(grep: "Read successful: response/nack")

            try await cluster.capturedLogs(of: firstHandler.shell.node)
                .log(grep: #""swim/suspects/count": 1"#)
            try await cluster.capturedLogs(of: secondHandler.shell.node)
                .log(grep: #""swim/suspects/count": 1"#)
        }
    }
}

private struct TestError: Error {
    let message: String
    let error: Error

    init(_ message: String, error: Error) {
        self.message = message
        self.error = error
    }
}

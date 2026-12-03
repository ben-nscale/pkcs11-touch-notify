import Darwin
import Foundation
import Testing

@testable import TouchContext

/// Plays the agent: listens on a unix socket, lets `nc` connect, and checks agentClients finds nc
/// by matching socket addresses.
@Test func findsTheProcessConnectedToTheAgent() throws {
    let path = "/tmp/p11tn-test-\(getpid()).sock"
    unlink(path)
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    defer {
        close(listener)
        unlink(path)
    }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: Array(path.utf8))
    }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    try #require(bound == 0)
    try #require(listen(listener, 1) == 0)

    let nc = Process()
    nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    nc.arguments = ["-U", path]
    nc.standardInput = Pipe()  // kept open, so nc stays connected
    nc.standardOutput = FileHandle.nullDevice
    try nc.run()
    defer { nc.terminate() }

    let connection = accept(listener, nil, nil)
    try #require(connection >= 0)
    defer { close(connection) }

    let clients = agentClients(agent: getpid())
    #expect(clients.contains(nc.processIdentifier))
    #expect(ancestry(of: nc.processIdentifier).first?.name == "nc")
}

// Finds the request being served: our parent is ssh-pkcs11-helper, its parent is ssh-agent, and the
// agent's other unix-socket peers are its clients (ssh, ssh-keygen, ...).

import Foundation

public struct Request: Sendable {
    public var context: TouchContext
    /// The client first, then its ancestors.
    public var chain: [Proc]
    /// Other clients connected to the agent at the same time; the panel can't tell which is waiting.
    public var otherClients: Int
}

/// The request the agent above `helper` is serving, or nil if it can't be worked out.
public func currentRequest(helper: pid_t) -> Request? {
    guard let agent = parentPID(of: helper) else { return nil }
    let chains = agentClients(agent: agent, excluding: [helper, getpid()])
        .map { ancestry(of: $0) }
        .filter { !$0.isEmpty }
    guard let chain = chains.first(where: { expectedClients.contains($0[0].name) }) ?? chains.first else {
        return nil
    }
    let context = describe(chain: chain, readFile: readSigningBuffer, repoName: repositoryName)
    return Request(context: context, chain: chain, otherClients: chains.count - 1)
}

/// Reads git's signing buffer, and nothing else: the path comes from another process's argv.
func readSigningBuffer(_ path: String) -> String? {
    guard lastComponent(path)?.hasPrefix(".git_signing_buffer_tmp") == true,
        let handle = FileHandle(forReadingAtPath: path)
    else { return nil }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: 64 * 1024)).flatMap { String(data: $0, encoding: .utf8) }
}

/// Name of the repository containing `directory`: the nearest ancestor with a `.git`.
func repositoryName(_ directory: String) -> String? {
    var url = URL(fileURLWithPath: directory)
    while url.path != "/" {
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
            return url.lastPathComponent
        }
        url.deleteLastPathComponent()
    }
    return nil
}

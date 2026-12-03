// Reads other processes of the same user through libproc and sysctl: parent, executable, argv,
// environment, working directory and unix-socket connections. None of this needs root.

import Darwin

/// What we know about one process. Fields we could not read are empty.
public struct Proc: Sendable {
    public var pid: pid_t
    public var path: String
    public var args: [String]
    public var env: [String: String]
    public var cwd: String?

    public init(pid: pid_t, path: String, args: [String] = [], env: [String: String] = [:], cwd: String? = nil) {
        self.pid = pid
        self.path = path
        self.args = args
        self.env = env
        self.cwd = cwd
    }

    /// The executable's file name, e.g. "ssh-keygen".
    public var name: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// Reads a live process; nil if it has gone or is not ours.
    public static func read(_ pid: pid_t) -> Proc? {
        // PROC_PIDPATHINFO_MAXSIZE, which Swift can't import because it's a macro expression.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        var proc = Proc(pid: pid, path: string(from: buffer), cwd: workingDirectory(of: pid))
        if let raw = procArgs(of: pid), let parsed = parseProcArgs(raw) {
            proc.args = parsed.args
            proc.env = parsed.env
        }
        return proc
    }
}

/// The parent of `pid`, or nil once we reach launchd or cannot read it.
public func parentPID(of pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    let parent = pid_t(info.pbi_ppid)
    return parent > 1 ? parent : nil
}

/// `pid` and its ancestors, nearest first, stopping below launchd.
public func ancestry(of pid: pid_t, limit: Int = 32) -> [Proc] {
    var chain: [Proc] = []
    var next: pid_t? = pid
    while let current = next, chain.count < limit, let proc = Proc.read(current) {
        chain.append(proc)
        next = parentPID(of: current)
    }
    return chain
}

/// Processes holding the other end of a connection to one of `agent`'s unix sockets, i.e. its
/// clients. Matches socket addresses the way `lsof -U` does.
public func agentClients(agent: pid_t, excluding: Set<pid_t> = []) -> [pid_t] {
    let peers = Set(unixSockets(of: agent).map(\.peer).filter { $0 != 0 })
    guard !peers.isEmpty else { return [] }
    return userPIDs().filter { pid in
        pid != agent && !excluding.contains(pid) && unixSockets(of: pid).contains { peers.contains($0.pcb) }
    }
}

struct UnixSocket {
    /// Kernel address of this socket, and of the socket it is connected to (0 if none).
    var pcb: UInt64
    var peer: UInt64
}

func unixSockets(of pid: pid_t) -> [UnixSocket] {
    let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard size > 0 else { return [] }
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
    let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
    guard filled > 0 else { return [] }
    let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)
    return fds.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.stride).compactMap { fd in
        guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { return nil }
        var info = socket_fdinfo()
        guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, socketInfoSize) == socketInfoSize,
            info.psi.soi_kind == SOCKINFO_UN
        else { return nil }
        return UnixSocket(pcb: info.psi.soi_pcb, peer: info.psi.soi_proto.pri_un.unsi_conn_pcb)
    }
}

func userPIDs() -> [pid_t] {
    let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
    guard size > 0 else { return [] }
    // Room for processes started between the two calls.
    var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 64)
    let filled = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    return pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
}

func workingDirectory(of pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { string(from: Array($0.bindMemory(to: CChar.self))) }
    return path.isEmpty ? nil : path
}

/// The raw KERN_PROCARGS2 buffer: argc, executable path, argv and environment.
func procArgs(of pid: pid_t) -> [UInt8]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
    return Array(buffer.prefix(size))
}

/// Splits a KERN_PROCARGS2 buffer: a 32-bit argc, the executable path, NUL padding, then argc
/// NUL-terminated arguments followed by NUL-terminated environment entries.
public func parseProcArgs(_ raw: [UInt8]) -> (args: [String], env: [String: String])? {
    guard raw.count >= 4 else { return nil }
    let argc = Int(raw.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    var index = 4

    func nextString() -> String? {
        guard index < raw.count else { return nil }
        let start = index
        while index < raw.count, raw[index] != 0 { index += 1 }
        let value = String(decoding: raw[start..<index], as: UTF8.self)
        index += 1
        return value
    }

    guard nextString() != nil else { return nil }  // executable path
    while index < raw.count, raw[index] == 0 { index += 1 }

    var args: [String] = []
    for _ in 0..<argc {
        guard let arg = nextString() else { return nil }
        args.append(arg)
    }
    var env: [String: String] = [:]
    while let entry = nextString(), !entry.isEmpty {
        if let equals = entry.firstIndex(of: "=") {
            env[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        }
    }
    return (args, env)
}

private func string(from buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

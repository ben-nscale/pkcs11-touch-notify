// Turns the requesting process and its ancestors into two lines for the panel: what is being
// signed and who asked. Pure, so the tests can feed it made-up process chains.

/// What the panel shows besides "Touch your security key". Nil fields are left out.
public struct TouchContext: Sendable, Equatable {
    /// What the signature is for, e.g. "Sign commit “fix: typo” in homedir".
    public var operation: String?
    /// Who asked, e.g. "Claude Code (homedir) in Ghostty".
    public var requester: String?
    /// The client is not a program expected to use the key: worth a second look before touching.
    public var unexpected: Bool

    public init(operation: String? = nil, requester: String? = nil, unexpected: Bool = false) {
        self.operation = operation
        self.requester = requester
        self.unexpected = unexpected
    }
}

/// Programs that normally talk to the agent.
let expectedClients: Set<String> = ["ssh", "ssh-keygen", "ssh-add", "git"]

/// Describes a request from `chain`: the agent's client first, then its ancestors.
/// `readFile` reads git's signing buffer; `repoName` maps a directory to its repository's name.
public func describe(
    chain: [Proc],
    readFile: (String) -> String?,
    repoName: (String) -> String?
) -> TouchContext {
    guard let client = chain.first else { return TouchContext() }
    let operation: String?
    switch client.name {
    case "ssh-keygen":
        operation = keygenOperation(chain: chain, readFile: readFile, repoName: repoName)
    case "ssh":
        operation = sshOperation(args: client.args)
    default:
        operation = "Requested by \(client.name)"
    }
    return TouchContext(
        operation: operation,
        requester: requester(chain: chain),
        unexpected: !expectedClients.contains(client.name)
    )
}

// MARK: - ssh-keygen -Y sign (git commit and tag signing)

func keygenOperation(chain: [Proc], readFile: (String) -> String?, repoName: (String) -> String?) -> String? {
    let client = chain[0]
    let args = client.args
    guard let y = args.firstIndex(of: "-Y"), args.indices.contains(y + 1), args[y + 1] == "sign" else {
        return nil
    }
    let namespace = value(after: "-n", in: args) ?? "unknown"
    guard namespace == "git" else { return "Sign \(namespace) data" }

    let git = chain.first { $0.name == "git" }
    let subcommand = git.flatMap { gitSubcommand(args: $0.args) }
    // A bare repo with a separate work tree (like a dotfiles repo) is named by its git dir.
    let repo = git.flatMap(gitDirName) ?? (git?.cwd ?? client.cwd).flatMap(repoName)
    // git passes the object to sign in a temporary file, as the last argument.
    let buffer = args.last.flatMap(readFile)

    var text: String
    if let buffer, buffer.hasPrefix("object ") {
        let tag = buffer.split(separator: "\n").first { $0.hasPrefix("tag ") }?.dropFirst(4)
        text = tag.map { "Sign tag \($0)" } ?? "Sign tag"
    } else {
        text = buffer.flatMap(commitSubject).map { "Sign commit “\($0)”" } ?? "Sign commit"
        if let subcommand, !["commit", "tag"].contains(subcommand) {
            text += " (git \(subcommand))"
        }
    }
    if let repo {
        text += " in \(repo)"
    }
    return text
}

/// First line of a commit object's message (after the header's blank line).
func commitSubject(_ commit: String) -> String? {
    guard let blank = commit.range(of: "\n\n") else { return nil }
    let subject = commit[blank.upperBound...].prefix { $0 != "\n" }
    return subject.isEmpty ? nil : String(subject)
}

/// "homegit" for `git --git-dir=~/.homegit` or GIT_DIR=~/.homegit; nil if git finds its repo itself.
func gitDirName(_ git: Proc) -> String? {
    let option = git.args.first { $0.hasPrefix("--git-dir=") }?.dropFirst("--git-dir=".count)
    let path = option.map(String.init) ?? value(after: "--git-dir", in: git.args) ?? git.env["GIT_DIR"]
    guard let name = path.flatMap(lastComponent), name != ".git" else { return nil }
    return name.hasPrefix(".") ? String(name.dropFirst()) : name
}

/// The git subcommand in `args` (args[0] is the program), skipping global options.
func gitSubcommand(args: [String]) -> String? {
    let optionsWithValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace"]
    var index = 1
    while index < args.count {
        let arg = args[index]
        if optionsWithValue.contains(arg) {
            index += 2
        } else if arg.hasPrefix("-") {
            index += 1
        } else {
            return arg
        }
    }
    return nil
}

// MARK: - ssh (git push and fetch, logins)

func sshOperation(args: [String]) -> String? {
    guard let target = sshTarget(args: args) else { return nil }
    let host = target.destination.split(separator: "@").last.map(String.init) ?? target.destination
    let words = target.command.joined(separator: " ").split(separator: " ").map(String.init)
    guard let program = words.first else { return "SSH login to \(host)" }

    let repo = words.dropFirst().first.map { word in
        var repo = word.filter { $0 != "'" && $0 != "\"" }
        if repo.hasSuffix(".git") {
            repo.removeLast(4)
        }
        return repo.hasPrefix("/") ? String(repo.dropFirst()) : repo
    }
    switch program {
    case "git-receive-pack":
        return "Push to \(host):\(repo ?? "?")"
    case "git-upload-pack", "git-upload-archive":
        return "Fetch from \(host):\(repo ?? "?")"
    default:
        let command = words.joined(separator: " ")
        let shown = command.count > 40 ? String(command.prefix(39)) + "…" : command
        return "Run “\(shown)” on \(host)"
    }
}

/// The destination and remote command in an ssh command line (args[0] is the program).
func sshTarget(args: [String]) -> (destination: String, command: [String])? {
    // ssh options that take a value, from ssh(1).
    let optionsWithValue = Set("BbcDEeFIiJLlmOoPpQRSWw")
    var index = 1
    while index < args.count {
        let arg = args[index]
        if arg == "--" {
            index += 1
            break
        }
        guard arg.hasPrefix("-"), arg.count > 1 else { break }
        // Flags can be combined (-vT); a value-taking flag ends the group, with its value either
        // glued on (-p22) or in the next argument (-p 22).
        let flags = arg.dropFirst()
        if let option = flags.firstIndex(where: optionsWithValue.contains), flags.index(after: option) == flags.endIndex
        {
            index += 1
        }
        index += 1
    }
    guard index < args.count else { return nil }
    return (args[index], Array(args[(index + 1)...]))
}

// MARK: - Requester

func requester(chain: [Proc]) -> String? {
    let claude = chain.first { $0.name == "claude" }.map { claude in
        "Claude Code" + (claude.cwd.flatMap(lastComponent).map { " (\($0))" } ?? "")
    }
    // The outermost app bundle: the terminal, editor or Claude app the request came through.
    let app = chain.reversed().lazy.compactMap { appName(path: $0.path) }.first
    switch (claude, app) {
    case (let claude?, let app?): return "\(claude) in \(app)"
    case (let claude?, nil): return claude
    case (nil, let app?): return "From \(app)"
    case (nil, nil): return nil
    }
}

/// "Ghostty" for ".../Ghostty.app/Contents/MacOS/ghostty"; nil outside an app bundle.
func appName(path: String) -> String? {
    path.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
}

func lastComponent(_ path: String) -> String? {
    path.split(separator: "/").last.map(String.init)
}

func value(after option: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: option), args.indices.contains(index + 1) else { return nil }
    return args[index + 1]
}

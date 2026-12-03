import Darwin
import Testing

@testable import TouchContext

let ghostty = "/Applications/Ghostty.app/Contents/MacOS/ghostty"
let claudeCLI = "/Users/u/Library/Application Support/Claude/claude-code/2.1/claude.app/Contents/MacOS/claude"
let commitBuffer = "tree abc\nparent def\nauthor A <a@b> 1 +0000\n\nfeat: add thing\n\nMore detail.\n"

func keygen(buffer: String = "/tmp/.git_signing_buffer_tmpX") -> Proc {
    Proc(
        pid: 10, path: "/opt/homebrew/bin/ssh-keygen",
        args: ["ssh-keygen", "-Y", "sign", "-n", "git", "-f", "/k.pub", buffer])
}

func describeChain(_ chain: [Proc], buffer: String? = commitBuffer) -> TouchContext {
    describe(chain: chain, readFile: { _ in buffer }, repoName: { $0.hasPrefix("/w/proj") ? "proj" : nil })
}

@Test func commitFromClaudeCodeInATerminal() {
    let context = describeChain([
        keygen(),
        Proc(pid: 11, path: "/opt/homebrew/bin/git", args: ["git", "commit", "-m", "x"], cwd: "/w/proj/sub"),
        Proc(pid: 12, path: "/bin/bash"),
        Proc(pid: 13, path: claudeCLI, cwd: "/w/proj"),
        Proc(pid: 14, path: ghostty),
    ])
    #expect(
        context
            == TouchContext(
                operation: "Sign commit “feat: add thing” in proj",
                requester: "Claude Code (proj) in Ghostty"
            ))
}

@Test func commitDuringRebaseInDotfilesRepo() {
    let git = Proc(
        pid: 11, path: "/opt/homebrew/bin/git",
        args: ["git", "--work-tree=/Users/u", "--git-dir=/Users/u/.homegit", "rebase", "main"], cwd: "/Users/u")
    let context = describeChain([keygen(), git, Proc(pid: 14, path: ghostty)])
    #expect(context.operation == "Sign commit “feat: add thing” (git rebase) in homegit")
    #expect(context.requester == "From Ghostty")
}

@Test func tag() {
    let buffer = "object abc\ntype commit\ntag v1.0\ntagger A <a@b> 1 +0000\n\nRelease\n"
    let git = Proc(pid: 11, path: "/opt/homebrew/bin/git", args: ["git", "tag", "-s", "v1.0"], cwd: "/w/proj")
    #expect(describeChain([keygen(), git], buffer: buffer).operation == "Sign tag v1.0 in proj")
}

@Test func unreadableBufferStillSaysCommit() {
    let git = Proc(pid: 11, path: "/opt/homebrew/bin/git", args: ["git", "commit"], cwd: "/elsewhere")
    #expect(describeChain([keygen(), git], buffer: nil).operation == "Sign commit")
}

@Test func otherSigningNamespace() {
    let client = Proc(
        pid: 10, path: "/usr/bin/ssh-keygen", args: ["ssh-keygen", "-Y", "sign", "-n", "file", "-f", "k", "x"])
    #expect(describeChain([client]).operation == "Sign file data")
}

@Test func gitPushAndFetch() {
    let push = Proc(
        pid: 10, path: "/opt/homebrew/bin/ssh",
        args: ["ssh", "-o", "SendEnv=GIT_PROTOCOL", "git@github.com", "git-receive-pack 'ben-nscale/homedir.git'"])
    #expect(describeChain([push]).operation == "Push to github.com:ben-nscale/homedir")

    let fetch = Proc(
        pid: 10, path: "/opt/homebrew/bin/ssh",
        args: ["ssh", "-vT", "-p", "22", "git@github.com", "git-upload-pack", "'/ben-nscale/x.git'"])
    #expect(describeChain([fetch]).operation == "Fetch from github.com:ben-nscale/x")
}

@Test func sshLoginAndRemoteCommand() {
    let login = Proc(pid: 10, path: "/opt/homebrew/bin/ssh", args: ["ssh", "-p2222", "-A", "me@box"])
    #expect(describeChain([login]).operation == "SSH login to box")

    let command = Proc(pid: 10, path: "/opt/homebrew/bin/ssh", args: ["ssh", "box", "uptime"])
    #expect(describeChain([command]).operation == "Run “uptime” on box")
}

@Test func unexpectedClient() {
    let context = describeChain([Proc(pid: 10, path: "/usr/bin/python3"), Proc(pid: 11, path: ghostty)])
    #expect(context == TouchContext(operation: "Requested by python3", requester: "From Ghostty", unexpected: true))
}

@Test func signingBufferReaderOnlyReadsGitBuffers() {
    #expect(readSigningBuffer("/etc/hosts") == nil)
}

@Test func parsesProcArgs() throws {
    var raw = withUnsafeBytes(of: Int32(2)) { Array($0) }
    raw += Array("/bin/echo".utf8) + [0, 0, 0]
    raw += Array("echo".utf8) + [0] + Array("hi".utf8) + [0]
    raw += Array("A=1".utf8) + [0] + Array("B=x=y".utf8) + [0, 0]
    let parsed = try #require(parseProcArgs(raw))
    #expect(parsed.args == ["echo", "hi"])
    #expect(parsed.env == ["A": "1", "B": "x=y"])
}

@Test func readsOwnProcess() throws {
    let me = try #require(Proc.read(getpid()))
    #expect(!me.path.isEmpty)
    #expect(!me.args.isEmpty)
    #expect(me.cwd != nil)
}

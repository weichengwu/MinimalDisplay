import Foundation
import DisplayCLI

let args = Array(CommandLine.arguments.dropFirst())
if args.contains("-h") || args.contains("--help") {
    let text = """
    minimal-display-mcp — MinimalDisplay stdio MCP Server (CLI-backed)

    用法:
      minimal-display-mcp [--cli-path <path>] [--state-dir <path>]

    选项:
      --cli-path <path>    指定 minimal-display 可执行文件路径（默认自动查找同目录的 minimal-display / MinimalDisplay）
      --state-dir <path>   指定状态目录（透传给 CLI）
      -h, --help           显示帮助信息
      -v, --version        显示版本号
    """
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
    exit(0)
}
if args.contains("-v") || args.contains("--version") {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        ?? MinimalDisplayCLI.fallbackVersion
    FileHandle.standardOutput.write(Data("minimal-display-mcp \(version)\n".utf8))
    exit(0)
}

var cliPath: URL?
var stateDir: URL?
var i = 0
while i < args.count {
    let arg = args[i]
    if arg == "--cli-path", i + 1 < args.count {
        cliPath = URL(fileURLWithPath: args[i + 1])
        i += 2
    } else if arg.hasPrefix("--cli-path=") {
        cliPath = URL(fileURLWithPath: String(arg.dropFirst("--cli-path=".count)))
        i += 1
    } else if arg == "--state-dir", i + 1 < args.count {
        stateDir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        i += 2
    } else if arg.hasPrefix("--state-dir=") {
        stateDir = URL(fileURLWithPath: String(arg.dropFirst("--state-dir=".count)), isDirectory: true)
        i += 1
    } else {
        FileHandle.standardError.write(Data("未知参数：\(arg)。运行 `minimal-display-mcp --help` 查看用法。\n".utf8))
        exit(1)
    }
}

let resolvedCLI = cliPath ?? MCPServer.defaultCLIExecutableURL()
exit(MCPServer.runStdio(cliExecutableURL: resolvedCLI, stateDirectory: stateDir))

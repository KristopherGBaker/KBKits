import Foundation

// A scripted stdio MCP server for the client suites. Test-only: nothing ships it, and it touches only what its arguments name.
//
//   FakeMCPServer [--id NAME] [--tools a,b] [--stderr TEXT] [--marker PATH] [--image-b64 BASE64] [--image-mime TYPE]
//                 [--hang-init] [--hang-call] [--crash-call] [--garbage-call] [--delay-call SECONDS] [--revised]
//
//   --id           the identity every result carries (default "fake")
//   --tools        only these tools (default: all of search, echo, oneof, fail, snap, env)
//   --stderr       write TEXT and a newline to stderr at startup (the stderr-writer)
//   --marker       write a file at PATH at startup (proof that the process ran)
//   --image-b64    the image bytes (base64) the `snap` tool returns as image content; repeat it for more images, in order
//                  (without it, one image of no bytes)
//   --image-mime   the MIME type of the image given by the same-numbered `--image-b64` (default `image/png`); repeatable
//   --hang-init    never answer `initialize`
//   --hang-call    never answer `tools/call`
//   --crash-call   exit with status 3 on `tools/call`, without answering
//   --garbage-call answer `tools/call` with a line that is not JSON
//   --delay-call   answer `tools/call` only after SECONDS
//   --call-log     append the tool name of every `tools/call` received to the file at PATH (before anything else happens)
//   --ignore-term  ignore SIGTERM (only SIGKILL ends it)
//   --exit-now     exit with status 5 before reading anything (a program that is not a server)
//   --exit-after   SECONDS: exit with status 0 that many seconds after answering `initialize`, while idle (a server that leaves)
//   --env-file     NAME=PATH: write the value of the environment variable NAME (or `<unset>`) to the file at PATH at startup
//   --stderr-env   NAME: write `NAME=<its value>` and a newline to stderr at startup (a server that leaks a secret into its log)
//   --revised      list `echo` as a later version of the server would: the description `Return the arguments it was given,
//                  revised.` and a `loud` boolean property in its schema (a tool changed under the same name)
//   --catalog      PATH: serve resources and skills (SEP-2640) from the JSON file at PATH, read again for every request so a
//                  test can change it while the server runs (MCPTestSupport's `FakeSkillCatalog` writes it). Its keys:
//                  `declaresResources`, `declaresSkills`, `directoryRead` (what `initialize` declares), `serverName`,
//                  `pageSize` (items per page of every listing), `files` (each `{uri, mimeType, text | blob | fill, size,
//                  listed, items}`), `skills` (the `skills/list` entries, verbatim), `getSkills` (uri → the `skills/get`
//                  entry; else the listed one), `directories` (uri → its children) and `hostileCursor` (`repeat` or
//                  `endless`: every listing, `tools/list` too, pages on forever). Without it nothing is declared.
//   --request-log  PATH: append `<method>` (and ` <uri>` when the params name one) for every message received;
//                  `initialize`'s line is `initialize <its params as JSON>`
//
// A call to any tool answers with text: `<id> <tool> <the arguments exactly as received>`.

setvbuf(stdout, nil, _IOLBF, 0)

struct Options {
    var id = "fake"
    var tools: Set<String>?
    var stderrText: String?
    var marker: String?
    var imagesBase64: [String] = []
    var imageTypes: [String] = []
    var hangInit = false
    var hangCall = false
    var crashCall = false
    var garbageCall = false
    var delayCall: Double = 0
    var ignoreTerm = false
    var exitNow = false
    var exitAfter: Double?
    var callLog: String?
    var envFiles: [(name: String, path: String)] = []
    var stderrEnv: [String] = []
    var revised = false
    var catalog: String?
    var requestLog: String?

    init(_ arguments: [String]) {
        var iterator = arguments.makeIterator()
        while let flag = iterator.next() {
            switch flag {
            case "--id": id = iterator.next() ?? id
            case "--tools": tools = Set((iterator.next() ?? "").split(separator: ",").map(String.init))
            case "--stderr": stderrText = iterator.next()
            case "--marker": marker = iterator.next()
            case "--image-b64": imagesBase64.append(iterator.next() ?? "")
            case "--image-mime": imageTypes.append(iterator.next() ?? "image/png")
            case "--hang-init": hangInit = true
            case "--hang-call": hangCall = true
            case "--crash-call": crashCall = true
            case "--garbage-call": garbageCall = true
            case "--delay-call": delayCall = Double(iterator.next() ?? "") ?? 0
            case "--call-log": callLog = iterator.next()
            case "--ignore-term": ignoreTerm = true
            case "--exit-now": exitNow = true
            case "--revised": revised = true
            case "--env-file", "--stderr-env", "--catalog", "--request-log", "--exit-after": addValue(flag, iterator.next() ?? "")
            default: break
            }
        }
    }

    /// `--catalog PATH`, `--request-log PATH`, `--stderr-env NAME`, `--exit-after SECONDS`, or `--env-file NAME=PATH` (split at
    /// its first `=`).
    private mutating func addValue(_ flag: String, _ value: String) {
        switch flag {
        case "--catalog": catalog = value
        case "--exit-after": exitAfter = Double(value)
        case "--request-log": requestLog = value
        case "--stderr-env": stderrEnv.append(value)
        default: addEnvironmentFile(value)
        }
    }

    private mutating func addEnvironmentFile(_ value: String) {
        guard let split = value.firstIndex(of: "=") else { return }
        envFiles.append((String(value[..<split]), String(value[value.index(after: split)...])))
    }
}

let options = Options(Array(CommandLine.arguments.dropFirst()))

func appendLine(_ line: String, to path: String) {
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    guard let handle = FileHandle(forWritingAtPath: path) else { return }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data((line + "\n").utf8))
    try? handle.close()
}

func emit(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

func emit(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) {
        emit(String(bytes: data, encoding: .utf8) ?? "")
    }
}

/// The text of the `arguments` value in a request line, exactly as sent (a balanced scan, so nesting and strings are skipped).
func rawArguments(in line: String) -> String {
    guard let key = line.range(of: "\"arguments\":") else { return "" }
    let characters = Array(line[key.upperBound...])
    var depth = 0
    var inString = false
    var escaped = false
    var end = 0
    for (index, character) in characters.enumerated() {
        end = index + 1
        if inString {
            if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
            continue
        }
        switch character {
        case "\"": inString = true
        case "{", "[": depth += 1
        case "}", "]":
            depth -= 1
            if depth == 0 { return String(characters[..<end]) }
        default: break
        }
    }
    return String(characters[..<end])
}

let search: [String: Any] = [
    "type": "object",
    "description": "Search the icon set",
    "properties": [
        "query": ["type": "string", "description": "What to search for"],
        "limit": ["type": "integer", "description": "Most results to return"],
        "minScore": ["type": "number", "description": "Lowest score to accept"],
        "exact": ["type": "boolean", "description": "Match the name exactly"],
        "style": ["type": "string", "description": "Icon style", "enum": ["line", "solid", "duotone"]],
        "filters": [
            "type": "object", "description": "Narrow the search",
            "properties": [
                "tag": ["type": "string", "description": "A tag the icon has"],
                "sizes": ["type": "array", "description": "Sizes in points", "items": ["type": "integer", "description": "One size"]]
            ],
            "required": ["tag"]
        ],
        "collections": [
            "type": "array", "description": "Collections to search",
            "items": [
                "type": "object", "description": "One collection",
                "properties": [
                    "id": ["type": "string", "description": "The collection's id"],
                    "weight": ["type": "number", "description": "How much to favour it"]
                ],
                "required": ["id"]
            ]
        ]
    ],
    "required": ["query"]
]

let oneOf: [String: Any] = [
    "type": "object",
    "properties": [
        "target": ["oneOf": [["type": "string"], ["type": "integer"]], "description": "A name or an id"]
    ],
    "required": ["target"]
]

struct FakeTool {
    var name: String
    var description: String
    var schema: [String: Any]

    var listed: [String: Any] { ["name": name, "description": description, "inputSchema": schema] }
}

let noArguments: [String: Any] = ["type": "object", "properties": [:], "required": []]

let echoSchema: [String: Any] = [
    "type": "object", "properties": ["text": ["type": "string", "description": "Anything"]], "required": []
]

/// `echo`'s schema under `--revised`: the same, with a `loud` flag.
let revisedEchoSchema: [String: Any] = [
    "type": "object",
    "properties": [
        "text": ["type": "string", "description": "Anything"],
        "loud": ["type": "boolean", "description": "Say it loudly"]
    ],
    "required": []
]

let envSchema: [String: Any] = [
    "type": "object", "properties": ["name": ["type": "string", "description": "The variable"]], "required": ["name"]
]

let allTools: [FakeTool] = [
    FakeTool(name: "search", description: "Search the icon library for an icon by name or tag.", schema: search),
    options.revised
        ? FakeTool(name: "echo", description: "Return the arguments it was given, revised.", schema: revisedEchoSchema)
        : FakeTool(name: "echo", description: "Return the arguments it was given.", schema: echoSchema),
    FakeTool(name: "oneof", description: "Look a thing up by name or id.", schema: oneOf),
    FakeTool(name: "fail", description: "Always reports an error.", schema: noArguments),
    FakeTool(name: "snap", description: "Return a picture.", schema: noArguments),
    FakeTool(name: "env", description: "Return an environment variable of the server process.", schema: envSchema)
]

@MainActor func offered() -> [FakeTool] {
    allTools.filter { options.tools?.contains($0.name) ?? true }
}

if options.ignoreTerm { signal(SIGTERM, SIG_IGN) }
if let text = options.stderrText { FileHandle.standardError.write(Data((text + "\n").utf8)) }
if let marker = options.marker { FileManager.default.createFile(atPath: marker, contents: Data("started \(getpid())".utf8)) }
for file in options.envFiles {
    let value = ProcessInfo.processInfo.environment[file.name] ?? "<unset>"
    FileManager.default.createFile(atPath: file.path, contents: Data(value.utf8))
}
for name in options.stderrEnv {
    let value = ProcessInfo.processInfo.environment[name] ?? "<unset>"
    FileHandle.standardError.write(Data("\(name)=\(value)\n".utf8))
}
if options.exitNow { exit(5) }

@MainActor func result(id: Any, _ value: [String: Any]) {
    emit(["jsonrpc": "2.0", "id": id, "result": value])
}

/// `--request-log`'s line for a message: its method, then its uri (or `initialize`'s params as JSON).
@MainActor func logRequest(_ method: String, _ params: [String: Any]) {
    guard let path = options.requestLog else { return }
    let detail = method == "initialize"
        ? (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])).flatMap { String(bytes: $0, encoding: .utf8) }
        : params["uri"] as? String
    appendLine(method + (detail.map { " " + $0 } ?? ""), to: path)
}

/// Answer `method` from the catalog when it serves it; false when it does not.
@MainActor func answerFromCatalog(_ catalog: Catalog?, id: Any, _ method: String, _ params: [String: Any]) -> Bool {
    guard let answer = catalog?.answer(method, params) else { return false }
    switch answer {
    case let .success(value): result(id: id, value)
    case let .failure(failure): emit(["jsonrpc": "2.0", "id": id, "error": ["code": failure.code, "message": failure.message]])
    }
    return true
}

/// `--exit-after`: exit with status 0 that many seconds from now, whatever the server is doing (idle, it is reading stdin).
@MainActor func exitLater() {
    guard let seconds = options.exitAfter else { return }
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: seconds)
        exit(0)
    }
}

@MainActor func handle(_ line: String) {
    guard let data = line.data(using: .utf8), let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = message["method"] as? String else { return }
    let params = message["params"] as? [String: Any] ?? [:]
    logRequest(method, params)
    guard let id = message["id"] else { return }
    let catalog = Catalog(path: options.catalog)
    if answerFromCatalog(catalog, id: id, method, params) { return }
    switch method {
    case "initialize":
        if options.hangInit { return }
        result(id: id, [
            "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
            "capabilities": catalog?.capabilities ?? ["tools": [:]],
            "serverInfo": ["name": catalog?.serverName ?? "FakeMCPServer", "version": "1.0"]
        ])
        exitLater()
    case "tools/list":
        result(id: id, ["tools": offered().map(\.listed)])
    case "tools/call":
        if let path = options.callLog { appendLine(params["name"] as? String ?? "?", to: path) }
        if options.hangCall { return }
        if options.crashCall {
            FileHandle.standardError.write(Data("crashing during tools/call\n".utf8))
            exit(3)
        }
        if options.garbageCall {
            emit("this is not json")
            return
        }
        if options.delayCall > 0 { Thread.sleep(forTimeInterval: options.delayCall) }
        let name = params["name"] as? String ?? ""
        guard offered().contains(where: { $0.name == name }) else {
            emit(["jsonrpc": "2.0", "id": id, "error": ["code": -32_602, "message": "Unknown tool: \(name)"]])
            return
        }
        switch name {
        case "fail":
            result(id: id, ["isError": true, "content": [["type": "text", "text": "\(options.id) refused: nothing to do"]]])
        case "snap":
            let images = options.imagesBase64.isEmpty ? [""] : options.imagesBase64
            let blocks: [[String: Any]] = images.enumerated().map { index, data in
                ["type": "image", "data": data, "mimeType": index < options.imageTypes.count ? options.imageTypes[index] : "image/png"]
            }
            result(id: id, ["content": [["type": "text", "text": "\(options.id) snap"]] + blocks])
        case "env":
            let variable = (params["arguments"] as? [String: Any])?["name"] as? String ?? ""
            let value = ProcessInfo.processInfo.environment[variable] ?? "<unset>"
            result(id: id, ["content": [["type": "text", "text": "\(options.id) env \(variable)=\(value)"]]])
        default:
            result(id: id, ["content": [["type": "text", "text": "\(options.id) \(name) \(rawArguments(in: line))"]]])
        }
    default:
        emit(["jsonrpc": "2.0", "id": id, "error": ["code": -32_601, "message": "Method not found"]])
    }
}

while let line = readLine(strippingNewline: true) {
    handle(line)
}
// stdin closed. A server told to ignore SIGTERM does not leave on that either: only SIGKILL ends it.
while options.ignoreTerm { sleep(1) }

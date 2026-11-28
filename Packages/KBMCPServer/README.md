# KBMCPServer

KBMCPServer lets an app host an MCP (Model Context Protocol) server, so a local agent such as Claude Code can call
into it. It has six parts: a JSON-RPC 2.0 core, closure-based tools (answering with text or images), optional
resources and skills (the MCP Skills extension), a loopback Streamable HTTP transport on `NWListener`, a stdio
transport for command-line servers, and a lifecycle controller that persists nothing.

It was extracted from Aside's MCPServerKit, with the app-specific tools left behind.

**What it is not.** It is not an MCP client. It has no SSE stream, no `GET` stream, no sessions, no prompts, no
resource templates and no resource subscriptions; every request is answered with one JSON response per `POST`. It has
no persistence: the app supplies the port, the token and the enabled flag, and stores whatever changes. It does not
parse YAML: a skill's frontmatter is handed to it already parsed. It is not portable to Android, because it uses
Network, Security, CryptoKit and os. It is not a general HTTP server either; it answers exactly one route.

## Install

KBMCPServer is a product of the KBKits package:

```swift
dependencies: [
    .package(url: "https://github.com/KristopherGBaker/KBKits.git", from: "1.1.0")
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "KBMCPServer", package: "KBKits")
    ])
]
```

It needs nothing outside the SDK: Foundation, Network, Security, CryptoKit, Observation, Synchronization and os.

## Quick start

Define tools, put them in a handler, and give the handler to a controller:

```swift
import KBMCPServer

let echo = MCPTool(
    name: "echo",
    title: "Echo",
    description: "Returns its text argument.",
    inputSchema: ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]],
    readOnly: true
) { arguments in
    .string(try MCPArguments(arguments).string("text"))
}

let handler = MCPRequestHandler(
    serverName: "myapp",
    serverVersion: "1.0.0",
    instructions: "Tools for reading MyApp's library.",
    tools: [echo]
)

// The app owns persistence: read these from wherever it keeps settings.
let controller = MCPServerController(
    port: MCPServerController.defaultPort,
    token: storedToken ?? MCPServerController.makeToken(),
    isEnabled: storedEnabled,
    handler: handler
)
await controller.start()                            // does nothing unless enabled
let newToken = await controller.regenerateToken()   // persist it; the old one stops working
```

`MCPServerController` is `@MainActor`, so create and call it from the main actor.

Register the server with Claude Code by printing `controller.claudeCodeCommand(name: "myapp")`:

```sh
claude mcp add --transport http myapp http://127.0.0.1:47821/mcp --header "Authorization: Bearer <token>"
```

### Images in tool results

A tool built with `content:` answers with content blocks instead of one value. Text and images can be mixed:

```swift
let snapshot = MCPTool(
    name: "snapshot",
    title: "Snapshot",
    description: "Renders the current page as a PNG.",
    inputSchema: ["type": "object"],
    readOnly: true
) { _ in
    [.text("The current page:"), .image(data: try renderPNG(), mimeType: "image/png")]
}
```

The image goes on the wire as `{"type":"image","data":<base64>,"mimeType":"image/png"}`. A tool built with `handler:`
answers exactly as it always has, with one text block.

### Resources

Pass an `MCPResourceProvider` to serve `resources/list` and `resources/read`. The fixed-set initializer takes each
resource with its text or binary body; `init(list:read:)` takes closures instead, for resources produced on demand:

```swift
let resources = MCPResourceProvider([
    (MCPResource(uri: "myapp://library/index", name: "index", mimeType: "text/markdown"), .text("# Library\n")),
    (MCPResource(uri: "myapp://library/cover", name: "cover", mimeType: "image/png"), .blob(coverPNG))
])
```

### Serving a skill

Skills are served over the MCP Skills extension (SEP-2640). Each skill's files become resources under
`skill://<path>/<file>`, and the handler answers `skills/list` and `skills/get` with each skill's frontmatter and the
SHA-256 digest and size of every file:

```swift
let gitWorkflow = try MCPSkill(
    path: "git-workflow",                       // → skill://git-workflow/SKILL.md
    frontmatter: [                              // the SKILL.md frontmatter, already parsed
        "name": "git-workflow",
        "description": "Follow the team Git conventions for branches and commits.",
        "license": "Apache-2.0"
    ],
    directory: Bundle.main.url(forResource: "git-workflow", withExtension: nil)!
)

let handler = try MCPRequestHandler(            // throws if the skills don't form one tree
    serverName: "myapp",
    serverVersion: "1.0.0",
    instructions: "Load skill://git-workflow/SKILL.md before touching the repository.",
    tools: [echo],
    resources: resources,                       // optional; may be nil
    skills: [gitWorkflow],
    skillsDirectoryRead: true                   // also serve resources/directory/read
)
```

The library does not parse YAML. The `frontmatter` you pass must be identical in content to the frontmatter the
`SKILL.md` begins with, every field included: it is published verbatim, and hosts compare it with the file field by
field and refuse the skill on any difference.

**Skills that change while the server runs.** The `skills:` array is fixed for the handler's lifetime. An app whose skills change while it runs (a skill edited on
disk, a document's skills edited in the app) passes a `skillSource:` closure instead, which returns the current skills:

```swift
let library = SkillLibrary()                    // the app's own store of MCPSkill values

let handler = MCPRequestHandler(                // does not throw: the checks run per request
    serverName: "myapp",
    serverVersion: "1.0.0",
    instructions: "Load skill://git-workflow/SKILL.md before touching the repository.",
    tools: [echo],
    skillSource: { try await library.currentSkills() },
    skillsDirectoryRead: true
)
```

Each `skills/list`, `skills/get`, `resources/list`, `resources/read` and `resources/directory/read` calls the source
exactly once and answers entirely from that snapshot, so a listing's digests, sizes and frontmatter always describe the
bytes a read of the same snapshot returns, and an edit shows on the next request, with no restart. `initialize`,
`ping` and tools never call it. Every snapshot gets the checks the `skills:` initializer runs at init (one tree, the
per-skill limits of complete manifests). A source that throws, or a snapshot that fails them, answers that request
`-32603` with the error's text; nothing else is reported, and the next request takes a fresh snapshot. The capability
is declared whatever the source returns: an empty snapshot is an empty catalog.

Cost: each request costs one call of the source, plus the tree and limit checks over the snapshot. There is no cache.
Digests are computed when the app builds each `MCPSkill`, so a source that returns the same values again until
something changes costs no rehash, and a digest can never disagree with the bytes it was computed from. Rebuild a
skill (or call `MCPSkill(path:frontmatter:directory:)` again) only when its files change.

`MCPSkill(path:frontmatter:files:)` takes the files in memory instead (relative path to bytes), and
`MCPSkill.dynamic(path:frontmatter:files:)` takes a closure that produces them on every read, for generated content;
its entry carries `"resources": "dynamic"` instead of digests. Pass `listed: false` to serve a skill only to clients
that already know its URI: `skills/get` and `resources/read` answer for it, `skills/list` and `resources/list` leave it
out.

A nested skill (a `SKILL.md` below another skill's root) is registered as a skill of its own, with its own path and
frontmatter. Every path belongs to exactly one skill, the one whose root is the innermost containing it, so the result
never depends on the order skills are registered in:
- **Only static skills nest.** A dynamic skill may neither contain another skill nor sit inside one. Its files are
  known only when read, so neither its manifest nor the tree around it could be checked. The `skills:` initializer
  throws an `MCPSkillError` naming both skills, whichever was registered first; with `skillSource:`, the same check
  runs on every request's snapshot, and a snapshot that fails it answers `-32603` for that request. A dynamic skill
  beside other skills, with no root inside another's, is served as usual.
- **Reads, listings and directory reads** of anything inside a nested skill's root are answered by the nested skill.
  The enclosing skill never serves its own copy there.
- **The enclosing skill's manifest** is still complete, as SEP-2640 requires: its own files plus each listed nested
  skill's files, with the nested skill's digests.
- **An unlisted skill nested in a listed one** stays unlisted. Its subtree is left out of the enclosing skill's
  manifest, `resources/list` (the provider's entries under it included) and the enclosing skill's directory listings.
  It is still served to a client that knows its URI: `skills/get`, `resources/read`, and `resources/directory/read`
  from its own root down.

A path is a file or a directory, never both. A skill with a file below another of its files (`a` and `a/b.txt`), or
with a declared directory at or below a file, throws `MCPSkillError` at registration. The `skills:` initializer of
`MCPRequestHandler` throws when the skills disagree, and with `skillSource:` the same checks run on every request's
snapshot, a failing one answering `-32603` for that request:
- two skills share a root;
- a dynamic skill contains another skill or sits inside one;
- a path is a file in one skill and a directory in another (another skill's root included);
- an enclosing skill holds a file inside a nested skill that the nested skill lacks or gives different bytes;
- a skill's complete manifest, its listed nested skills' files included, exceeds the per-skill limits.

A dynamic skill's generated files are checked when read: a file wins, and anything generated below it is dropped. `resources/directory/read` on any file
URI is `-32602`.

`MCPSkill(path:frontmatter:directory:)` reads the directory once, at registration. Every regular file is a file of the
skill, hidden ones (`.support.md`, `.config/settings.json`) included, and every real subdirectory, empty ones included,
is one of its directories. A symbolic link is followed only when it resolves to a regular file inside the directory,
and is then served at the link's own path. A link that leads outside the directory, is broken, or points at anything
but a regular file is left out, and linked directories are neither listed nor entered. An in-memory skill names its
empty directories with `directories:` (`MCPSkill(path:frontmatter:files:directories:)`).

Every `skill://` URI the server publishes (entry `uri`s, manifest `resources`, `resources/list`, directory entries) is
percent-encoded segment by segment per RFC 3986: anything outside `A-Z a-z 0-9 - . _ ~` becomes `%XX` over its UTF-8
bytes. So `references/space name.md` under `acme corp/café/enc` is
`skill://acme%20corp/caf%C3%A9/enc/references/space%20name.md`, and `#`, `?` and `%` become `%23`, `%3F` and `%25`. A
skill whose names need no encoding keeps its plain URIs. Requests are decoded the same way, so every published URI
reads back. A URI with an empty, `.` or `..` segment after decoding, an encoded `/`, or invalid percent-encoding is
`-32602`.

### Over stdio

A command-line tool can serve the same handler over stdio instead, for clients that launch the server as a subprocess
(`claude mcp add myapp -- /path/to/tool mcp`):

```swift
try await MCPStdioTransport(handler: handler).serveStandardIO()
```

Each line on standard input is one JSON-RPC message, and each reply is one line on standard output, so log to
standard error. `serve(_:write:)` takes any `AsyncSequence` of lines instead, which is how the tests drive it.

### Without the controller

`MCPHTTPServer(handler:token:)` can be used on its own. `start(port:)` returns `.running(port:)` with the port actually
bound (pass 0 for any free port) or `.failed(message)`, and `stop()` is synchronous. The optional `connectionTimeout`
parameter is the time a client has to deliver its whole request, and defaults to
`MCPHTTPServer.defaultConnectionTimeout` (30 seconds). It does not limit the handler: a tool that takes longer still
gets its reply written. `MCPServerController(port:token:isEnabled:handler:connectionTimeout:)` passes the same value
to every server it starts.

## Main types

- `MCPRequestHandler`: the transport-independent core. `handle(body:)` takes one request body and returns the reply
  bytes, or nil when nothing needs an answer. `supportedProtocolVersions` lists the protocol versions it speaks. The
  four-argument initializer serves tools only. The `skills:` initializer adds `resources:`, `skills:`,
  `skillsDirectoryRead:` and `pageSize:` (the most items on one page of a paginated list, `defaultPageSize` = 100,
  clamped to `1...maxPageSize`, which is 10,000), and `throws` `MCPSkillError` when the skills do not form one tree.
  The `skillSource:` initializer takes the same parameters with a closure returning the current skills in place of
  `skills:`; it is non-throwing, because it checks each request's snapshot instead. The four-argument one cannot fail.
- `MCPTool`: a name, title, description, `inputSchema`, `readOnly` and `destructive` flags (both default to false), and
  an async throwing handler. Built with `handler:`, it maps arguments to one `MCPValue`; built with `content:`, to
  `[MCPContent]`. Both forms expose `handler` (an `MCPValue`; for a content tool, the blocks' wire form) and
  `contentHandler` (the blocks; for a value tool, one text block). The flags become the `readOnlyHint`,
  `destructiveHint` and `idempotentHint` annotations; `idempotentHint` follows `readOnly`, and `openWorldHint` is
  always false.
- `MCPContent`: one result block, `.text(String)` or `.image(data:mimeType:)` (raw bytes; base64 on the wire).
- `MCPResourceProvider`: a server's own resources, as a fixed list of `(MCPResource, MCPResourceContents.Body)` or as
  `list` and `read` closures. `read` returns nil for a URI it does not serve.
- `MCPResource`: a `resources/list` entry (`uri`, `name`, and optional `title`, `description`, `mimeType`, `size`).
- `MCPResourceContents`: what `resources/read` returns for a URI, a `mimeType` and a `.text` or `.blob` body.
- `MCPSkill`: one skill: a `path`, its parsed `frontmatter`, its files (from memory, a directory, or a `dynamic`
  closure) and whether it is `listed`. Registration throws `MCPSkillError` when the frontmatter is not an object or
  lacks a string `name` or `description`, when `name` is not the final path segment or breaks the Agent Skills name
  rule (1-64 characters of `a-z`, `0-9` and single inner hyphens), when there is no `SKILL.md`, or past SEP-2640's
  limits of `maxFiles` (512) files and `maxTotalSize` (16,777,216) bytes.
- `MCPArguments`: typed reads from a call's arguments that throw agent-readable errors, such as
  `Missing required string argument 'id'.` It has `string(_:)` (required and non-empty), `optionalString(_:)`,
  `optionalInt(_:)`, `optionalBool(_:)`, `optionalStringArray(_:)`, `uuid(_:)` and `optionalUUIDArray(_:)`.
- `MCPToolError`: throw it from a handler to give the agent a message it can act on.
- `MCPValue`: the JSON document type for envelopes, arguments and results. It is expressible by string, integer,
  Boolean, array and dictionary literals, and has `stringValue`, `intValue`, `boolValue`, `arrayValue`, `objectValue`
  and a string subscript.
- `MCPStdioTransport`: newline-delimited JSON-RPC over standard input and output (or any line sequence), handled in
  order, one message at a time.
- `MCPHTTPServer`: the loopback transport and its `State` (`stopped`, `running(port:)`, `failed`).
- `MCPServerController`: an `@MainActor @Observable` lifecycle around one server. It has `start()`, `setEnabled(_:)`,
  `setPort(_:)`, `regenerateToken()`, `stop()`, `endpoint`, `claudeCodeCommand(name:)` and `makeToken()`, and exposes
  `isEnabled`, `port`, `token` and `state` for a settings screen to observe. Its optional `connectionTimeout:`
  (default `MCPHTTPServer.defaultConnectionTimeout`) is passed to every server it starts.

### Why `MCPValue` and not `JSONValue`

Aside's original type was `JSONValue`. Consuming apps (Aside first) already declare a public `JSONValue` of their own,
so importing both modules would make the bare name ambiguous in every file that mentions it. Module-qualifying each
use would work, but only if every call site did it. A distinct name removes the clash.

## Protocol

- Methods: always `initialize`, `ping`, `tools/list`, `tools/call`; `resources/list` and `resources/read` with a
  resource provider or skills; `skills/list` and `skills/get` with skills; `resources/directory/read` with skills and
  `skillsDirectoryRead`. Anything else, a method the handler was not given what it needs for included, is
  `-32601 Method not found: <method>`. There is no `resources/subscribe` and no `resources/templates/list`.
- Capabilities: `tools` (`listChanged: false`) always; `resources` (`subscribe: false`, `listChanged: false`) with a
  provider or skills; `extensions: {"io.modelcontextprotocol/skills": {}}` with skills, or
  `{"directoryRead": true}` inside it with `skillsDirectoryRead`. A server with no provider and no skills declares
  exactly what it always did.
- Capabilities are decided at init: a handler given a `skillSource:` declares the Skills extension and `resources`
  whatever the source returns, so an empty snapshot is an empty `skills/list`, not a missing capability, and
  `initialize` never calls the source.
- Live skills: with `skillSource:`, each `skills/list`, `skills/get`, `resources/list`, `resources/read` and
  `resources/directory/read` takes one snapshot (one call of the source) and answers from it alone, so one response
  never mixes two snapshots. A snapshot that throws or fails the tree and limit checks answers `-32603` with the
  error's text for that request only; it is reported no other way (no log, no callback), and the next request takes a
  fresh snapshot.
- Protocol versions, newest first: `2025-06-18`, `2025-03-26`, `2024-11-05`. `initialize` echoes a supported requested
  version and otherwise answers `2025-06-18`. The Skills extension needs no newer version: SEP-2133 lets a server on an
  initialization-based version (`2025-11-25` and earlier) declare extensions in `initialize`'s
  `capabilities.extensions`, and SEP-2640 depends only on base resources. `2026-07-28` is not spoken: there is no
  `server/discover`, no per-request `_meta` version and capabilities, no `Mcp-Method` or `Mcp-Name` header, no
  `ttlMs` or `cacheScope`, and no `resultType` (the specification's examples carry `"resultType": "complete"` because
  they are written for `2026-07-28`; a client reads its absence as `complete`).
- Pagination: `resources/list`, `skills/list` and `resources/directory/read` return at most `pageSize` items and a
  `nextCursor` when more remain; the last page has none. A cursor the handler did not issue (malformed, not a string,
  or out of range) is `-32602`; an absent, null or empty cursor is the first page. A skill entry is never split across
  pages.
- `resources/read` returns one `contents` item, `{uri, mimeType, text}` or `{uri, mimeType, blob}` (base64). A skill
  file's content is always exactly its bytes, so its size and SHA-256 match the manifest: it is text when its type is
  textual (`SKILL.md` is `text/markdown`) and the text's UTF-8 is byte for byte the file (a byte-order mark kept), and a
  blob otherwise. An unknown URI is `-32602 Resource not found` with `data.uri`; a missing or non-string `uri` is
  `-32602` too. A provider or dynamic skill that throws is `-32603`.
- A skill always wins for its own files. A URI that is a file of a served skill, listed or not, is read from the skill
  even when the provider also claims it, and the provider's entry for it is left out of `resources/list`. Any other URI,
  `skill://` ones included, goes to the provider.
- `resources/list` lists the provider's resources, then every listed skill's files, each URI once. A skill's
  `SKILL.md` resource carries the frontmatter's `name` and `description`.
- `skills/list` answers `{"skills": [entry, …]}` for every listed skill, and `skills/get` answers `{"skill": entry}` for
  any served skill, listed or not, given its `SKILL.md` URI (anything else is `-32602`). An entry is
  `{uri, frontmatter, resources}`: `resources` lists every file once, `SKILL.md` included, as
  `{uri, digest: "sha256:<64 lowercase hex>", size}`, or is the string `"dynamic"`. A nested skill has its own flat
  entry, and its files are also in the enclosing skill's `resources`.
- `resources/directory/read` lists a skill directory's direct children (`skill://<path>` or below, no trailing slash):
  files as their `resources/list` entries and subdirectories as `mimeType: "inode/directory"`. An empty directory is
  listed by its parent and answers `{"resources": []}`. A file or unknown URI is `-32602`.
- A message with no `id` (or `id: null`) is a notification, and one with no `method` is a client response. Neither gets
  a reply; over HTTP that is `202 Accepted` with an empty body. A batch answers only its requests, in order.
- A tool that throws produces a result with `isError: true`, not a JSON-RPC error, so the model reads the message and
  can retry. `MCPToolError` passes its message through unchanged; any other error becomes
  `Tool failed: <localizedDescription>`. An unknown tool is `-32602`.
- A `handler:` tool's string result is returned as text verbatim. Any other result is pretty-printed JSON text with
  sorted keys, because client support for structured content varies. A `content:` tool's blocks are returned as given.

## Security model

The server exposes whatever its tools, resources and skills can reach, so it is locked to the local user.

- **Loopback only.** The listener requires the loopback interface; it is never reachable from the LAN.
- **Bearer token.** Every request needs `Authorization: Bearer <token>`, compared in constant time. `makeToken()`
  returns 32 bytes from `SecRandomCopyBytes` as 64 lowercase hex characters. Regenerating the token invalidates the old
  one at once, so agents must be registered again.
- **Host and Origin checks (DNS rebinding).** `Host` must be `localhost`, `127.0.0.1` or `::1`, and an `Origin`, when
  present, must name one of those hosts. A web page that rebinds its own domain to 127.0.0.1 still sends its own name
  and is refused with 403. A bare `::1` Host is accepted, but an unbracketed `::1:8080` is refused as ambiguous (it is
  itself an IPv6 address); a port on IPv6 needs brackets, as in `[::1]:8080`.
- **One route.** Only `POST /mcp` is served (a query string is ignored). Other paths are 404, and any other method is
  405 with `Allow: POST`, which a client reads as "no SSE stream offered".
- **Size caps.** Headers are capped at 32 KiB (431). Bodies are capped at 8 MiB (413), refused on the declared
  `Content-Length` before any of the body is read. `Transfer-Encoding` of any kind is 501.
- **Timeouts.** A client has 30 seconds from connecting to deliver its whole request, headers and body; one that has
  not is cancelled. The value is `connectionTimeout` on `MCPHTTPServer`, and the controller passes its own
  `connectionTimeout:` through. The header and body caps above are unchanged. The timeout is a read deadline, not a
  limit on the handler: once a request has been read, its reply is written whenever the handler answers, so how long
  a tool may take is the app's to bound.
- **One exchange per connection.** Each response carries `Connection: close` and `Cache-Control: no-store`, and the
  connection is closed after it is written.

The checks run in a fixed order: Host, Origin, token, path, method. A foreign page learns nothing beyond the first
check it fails.

## Invariants

- **Tools are listed in registration order; when two share a name, the first one runs.**
- **Request ids echo exactly.** A whole number stays an integer on the wire (`7`, never `7.0`).
- **`.running(port:)` is the bound port**, never the requested 0. A port already in use, or a listener that can only
  wait, resolves to `.failed` rather than hanging `start`. The message for a clash contains
  `Port <p> is already in use.`
- **The controller never reads or writes storage.** `setPort(_:)` accepts 0 or 1024 and above and ignores privileged
  ports; each accepted change restarts the server when it is enabled. `endpoint` reports the bound port while running
  and the configured port otherwise.

## Tests

From the repository root:

```sh
swift test --filter KBMCPServerTests
```

The loopback tests bind real ports on 127.0.0.1; the stdio tests feed the transport an in-memory line sequence.

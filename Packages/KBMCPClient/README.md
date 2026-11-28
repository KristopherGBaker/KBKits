# KBMCPClient

KBMCPClient lets an app connect to MCP (Model Context Protocol) servers and use their tools, resources and skills. It
has five parts: a client per server over stdio (a child process leading its own process group) or streamable HTTP,
OAuth 2.1 sign-in for HTTP servers, resources and skills (the MCP Skills extension, SEP-2640), the `mcpServers` config
file that Claude Code and Claude Desktop use, and a per-server log that hides secrets.

It was extracted from Silverpoint's MCP client. Everything that named that app is now a parameter: the app passes
who it is (`MCPClientIdentity`) and where its config file lives (`MCPServersFile`). Nothing has a default app.

**What it is not.** It is not an MCP server; that is KBMCPServer, whose `MCPValue` this module shares. It has no
`GET` event stream, no sessions, no prompts, no sampling, no roots and no resource subscriptions. It persists nothing
but the config file it is asked to save: tokens and secrets go to a store the app supplies. It opens no browser and
shows no UI: the app hands it an opener.

## Install

KBMCPClient is a product of the KBKits package:

```swift
dependencies: [
    .package(url: "https://github.com/KristopherGBaker/KBKits.git", from: "1.4.0")
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "KBMCPClient", package: "KBKits")
    ])
]
```

It depends on KBMCPServer (for `MCPValue`) and on nothing outside the SDK: Foundation, Darwin, CryptoKit and
Synchronization.

## Who the app is: `MCPClientIdentity`

Every client and every sign-in is built with the app's identity. There is no default.

```swift
import KBMCPClient

let identity = MCPClientIdentity(
    name: "MyApp", version: "2.3",
    clientIDMetadataDocumentURL: "https://myapp.example/oauth/client-metadata.json"
)
```

The short initializer uses one name everywhere. The full one sets each field on its own:

| Field | Where it goes |
|---|---|
| `clientInfoName`, `clientInfoVersion` | `clientInfo` in `initialize` |
| `clientIDMetadataDocumentURL` | the `client_id` of a sign-in with a Client ID Metadata Document, and the document's own `client_id` |
| `metadataDocumentClientName` | the document's `client_name` |
| `registrationClientName` | the `client_name` of a dynamic client registration |
| `displayName` | the OAuth messages ("registering MyApp at …", "refused to register MyApp", "no way for MyApp to register") and the page the browser shows after sign-in |

## Connecting a stdio server

```swift
let client = MCPClient(
    name: "icons", identity: identity,
    transport: .stdio(command: "npx", args: ["-y", "@acme/icons-mcp"], env: ["ICONS_REGION": "eu"]),
    logDirectory: logs                          // the server's stderr goes to <logs>/icons.log
)
let info = try await client.connect()           // spawn, then `initialize`; a failure leaves no child behind
let tools = try await client.listTools()        // follows every nextCursor
let result = try await client.callTool("search", arguments: ["query": "arrow"])
print(result.text, result.images.count)
await client.close()
```

A `command` without a `/` is looked up in the child's `PATH`. `env` is added over `baseEnvironment` (the app's
environment by default).
`redacting:` takes the secret values the config carries: each is replaced by `[redacted]` in everything written to the
log, the server's own output included. `callTool(_:rawArguments:)` sends a model's argument bytes exactly as written.
`MCPClientOptions` sets the connect and request timeouts (30 and 60 seconds) and the most pages one listing follows.
Every failure is a typed `MCPClientError` naming the server.

## Connecting an HTTP server

```swift
let client = MCPClient(
    name: "docs", identity: identity,
    transport: .http(url: "https://docs.example.com/mcp", headers: ["X-Team": "design"]),
    logDirectory: logs
)
try await client.connect()
```

Each message is one `POST` (streamable HTTP), answered with JSON or an SSE stream. Requests go through `http:` (an
ephemeral `URLSession` of the client's own by default, which never follows a redirect off the server's resource). A
server with an `Authorization` header of the app's own uses it; one without signs in with OAuth when given `auth:`.

## OAuth, and what the app supplies

An HTTP server that answers 401 signs in with OAuth 2.1 (the MCP authorization spec): its protected resource metadata,
then its authorization server's metadata (RFC 8414 or OpenID discovery), then the authorization code flow with PKCE
(S256), `state`, `resource` (RFC 8707) and the RFC 9207 `iss` check, through the person's browser and a one-shot
loopback redirect. Tokens are refreshed once when they expire or are refused, and are sent only to the resource and
issuer they were issued for. The client is, in order: the person's own client ID (from the config), else the app's
Client ID Metadata Document when the authorization server supports one, else a dynamic registration (RFC 7591), kept
per server and bound to the issuer.

```swift
let auth = MCPAuthorization(
    server: "docs", url: "https://docs.example.com/mcp", identity: identity,
    client: config.oauth,                       // the person's own client, if any
    store: keychainStore,                       // any MCPTokenStore
    opener: { url in await openInBrowser(url) },// the browser
    receiver: LoopbackRedirectReceiver(),       // the redirect back
    logDirectory: logs
)
let client = MCPClient(name: "docs", identity: identity, transport: config.transport, logDirectory: logs, auth: auth)
do {
    try await client.connect()
} catch MCPClientError.authorizationRequired {
    try await auth.signIn()                     // from the person's click, never on its own
    try await client.connect()
}
```

The app supplies:

- **its identity** (`MCPClientIdentity`), above;
- **a token store** (`MCPTokenStore`): where each server's tokens, registration and client secret are kept, normally the
  app's Keychain (`InMemoryMCPTokenStore` keeps them in memory);
- **an opener** (`MCPURLOpener`): opens the authorization page in the browser and says whether it could;
- **a redirect receiver** (`MCPRedirectReceiver`): `LoopbackRedirectReceiver` listens on 127.0.0.1 for one sign-in and
  answers the browser with a page naming the identity's `displayName`;
- **its Client ID Metadata Document**, hosted at `clientIDMetadataDocumentURL`. `MCPClientMetadataDocument.json(for:)`
  renders it (`client_id`, `client_name`, the portless loopback `redirect_uris`, `token_endpoint_auth_method: none`,
  the grant and response types, `application_type: native`); serve those bytes as a static file.

`signOut()` forgets the tokens and cancels a sign-in or refresh in flight; `invalidate()` does the same when a server is
removed, renamed or moved. `knownSecrets` lists every token value seen, to hide from what leaves the app.

## The config file

`MCPServersConfig` is the `mcpServers` document Claude Code and Claude Desktop use (`command`, `args`, `env`, or `url`,
`headers`), so a config can be pasted in (`parsePaste(_:)`), plus fields of the module's own: `enabled`, `alwaysAllow`,
`alwaysAllowResources`, `alwaysAllowSkills`, `oauth`, and `secretHeaders` / `secretEnv`, the names whose values the app
keeps elsewhere (the file keeps the name with an empty value). `resolved(_:)` fills them in when connecting.

The app names its folder and the environment variable that overrides the file:

```swift
let file = MCPServersFile.defaultURL(appFolder: "MyApp", overrideVariable: "MYAPP_MCP_SERVERS_FILE")
let logs = MCPServersFile.defaultLogDirectory(appFolder: "MyApp", overrideVariable: "MYAPP_MCP_SERVERS_FILE")
var config = try MCPServersFile.load(from: file)   // a missing file is an empty config
try MCPServersFile.save(config, to: file)          // creates the folder
```

- Unset or empty: `~/Library/Application Support/MyApp/mcp-servers.json`, logs in `…/MyApp/MCP Logs`.
- Set: exactly that path (a leading `~` is the real home), logs in `mcp-logs` beside it, so a redirected run never
  writes into the real Application Support folder.

Both take `environment:` and `home:` too, so a test never touches the real file.

## Skills and resources

After `connect()`, `serverInfo` says what the server declared: `declaresResources`, `declaresSkills` (the
`io.modelcontextprotocol/skills` extension, which `initialize` declares on the client's side) and `directoryRead`.

```swift
let resources = try await client.listResources()          // [MCPResourceInfo], every page
let contents = try await client.readResource(resources[0].uri)
let skills = try await client.listSkills()                // [MCPSkillEntry]: uri, frontmatter, manifest
let skill = try await client.getSkill(skills[0].uri)      // listed or not
let children = try await client.readDirectory("skill://git-workflow")
```

`skills/*` is sent only to a server that declared the extension, and `resources/directory/read` only to one that
declared `directoryRead: true`; otherwise the call throws `notDeclared` before anything is sent. A listing that sends a
cursor twice or pages past `maxPages` is refused whole. Resources and skills go through the same transport as tool
calls, OAuth included.

## Process groups

A stdio server is started with `posix_spawn` as the leader of a process group of its own. `close()` ends the group:
SIGTERM to the server and everything it started (the real server behind `npx` or `uvx`, a browser it launched), then
SIGKILL after a grace period for whatever is still running; a server that exits by itself has its group ended the same
way. `terminateNow()` does it synchronously, for app termination. A process that detaches itself (`setsid`, a daemon)
leaves the group and is not followed. `processID` is the leader's pid while it runs.

## iOS

The whole module builds for iOS (`xcodebuild -scheme KBMCPClient -destination 'generic/platform=iOS' build`); no part
of it is compiled out. What runs there:

- **HTTP servers, OAuth, resources, skills and the config file** work as on macOS. `MCPServersFile`'s default home is
  the app's container there.
- **Stdio servers do not.** iOS does not let an app start processes, so `connect()` on a stdio transport fails with
  `MCPClientError.failedToStart`. Use HTTP servers on iOS.
- **The loopback redirect listener** compiles and listens, but a browser that sends the app to the background can
  suspend it before the redirect arrives; it is tested on macOS only.

## Testing with the fake

KBKits has two test-only targets that no product contains:

- **`FakeMCPServer`**, an executable (Foundation only): a scripted stdio MCP server. Its flags (see its `main.swift`)
  make it hang, crash, answer garbage, ignore SIGTERM, leak a secret to stderr, serve a resources and skills catalog
  (`--catalog`, which can also page forever), and log every request (`--request-log`, `initialize` with its params).
- **`MCPTestSupport`**: finds the built `FakeMCPServer` (`FakeMCPServer.transport(_:)`), a fake OAuth world (an
  authorization server, an MCP server, a redirect receiver and an opener, all in-process: `FakeOAuthFixture`), a fake
  process group (`FakeServerGroup`: a leader with a child and a grandchild), a skill catalog writer
  (`FakeSkillCatalog`), and `MCPClientIdentity.test`.

A test target that spawns the fake depends on it, so it is built beside the test bundle:

```swift
.testTarget(name: "MyTests", dependencies: ["KBMCPClient", "FakeMCPServer", "MCPTestSupport"])
```

From the repository root:

```sh
swift test --filter KBMCPClientTests
```

The suites spawn real child processes and bind real ports on 127.0.0.1; OAuth runs against the in-process fakes, so
nothing reaches the network, a browser or the Keychain.

# Changelog

KBKits is versioned as one package: every product shares the root package's version. See
`README.md`, "Releasing".

## 1.5.1

### Fixed

- KBDictionaryKit: `ReadingValidator` judges 来 by its own verb. The analyzer splits 来て into 来 + て, so the
  validator saw the bare 来, which JMdict lists as the noun らい. The reading carried over from 来る (くる) can never
  give き or こ, so correct readings were called impossible: 来て, 来た, 来ます and 来ない showed らい. Now, when the
  base form is 来る or a compound ending in it with kana before the 来 (やって来る, 持って来る), き, こ or く over the
  来 followed by the surface's kana is kept, for the bare 来 and for 来 with okurigana. A reading that is not
  ka-hen is repaired only when the okurigana settles it (来た read らいた becomes きた, 来ない becomes こない, 来る
  becomes くる); a bare 来, or a tail such as 来たら, keeps the analyzer's reading as `.unknown`. Only the verb 来 is
  affected: 来月, 以来, 将来, 来 under any other base form, 出来る (でき) and every regular verb and adjective are judged
  as before.
- KBJapaneseKit: `FuriganaTier.annotatedPayloadProvider` caches per surface, reading and base form. Keyed by
  surface and reading alone, 来 read き as a noun answered for 来 read き as the verb, and the other way round.

Consumers change nothing: no symbol is added or changed.

## 1.5.0

### Added

- KBDictionaryKit: `JMDictWordResolver`, which finds the JMdict entries a learner means when they tap one token of
  a sentence. `resolve(_:tapped:)` takes plain tokens (`Token`: surface, and optionally the reading in context,
  the lemma and the part of speech) and the tapped index. It returns a `Resolution`: the dictionary form matched,
  the entries best first, the token range covered and, for a compound, each `Part` with its own entries. The
  longest entry covering the tapped token wins, so any token of 地球温暖化 opens the compound. Conjugation is undone
  across tokens through `Deinflector` (読ん + で is 読む), with every candidate verb ranked by the reading less its
  okurigana (通った read とおった is 通る, 行った read おこなった is 行う), and the reading in context ranks
  homographs (際 read さい). A particle does not end a kanji-led match (今日 + は is not こんにちは), and kana grammar
  such as にあたって is matched while kana neighbours that only spell a noun are not. The part of speech, as an
  IPADIC or UniDic label or a JMdict code, ranks the entries of a token's own word (alone or conjugated) after the
  reading; a compound or kana phrase over several tokens ignores it. Lookups are bounded at 12 characters
  and 4 tokens before the tap. When the dictionary has no entry the result is `nil`; nothing is pieced together
  from kanji. Additive: no existing symbol changes. See `Packages/KBDictionaryKit/README.md`.

## 1.4.0

### Added

- KBMCPClient, a new product: an MCP client, moved from Silverpoint with its behavior unchanged. It connects over stdio
  (each server spawned as the leader of its own process group, ended as a group on close) and streamable HTTP, with
  OAuth 2.1 sign-in for HTTP servers (discovery, Client ID Metadata Document, dynamic registration, PKCE, a loopback
  redirect listener, refresh). Its `initialize` declares the skills extension, and it lists and calls tools, reads
  resources and skills, and loads and saves the `mcpServers` config file. Everything app-specific is a parameter with no
  default: `MCPClientIdentity` (the `clientInfo` name and version, the metadata document URL and client name, the
  registration client name, and the display name the OAuth messages and the redirect page use) is required by
  `MCPClient` and `MCPAuthorization`, `MCPClientMetadataDocument.json(for:)` renders the document the app hosts, and
  `MCPServersFile.defaultURL`/`defaultLogDirectory` take the app's folder and override variable. It depends on
  KBMCPServer only and builds for iOS, where stdio servers cannot start. The test-only `FakeMCPServer` executable and
  `MCPTestSupport` target come with it; no product contains them. See `Packages/KBMCPClient/README.md`.

## 1.3.0

### Added

- KBMCPServer: live skills. `MCPRequestHandler(serverName:serverVersion:instructions:tools:resources:skillSource:…)`
  takes an `@Sendable` async closure returning the current `[MCPSkill]` instead of a fixed `skills:` array, for apps
  whose skills change while they run. Each `skills/list`, `skills/get`, `resources/list`, `resources/read` and
  `resources/directory/read` calls `skillSource` once and answers from that snapshot, so listings, digests, sizes and
  frontmatter always agree with what `resources/read` returns, with no restart. Each snapshot gets the tree and limit
  checks the `skills:` initializer runs at init; a bad one answers `-32603` for that request only. The capability is
  declared at init, whatever the source returns. The initializer does not throw, and the existing ones are unchanged.
  See `Packages/KBMCPServer/README.md`, "Serving a skill" and "Protocol".

## 1.2.1

### Fixed

- KBMCPServer: a slow handler's reply is no longer cut off by the HTTP timeout. `connectionTimeout` (still 30 seconds
  by default) is now a read deadline: it bounds the time a client has to deliver its whole request, and once a request
  is read, its reply is written whenever the handler answers. Until now, any tool call taking longer than the timeout
  lost its reply. `MCPServerController` takes an optional `connectionTimeout:` and passes it to every server it starts.
  The existing initializers are unchanged.

## 1.2.0

### Added

- KBMCPServer: image content in tool results. A tool built with `content:` answers with `MCPContent` blocks, text and
  images mixed (`{"type":"image","data":<base64>,"mimeType":…}`); a `handler:` tool answers as before.
- KBMCPServer: resources. An `MCPResourceProvider` (a fixed set, or `list`/`read` closures) serves `resources/list` and
  `resources/read`, with text or binary bodies, `MCPResource` and `MCPResourceContents`.
- KBMCPServer: the Skills extension (SEP-2640, `io.modelcontextprotocol/skills`), declared in `initialize`'s
  `capabilities.extensions`. `MCPSkill` serves a skill folder (or a dynamic skill) as `skill://` resources and answers
  `skills/list` and `skills/get` with each skill's front matter and manifest (`{uri, digest, size}` per file), and
  `resources/directory/read` with `skillsDirectoryRead`. Nested skills, percent-encoded URIs, file and size limits
  (`MCPSkill.maxFiles`, `maxTotalSize`), exact bytes and pagination (`defaultPageSize`, `maxPageSize`) are in
  `Packages/KBMCPServer/README.md`, "Serving a skill" and "Protocol".

### Changed

- A server given no resource provider and no skills declares and answers exactly what it did in 1.1.0. Nothing a
  consumer must change: the new `MCPRequestHandler` initializer takes the provider and skills, and the old one is kept.

## 1.1.0

### Added

- Every library is now a product of the root package, so one versioned dependency on
  `https://github.com/KristopherGBaker/KBKits.git` reaches all of them:
  - KBAnkiKit, KBCore, KBDictionaryKit, KBJapaneseKit and KBReadingKit;
  - KBLLM, KBLLMRuntime, KBLLMTesting, KBLLMAnthropic, KBLLMOpenAI, KBLLMURLSession and KBLLMApple;
  - KBMCPServer;
  - KBMarkdown and KBMarkdownUI.
- `CHANGELOG.md` and the release process in `README.md`.

### Changed

- KBLLM, KBMCPServer and KBMarkdownKit are no longer packages of their own. Their manifests under
  `Packages/` are gone, and their targets are in the root manifest with the settings they had.
  To migrate, depend on the root package and change `package: "KBLLM"`, `"KBMCPServer"` or
  `"KBMarkdownKit"` to `package: "KBKits"`. Product and module names are unchanged.
- The MisakiSwift and ZIPFoundation forks are required by exact version (`1.1.0-kits.1` and
  `0.9.21-kits.1`) instead of by branch, so KBKits resolves as a versioned dependency.
- The package declares `defaultLocalization: "en"` (KBMarkdownUI's String Catalog needs it).

## 1.0.0

- KBKanaKit and KBNotificationKit.

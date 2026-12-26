# iOS App Development Guidelines

## OSS / Enterprise Architecture

This repo is the OSS Aptove iOS app. The app code is also exposed as an SPM library (`AptoveCore` via `Package.swift`) so that `ios-ent` (separate private repo) can depend on it and add enterprise-only features without forking.

| Component | Role |
|-----------|------|
| `Aptove/` (all files except `AptoveApp.swift`) | `AptoveCore` SPM library — shared with `ios-ent` |
| `AptoveApp.swift` | OSS app entry point — excluded from the library |
| `FeatureRegistry` | Runtime registry where enterprise builds inject extensions before first render |

`ios-ent` provides its own `@main` app entry point, imports `AptoveCore`, and registers enterprise providers into `FeatureRegistry` before the first SwiftUI render.

---

## CRITICAL: Changes to `AptoveCore` May Break `ios-ent`

Because `ios-ent` imports `AptoveCore` as an SPM dependency, any change to the shared code is effectively a change to a public API. **Before making any of the following changes, stop and ask the developer for approval:**

- Removing or narrowing `public` or `internal` visibility on any type, protocol, or member that `ios-ent` could be using
- Changing the signature of a `public protocol` in a breaking way (adding a required method, renaming a property, changing a type)
- Removing or restricting an extension point — a `FeatureRegistry` property, a protocol, a hook — that `ios-ent` injects into
- Adding a new required method to a protocol that `ios-ent` likely conforms to
- Adding a Swift Package dependency to `Package.swift` that could conflict with `ios-ent`'s dependency graph
- Moving `ios-ent`-only logic into `AptoveCore` where it would leak into the OSS build
- Removing a file from `Aptove/` that is currently included in `AptoveCore` (check `Package.swift` exclusions first)
- Hardcoding behavior that was previously delegated to `FeatureRegistry` or an injected extension

**When in doubt, flag it.** Say: "This change to `AptoveCore` may affect `ios-ent` — please confirm before I proceed."

---

## General Rules for AptoveCore

1. **No enterprise-specific code.** `AptoveCore` must compile cleanly without any knowledge of what `ios-ent` adds. Enterprise logic belongs in `ios-ent`.

2. **No hardcoded assumptions about registered features.** Code in `AptoveCore` must behave correctly whether `FeatureRegistry` is empty (OSS) or populated (enterprise).

3. **Extension points must remain open.** Do not remove or narrow `FeatureRegistry` properties or any protocol without developer approval.

4. **Prefer optional / default protocol requirements.** When adding a method to a protocol in `AptoveCore`, provide a default implementation where possible so existing conformances in `ios-ent` are not broken.

---

## Plugin/Extension Pattern (Transport System as Example)

The transport provider system illustrates the general extensibility pattern used in `AptoveCore`:

- `TransportProvider` protocol (`Aptove/Services/TransportProvider.swift`) — defines the interface
- `FeatureRegistry.shared.transportProviders` — the injection point
- `PairingType.plugin(String)` — catch-all in `PairingService` that dispatches to `FeatureRegistry`
- Built-in transports (Local, Tailscale) are handled directly in `PairingService`; enterprise transports go through the registry

This same pattern should be followed for any future extension point: define the protocol and registry property in `AptoveCore`, inject from `ios-ent`'s entry point.

### FeatureRegistry registration (ios-ent entry point)

```swift
// Called before the first SwiftUI render in ios-ent's @main
FeatureRegistry.shared.someProviders = [
    MyEnterpriseProvider(),
]
```

### TransportProvider protocol (reference)

```swift
public protocol TransportProvider {
    var transportName: String { get }    // matches bridge transport key
    var displayName: String { get }      // shown in UI
    var pairingPath: String { get }      // e.g. "/pair/mytransport"
    var usesExternalTLS: Bool { get }    // true = no cert pinning
    func pair(pairingURL: PairingURL) async throws -> PairingResult
}
```

---

## Coding Rules

### Use adaptive colors for light and dark mode

Never hardcode `.white`, `.black`, or other fixed colors for text or icons. The app supports both light and dark mode — hardcoded colors become invisible on one appearance. Use semantic/adaptive colors instead.

```swift
// ❌ Wrong — invisible on light backgrounds
Text("Label").foregroundStyle(.white)

// ✅ Correct — adapts to light/dark automatically
Text("Label").foregroundStyle(.primary)       // main text
Text("Label").foregroundStyle(.secondary)     // dimmed text
Image(systemName: "gear").foregroundStyle(.accentColor)  // tinted icon
```

| Need | Use |
|------|-----|
| Primary text | `.primary` |
| Secondary/dimmed text | `.secondary` |
| Tinted interactive elements | `.accentColor` or `.blue` |
| Backgrounds | `Color(.systemBackground)`, `Color(.secondarySystemBackground)` |

### No hardcoded enterprise identifiers

Never branch on a specific enterprise feature name in `AptoveCore`. Use registry lookups instead.

**Wrong:**
```swift
case "some-enterprise-transport": priority = 2
```

**Right:**
```swift
priority = FeatureRegistry.shared.provider(forTransport: transport) != nil ? 2 : 3
```

### PairingType switch statements must handle `.plugin`

Every `switch pairingURL.pairingType` must include `.plugin`. Never add a named case for an enterprise transport.

```swift
case .plugin(let name):
    let label = FeatureRegistry.shared.provider(forTransport: name)?.displayName ?? name
    pairingStatus = "Connecting via \(label)..."
```

### No enterprise-specific private methods in PairingService

Dispatch through the registry generically — never add methods like `pairCloudflare()` or `pairVPN()` to `PairingService`.

```swift
case .plugin(let name):
    guard let provider = FeatureRegistry.shared.provider(forTransport: name) else {
        throw PairingError.unsupportedPairingType(name)
    }
    return try await provider.pair(pairingURL: pairingURL)
```

### Package.swift exclusions

Only app-entry-point files belong in `exclude` (`AptoveApp.swift`, assets, entitlements, localization). All `Services/`, `ViewModels/`, `Models/`, and `Views/` files are included in `AptoveCore` by default. When adding a new file that is OSS-app-only, add it to `exclude`.

---

## UI Performance Rules

### Never use `Task.sleep` or `DispatchQueue.asyncAfter` to fix timing issues

Arbitrary delays are not a fix — they are a sign that the code is reacting to the wrong signal. A delay that works on a fast device may fail on a slow one, and one that works in development may fail under real network conditions.

**Wrong:**
```swift
// ❌ Hoping the connection is ready after some time
Task {
    try? await Task.sleep(nanoseconds: 600_000_000)
    await viewModel.sendMessage(text)
}
// ❌ Hoping navigation has settled
DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
    navigationPath.append(destination)
}
```

**Right — react to the actual condition being met:**
```swift
// ✅ Already connected → send immediately; if not, onChange fires when it becomes ready
if agentManager.agents.first(where: { $0.id == agentId })?.status == .connected {
    Task { await viewModel.sendMessage(text) }
}
// Combined with a .onChange(of: agentManager.agents) that checks the status:
// guard agents.first(...)?.status == .connected, let pending = ... else { return }
// Task { await viewModel.sendMessage(pending) }
```

| Anti-pattern | Proper signal |
|---|---|
| `sleep` before sending a message | Observe `ConnectionStatus == .connected` via `.onChange` |
| `asyncAfter` before reading new state | Observe the `@Published` property directly with `.onChange` |
| `sleep` after a save | Use a completion callback or observe the saved `@Published` state |
| `asyncAfter` to sequence two state mutations | Use `Task { @MainActor in }` sequencing or combine into one mutation |

**Exception:** A single small `asyncAfter` is acceptable when forcing a NavigationStack reset that must complete before a push (e.g. `navigationPath = NavigationPath()` then push 0.1 s later). This is a known SwiftUI layout constraint, not a timing guess — document it with a comment.

---

### Never call blocking APIs on the main actor

`@MainActor` classes/functions run on the main thread. Any synchronous blocking call stalls the UI. Common offenders in this codebase:

| API | Risk | Fix |
|-----|------|-----|
| `AVAudioSession.setCategory/setActive` | Blocks 5–50ms | `nonisolated async` helper |
| `SecItemCopyMatching/SecItemAdd/SecItemDelete` (Keychain) | Blocks 50–500ms | `nonisolated async` helper |
| `NSManagedObjectContext.fetch()` in per-chunk/per-frame paths | Blocks 10–100ms | `fetchBatchSize`; move out of hot paths |
| `NSRegularExpression(pattern:)` per call | Allocs regex engine each time | `private static let` constant |
| `DateFormatter()` / `JSONEncoder()` / `JSONDecoder()` per call | Allocs + configures each time | `private static let` constant |

**Pattern: `nonisolated static async` helper for off-thread work**

A `nonisolated async` function awaited from `@MainActor` runs on the Swift cooperative thread pool, not the main thread. Use this to move blocking I/O (Keychain, AVAudioSession) off the main actor:

```swift
// ✅ Correct — runs off main thread
nonisolated static func retrieveAsync(for id: String) async throws -> Config {
    try retrieve(for: id)           // calls SecItemCopyMatching here, off main thread
}

// In @MainActor code:
let config = try await KeychainManager.retrieveAsync(for: agentId)
```

**Pattern: `Task.detached` for fire-and-forget blocking cleanup**

```swift
private func stopEngine() {
    // ... synchronous cleanup on main actor ...
    Task.detached {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
```

### Never call Keychain (`SecItem*`) synchronously on `@MainActor`

Both `KeychainManager` and `TransportCredentialManager` expose `*Async` variants. Always use them from `@MainActor` contexts (ViewModels, AgentManager):

```swift
// ❌ Wrong — blocks main thread for 50-500ms
try KeychainManager.save(config: config, for: agentId)

// ✅ Correct — Keychain write runs off main thread
try await KeychainManager.saveAsync(config: config, for: agentId)
```

### Throttle high-frequency `@Published` side-effects during streaming

Callbacks that fire on every streamed chunk must not trigger expensive side effects on each call. Pattern: throttle with a timestamp check.

```swift
// ❌ Wrong — called 50× per second during streaming
onChunk: { chunk in
    Task { @MainActor in
        self.messages[i].text += chunk   // fine — just a property set
        self.updateConversation()        // BAD: copies array + sorts agents every chunk
    }
}

// ✅ Correct — throttled; SwiftUI re-renders from @Published without the expensive call
onChunk: { chunk in
    Task { @MainActor in
        self.messages[i].text += chunk
        let now = Date()
        if now.timeIntervalSince(self.lastUpdateTime) >= 0.3 {
            self.updateConversation()
            self.lastUpdateTime = now
        }
    }
}
```

Always call the un-throttled version once at end-of-stream to flush final state.

### Use `static let` for expensive-to-construct objects

```swift
// ❌ Wrong — allocated on every call / view render
private var timeString: String {
    let formatter = DateFormatter()       // expensive!
    return formatter.string(from: timestamp)
}
private func extractJson(_ text: String) -> String? {
    let regex = try? NSRegularExpression(pattern: ...)  // expensive!
}

// ✅ Correct — allocated once
private static let timeFormatter: DateFormatter = {
    let f = DateFormatter(); f.timeStyle = .short; return f
}()
private static let codeFenceRegex = try? NSRegularExpression(pattern: ...)
private static let encoder = JSONEncoder()
private static let decoder = JSONDecoder()
```

### Avoid redundant CoreData refreshes after mutations

`AgentRepository` uses a `NSManagedObjectContextObjectsDidChange` observer that automatically calls `refreshAgents()` whenever context objects change. Do **not** call `refreshAgents()` explicitly after `saveContext()` — the observer fires before save and handles it. Duplicate calls cause two full fetches per mutation.

```swift
// ❌ Wrong — triggers two fetches per mutation
entity.name = newName
saveContext(context)
refreshAgents()   // redundant; observer already fired on entity.name = ...

// ✅ Correct — observer handles refresh automatically
entity.name = newName
saveContext(context)
```

### Set `fetchBatchSize` on NSFetchRequest for list queries

Avoid loading the full result set into memory at once:

```swift
let request = AgentEntity.fetchRequest()
request.fetchBatchSize = 20   // load in pages of 20
```

### Waveform / audio buffer updates must use `DispatchQueue.main.async`

Audio tap callbacks (`installTap`) run on a background audio thread. Always dispatch UI state mutations back to main:

```swift
inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
    // compute off audio thread ...
    DispatchQueue.main.async { self?.waveformSamples.append(level) }
}
```

### Move message filtering out of SwiftUI `body`

Inline `.filter { }` in `ForEach` re-allocates on every SwiftUI render pass. Use a computed property with an early-exit for the common (no-filter) case:

```swift
// ❌ Wrong — allocates filtered array on every render
ForEach(viewModel.messages.filter { $0.type != .thought }) { ... }

// ✅ Correct
private var displayedMessages: [Message] {
    guard !isVerboseMode else { return viewModel.messages }
    return viewModel.messages.filter { $0.type != .thought && $0.type != .toolStatus }
}
```

### Prefer `async`/`await` over `DispatchQueue.main.async` in new code

New ViewModels should use `Task { @MainActor in ... }` rather than `DispatchQueue.main.async` for clarity about actor isolation. The `DispatchQueue.main.async` pattern in existing audio tap callbacks is acceptable since those closures run on the audio thread outside Swift concurrency.

### Never mutate an observed property synchronously inside its own `onChange`

Setting the same property you're observing inside `.onChange(of:)` causes SwiftUI attribute graph cycles (`Cycle detected through attribute: XXXXXX` in logs). The change handler fires, mutates the attribute, and SwiftUI tries to re-evaluate it within the same rendering pass.

```swift
// ❌ Wrong — mutates the observed property synchronously, causing an attribute cycle
.onChange(of: viewModel.someValue) { _, value in
    // process value...
    viewModel.someValue = nil
}

// ✅ Correct — defer the clear to the next runloop turn
.onChange(of: viewModel.someValue) { _, value in
    // process value...
    Task { @MainActor in viewModel.someValue = nil }
}
```

This applies to any `@Published`, `@State`, or `@Binding` property observed by `onChange`.

---

## Localization

The app supports **English (`en`) and Turkish (`tr`)**. All user-visible strings must be localized. Never hardcode English text directly in views.

### Supported languages and catalog files

| Language | File |
|----------|------|
| English | `Aptove/en.lproj/Localizable.strings` |
| Turkish | `Aptove/tr.lproj/Localizable.strings` |

### Rules

1. **Every user-visible string needs a key in both catalog files.** When you add a new string, add it to `en.lproj/Localizable.strings` AND `tr.lproj/Localizable.strings` in the same commit.

2. **When a key's English text changes, update the Turkish translation too.** Do not leave the Turkish entry pointing at outdated text. If you don't know the correct Turkish translation, add a `// TODO: translate` comment in the `.strings` file and flag it.

3. **When a key is removed, remove it from both files.**

4. **Use `Text("key")` / `Button("key")` for in-body text.** SwiftUI treats string literals as `LocalizedStringKey` and resolves them via the `\.locale` environment set in `AptoveApp`. No extra wrapper needed.

5. **Use `Bundle.localized(key, language: appLanguage)` for `.navigationTitle()` only.** UIKit's navigation bar ignores SwiftUI's `\.locale` environment. Every view with a `.navigationTitle()` must read `@AppStorage("appLanguage") private var appLanguage: String = ""` and call `Bundle.localized`.

6. **Use named keys (not raw text) when the display string contains special characters or punctuation that may vary by locale** — e.g. use `"memory_correcting"` not `"Correcting…"` directly, so the key and display value are decoupled.

### Exception: LLM bridge messages for speech correction

Instruction strings sent in `sendVoiceCorrectionRequest()` (`ChatViewModel.swift`) are **exempt** from the i18n rule. These are machine-readable prompts sent to the LLM via the ACP bridge — not user-visible UI text. Translate them per-language directly in Swift using a conditional; do **not** add them to `Localizable.strings`:

```swift
// ✅ Correct — hardcoded per-language, intentionally not in Localizable.strings
let instructions: String
switch String(voiceLanguage.prefix(2)) {
case "tr": instructions = "Transkripsiyon hatalarını... {\"corrected_text\": \"...\"}"
case "es": instructions = "Corrige los errores... {\"corrected_text\": \"...\"}"
// … one case per language …
default:   instructions = "Fix transcription errors… {\"corrected_text\": \"...\"}"
}
```

To support an additional language add a new `case` matching the 2-char language code prefix. See `ChatViewModel.swift` → `sendVoiceCorrectionRequest()` for the full list.

### Patterns

```swift
// ✅ In-body text — LocalizedStringKey resolved via \.locale
Text("Cancel")                        // looks up "Cancel" in strings file
Button("Delete") { ... }              // same
Section("Agent Information") { ... }  // same
.alert("Connection Error", ...)       // same

// ✅ Navigation title — must use Bundle.localized
@AppStorage("appLanguage") private var appLanguage: String = ""
...
.navigationTitle(Bundle.localized("Configuration", language: appLanguage))

// ❌ Wrong — hardcoded English, not translated
Text("Tap mic to dictate")            // missing from catalog → never translates
.navigationTitle("Configuration")     // UIKit ignores \.locale → always English
```

### Adding a new screen checklist

- [ ] Add all user-visible string keys to `en.lproj/Localizable.strings`
- [ ] Add Turkish translations to `tr.lproj/Localizable.strings`
- [ ] Add `@AppStorage("appLanguage") private var appLanguage: String = ""` to the view
- [ ] Use `Bundle.localized(key, language: appLanguage)` for `.navigationTitle()`
- [ ] Use plain `Text("key")` / `Button("key")` for everything else

---

## Transport Priority (AgentManager)

Priority determines which endpoint is preferred for auto-connect. Computed dynamically — never add hardcoded transport names:

| Priority | Transport |
|----------|-----------|
| 0 | `tailscale-serve` |
| 1 | `tailscale-ip` |
| 2 | Enterprise plugins (anything registered in `FeatureRegistry`) |
| 3 | `local` (fallback) |


---

## Encryption Export Compliance

The app declares `ITSAppUsesNonExemptEncryption = NO`. This is correct as of November 2026 — all dependencies use only OS-provided encryption (TLS via URLSession, Keychain).

**When adding a new Swift package dependency**, check whether it implements any cryptographic algorithms itself (e.g. custom TLS, AES/RSA outside of Apple's frameworks, password hashing, JWT signing, etc.). If it does:

1. **Flag it to the developer immediately** before merging — say: "This package (`<name>`) implements `<algorithm>` — this may require updating the encryption export declaration (`ITSAppUsesNonExemptEncryption`) and potentially filing documentation with Apple."
2. Update the dependency audit table in `README.md` with the new package and its encryption status.

Packages that are **always safe** (no disclosure needed): UI libraries, layout helpers, logging, data structures, image loading via standard HTTPS, Markdown renderers, syntax highlighters.

Packages that **need scrutiny**: anything that imports `CryptoKit`, `CommonCrypto`, `Security` directly, links OpenSSL/BoringSSL/libsodium, or has "crypto", "JWT", "TLS", "cipher", "hash" in its description.

---

## CRITICAL: Modifying Existing Tests Requires User Confirmation

**Before editing or deleting any existing test** — even in auto-approve / bypass-permissions mode — you MUST stop and ask the user for explicit confirmation. This applies to:

- Changing assertions in an existing test function
- Removing or disabling existing test cases
- Altering test setup/teardown in a way that changes what is covered
- Weakening a test to make it pass (loosening assertions, reducing scope)

Adding brand-new test functions or new test files for new features does NOT require confirmation.

---

## Run Tests Before Committing

Always run the test suite before committing. Two destinations are required:

```bash
# iOS Simulator — general unit tests
xcodebuild test -project Aptove.xcodeproj -scheme Aptove \
  -destination 'platform=iOS Simulator,name=iPhone 17' 2>&1 | grep -E 'passed|failed|error:'

# Mac Catalyst — selection and markdown regression guards
xcodebuild test -project Aptove.xcodeproj -scheme Aptove \
  -destination 'platform=macOS,variant=Mac Catalyst' 2>&1 | grep -E 'passed|failed|error:'
```

Tests under `#if targetEnvironment(macCatalyst)` — including `MessageBubbleTextSelectionTests` and `MessageBubbleMarkdownRenderingTests` — only compile and run against the Mac Catalyst destination. **Skipping that destination means those tests provide zero protection.** This is exactly why the markdown font-overwrite regression was committed with passing-looking tests: the iOS Simulator run never executed the guards.

---

## ACP Session Workarounds

### "Session already loaded" error on reconnect

Some ACP agents (notably Copilot) reject `session/load` with JSON-RPC error `-32602` when the requested session is already the active session on the agent process. This is not standardized in ACP — there is no protocol-level error code for "already loaded" vs "not found." Both use the generic JSON-RPC "Invalid params" code `-32602`.

**Workaround:** `ACPClientWrapper.isSessionAlreadyLoadedError(_:sessionId:)` checks for code `-32602` with the session ID present in the error message. If matched, the `session/load` catch block treats it as a successful resume instead of falling through to `session/new`.

This is a known issue across the ACP ecosystem:
- [Raven PR #872](https://github.com/EverMind-AI/Raven/pull/872) — same fix (match code + "already loaded" string)
- [signalridge/mare PR #386](https://github.com/signalridge/mare/pull/386) — proposed structured `busy: true` error data
- [claude-agent-acp PR #1199](https://github.com/agentclientprotocol/claude-agent-acp/pull/1199) — made `session/load` more idempotent on the agent side

**If this workaround becomes unnecessary** (e.g., agents make `session/load` idempotent), the `isSessionAlreadyLoadedError` check can be removed — the fallback to `session/new` will handle it.

**Files:**
- `ACPClientWrapper.swift` → `isSessionAlreadyLoadedError(_:sessionId:)` (helper)
- `ACPClientWrapper.swift` → `performNegotiatedConnect()` (V1 and V2 catch blocks)

---

## CoreData Schema

### AgentEntity

| Attribute | Type | Required | Default | Notes |
|---|---|---|---|---|
| `agentId` | String | ✅ | — | Primary key (unique constraint) |
| `name` | String | ✅ | — | Display name |
| `url` | String | ✅ | — | WebSocket endpoint |
| `protocolVersion` | String | ✅ | — | ACP protocol version |
| `agentDescription` | String | ❌ | — | Optional description |
| `capabilities` | String | ✅ | `"[]"` | JSON-encoded dictionary |
| `connectionStatus` | String | ✅ | `"DISCONNECTED"` | Raw value of `ConnectionStatus` enum |
| `colorHue` | Float | ✅ | `0.0` | Avatar color (0.0–1.0) |
| `createdAt` | Date | ✅ | — | Creation timestamp |
| `lastConnectedAt` | Date | ❌ | — | Last successful connection |
| `activeSessionId` | String | ❌ | — | Current ACP session ID |
| `sessionStartedAt` | Date | ❌ | — | Session start timestamp |
| `supportsLoadSession` | Bool | ✅ | `false` | Whether agent supports session resumption |

`MessageEntity` is scaffolded in the schema but not actively used — messages are stored
in-memory in `AgentManager.conversations` and cleared on app restart.

### CoreData developer rules

- **Schema changes**: use CoreData versioned models (`.xcdatamodeld` with multiple versions) and
  lightweight migration. Never edit the existing model version in place.
- **Testing**: use `CoreDataStack.makeInMemory()` for unit tests — in-memory stack, no disk I/O,
  isolated per test.
- **Thread safety**: always perform writes on `coreDataStack.backgroundContext` via `context.perform {}`;
  read on `coreDataStack.viewContext` on the main thread only.

---

## Mac Catalyst Performance Profiling

### How to diagnose CPU issues from the CLI

When the app feels slow or the macOS spinning beach ball appears:

1. **Check CPU usage:**
   ```bash
   ps aux | grep -i "[A]ptove.app" | awk '{printf "PID: %-8s CPU: %-6s MEM: %-6s\n", $2, $3, $4}'
   ```

2. **Check if CPU time is actively growing** (confirms active spinning vs stale average):
   ```bash
   for i in 1 2 3; do ps -p <PID> -o pid,time=; sleep 2; done
   ```

3. **Sample the process** to find the hot function:
   ```bash
   sample <PID> 3 -f /tmp/aptove_sample.txt
   # Find hottest app functions:
   grep "Aptove.debug.dylib" /tmp/aptove_sample.txt | grep -v "__debug_main\|AptoveApp" | sort | uniq -c | sort -rn | head -20
   ```

4. **Kill stale instances** before rebuilding (CodeSign fails if the binary is locked):
   ```bash
   ps aux | grep -i "[A]ptove.app" | awk '{print $2}' | xargs kill
   ```

### Known Mac Catalyst performance pitfalls

| Pitfall | Symptom | Fix |
|---------|---------|-----|
| `UITextView.sizeThatFits()` in `UIViewRepresentable.sizeThatFits` | 100% CPU layout loop | Use `NSAttributedString.boundingRect` instead, cache the height |
| `UITextView.layoutManager` access | TextKit 1 fallback, slow rendering | Never access `.layoutManager` on TextKit 2 views |
| `sizeThatFits` returning different width than proposed | SwiftUI re-proposes endlessly | Always echo back `proposal.width`, only compute height |
| Uncached `sizeThatFits` height | Loop even with correct width | Cache height in coordinator, clear only when text changes |
| `NSString.boundingRect` in computed `body` property | Re-measured on every SwiftUI re-render | Cache with `@State`, compute once per message |
| `updateUIView` rebuilding attributed string unconditionally | Each rebuild invalidates layout → triggers sizeThatFits loop | Guard with a key check, skip if inputs unchanged |
| All agents auto-connecting in parallel | Floods main thread with concurrent CoreData + network | Connect sequentially in a single Task |
| Synchronous Keychain calls on @MainActor | 50-500ms main thread blocks | Use `*Async` variants |
| CoreData fetches without `fetchBatchSize` | Loads entire result set into memory | Set `fetchBatchSize = 20` on list queries |

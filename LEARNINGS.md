# Learnings

`LEARNINGS.md` is for durable engineering wisdom that should survive refactors and apply across both `music/` and `video/`. Use the **scope ladder** when deciding where a new insight should live:
- **Repo-wide and durable** (works across apps/repos): put it in `LEARNINGS.md`.
- **App-specific architecture/policy** (states, flows, contracts, UX rules): put it in app architecture notes (for example `music/ai/ARCHITECTURE.md`).
- **Symbol-local contract** (one module/function/type behavior): put it in code docblocks near the symbol.
- **Naming/API smell** (callers keep misusing it): prefer renaming/re-shaping the API over adding prose.
- Quick test: if it remains true after renaming modules and shipping new features, it is likely `LEARNINGS.md`; if it depends on current product behavior, it belongs in architecture docs.

## Engineering discipline

- **Every warning is harmful.** Warnings indicate mismatch between intent and reality; either fix immediately or stop and design a clean fix.
- **Don't guess; inspect first.** Confirm reality from code/runtime state before recommending changes.
- **Get the owner’s explicit sign-off before changing the music index’s core data structures or algorithms.** Read the original design first. The single-page folder listing, schema-and-size cache reuse, and readable filenames with accepted collisions are deliberate tradeoffs. If a review or synthetic test challenges one, bring the owner the evidence and the proposed change before modifying or deploying it. [Original indexing decisions](music/ai/PLAN-M3.md#learnings-from-example-code)
- **Derive contracts from essential data flow.** Identify the minimum data required for correct output; remove extra inputs and document staleness/invariant implications.
- **Recover intent before deleting code.** Assume dead-looking code had a purpose; verify whether that purpose is now met elsewhere before removal.
- **Generalize local cleanups into pattern audits.** A good fix in one site is a signal to scan similar call paths for consistency and quality.
- **Fix prerequisites cleanly.** If goal X requires Y first, solve Y properly rather than layering hacks.
- **Don't defer quality fixes.** Bugs, races, and invariant leaks are cheapest to fix immediately.
- **Debug tools must be single-purpose.** A diagnostic control should expose bugs, not compensate for them.
- **Treat design-doc silence as "no."** Do not invent un-specified behavior; document any new behavior explicitly.
- **Look for existing code first**. If adding something, can you re-use existing code? or cleanly refactor existing code to serve the new purpose?
- **Be happy to refactor**. As a good engineer you seek out opportunities to improve the health of the codebase, and are eager to do them.
- **Keep a narrow fix local.** When two existing calls need the same request option, add it at both call sites. Extract a helper when the fix requires shared logic or the user asks for the refactor.
- **Reviewers can turn accepted behavior into a requirement.** A reviewer can reproduce an edge case accurately and still recommend the wrong fix. In M18, changing folder pins could cause another download. We accept repeat downloads as routine. We also leave the outcome of re-pinning during deletion unspecified. Adding persistent state to preserve the bytes, then testing for zero repeat downloads, made an invented promise look like a regression test.
- **Give every review round its own dedicated KISS reviewer.** Use only the prescribed specialist roles. A general reviewer prompted to consider simplicity loses the independent judgment that KISS is there to supply. Give all specialists the same revision and the owner's accepted trade-offs. Before acting on a finding, identify the promised behavior it affects and weigh it alongside the KISS findings. When fixes change the code, the KISS reviewer must see that revision too. [Peer review instructions](AGENTS.md#agent-peer-review)
- **Review recovery behavior as part of the UX.** OnePlay's startup timer displayed a reload screen even though local cache loading later succeeded. The timer logged a real delay, while the terminal UI prevented recovery. Review what listeners see and can do when routine lifecycle interruptions delay otherwise successful work. [UX review requirements](AGENTS.md#agent-peer-review)
- **Preserve the reasoning in existing comments.** Explanations of invariants, propagation, and recovery are part of the design record. If a sentence needs correction for the task, edit that sentence and preserve the surrounding rationale.
- **Give surprising options a brief reason at each use.** One line beside each `cache: 'no-store'` explains what a future maintainer could otherwise miss: the folder ETag can stay the same while its recursive size changes.

## Architecture and refactorability

- When another component acts on a persisted edit, acknowledge IndexedDB writes on transaction completion. An individual request can succeed before the transaction aborts. Compute each overlapping edit from the last committed model so a failed change cannot leak into a later full-document write.

- **Bias toward purity from the first implementation.** Pure functional-style input→output logic is far cheaper to move, test, and recombine later than mixed logic/effects.
- **Separate decision logic from effects early.** Keep computation in pure helpers/reducers; keep I/O, storage, DOM, and network writes in thin orchestration layers.
- **Design modules around effect boundaries.** A module should either decide what should happen (pure) or perform side effects (impure), not both.
- **Treat modularity as a maintenance multiplier, not a cleanup pass.** Building with clear boundaries up front avoids expensive, risky refactors after feature completion.

## Async, cancellation, and concurrency

- **Keep diagnostics opaque.** A message can be absent, translated or even the exact text of a different failure. Make decisions from results and signals. Both received and manufactured HTTP responses obey the same status policy. [M26 contracts and reviews](music/ai/PLAN-M26-results.md)

- **Cancelable async work needs real cancellation plumbing.** Pass the `AbortSignal` through I/O and check it before publishing the result. A body can finish decoding after the native bridge has completed the request and detached its cancellation listener.
- **User cancel and timeout are different contracts.** Check the caller signal before the deadline. A browser can abort a live stream without a user cancellation. A shared renewal belongs to the account, even when its first waiter leaves.
- **Cancel a waiter separately from a shared operation.** A cancelled reader should release its worker even when another caller still needs the same token refresh. Account cleanup must wait for the underlying SDK callback if it can still write credentials.
- **Use a terminal latch only for irreversible startup outcomes.** A timer says work took longer than expected. Keep valid late results admissible and offer recovery while work is pending. Fence a partial initialization that cannot safely be reused, and distinguish a rejected cache read from cache absence.
- **Use single-flight coordinators for shared refresh/init paths.** UI disable states alone do not prevent race conditions.
- **For idempotent async init, guard with an in-flight promise.** `if (ready)` checks alone are unsafe under concurrent callers.
- **Invalidate orphaned background tasks with a generation counter.** `abort()` alone is not enough once work has passed its last abort check.
- **Idempotent setters prevent callback feedback loops.** No-op when effective value is unchanged.
- **Record newer observations before deduplicating their notifications.** An unchanged connectivity value can still supersede the state captured for an asynchronous bridge reply.
- Record command admission at the owner’s state boundary. A native playback reply samples the live decoder after a checkpoint write, by which time the queue can have advanced or stopped and resumed. Compare the admission's identity and latest stop ID with the newest accepted sample.
- **If fire-and-forget is truly required, encode it in the callee contract.** The callee owns all errors and returns `void`.

## Network and reliability

- **Remember suspension across the individual request.** A failure can arrive just before or just after the document becomes visible again. Current visibility alone misses one ordering. OnePlay saw HTTP 200 headers, screen lock, suspension and a timeout on wake three times. Preserve successful work and replay only interrupted, safe-to-repeat requests. [M25 evidence and tests](music/ai/PLAN-M25-lockscreen.md)

- **Name who makes each decision in a diagnosis.** For HTTP revalidation, the browser stores the ETag and sends `If-None-Match`, the server decides whether to return 304, the browser supplies the saved body, and the app compares the size. Say which steps the device log shows and which were reproduced separately.
- **Request only OAuth scopes the product actually uses.** Extra scopes add consent friction and policy risk.
- **HTTP body reads are fallible I/O.** `response.text()`/`response.json()` can fail after status is known; log status and parse stage explicitly.
- **Classify failures by permanence.** Retry transient transport failures; avoid destructive state transitions on 5xx/network faults.
- **`navigator.onLine` is reliable only as a negative signal.** `false` means definitely offline; `true` does not prove internet reachability.
- **Use visibility/resume events as backstops for missed network events.** Browser lifecycle events are not perfectly reliable in PWAs.

## Identity provider behavior (Entra/OAuth)

- **iOS PWAs break iframe-based silent auth.** Third-party cookie policies make hidden-iframe `prompt=none` flows unreliable.
- **Use top-level redirect for silent re-auth on mobile PWAs.** Pair it with one-shot and cooldown guards to prevent loops.
- **`prompt=none` on localhost redirect URIs can still return `interaction_required`.** Provider trust/consent interstitials require real UI and cannot be satisfied silently.
- **In signed-out evidence states, offer reconnect, not sign-out.** Recovery affordance should match actual session reality.
- **Prepare the return screen before presenting native sign-in.** The system authentication sheet can close while the SDK still owes its result. Keep any reload action that would cancel sign-in out of the pending screen. Hold the SDK result and account verification separately in a foreground test window so a visibility gate cannot hide a premature retry.

## Graph/OneDrive API behavior

- **Bypass the HTTP cache when probing a folder's recursive size.** Graph can keep the folder's HTTP ETag after a descendant changes size. A browser revalidating with that tag can receive a 304 and reuse the old JSON. Use `cache: 'no-store'` for these metadata probes.
- **Graph batch cache uploads may require base64-as-`text/plain`.** Some endpoints mishandle batch `application/json` request bodies.
- **Graph batch `:/content` responses can require manual redirect follow.** Treat 302 as expected and fetch the redirect URL explicitly.
- **Some Graph batch JSON payloads arrive as encoded strings.** Decode and parse defensively rather than assuming direct object JSON.

## Offline-first and persistence

- Construct persistent directory URLs with an explicit directory flag. Foundation may otherwise infer a different trailing slash after the directory exists. OnePlay treated the second open of the same account directory as a different account during offline WebKit relaunch.

- Scope both synchronous UI keys and async database operations at the library boundary. Check playback’s large checkpoint spill and legacy fallback when adding a profile. Both can bypass a scoped localStorage adapter.
- Close personal-library transport and write admission before purging its stores on sign-out. Drain admitted IndexedDB writes through transaction completion. An operation-specific cancellation can have a narrower scope, such as letting an already dispatched share update finish before disconnect deletes it.
- Register a cancellable bridge operation in the receive callback before queuing its work. Recheck the same operation ID before starting work and before publishing its result.
- On an uncertain route, retry the failed operation with bounded backoff. A different host, recording or HTTP method can stay unavailable after the requested operation recovers.

- **Keep pre-render state synchronous and cache state asynchronous.** Use localStorage for instant UI restore; IndexedDB for heavy cached data.
- **Separate high-frequency and low-frequency persisted fields.** Avoid rewriting large state blobs for tiny updates.
- **Multiple writers to shared persisted objects must preserve unknown fields.** Read-modify-write, never overwrite with defaults.
- **Do not consume one-shot restore values before success.** Clear restored values only after the restore action completes.
- **Deferred data must not trigger eager invalidation.** If dependencies are not loaded yet, defer validation instead of resetting state.
- **Programmatic scroll/state restoration needs guardrails.** Empty-container scroll events and resource-default values can silently corrupt restored state. When Search and the tree reuse a viewport, save the outgoing list’s offset before replacing it. Switching a scrolled viewport to `overflow: visible` for an animation can also reset its offset.
- Observe wheel, touch and keyboard input when the effect depends on user browsing. Chromium and WebKit send trusted scroll events for a script's `scrollTop` assignment as well as a user scroll. Those events can still save the resulting offset.
- **Tests must clear persistent state in setup.** Shared browser profiles make state leakage otherwise inevitable.


## Evidence-driven offline design

- **Model connectivity as evidence, not a boolean.** Distinguish unknown/no-evidence, signed-in evidence, signed-out evidence, and definite offline.
- **Classify HTTP evidence at the right boundary.** Most 4xx replies establish reachability. A 408 counts as a timeout. A 429 asks for backoff. Neither proves a need to sign in. A token-service response cannot establish that a OneDrive file is missing.
- **Gate background work and UI affordances on evidence state.** This keeps behavior explicit under flaky networks and auth loss.
- **Use `online`/`offline` plus `visibilitychange` reconciliation.** Lifecycle events are imperfect and need a backstop.
- **Keep a rejected browser session distinct from transport evidence.** With an empty library, restore the known sign-in action as soon as connectivity allows, even while independent responses are pending. Test both orders of reconnect and credential invalidation. Preserve access to a valid cached tree.
- **Suppress periodic work in terminal states.** Signed-out and definite-offline states should stop retry churn until recovery signals arrive.

## Data modeling

- **Use stable identity keys, not display names.** Resolve presentation labels at render time.
- **Use discriminated unions for variant root/entity types.** Dispatch on `type`, not string-prefix heuristics.
- **Business logic must derive from data model, not DOM styling hooks.** CSS classes are presentation, not source-of-truth semantics.
- **Graph integrity needs full traversal.** Use DFS for cycle detection, and copy visited sets per sibling when DAG sharing is valid.
- **Reference healing/migration often requires two-pass algorithms.** First compute survivors, then rebuild references.
- **Batch APIs need intra-batch dedup as well as existing-state dedup.**

## UI/DOM/CSS patterns

- **Keep semantic classes stable; add separate styling classes for visual variants.** This preserves test and behavior contracts.
- **For popup dismissal, prefer capture-phase `pointerdown` outside checks.** Bubble `click` listeners are fragile under `stopPropagation()`.
- **Long-press gestures should suppress the synthetic follow-up click.** Otherwise release can immediately undo the long-press action.
- **Toggle the popup on repeated clicks of the same anchor.**
- **Clamp fixed-position popups to all viewport edges.**
- **Measure a row popup after the controls change the layout.** Reveal the pressed row if the new bar covers it. Dismiss on a changed list scroll offset so a queued layout-induced scroll event cannot immediately close the popup.
- **Defer outside-click listener installation to avoid immediate self-close on open event.**
- **Live-updated views must not rebuild active controls.** Update text/state nodes in place to preserve focus and open native UI.
- **Use one validation predicate for both disabled state and submit guard.**
- **Physical overlays are more reliable than event interception for dead zones.**
- **For flex overflow, widen the flex container (`max-content` + floor width), not just the child.**
- **`:has()` depends on DOM presence, not visibility.** Remove nodes when layout should stop matching.
- **Read CSS `env()` values via custom properties, not direct `getComputedStyle('env(...)')`.**
- **Count rendered lines by vertical position or height.** In Chromium an inline element can return multiple client rectangles on the same line. Counting rectangles over-truncated breadcrumb text that fit in WebKit.
- **FLIP animations need deterministic cleanup fallback (timeout), not only `transitionend`.**
- **`max-height` transitions require measured pixel targets, not `auto`.**
- **Restarting CSS animations requires forced reflow between class remove/add.**

## Mobile/PWA platform behavior

- **App-like mobile tools should explicitly control zoom and overscroll behavior.**
- **iOS Safari can cache HTML aggressively; cache-busting and SW strategy must account for it.**
- **Long-press suppression on iOS needs layered defenses (CSS + JS fallback).**
- **Always handle `pointercancel` in gesture trackers.** System gestures frequently trigger it.
- A touch stream can keep targeting a row after a redraw detaches it. When a gesture must survive a redraw, listen on the original touch target and remove the listeners when the contact ends or is cancelled.
- **Respect safe-area/home-indicator interaction zones for bottom gestures.**
- **Keep touch targets at least 44x44 CSS px.**

## Service worker patterns

- **SW scope is determined by the SW script URL path.** Root placement is required when you want app-wide control on static hosting.
- **Use `updateViaCache: 'none'` for registration.** SW update checks should bypass stale HTTP cache.
- **Handle navigations explicitly in fetch handlers.** `caches.match(request)` is exact; SPA navigations with query strings need dedicated handling.
- **Guard `controllerchange` reloads with one-shot logic.** Prevent update-induced reload loops.
- **Delay registration until page load if needed by engine quirks.** Fresh browser contexts can throw `InvalidStateError` before provider init.
- **Normalize cached redirect responses before serving navigations.** Redirect metadata on cached responses can violate navigation redirect-mode constraints.
- **Assume eviction can happen.** iOS may purge SW cache/IndexedDB under storage pressure; recovery paths must be clean.

## Media playback and MediaSession

- A stable track ID and elapsed time can hide a decoder restart. Check graph identity and compare captured samples with a no-edit pass through the last audible frame. A tap on a discarded node cannot measure the replacement gap. A source tap also ends upstream of the device, so check the physical route separately. [M27 measurements](music/ai/PLAN-M27-modes.md#implementation-and-evidence)

- A complete indexed download counts as available offline. Preserve its filename suffix on disk. A real MP3 with 419,201 bytes before its first frame exposed why asking a decoder to approve a temporary download rejects valid files.

- An exact-duration query can turn a streaming MP3 open into a full-file scan. Test cached startup with an unindexed file and withhold every middle byte until audio plays. Indexed synthetic files miss this failure. [Phone trace and decoder measurements](music/ai/AUDIO-FETCHING.md#build-28-cellular-next-on-an-unindexed-mp3)

- A streaming regression test can hold back a response after its first block until the decoder asks for a distant tail. This proves incremental delivery without a timing threshold. Surface fixture timeouts on the main test thread so a closed socket cannot accidentally pass the test. [Transport checks](experiments/ios-playback/tools/check-ranges.py)

- Measure decoder reads, HTTP ranges, connection reuse and time to first PCM separately. On a slow link an MP3 opening its tail can stall behind a single whole-file transfer. A cached seek can also become cold when replacing the decoder discards its compressed bytes. [iOS and PWA traces](experiments/ios-playback/Evidence/phase5/BUFFERING.md)
- For a recent incident on a paired iPhone, the device's unified log can join OnePlay’s range timings and frame underruns to CFNetwork task errors. If iOS has discarded the app’s info messages, CFNetwork task starts and summaries may still be available in a historical USB log archive. Join by timestamp and account for a single response that crosses Power Profiler sample boundaries. Use a short time window, keep the archive private, and extract only sanitized measurements. [Cellular to Wi-Fi handoff](music/ai/AUDIO-FETCHING.md#luphone13-cellular-to-wi-fi-handoff-build-21)
- An MP3 time-to-byte estimate can size the network range while Core Audio still selects the actual sample. Test uneven VBR and compare with the same seek on local bytes. Test an evicted header separately from a normal scrub after playback has started. [Cellular seek measurements](music/ai/AUDIO-FETCHING.md#build-21-cellular-seeks-and-earlier-successor-lookup)

- **Check both sides of a recorded audio join independently.** A queue transition callback can arrive on time while the output has a gap. Align waveforms on both sides against an independent edit on the same route. Periodic fades need an onset or a level check to disambiguate repeated cycles.

- **Reset media element state before async track switches to prevent stale event races.**
- **Drive play/pause UI from media events, not optimistic click updates.**
- Skip unreadable recordings during playback. A network interruption is a separate failure and leaves the current track selected.
- **Scrubbing should preserve prior play/pause intent.**
- HTML audio can queue `timeupdate` and `pause` before `ended`, with `paused` already true. Leave an EOF deadline for the terminal policy to consume. Clear it on every terminal path so replay gets a fresh interval.
- **On iOS, ended-to-next transitions must avoid async gaps where possible.** Sync-ready next URLs reduce background suspension risk.
- **Sync-first async wrappers are useful when handlers must branch on immediate availability.**
- **Wrap MediaSession action registration in per-action try/catch for partial platform support.**
- **Treat OS `play` actions as play-only; avoid toggle semantics.**
- **Clamp and guard `setPositionState` inputs; platform implementations can throw on edge values.**

- On a real tagged MP3, `kAudioFilePropertyAlbumArtwork` returned an unsupported-property error. Core Audio’s `kAudioFormatProperty_ID3TagToDictionary` exposed the front and back pictures from the same bytes. The native artwork test keeps this distinction covered with a 326-byte ID3 fixture.
- A signed test host with a separate bundle ID gets its own Home Screen icon and private data. Give it a distinct display name, such as “OnePlay Music Tests”. After the device run, remove the disposable test host by its exact bundle ID and verify the production app still appears in the device inventory.
- A simulated audio session can publish metadata to the media daemon while SpringBoard shows no Lock Screen controls. We also played a four-second voice prompt in a separate simulator process and the other player kept advancing. Exercise the native decision logic with fixtures and use a physical device for cross-app arbitration, disconnects, and audible route handoffs. [Apple's simulator limitations](https://developer.apple.com/library/archive/documentation/Audio/Conceptual/AudioSessionProgrammingGuide/OptimizingForDeviceHardware/OptimizingForDeviceHardware.html)

## TypeScript and testability

- **Avoid TDZ traps with synchronous builder callbacks.** Pass constructed objects into callbacks after initialization.
- **Derive flags from existing data instead of threading redundant booleans through call chains.**
- **Write optional-chain conditions in forms TypeScript can narrow correctly.**
- **Test async engines with state-change callbacks, not arbitrary sleeps.**
- **Preserve arithmetic order when rounding selects between discrete outcomes.** An algebraically equivalent conversion can move an exact half-turn across a floating-point rounding boundary and reverse a wheel seek. Test the actual pointer coordinates and resulting media position.
- **DI test stubs for expected side effects should sink calls, not throw.**
- **Test-only dependency/global overrides must be explicitly named and idempotent.**
- **If test state is user-dependent, add deterministic data hooks instead of assuming empty real accounts.**

## Testing and Playwright practice

- WebKit’s JavaScript `.click()` can activate an invisible button. A test that bypasses library startup must reveal the tree and footer as startup would. Check the button’s center with `document.elementFromPoint` and inspect the device screenshot. The first [mode cycle test](music/ios/Tests/AccountTests.swift#L1566) passed against a blank blue screen.

- **Match validation to the change.** Pick the smallest set of checks expected to catch its regressions. For build metadata, inspect the produced artifacts and check the displayed value if it changed. Broaden the run when the change affects shared behavior or a focused check gives a concrete reason.
- **Reproduce the user's starting state.** For a refresh bug on a returning device, seed the old response and index, then use the same Refresh button. A fresh sign-in exercises first-time indexing and can hide the failure.
- **Avoid `networkidle` for apps with continuous background traffic.** Use structural readiness checks/log polling instead.
- **Start broad runs with a short, bounded probe when broad coverage is warranted.** Early failure clustering saves long waits.
- **Inspect test logs incrementally during long runs.** Don't wait for full completion to discover systemic failures.
- **Isolate destructive auth/token tests in throwaway browser profiles.** Shared profiles should stay usable for manual workflows.
- **Neutralize service-worker interference in integration harnesses.** Unregister/stub as needed to avoid stale shell or reload side effects.
- **Budget explicit waits for real production startup work.** Token refresh and first render can require deterministic grace time.
- When a UI state can repeat, wait for the event or revision that produced it. An already compact drawer can satisfy a check before WebKit paints the next stop. Reopening in that gap leaves the later stop free to close it and suspend Debug updates.

- On a USB-connected iPhone, the status-bar setting alone does not establish which route carried a test download. Record URLSession transaction metrics per request, including the cellular flag, across the whole run. A native PCM tap can measure joins under lock without requiring the listener to time a screen recording. See the [M17 device measurements](music/ai/PLAN-M17-ios.md#gate-2-measurements-on-luphone13-2026-11-24).

- Before interpreting an iPhone Power Profiler capture, check the charging and display lanes and the app’s per-interface byte counts. Instruments reports zero system power while charging. Compare battery drain over discharging intervals with the display off, and verify the streaming route from transaction metrics. [Apple’s Power Profiler documentation](https://developer.apple.com/documentation/xcode/measuring-your-app-s-power-use-with-power-profiler)

- When a seek sounds prompt but its spinner lingers, measure the first scheduled PCM and the visible ready transition separately. A one-second position poll can leave a finished seek looking stalled for almost a second. [Native drawer behavior and simulator measurements](music/ai/AUDIO-FETCHING.md)

# M25 · Indexing across screen lock

## Problem

On December 17, 2026, LuPhone13 running build 424 found a changed Listen Again Radio share. The primary library finished updating. Settings later showed “Last updated … ✓” while the phone and OneDrive still held February's share root with 40,975 tracks. The live folder contained 33,654 MP3s across 3,858 folders including the root. Its ID was unchanged. The listener expected the app to recover without having to keep the screen awake.

The device log shows three OnePlay requests with HTTP 200 headers followed by screen lock, suspension and a network timeout on resume. The JS indexer reported a timeout at each wake. Times below are Pacific. The system log redacts URLs. These observations establish overlap with suspension, without identifying a particular failing folder or proving every timeout is due to lock.

| Lock | Wake and share timeout |
| --- | --- |
| 21:45:19 | 22:34:49 |
| 22:37:31 | 22:51:01 |
| 22:54:13 | 22:57:30 |

At 23:02:50 the primary check updated the global timestamp. A successful share metadata probe established access, but the rebuild was paused after two timeouts. No share commit occurred. The 540 newly written subtree caches matched the live data. An uninterrupted local replay used 551 Graph batches with the captured cache and 647 without it. Restarting from the root after every lock can repeatedly spend the user's whole awake interval revisiting earlier folders.

The original captures, checksums, system timeline and replay live in the private, ignored repository tmp directory. Keep account identifiers and share links out of source and diagnostics.

## Design and implementation plan

1. Keep the existing index work queue alive. Treat a timeout or transport failure as inconclusive when that particular batch started hidden or crossed a hide. Observe document visibility in both the browser and the bundled app. Accept successful batches normally, even in a background tab. An earlier hide outside this batch gives no extra retries.
2. Wait until visible, then redispatch the same requests with a new 45-second deadline. A wake can precede or follow the rejection. Require a new interruption for another such retry. Keep progress and queued work, and distribute responses exactly once. Log recovery without URLs. Cover native and browser transport failures, including interrupted body reads. Preserve explicit cancellation, definitive HTTP errors, throttling/backoff, invalid data handling and ordinary bounded retries. A disconnect or sign-out must release any visibility wait, drain an already dispatched cache PUT and prevent further writes. Keep existing schema, paths, size checks and cache encoding. A killed document uses the existing cold-start cache.
3. Use the coordinator's existing per-pull set of verified or committed folders. Advance the global timestamp and award the tick only after a complete check of the primary library and all connected shares. A skipped, denied, failed or pending source cannot earn success. Preserve the older timestamp as history without a tick until verified, including on an offline launch. Keep recovery and all cached playback, browsing, pins and favorites available.
4. In Settings keep “Checking for updates…” during probes, “Updating Listen Again Radio…” before progress and “Listen Again Radio: 42% …” during work. Keep progress through an interrupted batch. An idle cached timeout shows “Listen Again Radio update pending” and leaves Refresh now available. Keep the existing error and reconnect actions for genuine problems. On a first index stay on the existing indexing screen through interruption. No new prompt, blocking state or manual recovery step. The tree stays usable with the last committed index.

## Verification plan

- Exercise both orderings of wake and failure, success across lock, repeated lock, cancellation, genuine visible failure and the existing throttle and write boundaries. Prove that a failed later batch does not repeat the root.
- Use isolated mobile browser fixtures for primary and share status, the first progress gap, retries, stale or skipped shares and the final tick. Verify the previous timestamp survives a partial refresh.
- Replay the captured folder metadata with injected interruptions and compare the resulting tree with an uninterrupted build. Use fixtures to avoid changing the listener's live sources. Check TypeScript and the signed bundle. Review the implementation, deploy the web app and check the affected production interactions. Install and verify the matching phone build. Distinguish simulated interruption from an observed physical lock in the results.

## Plan review

The KISS reviewer recommended tracking interruption only during an exchange, keeping server backoff separate, and testing a mixed read/write batch and a failed shares-list read. The UX reviewer requested continuous busy state through handoffs, positive verification of share membership, and the existing offline and reconnect paths if the network remains unavailable after wake. Both supported automatic in-place recovery. The implementation follows those constraints.

## Implementation and review

The OneDrive provider passes the document's visibility into the shared builder. Each batch observes only its own exchange, including the body. The two Graph transports report network loss and request timeouts with synthetic responses. A broken stream has a distinct error type so malformed JSON keeps its normal failure path. A replay gets a fresh deadline. It reuses the pending requests and queue, including any idempotent cache PUTs. A document that remains hidden can finish healthy exchanges.

Settings uses the coordinator's verified folders and a successful shares-list read. It shows pending sources alongside the historical timestamp after cached timeouts. A fresh primary check cannot hide a paused share. Cached indexing retains its existing ten-second retry and pause policy for ordinary timeouts.

- In the first implementation review, both specialists raised the case of a response stream abort without caller cancellation. The builder now distinguishes this from an explicit disconnect. The UX review also identified a delayed favorites body that could leave finished indexing looking busy. The coordinator publishes index completion independently and retains a manual refresh requested while favorites finish.
- In the second review both reviewers found that reopening Settings during that queued refresh could briefly restore the previous tick. The coordinator now owns that busy state too. The regression test closes and reopens Settings while the favorites response is held.
- The KISS and UX reviewers checked the final change and found no remaining blockers.

## Test results · December 17, 2026

- TypeScript and all 195 unit tests passed. Coverage includes interrupted mixed GET and PUT batches, success while hidden, both event orders, abort and disconnect, genuine timeouts, throttling, lock during backoff and invalid data.
- All 41 local startup scenarios passed in Chromium. The affected Settings tests passed again after the final queued refresh change. Three focused cases passed in Chromium and WebKit locally and against production using isolated, simulated Graph responses. They cover first-index recovery, a stale share after the two-timeout pause, reopening Settings during the final write and during a queued refresh, failed share membership and ordinary retry limits.
- A local metadata replay using the captured partial cache produced identical JSON trees with 33,654 tracks. The uninterrupted run sent 551 batches. Four injected interruptions required 555 sends, including a retry of the final root write. The replay discarded all cloud writes. It tests queue preservation, not OneDrive's acceptance of any specific upload.
- Web build 425 was deployed. The live service worker, entrypoint and affected modules matched the local artifacts. The signed iOS Release passed code signature verification, matched the web modules and was installed on LuPhone13. Device inventory confirmed build 425. The original lock evidence came from the phone on build 424. The new tests simulated interruptions, without a physical lock/wake run of build 425.

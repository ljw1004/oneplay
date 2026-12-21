# ARCHITECTURE

- Typescript, without webpack. The `index.html` contains all HTML and CSS. Code is in `src/index.ts` plus other typescript files.
- Minimal dependencies, framework-free.
- Manual MS Graph auth using PKCE and similar `authFetch`
- The app lets you explore music folders and files in a hierarchical view. It has multiple roots, one for each favorite/playlist, plus one for each OneDrive account you've connected to.
- For speed, it uses an index of each OneDrive account. The index is built locally, stored on the server, but also stored locally in IndexedDB. But you can view a folder even when the index for that folder isn't yet available.

All HTML and CSS live in `index.html`;
all logic lives in TypeScript modules compiled to `dist/`.

## Layers

The code falls into five layers:

1. **Entry / orchestration** — `src/index.ts`, `src/index-startup.ts`, `src/index-sync.ts`: composition root, recoverable startup status, and sync scheduling/orchestration.
2. **Domain modules** — `src/auth.ts`, `src/indexer.ts`, `src/favorites.ts`, `src/downloads.ts`, `src/tracks.ts`: testable logic with injected deps, no DOM access.
3. **UI components** — `src/tree.ts`, `src/playback.ts`, `src/playback-ui.ts`, `src/select.ts`, `src/modal.ts`: own DOM subtrees/primitives and expose callbacks for wiring.
4. **Persistence primitives** — `src/db.ts` (IndexedDB), localStorage, OneDrive App folder.
5. **Observability** — `src/logger.ts`, `src/logger-web.ts`.

The boundary rule: UI components do not own network concerns. Network and
persistence live in domain modules or are orchestrated by `src/index.ts`.


### Bundled iOS library

The Xcode target under `ios/` compiles the same TypeScript and serves the selected shell files at `oneplay://app/music/index.html`. Each main document gets one WKWebView and one bridge. A reload or WebKit process exit cancels its library requests and releases unread response files. The native account and player live outside the view. The hosted PWA keeps its service worker, browser PKCE client and HTML audio player.

Swift pairs an MSAL home account with its Graph drive ID. Startup reads that pairing locally, and the page can render the corresponding IndexedDB index before sync. Swift owns account verification, access-token renewal and network evidence. The page receives Graph responses through `native-library.ts`. Large bodies stay in a temporary file while the page acknowledges 256 KiB chunks. The batch indexer's content follow uses the transport that received the redirect.

In the bundled app, tapping Test oauth expiry in Settings > Debug simulates MSAL requiring interaction. The native account rejects silent acquisition until interactive reconnect verifies the same drive, or the app process ends. The simulation preserves Keychain credentials and cached library data.

Swift keeps up to 200 native auth and recovery diagnostics for Settings > Debug > Logs, separately from the 300 JavaScript entries. Each page pulls after its last rendered ID and replays the visible window at opening. Sign-out drains playback and clears the native logs and WebKit store. App startup removes temporary playback journal files left by earlier builds.

Both logs show local time to the millisecond. Swift records scene background and foreground callbacks. The personal library logs when the document hides and resumes. Neither observation proves a screen lock or process suspension. Index interruptions and deadlines report wall time since the current batch deadline was issued. Suspension can outlast that interval while the timeout signal is still pending. A separate dispatch entry confirms when a wake retry actually begins.

Sign-out records cleanup and the device theme before it yields. Startup completes pending cleanup before loading a page. The marker survives until playback, temporary files, the account's WebKit data and private Keychain credentials have been cleared. Indexed MP3 playback uses the signed target's range decoder. The Debug build provides listening checks from the currently playing OneDrive album.

The bundled library walks the selected physical folder or nested favorite in display order. Each track has a stable occurrence key and its current row path. Swift owns canonical order, shuffle passes, the audible occurrence, the prepared successor and the sleep deadline. Snapshots describe the audible track and never send the queue back with a position update. A web view can disappear while the native player advances. Its replacement samples the live session before painting the drawer. The hosted PWA keeps its audio element and uses the same controls.

The iOS player uses a nonmixable playback session with spoken-audio mode for every recording, including music, and long-form routing for AirPlay and Bluetooth output. Swift takes audio focus when PCM is ready. System transport keys act on the audible occurrence. iOS receives the cleaned track title, album and a position/rate pair on playback changes while WebKit can be suspended. Control Center and the Lock Screen receive the audible recording’s embedded front cover or the OnePlay app icon. The artwork worker reads the pinned MP3 or its versioned streaming prefix without starting a transfer. Output selection is available through Control Center.

A system interruption parks the decoder at its last observed render position, retaining its occurrence, successor and media admission. Automatic resume requires an iOS recommendation, the same interrupted occurrence, and a live sleep deadline if Timer is armed. Cycling modes or changing Settings during the interruption cannot extend the original permission to resume. A subsequent Pause, an output disconnect or a media-services reset withdraws that permission. Graph replacements preserve the render position and leave a paused session parked.

A native session assigns a slot to each occurrence. Each render anchor carries the pass and the specific play of that occurrence. A mode or timer edit preserves the current decoder, graph and position. One serial worker prepares the next recording independently of the current decoder. A manual Next can be prepared even when automatic advance is disabled. A changed target invalidates the old preparation by identity, including if the same file is selected again.

[PCMOutput](../ios/App/PCMOutput.swift) feeds one AVAudioSourceNode from a fixed stereo buffer. It keeps the outgoing tail intact. Edits and the renderer compete to update the same versioned schedule. The renderer claims an incoming prefix before using its first nonzero contribution, including during an overlap of up to 88 frames. That claim determines the item for commands, snapshots and checkpoints immediately. Only consumed media advances the clock. An automatic wait at the end can still be redirected. A committed stop is final even while the device drains its output. [Mode changes and measurements](PLAN-M27-modes.md#implementation-and-evidence)

A queue edit blocks handoff until the complete revision is available. If the track ends in the meantime, only continued play intent, an unexpired timer and an eligible automatic successor can advance it on commit. Pause, output disconnection and expiry withdraw that permission. If the current row disappears, its old pass determines the first surviving neighbor. A confirmed revoked source stops immediately. Large queues cross WebKit in groups of up to 512 entries and commit together. [Phase 5 plan](PLAN-M17-ios.md) · [Playback measurements](../../experiments/ios-playback/Evidence/phase5/BUFFERING.md)

Swift saves the live queue and each private favorite in Application Support under the MSAL home-account and Graph drive pairing. The structural file holds the catalog, canonical order, current pass, held-song neighbors, chosen Shuffle boundary, mode, timer setting and a complete restart point. A serial writer atomically replaces it. Five-second position checkpoints identify the structural generation, occurrence and slot. An unreadable or mismatched checkpoint falls back to the structural point. Source access survives a restart. Sign-out drains the writer before removing the account files.

A fresh app process restores paused. Its decoder waits for Play before activating audio or requesting media. A replacement web view reads the existing player. Folder Play matches a private bookmark by occurrence key in the newly selected queue, including after a row moves. A track tap starts that occurrence at zero, and folder Play in Shuffle draws a fresh pass. TypeScript supplies the outer favorite’s optional starting mode independently of its private bookmark, and migrates old bundled localStorage and IndexedDB positions through a complete cached library projection. New native positions are written only by Swift.

Swift persists source access and its revision together under the account pairing. A WebKit document proposes a change against the revision it read. A verified share probe can allow or deny that source, and an explicit disconnect withdraws it locally. The account and document identity qualify pending requests. A retired account proof or an older probe cannot change access after a newer decision. The player checks access on queue commit and on cold restore.

Native playback owns one account-scoped URLSession and a 40 MB in-memory compressed-byte pool. Decoder replacement retains versioned blocks, and sign-out replaces the pool. The live network path governs forward range size. During metered playback the reader aims 45 seconds past decoded PCM in the current track, with a 2 MiB read-ahead cap per request. During a metered scrub, the first cache miss can stream through Core Audio’s estimated target plus the normal 256 KiB window. The immediate successor’s URL is resolved when the current track begins. With three seconds of current PCM queued, the successor worker can request a 256 KiB opening and a decoder tail probe on either route. Manual-only modes prepare the same Next target while retaining their stop-at-end behavior. On unmetered Wi-Fi the rolling 6 MB window spans the current track and its immediate successor. Missing blocks before the playhead do not gate successor preparation. The account reuses recent signed URLs across seeks, selections and natural joins. A missing range uses that URL directly, and a CDN rejection triggers renewal on demand. Playback transitions and command replies share one sequence number so delayed replies cannot repaint stale indicators. [Fetching algorithms and validation](AUDIO-FETCHING.md) · [Listener interaction review](INTERACTIONS.md)

### Offline recordings on iOS

The selection bar edits favorite and physical folder pins in the same favorites document. The bundled page sends their source-grouped track keys to Swift. A partial index, inaccessible share or reference awaiting healing preserves that owner's previous files. Swift stores owners under the native account pairing. The native manifest treats folder and favorite IDs alike. Changing pins can cause recordings to download again.

A pin edit is confirmed when its favorites document commits to IndexedDB. The page publishes the saved owners in the background. Swift uses their combined membership to schedule transfers and clean up unused files.

Swift schedules two pin transfers in a background URLSession. Each task has an account binding and a durable task ID. The file must match the Graph length before Swift records its expected length and version and stores it with the indexed filename suffix in the account’s backup-excluded Audio directory. A decoder can retain its open file through unpin, pause and seek. Sign-out closes admission before account cleanup. A partial download retries automatically with fresh OneDrive metadata. Only playback interprets the bytes as audio. An unreadable recording is skipped and its offline copy still counts toward the total. Transient failures retry with increasing delays. Returning to the app or regaining signed-in connectivity rechecks blocked recordings. On foreground return the page pulls missed inventory revisions. Normal completions update counts through reverse membership, without walking the library again. [Native downloader](../ios/App/OfflinePins.swift) · [Shared UI projection](../src/native-pins.ts)

### Demo library

OnePlay admits a chooser, Demo, or a personal library at document opening. The two library profiles share tree, search, player, favorite and pin behavior. Demo is a public `demo` root and supplies no Graph grant or remote app documents. Its flat GitHub Pages manifest contains a media commit, relative MP3 paths, byte lengths and Git blob IDs. Each raw URL uses the manifest commit. An escaped path and blob ID identify cached bytes across publications. A track replacement at the same path gets a new byte key while favorite healing can keep the reference.

The browser keeps Demo library state in a distinct IndexedDB database and localStorage namespace. The signed app uses a distinct WebKit data store and a native `DemoPlayback` root. Explicit sign-out from either workspace returns to the provider chooser. Demo saves its playback position and retains its stores. OneDrive clears its local credentials and personal stores. Browser sign-out stays within the app. Swift binds one player and one pin worker to the admitted workspace. Its committed Demo catalog survives WebKit replacement, supplies native media lookups, and can recover pins on a background session wake. A verified personal pairing commits a switch even if the page that requested it is gone. The chooser may stage a Demo catalog before admitting the playback workspace. [M22 demo plan](PLAN-M22-demo.md)

## Module map

- **index.html** — All HTML + CSS. Single `<script type="module">` loads `dist/index.js`. DOM elements: `#status`, `#tree-container` (`#breadcrumbs`, `#children`), `#settings-container`, `#player` (audio), `#footer`, `#action-bar`, `#select-cancel`, `#log-panel`.
- **src/index.ts** — Composition root orchestrator. Wires modules together, manages view/offline projection.
  - **src/index-startup.ts** — Owns opening, visible-wait retry, indexing, sign-in and failure rendering.
  - **src/index-sync.ts** — Sync orchestrator. Owns pull single-flight, periodic/online scheduling, account/share probe/index refresh, and settings sync status projection.
- **src/auth.ts** — OAuth2 PKCE against Microsoft Entra. The browser fetch wrapper owns authenticated requests, token renewal, and network evidence.
- **src/provider.ts** — Shared `Result<T, E>` and browser document and media contracts. Only a confirmed document miss returns success with null. Downloads succeed with complete Blobs. Decisions consume typed outcomes. Diagnostics are opaque. Swift uses Result and resolves admission replies for sign-in, demo opening and queue start with the same tagged shape. [M26](PLAN-M26-results.md)
- **src/onedrive-provider.ts** — OneDrive adapter for app-folder documents, share redemption, catalog probes, index construction, and browser media. `index.ts` binds the browser or native Graph transport to it. The native share proof stays with its original response.
- **src/indexer.ts** — Builds the music index by walking OneDrive via batched Graph API. Per-folder cache files on OneDrive enable incremental re-indexing by folder path.
- **src/db.ts** — Key-value wrapper around IndexedDB. Two stores: "data" (index and favorites cache) and "audio" (offline audio blobs).
- **src/tree.ts** — Renders the hierarchical folder/file view with breadcrumb navigation. The only module that touches `#breadcrumbs` and `#children` DOM elements.
- **src/playback.ts** — Playback orchestrator. Owns playback state machine and audio element side effects.
  - **src/playback-engine.ts** — Pure functional-style helpers for playback policy/cache. Includes selection/timer/media helpers plus download URL cache and near-end prefetch state machine.
  - **src/playback-ui.ts** — Footer/expansion UI component. Owns the footer DOM, pointer capture and drag preview. The player samples the media clock on expansion and gives each drag a seek callback bound to the play counter and source at press. A track change discards the preview on movement and invalidates release even if the pointer stayed still.
- **src/favorites.ts** — Data model for shortcuts (☆) and playlists (♫). Handles persistence to IndexedDB + OneDrive, healing broken references, cycle detection.
- **src/tracks.ts** — Track list computation. Traverses the index tree (physical) or favorites graph (logical) to produce ordered lists of track paths. Used by both playback and downloads.
- **src/select.ts** — Select mode state machine/orchestrator. Owns selection mode transitions and action-bar flow.
  - **src/select-dialogs.ts** — Select dialog/domain helpers. Resolves selected paths into playlist member refs and related select-dialog data transforms.
  - **src/modal.ts** — Shared modal primitives. Reusable modal/dropdown/input helpers consumed by select/settings UIs.
- **src/settings.ts** — Settings builds controls on open and updates the OneDrive status in place. It shows Theme, timer duration, shared folders, OneDrive refresh and account actions, then Debug. Settings and the provider chooser share the Privacy and Support links. The service worker lets these standalone pages load from the network under `/oneplay/music/`, and the bundled app opens them in the system browser.
- **src/downloads.ts** — Background download engine for offline audio. Manages a queue of `driveId:itemId` keys, two concurrent download slots, quota enforcement, and evidence-based connectivity tracking.
- **src/logger.ts** — Environment-agnostic `log`/`logError`/`logCatch`. Swappable impl.
- **src/logger-web.ts** — Browser quad-write impl (console, window array, DOM panel, localStorage). Initialized by `src/index.ts` at startup.
- **sw.js** — Service worker (plain JavaScript, not TypeScript). Caches the app shell (HTML, JS, images) so the PWA launches offline from the iOS home screen. Cache-first for app shell assets; passthrough for API calls and audio URLs. Lives at the project root (not in `dist/`) because SW scope is determined by its URL path.


## Key abstractions

Three types form the "language" of the app — every module speaks them:

- **`FolderPath`** (`readonly string[]`) — the universal navigation identifier.
  Every path starts with `["OnePlay Music", rootKey, ...]`. Root keys are the
  OneDrive `driveId`, `share:{shareId}`, `demo`, or `fav:{uuid}`. Deeper segments
  are folder and file names, with synthetic `m:N` segments for playlist members.
  Tree navigation, playback, selection, and state persistence all use this type.

- **`RootsMap`** (`Map<string, Root>`) — the app's "mounted filesystem". Each
  `Root` is a tagged union dispatched on `type: 'onedrive' | 'share' | 'demo' | 'shortcut' | 'playlist'`.
  Code dispatches on the discriminant, never on string-prefix parsing of keys.

- **`MusicData` / `MusicFolder` / `MusicFile`** — the cached index model.
  `MusicFolder` is recursive with `{ id, children: { [name]: MusicFolder | MusicFile } }`.
  `MusicFile` is a leaf with `{ id }`. The index owns helpers like
  `walkFolder(root, segments)` and `sortedFolderChildren(folder)` for safe
  traversal and canonical display order.


## Startup sequence

`index.html` loads `dist/index.js` and calls `onBodyLoad()` on DOMContentLoaded.

1. **`initWebLogger()`** — Install browser logging.
2. **Schedule service worker registration** — The hosted shell schedules registration before any startup branch so a signed-out visit can install it for offline use. `SW_DEBUG` mode auto-reloads on SW update.
3. **Admit the workspace** — Use native pairing or Demo selection in the bundle. In the browser, finish any Entra callback before choosing the personal library, Demo or the chooser.
4. **Restore workspace state** — Read the active library's view, scroll and playback keys synchronously. The chooser offers both options. Demo loads its local catalog before revalidating in the background.
5. **Load personal favorites, shares and indexes** — Read cached OneDrive state. A confirmed primary index miss permits first indexing. A rejected read keeps pulls closed and offers document retry.
6. **`showTree()`** — Both workspaces wire the tree and playback. `wireFavoritesUi()` attaches favorites and creates Select and download controls once per document.
7. **`restorePlaybackState()`** — The browser restores its saved playback position. The bundled page paints the native player's current snapshot.
8. **`requestPullFromOneDrive()`** — The personal workspace can refresh after installing a local tree or confirming a cache miss. The coordinator syncs intents, checks indexes, heals confirmed references and updates offline state. Definite offline evidence skips the startup pull.

The key design split is `ensureFavorites()` (data module, no tree dependency)
vs `wireFavoritesUi()` (wires to tree, creates select + downloads). This
ensures the favorites module exists before any network pull, fixing the
sign-out → sign-back-in path where `pullFavoritesFromOneDrive` was previously
skipped because favorites hadn't been created yet.

A cached tree becomes usable before the OneDrive pull. It keeps its layout
during synchronous setup so breadcrumb measurement and scroll restoration work.
The page connects native playback after the first tree and its controls are
ready. The native footer then takes its position from the live player. A partial
first installation closes pull admission and keeps queue updates out of Swift.
Document retry restores the tree. If the footer changes the viewport before the
first saved scroll offset fits, its redraw can complete the restore while the
listener leaves that offset alone.

## Module communication

Modules are created as singletons by `src/index.ts` using factory functions
(`createTree`, `createPlayback`, `createFavorites`, `createSelect`,
`createDownloads`). Each factory returns an interface with getters, setters, and
callback slots that `src/index.ts` wires together. No module imports another
module's singleton. Instead, `src/index.ts` passes references and wires callbacks:

- **tree → playback**
  - `tree.onTrackClick` calls `playback.playTrack()`
  - `tree.onPlayClick` calls `playback.playFolder()`
- **playback → tree**
  - `playback.onPlaybackChange` calls `tree.setPlaybackInfo()` so the tree shows chevrons/spinners
- **favorites → everyone**
  - `favorites.onChange` triggers tree re-render, playback context update, select roots update, and offline state recomputation
- **downloads → tree/select**
  - `downloads.onStateChange` updates offline icons on tree rows and refreshes the offline modal if open
- **select → favorites**
  - select calls `favorites.add()`, `.remove()`, `.addMembers()`, `.rename()`, etc. to mutate data
- **playback → downloads**
  - playback calls `downloads.getOfflineBlob()` to check the local cache before streaming from OneDrive

## Data flow: index

The music index is a tree of `MusicFolder` and `MusicFile` nodes rooted at the
user's OneDrive Music folder.

- MusicData { size, folder: MusicFolder, count }
  - MusicFolder { id, children: { [name]: MusicFolder | MusicFile } }
    - MusicFile { id }

The primary and shared-root probes request fresh metadata with `cache: 'no-store'`.
Build 251's schema 1 uses a root `index.json` in each cache namespace. A subfolder's
filename joins its path segments with underscores, so `A/B` and `A_B` both map to
`A_B.json` by design. Reuse uses the schema version and recursive byte count.
OneDrive can take several minutes to propagate that size to ancestors.

In a OneDrive Personal test on 2026-11-24, Graph still reported the old Music
total 2m 31s after creating `Music/Pop/Queen/alpha.mp3`. The saved Queen index
contained the file by 3m 34s and the full Music index by 3m 40s. These
end-to-end timings include polling and rebuilding. The exact propagation time
and its upper bound are unknown.

The coordinator owns probe order, the decision to rebuild, progress, local snapshot commit, and publication for healing. The OneDrive adapter invokes the existing builder with authenticated Graph batches and the originating host's credential-free content follow. It derives the existing per-folder cache namespace from the share ID and keeps these caches separate from the app document store.

The index is stored in three places:
1. **IndexedDB** (`index:{driveId}`) — for instant offline startup.
2. **OneDrive App folder** — per-folder cache files for incremental re-indexing.
3. **RAM** — the live `MusicData` object passed to tree and playback.


## Data flow: favorites

Two types of favorites:
- **Shortcut** (☆): a reference to a OneDrive folder (by `driveId` + `path` +
  `id`). Cannot be renamed or have members added.
- **Playlist** (♫): an ordered list of `PlaylistMember` entries, each either an
  `ItemRef` (OneDrive folder/file) or a `FavRef` (reference to another
  favorite).

Favorites are stored in three places:
1. **IndexedDB** (`favorites`) — local cache, instant load.
2. **OneDrive App folder** (`favorites.json`) — durable cloud backup.
3. **RAM** — the live `FavoritesData` object.

Mutations always write locally first (IndexedDB + onChange callback for
immediate UI update), then fire-and-forget an upload to OneDrive via a
dirty-flag coalescing pump (rapid mutations collapse to one upload).

Physical folder pins live beside favorites in the same document. Their source root, share connection UUID and path segments identify coverage. A parent pin replaces its descendants. Disconnecting a share clears that connection's intent locally before remote cache cleanup. An older remote document leaves local edits in place until a subsequent save uploads them.

### Synthetic path segments

Playlist members are addressed by synthetic segments like `m:0`, `m:1` in the
path. These are internal identifiers that must never leak to the UI. The
`resolvePathSegmentName()` function centralizes the translation from `m:N` to a
human-readable name (the member's folder/file name or referenced favorite's
name). All code that displays a path segment to the user calls this function.

### Healing

An ItemRef can be rewritten or removed only after sync confirms its own root's
current, complete index or the user explicitly disconnects that root. An old
visible cache or an inaccessible share cannot establish that a track was deleted.

When the index is refreshed, favorites are healed:
1. ItemRefs are matched first by path (prefer stable location), then by
   OneDrive item ID (handles renames).
2. FavRefs pointing to deleted favorites are removed.
3. Two-pass algorithm: first compute surviving IDs, then rebuild the list (so
   forward references aren't incorrectly removed).


## Data flow: playback

Playback has several key concepts:

- **Playback folder**: the folder whose recursive descendants form the track
  list. Set by clicking ▷ on a folder or clicking a track (which sets its
  parent as the playback folder).
- **Queue entries** carry a stable occurrence key, a logical path for the tree, the source root, physical drive/item IDs, title and album. The shared library walk distinguishes two playlist routes to the same recording.
- **Playback modes** are One, All, Repeat, Shuffle and Timer. Each player owns its current pass, the audible occurrence and the natural-end policy. A folder or song starts in its outer favorite’s last explicitly selected mode, falling back to the live mode. A fresh session starts in All. Queue revisions and the private bookmark setting preserve the live mode.
- **Remember my spot** saves the outgoing position for each private favorite. Folder Play resumes a surviving occurrence, an explicit track tap starts at zero, and Shuffle starts a fresh pass.

### Playlist edits

Each player matches the audible occurrence against the revised queue by key. A surviving recording keeps its media position as its row moves. A removed recording retains its title and playback controls while its tree indicator disappears. Previous and Next search its former neighbors for a surviving playable occurrence. A structural edit fences advancement until the replacement queue is ready. Revoking access to the audible source stops it immediately.

A row-only change preserves the browser's shuffle order and updates the paths in that order. A membership change starts a new permutation with the surviving current occurrence first. Leaving Shuffle restores canonical order.

### Race prevention

An `asyncCounter` is incremented on every `playNext()` call. After the async
URL fetch, the counter is checked; stale fetches are discarded. Before the
fetch, the audio element is reset (`pause(); removeAttribute('src'); load()`)
to prevent events from the previous track.


## Data flow: downloads

Both players use the same time-sliced projection of offline favorites and explicit folder pins. Unmarked folders and favorites are counted only while their offline dialog is open. A partially marked folder’s dialog shows the number of explicitly marked descendants and their unique downloaded recordings. Each owner has a deduplicated set of physical track keys. An inventory delta updates counts for the owners of that track. Rows and dialogs read these counts. A physical folder arrow shows coverage from physical pins alone. An ancestor’s dotted arrow completes when its pinned descendants finish. The breadcrumb trail shows only its rightmost offline arrow. A deeper solid or dotted arrow suppresses earlier dots.

- **Browser retention.** Both folder pins and unpaused offline favorites contribute active keys. Paused owners also contribute retained keys. The downloader shares its local file-size map with playback and the folder dialog. It fetches missing active keys and deletes unowned blobs in one IndexedDB transaction when the retained set is nonempty and all surviving owners resolve against the local library. Storage reconciliation follows the local pin save in the background. An empty retained set preserves the existing browser cache.
- Until the favorites document is available, the browser reads its audio inventory without starting downloads or deleting files. Playback and Search use the inventory with current connectivity evidence.
- **Evidence state machine**: tracks connectivity as `no-evidence`,
  `evidence:signed-in`, `evidence:signed-out`, or `evidence:not-online`.
  Personal downloads pump with signed-in evidence. Demo can try a queued public recording on an uncertain route, subject to its transfer backoff. Error classification consults
  `navigator.onLine` (via `deps.isOnline()`) to choose between `no-evidence`
  and `not-online` on network failures.

  | Consumer | `no-evidence` | `signed-in` | `signed-out` | `not-online` |
  |---|---|---|---|---|
  | downloads pump | stopped | running | stopped | stopped |
  | download ↓ icon | static | animated | static | static |
  | non-cached tracks | normal | normal | grey, no-op | grey, no-op |
  | gear icon | normal | normal | ⚠ | normal |
  | recovery | wait | — | manual sign-in | auto: online event |
- **Generation counter**: bumped on every `abort()` / `recalculate()`. In-flight
  tasks check the counter before any state write. This prevents orphaned tasks
  from corrupting state (e.g., decrementing counters into negative).
- **Error classification**: 404 → remove from queue; 429/503 → push to back;
  timeout → transition to no-evidence; auth error → transition to signed-out.

The OneDrive adapter shares one metadata lookup between browser playback and downloads. Playback uses the returned expiry in its synchronous next-track cache. Download workers own queue policy and store complete blobs in IndexedDB's "audio" store. Playback checks that store via `getOfflineBlob()` before streaming. Swift continues using its account-owned media lookup for both native consumers.


## State persistence (M10)

Two storage layers serve different purposes:

- **localStorage** — Pre-render UI state. Read synchronously, so it's available before first render with no flash of wrong content.
  - `oneplay_music_view`, `oneplay_music_scroll`, `oneplay_music_playback`, `oneplay_music_time`, `oneplay_music_fav:{id}`
- **IndexedDB** — Cache of server data. Read asynchronously.
  - Music index, favorites, audio blobs
The browser writes the occurrence key and folder key with each global or private position. The five-second global checkpoint carries the playback generation, which also distinguishes repeated plays of one occurrence. Old numeric checkpoints apply only to path-only structural records. The browser resolves legacy localStorage and IndexedDB positions against its cached library. A moved key maps to the new row and a missing key discards its position. While an edit is pending, the global record can recover the removed recording and its former neighbors. Large neighbor lists are stored in the existing IndexedDB data store.

### Cold-start restore

On startup, the app reads persisted state and applies it visually without
loading audio. The audio element has no `src`. The first user tap triggers
`playNext()`, which fetches the URL and seeks to `restoredCurrentTime`. The
restored value is kept until the action fully succeeds (not consumed eagerly).

### Player drawer

The profile-scoped view record stores `{path, expanded, autoExpand}`. The shared
drawer owns both booleans and only manual open and close gestures change
`autoExpand`. A restored target uses the saved layout without a reveal. A
foreground Play uses the latest drawer action revision after the player admits
its target and publishes the playing marker. Navigation, compact-list browsing,
and a deliberate downward drag reaching the expanded drawer invalidate pending
openings. The tree owns the fade bounds. Passive touch samples detect a crossing
during the drag or project one at release. The original touch target owns those
events through a redraw of the same folder. Other list input leaves the open
drawer in place and supersedes a pending marker reveal. A confirmed natural stop
collapses it without invalidating an in-flight selection of another recording.

The native render lock records the latest natural stop and hands its ID to
the next run. Swift captures the session, target revision and stop ID at
Play admission. A delayed bridge reply opens the drawer only if the latest
painted snapshot still matches those values and is starting or playing. The
bridge identifies the session this document started, so a delayed first push
can distinguish foreground Play from resumed or migrated playback. The first
snapshot in each document establishes its stop baseline. Reattaching
WebKit leaves Swift's playback checkpoints and transport alone.


## Roots model

All top-level entries in the tree share a unified `RootsMap` (Map of string key
→ `Root` object). Root types are distinguished by a `type` discriminant:

- `'onedrive'` — a OneDrive account (key = driveId)
- `'share'` — a connected shared folder (key = `share:{shareId}`)
- `'demo'` — the public Demo library (key = `demo`)
- `'shortcut'` — a favorited folder (key = `fav:{uuid}`)
- `'playlist'` — a user-created playlist (key = `fav:{uuid}`)

Display order: favorites first (in creation order), then accounts (sorted by
key), then shares in connection order. When OneDrive or Demo is the sole root,
home keeps its app-root selection and displays that library's folder. Its child
paths and scroll offset still belong to that library. Display names come from the Root object at render time and are never
used as map keys.


## Select mode

A state machine governs three mutually exclusive UI states:

```
NORMAL  ⟷  SELECT  (long-press or right-click enters; Cancel exits)
NORMAL  ⟷  EXPANDED (swipe-up on footer enters; close button exits)
```

EXPANDED and SELECT are mutually exclusive: entering select mode collapses
expanded playback controls; while in select mode, expansion is blocked.

The body element gets a CSS class (`body.select-mode`) to toggle visibility of
the action bar vs. playback footer. This keeps the toggle atomic and CSS-driven.


## Key design patterns

### Factory + callback wiring

Every major module exports a `create*()` factory that returns an interface.
The orchestrator (`src/index.ts`) calls the factories and wires callbacks between
the returned interfaces. Modules never import each other's singletons. This
gives a clear dependency graph and makes unit testing straightforward (inject
mock deps via the factory).

### Offline-first

Every UI render path works from local data. Network operations run in the
background and update the UI reactively when they complete. Failures are
logged, never blocking. The user should always see something useful within
milliseconds of opening the app.

A service worker (`sw.js`) ensures the app shell (HTML, JS, images) is
available even when the network is completely unreachable — critical for
iOS home-screen PWAs, which cannot load without it. The SW uses cache-first
for shell assets and passthrough for all other requests (Graph API, audio
CDN). The deploy script stamps the build number into `CACHE_VERSION` in the
published service worker to trigger the update lifecycle.

### Context setter over parameter threading

When multiple functions need the same contextual data (favorites, roots,
accounts), a module-scoped `setContext()` call provides it rather than
threading extra parameters through every function. The setter must be called
after initialization and on every relevant change. This keeps call signatures
stable.

### Fire-and-forget with dirty-flag coalescing

When a fast local write (IndexedDB) and slow remote write (OneDrive) must both
happen on mutation: await the local write and fire onChange immediately, then
fire-and-forget the remote write via a dirty-flag pump. The pump serializes
uploads and coalesces rapid mutations. Functions that are truly fire-and-forget
return `void` (not `Promise<void>`) by wrapping their async body in an IIFE, so
callers cannot accidentally `await` them.

### Logical vs. physical paths

The track list and all path-based operations (chevron navigation, "is this
track in the current folder?") work with logical paths that route through
favorites. Physical resolution (driveId + itemId for fetching a URL from
OneDrive) happens only at play time. This means a track in a playlist is
identified by its position in the playlist, not by its OneDrive location.

### FLIP animation

Navigation transitions (clicking a folder, clicking a breadcrumb) use the FLIP
technique: snapshot element positions before DOM update, replace the DOM,
compute deltas, apply inverse transforms, then animate to final positions. This
gives spatial continuity during navigation.

### Evidence-based connectivity

The app instantiates the evidence model described in `LEARNINGS.md` with four
runtime states: `no-evidence`, `evidence:signed-in`, `evidence:signed-out`, and
`evidence:not-online`. Personal downloads require signed-in evidence, and periodic
pulls are suppressed in signed-out/not-online states.


## Key invariants

- **selectedPath always starts with "OnePlay Music"** and selectedPath[1] is a key in
  the roots map (or the path is reset to the deepest valid prefix).
- **playbackTrack === trackList[currentTrackIdx]** when both are defined.
- **Shortcuts always target folders**, never individual tracks. Enforced at
  add/load time.
- **Cycle detection uses DFS** through FavRef edges, with a visited set copied
  per sibling (DAG sharing is allowed; only ancestor cycles are blocked).
- **activeKeys ⊆ retainKeys** in the download engine (enforced in
  `setPinnedKeys`).
- **Generation counter checked before any state write** in download workers.
  Orphaned tasks skip all mutations.
- **render() is the sole DOM mutation point** for tree content. All state
  changes flow through it.
- **Play/pause button driven by audio events**, not set optimistically in click
  handlers. This prevents desync when `audio.play()` is rejected.
- **No auto-advance on errors.** Auto-advance on audio error causes cascading
  skips. Advance only on natural `ended` event.
- **Scroll listeners guarded against empty containers.** Programmatic
  `scrollTop` on an empty container fires a scroll event with value 0, which
  would corrupt saved scroll positions.


## Architectural don'ts

- **Don't add a global state container.** The code uses explicit module state + callbacks by design.
- **Don't let UI modules call Graph directly.** All fetch logic goes through `authFetch` or a domain module API.
- **Don't hold long-lived IndexedDB connections.** Keep per-call open/close (see `src/db.ts`).
- **Don't fire-and-forget promises from call sites.** If something must be backgrounded, the callee returns `void` and owns all error handling internally.


## App-specific contracts

### Auth and startup contracts

- Auto-redirect for refresh is guarded by startup-only one-shot, prior sign-in
  lineage, freshness/cooldown checks, current online state, no prior
  `interaction_required`, and no active audio playback.
- "Playback in progress" for redirect suppression means active audio output
  (`!audioEl.paused`), not merely restored playback metadata.
- `fetchAccountInfo` doubles as connectivity probe. 408, 429, 5xx and transport failures cannot establish a need for interactive sign-in.
- In `signed-out` evidence state, Settings presents reconnect (interactive
  auth), not sign-out.
- A grant rejection (400, 401 or 403) invalidates browser tokens and reports an account-wide 401. Other token-service failures cannot be interpreted as item responses. The account owns renewal. Each caller can abandon its own wait.
- Opening offers an optional **Try again** after 15 seconds of observed
  visibility. Hiding before the offer resets the interval. Progress or a
  concrete outcome ends the timer. A valid late result still renders.
  Explicit OneDrive connection from the chooser uses the indexing layout
  before progress is available. The native view displays it before presenting
  Microsoft and arms its timer after the sign-in reply confirms the paired store.
- A settled opening yields an installed tree, sign-in or a concrete failure.
  Try again uses document reload and the native bridge's existing retirement.
  Retrying a pending OAuth response can require a fresh sign-in after the
  one-use verifier was consumed.
- A confirmed missing Music folder or a completed first index with zero audio files closes pull admission when there is no installed library. The opening dialog's OK action runs ordinary local sign-out and returns to the provider chooser. The pull finishes independently of the dialog so sign-out can drain it. A 403 keeps retry available because the response can also mean denied access.
- An empty library offers retry when definitely offline. The browser can
  resume opening on an online event. An overlapping browser reconnect or
  native sign-in can queue a fresh pull when the old attempt settles. Browser
  reconnect restores a known sign-in action even while an independent response
  is pending. A native empty library uses explicit retry after reconnect.
  Cached browsing and playback stay available. The remaining browser evidence
  timing gaps are recorded in [M21 review findings](PLAN-M21-lock.md#execution-reviews).

### OneDrive/Graph indexing contracts

- Each folder gets one children listing with `$top=10000`. The indexer consumes that page. This per-folder limit is deliberate. [Original indexing decisions](PLAN-M3.md#learnings-from-example-code)
- Index requests bound their retry and backoff time. Whole-index rebuilds stop after three consecutive failures without batch progress or six attempts in all. A share disconnect waits for a dispatched cache write to settle before deleting the share cache.
- A failed batch exchange that started hidden or spanned a hide can have been interrupted by suspension. For transport errors and deadlines, keep the in-memory queue and repeat only those requests when visible. Cancellation still drains dispatched PUTs, server throttle backoff retains its limits and successful background work proceeds. Each new exchange needs its own interruption evidence. Real and synthetic 503s both count toward the three-exchange throttle limit. Both forms of 504 use ordinary build retries outside an interruption. An actual deadline ends a foreground attempt. Only a hidden exchange qualifies for a fresh deadline after wake. [M25](PLAN-M25-lockscreen.md)
- A shared folder listing is cached by OneDrive link. Reconnecting that link can show its last cached listing while the index refreshes. Pins belong to a particular connection UUID, so a reconnected share starts with its old pins cleared.

### Settings, shares, and refresh UI contracts

- Pull/index operations (startup, periodic, online recovery, manual refresh)
  run through one shared single-flight coordinator.
- A cached index rebuild that times out gets one quiet retry after ten seconds.
  A second consecutive timeout parks that source's rebuilds until Refresh now
  or a connectivity recovery offers another attempt. A successful rebuild or
  current-cache verification restores the retry budget. Metadata checks and
  other sources can still sync while browsing uses the committed index.
- App-level status icons are owned by the OnePlay Music row; per-share rows are
  visually quiet except long-running indexing spinner/progress.
- Live status payload additions must be backward-compatible for older test
  hooks and debug callers.
- Share rows with unavailable data (first index pending/probe failure/initial
  build failure) route users to Settings instead of inert empty navigation.
- Settings advances “Last updated” and shows ✓ only after verifying share membership and every current root or committing its replacement. Historical timestamps carry no tick until verified. A cached timeout can remain quietly pending while primary checks continue.
- Settings success copy never masks latest failure; runtime latest-failure wins
  until a new attempt starts.
- "Checking for updates" represents probe/sync phase only, not the full share
  indexing lifetime.
- Semantic row classes stay stable for logic/tests; visual parity uses separate
  styling classes.
- Share-add errors surface Graph-authored `error.message` text.
- Share disconnect copy is impact-aware and shows removal impact sentence only
  when references exist.

### Offline downloads contracts

- Download engine queue keying is per track (`driveId:itemId`), not per
  favorite.
- Queue policy is union of tracks from all unpaused offline favorites; paused
  suppresses contribution from that favorite only.
- `paused` is prioritization state, not durable user intent.
- Error policy:
  - 404: remove from queue.
  - 429 pauses dispatch for Retry-After or the fallback delay.
  - 503, transport failures and timeouts requeue the item and wait for fresh evidence.
  - Authentication failure triggers a queue rebuild on reconnect.
  - Storage faults remain local and do not classify connectivity.
- Playback streaming and background downloads are concurrent (no explicit
  playback-vs-download prioritization).
- Favorite popup text reflects offline-marked state only (not download
  sub-states); detailed state lives in modal.
- "Make unavailable offline" is silent about shared-track storage retention;
  storage may remain if tracks are still pinned by other favorites.
- OnePlay Music row spinner covers pull/sync/indexing, not background track
  downloads.
- Favorite download arrow animation means queue membership, not guaranteed
  active-byte transfer.
- Byte totals are only known for already-downloaded tracks; initial mark-offline
  flow shows recursive track count without total-byte guarantee.
- Resume-while-offline only marks dirty intent; queue recompute/pump resumes on
  recovery to signed-in evidence.
- Track-count display in offline modal is recursive through favorite references
  (same logical traversal model as playback).
- Error latches affecting icons/modals clear on connectivity recovery.
- Downloads and periodic pulls are suppressed in terminal evidence states
  (`signed-out`, `not-online`), with `online`/`visibilitychange` recovery
  backstops.

### Tree/search/select/playback contracts

- Legacy ItemRef fallback (`sourceRootKey` absent) matches only account roots;
  favorite roots are excluded from driveId fallback.
- Search mode owns `#breadcrumbs` and `#children` while active; normal tree
  render short-circuits to avoid clobbering search DOM.
- Denied-root filtering is enforced at all traversal boundaries, not only share
  roots.
- If a badge is no longer interactive, remove dedicated hit-area wrapper and
  keep badges as row siblings so row navigation owns tap behavior.
- Playlist creation from selections in a shortcut subtree resolves through the
  shortcut target and stores absolute OneDrive ItemRef paths.
- Folder Play in shuffle mode resets stale `currentTrackIdx` before
  `shuffleTrackList()` (`-1` sentinel first).
- MediaSession registrations are per-action try/catch; `play` action is
  play-only; `setPositionState` is clamped and guarded.

### Local test/validation contracts

- Sandbox-escape bash strings treat `!` as history expansion; scripts with `!`
  are written via heredoc/file before execution.
- Deploy flow forces world-readable server perms (`--perms --chmod=...`) to
  prevent static-asset 403s from restrictive remote umask.
- `music/deploy-counter.txt` supplies the shared build number for the PWA deployment and the iOS bundle. `npm run deploy` advances it before publishing, stamps the service worker and web Debug label, and reserves the number even if the upload fails partway through. Advance the file before an iOS-only release archive. For a coordinated release, deploy the PWA first and archive iOS with the resulting number. In Organizer, use Custom App Store Connect distribution with automatic build number management disabled so the exported bundle keeps the number stamped into Debug.
- Integration tests that intentionally mutate auth/token state run in isolated
  throwaway profiles, not the shared manual sign-in profile.

/**
 * OneDrive authentication for OnePlay Music.
 *
 * Implements OAuth2 PKCE code flow against Microsoft Entra (consumer accounts).
 * Created via createAuth() factory; the returned Auth object is the single
 * source of truth for both authenticated fetching and evidence state.
 *
 * Token lifecycle:
 *   1. User clicks sign-in → PKCE redirect to Microsoft → redirect back with ?code=
 *   2. handleOauthRedirect() exchanges code for access_token + refresh_token
 *   3. auth.fetch() adds Bearer header; on 401 it tries refresh_token grant
 *   4. Explicit app sign-out closes OneDrive transport and invalidates local tokens.
 *
 * Evidence state:
 *   auth.fetch() classifies every response via classifyEvidence() and
 *   transitions the evidence state machine automatically. External callers
 *   (online/offline events, debug button) can also call auth.transition().
 *
 * Token re-auth (M12):
 *   When the refresh_token expires (~24hrs), the app uses a top-level redirect
 *   with `prompt=none` (attemptSilentRedirect) to get fresh tokens without user
 *   interaction. This replaces the hidden-iframe approach which doesn't work on
 *   iOS PWAs due to third-party cookie blocking.
 *
 * INVARIANT: CLIENT_ID and GRAPH_SCOPES never change across the lifetime of a session.
 * INVARIANT: One shared renewal prevents concurrent 401-refresh races (thundering herd).
 * INVARIANT: oneplay_music_auth_lineage_time tracks when tokens were last refreshed via redirect.
 * INVARIANT: oneplay_music_redirect_attempt prevents redirect loops (cooldown check).
 * INVARIANT: oneplay_music_redirect_result records if auto-redirect got interaction_required.
 * INVARIANT: evidence transitions are no-ops on same-state (no spurious onChange).
 */

import type { Result } from './provider.js';
import { log, logError } from './logger.js';

// ---------------------------------------------------------------------------
// Evidence state types + classifier
// ---------------------------------------------------------------------------

/** Four-state machine tracking connectivity/auth evidence. Owned by the Auth
 *  module; consumed by downloads (pump guard), tree (track greying, icons),
 *  and index (pull scheduling, auto-redirect). */
export type EvidenceState = 'no-evidence' | 'evidence:signed-in' | 'evidence:signed-out' | 'evidence:not-online';

/** Options accepted by auth.fetch. timeoutMs is handled by the wrapper and
 *  never passed through to native fetch(). */
export interface AuthFetchOptions extends RequestInit {
    readonly timeoutMs?: number;
}

/** Shared authenticated fetch function type used across modules. */
export type AuthFetch = (
    url: string,
    retryOn429: boolean,
    options?: AuthFetchOptions,
) => Promise<Response>;

/** Never pass parser errors or response bytes into diagnostics. A broken
 * stream may recover on wake. Invalid data needs ordinary failure handling. */
async function readGraphTextResult(response: Response, operation: string): Promise<Result<string, 'unreadable'>> {
    try { return {ok: true, value: await response.text()}; }
    catch {
        logError(`${operation}: body unreadable status=${response.status}`);
        return {ok: false, error: 'unreadable'};
    }
}

export async function readGraphJsonResult(response: Response, operation: string): Promise<Result<any, 'unreadable' | 'invalid'>> {
    const text = await readGraphTextResult(response, operation);
    if (!text.ok) return text;
    try { return {ok: true, value: JSON.parse(text.value)}; }
    catch {
        logError(`${operation}: invalid JSON status=${response.status}`);
        return {ok: false, error: 'invalid'};
    }
}

/**
 * Classifies a fetch outcome into an evidence state.
 * Pure function — usable by both auth.fetch (for Graph calls) and downloads
 * (for plain SAS-token audio fetches). No side effects, no state mutation.
 *
 * @param status    — HTTP status (or synthetic 503 from errorResponse)
 * @param signedIn  — whether tokens are still valid (from isSignedIn)
 * @param online    — navigator.onLine (reliable negative signal)
 */
export function classifyEvidence(status: number, signedIn: boolean, online: boolean): EvidenceState {
    if (status < 500 && status !== 408) return signedIn ? 'evidence:signed-in' : 'evidence:signed-out';
    return online ? 'no-evidence' : 'evidence:not-online';
}

// ---------------------------------------------------------------------------
// Auth interface
// ---------------------------------------------------------------------------

export interface Auth {
    /** Evidence-aware authenticated fetch. Classifies every response and
     *  transitions evidence automatically. All modules receive this via DI. */
    fetch: AuthFetch;
    /** Returns the current evidence state. */
    getEvidence(): EvidenceState;
    /** Transitions evidence state. No-ops on same-state. Fires onEvidenceChange
     *  on actual transitions. Called by the wrapper and by external callers
     *  (online/offline events, debug button). */
    transition(newState: EvidenceState): void;
    /** Reconciles evidence against navigator.onLine.
     *  Uses navigator.onLine only as a reliable negative signal. */
    reconcileEvidenceFromNavigator(
        reason: string,
        options?: { logUnchanged?: boolean; suppressLog?: boolean },
    ): EvidenceState;
    /** Classifies evidence from an HTTP status and transitions auth evidence. */
    provideEvidenceFromHttpStatus(status: number, reason: string): EvidenceState;
    /** True if we have a plausible access token in localStorage.
     *  INVARIANT: signOut() writes sentinels starting with "null:" (e.g. "null: logged out ...").
     *  A rejected grant also sentinels (e.g. "null: 401 failed to refresh - ...").
     *  Transient/5xx failures do NOT sentinel — tokens may still be valid on retry.
     *  startsWith('null') correctly identifies intentionally invalidated tokens. */
    isSignedIn(): boolean;
    /** Initiates PKCE sign-in redirect. */
    signIn(): Promise<void>;
    /** Close OneDrive transport, clear its cache and invalidate local tokens. */
    signOut(onClear: () => Promise<void>): Promise<void>;
    /** Processes ?code= redirect on page load. Must be called first in onBodyLoad. */
    handleOauthRedirect(): Promise<{ error: string | null }>;
    /** Attempts silent token re-auth via top-level redirect with prompt=none.
     *  INVARIANT: redirects away from the page; control never returns. */
    attemptSilentRedirect(): Promise<void>;
    /** Fired on every actual evidence state transition. Wired by index.ts. */
    onEvidenceChange: (newState: EvidenceState, prevState: EvidenceState) => void;
}

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const CLIENT_ID = 'e4adae2b-3cf8-4ce8-b59f-d341b3bacbf6';
// Keep Graph scopes minimal: only OneDrive data access + refresh-token grant.
const GRAPH_SCOPES = 'Files.Read Files.ReadWrite.AppFolder offline_access';
const AUTHORIZE_URL = 'https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize';
const TOKEN_URL = 'https://login.microsoftonline.com/consumers/oauth2/v2.0/token';

// ---------------------------------------------------------------------------
// Stateless helpers (module-scoped — shared, pure, no instance state)
// ---------------------------------------------------------------------------

/** Redirect URI — canonical form: bare origin at root ("https://localhost:5500"),
 * origin+pathname for subdirectories ("https://unto.me/oneplay/music/").
 * Entra registrations must match these exact strings. */
const redirectUri = (): string =>
    window.location.pathname === '/'
        ? window.location.origin
        : window.location.origin + window.location.pathname;

/** Base64url-encodes a Uint8Array (no padding), per RFC 7636. */
const base64UrlEncode = (array: Uint8Array): string =>
    btoa(String.fromCharCode(...Array.from(array)))
        .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');

/**
 * Converts an exception into a synthetic Response (503). Allows callers to
 * have a single error-handling path for both network failures and HTTP errors.
 */
const errorResponse = (): Response => {
    return new Response('Network unavailable', { status: 503, statusText: 'Cannot make request' });
};

/** Synthetic timeout response used when wrapper-level timeoutMs elapses. */
const timeoutResponse = (timeoutMs: number): Response =>
    new Response(`Timeout after ${timeoutMs}ms`, {
        status: 504,
        statusText: 'Request timed out',
    });

/** Graph and CDN Retry-After can be delta seconds or an HTTP date.
 * Bound the delay to the largest signed timer value to avoid overflow. */
export function retryAfterMs(headers: Headers): number | undefined {
    const after = headers.get('Retry-After');
    if (!after) return;
    const delay = /^\d+$/.test(after) ? Number(after) * 1000 : Date.parse(after) - Date.now();
    if (delay >= 0) return Math.min(delay, 2_147_483_647);
}

/** Awaitable delay that can be canceled by an AbortSignal. */
export async function waitForMsWithAbort(ms: number, signal?: AbortSignal): Promise<void> {
    if (!signal) {
        await new Promise<void>((resolve) => setTimeout(resolve, ms));
        return;
    }
    signal.throwIfAborted();
    await new Promise<void>((resolve, reject) => {
        const onAbort = () => {
            clearTimeout(timeoutId);
            signal.removeEventListener('abort', onAbort);
            reject(signal.reason);
        };
        const timeoutId = setTimeout(() => {
            signal?.removeEventListener('abort', onAbort);
            resolve();
        }, ms);
        if (signal) signal.addEventListener('abort', onAbort, { once: true });
    });
}

/**
 * Like fetch(), but:
 * - preserves caller AbortError semantics (throws AbortError),
 * - returns synthetic timeout responses for timeoutMs expirations,
 * - converts other thrown exceptions into synthetic 503 responses,
 * - when enabled, allows up to three attempts on 429 or 503, including transport loss.
 */
async function myFetch(url: string, retryOn429: boolean, options?: AuthFetchOptions): Promise<Response> {
    const {timeoutMs, ...init} = options ?? {};
    const caller = init.signal ?? undefined;
    for (let attempt = 1; ; attempt++) {
        caller?.throwIfAborted();
        const timer = new AbortController();
        // A body can still be streaming long after the headers arrive.
        const signal = caller ? AbortSignal.any([caller, timer.signal]) : timer.signal;
        const timeout = timeoutMs === undefined ? undefined : setTimeout(() => timer.abort(), timeoutMs);
        let response: Response;
        try {
            response = await fetch(url, {...init, signal});
        } catch {
            caller?.throwIfAborted();
            response = timer.signal.aborted ? timeoutResponse(timeoutMs!) : errorResponse();
        } finally {
            clearTimeout(timeout);
        }
        caller?.throwIfAborted();
        const status = response.status;
        if (!retryOn429 || attempt === 3 || (status !== 429 && status !== 503)) return response;
        const delay = retryAfterMs(response.headers) ?? (status === 429 ? 2000 : 10000);
        // A long throttle must not hold an interactive grant open indefinitely.
        if (delay > 45_000) return response;
        log(`${status}: will retry request`);
        await waitForMsWithAbort(delay, caller);
    }
}

// ---------------------------------------------------------------------------
// Token exchange
// ---------------------------------------------------------------------------

type Tokens = { accessToken: string; refreshToken: string };

/** Both grants require the complete pair before touching durable credentials. */
async function readTokens(response: Response): Promise<Tokens | undefined> {
    const body = await readGraphJsonResult(response, 'token grant');
    if (!body.ok) return;
    const accessToken = body.value?.access_token;
    const refreshToken = body.value?.refresh_token;
    if (typeof accessToken !== 'string' || !accessToken || typeof refreshToken !== 'string' || !refreshToken) return;
    return { accessToken, refreshToken };
}

async function exchangeCodeForToken(code: string, codeVerifier: string): Promise<Result<Tokens, string>> {
    log(`exchangeCodeForToken: redirect_uri=${redirectUri()}`);
    const r = await myFetch(TOKEN_URL, true, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({
            client_id: CLIENT_ID,
            code,
            code_verifier: codeVerifier,
            redirect_uri: redirectUri(),
            grant_type: 'authorization_code',
        }).toString(),
        timeoutMs: 10000,
    });
    if (!r.ok) return {ok: false, error: r.status === 504 ? 'exchangeCodeForToken: timeout' : `exchangeCodeForToken: HTTP ${r.status}`};
    const tokens = await readTokens(r);
    return tokens ? {ok: true, value: tokens} : {ok: false, error: 'exchangeCodeForToken: parse invalid token response'};
}

// ---------------------------------------------------------------------------
// Factory
// ---------------------------------------------------------------------------

/**
 * Creates the Auth module. All auth operations and evidence state are
 * encapsulated in the returned object. Modules receive auth.fetch via DI.
 *
 * INVARIANT: only one Auth instance exists per page load.
 */
export function createAuth(): Auth {
    let evidence: EvidenceState = 'no-evidence';
    // Account retirement aborts all Graph requests, including cache writes that
    // deliberately ignore the narrower cancellation used for disconnecting one share.
    let libraryRequests = new AbortController();

    // -- isSignedIn (used internally and exposed on the interface) -----------

    const isSignedIn = (): boolean => {
        const token = localStorage.getItem('access_token');
        return token !== null && !token.startsWith('null');
    };

    // -- Internal authFetch (the raw implementation, without evidence) -------

    // Waiters share the outcome as well as the request. A failed renewal must
    // never send a second caller back to Graph with the same expired token.
    let renewal: Promise<Response | undefined> | undefined;

    /** Undefined admits a retry with the new token. Never forward a token response body. */
    async function renewCredentials(signal: AbortSignal): Promise<Response | undefined> {
        const token = localStorage.getItem('refresh_token');
        if (!token || token.startsWith('null')) return new Response(null, {status: 401});
        const response = await myFetch(TOKEN_URL, false, {
            method: 'POST',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
            body: new URLSearchParams({
                client_id: CLIENT_ID, refresh_token: token, grant_type: 'refresh_token', scope: GRAPH_SCOPES,
            }).toString(),
            signal,
        });
        const tokens = response.ok ? await readTokens(response) : undefined;
        signal?.throwIfAborted();
        // Logout or a newer connection may have committed while the body was pending.
        if (localStorage.getItem('refresh_token') !== token) return errorResponse();
        if (!tokens) {
            const status = response.status;
            logError(`token refresh failed status=${status}`);
            if (status === 400 || status === 401 || status === 403) {
                const sentinel = `null: ${status} failed to refresh`;
                localStorage.setItem('access_token', sentinel);
                localStorage.setItem('refresh_token', sentinel);
                return new Response(null, {status: 401});
            }
            // The token endpoint has no knowledge of the requested item.
            // Its 404, for example, must never establish a missing document.
            if (status === 408 || status === 504) return new Response(null, {status: 504});
            const after = response.headers.get('Retry-After');
            return new Response(null, {status: status === 429 ? 429 : 503,
                headers: after === null ? {} : {'Retry-After': after}});
        }
        localStorage.setItem('access_token', tokens.accessToken);
        localStorage.setItem('refresh_token', tokens.refreshToken);
        localStorage.removeItem('oneplay_music_redirect_attempt');
        localStorage.removeItem('oneplay_music_redirect_result');
        log('refreshed!');
    }

    /** A cancelled waiter leaves the shared renewal and other callers alone. */
    async function rawAuthFetch(url: string, retryOn429: boolean, options: AuthFetchOptions & {signal: AbortSignal}): Promise<Response> {
        /** Makes the actual request with the current access_token. */
        const doFetch = (): Promise<Response> => {
            const accessToken = localStorage.getItem('access_token');
            if (!accessToken || accessToken.startsWith('null')) {
                return Promise.resolve(new Response('Unauthorized: no access_token', { status: 401, statusText: 'Unauthorized' }));
            }
            const headers = new Headers(options.headers);
            headers.set('Authorization', `Bearer ${accessToken}`);
            return myFetch(url, retryOn429, {...options, headers});
        };

        const {signal} = options;
        signal.throwIfAborted();
        if (!renewal) {
            const token = localStorage.getItem('access_token');
            const response = await doFetch();
            if (response.status !== 401) return response;
            if (localStorage.getItem('access_token') !== token) return doFetch();
            if (!renewal) {
                // Account retirement cancels the grant. Disconnecting one share
                // cancels only that waiter, even if it requested renewal first.
                const deadline = AbortSignal.timeout(30_000);
                renewal = renewCredentials(AbortSignal.any([libraryRequests.signal, deadline]))
                    .catch(() => deadline.aborted ? timeoutResponse(30_000) : errorResponse())
                    .finally(() => { renewal = undefined; });
            }
        }
        signal.throwIfAborted();
        let abort!: () => void;
        const cancelled = new Promise<never>((_, reject) => {
            abort = () => reject(signal.reason);
            signal.addEventListener('abort', abort, {once: true});
        });
        try {
            const failure = await Promise.race([renewal, cancelled]);
            signal.throwIfAborted();
            return failure?.clone() ?? doFetch();
        } finally {
            signal.removeEventListener('abort', abort);
        }
    }

    // -- The Auth object ----------------------------------------------------

    const auth: Auth = {
        async fetch(url, retryOn429, options) {
            const admitted = libraryRequests.signal;
            admitted.throwIfAborted();
            const signal = options?.signal ? AbortSignal.any([options.signal, admitted]) : admitted;
            signal.throwIfAborted();
            const onlineBeforeFetch = navigator.onLine;
            const evidenceBeforeFetch = auth.reconcileEvidenceFromNavigator(
                'authFetch:init',
                onlineBeforeFetch ? { suppressLog: true } : { logUnchanged: true },
            );
            if (evidenceBeforeFetch === 'evidence:not-online') {
                const offlineResponse = errorResponse();
                auth.provideEvidenceFromHttpStatus(offlineResponse.status, 'authFetch:skip-offline');
                return offlineResponse;
            }
            const r = await rawAuthFetch(url, retryOn429, {...options, signal});
            signal.throwIfAborted();
            auth.provideEvidenceFromHttpStatus(r.status, 'authFetch');
            return r;
        },

        getEvidence: () => evidence,

        transition(newState) {
            const prev = evidence;
            if (newState === prev) return;
            evidence = newState;
            auth.onEvidenceChange(newState, prev);
        },

        reconcileEvidenceFromNavigator(reason, options) {
            const online = navigator.onLine;
            const next = online
                ? (evidence === 'evidence:not-online' ? 'no-evidence' : evidence)
                : 'evidence:not-online';
            if (next !== evidence) {
                if (options?.suppressLog !== true) {
                    log(`evidence: navigator reconcile reason=${reason} online=${online} -> ${next}`);
                }
                auth.transition(next);
            } else if (options?.logUnchanged === true && options?.suppressLog !== true) {
                log(`evidence: navigator reconcile reason=${reason} online=${online} -> ${next} (unchanged)`);
            }
            return auth.getEvidence();
        },

        provideEvidenceFromHttpStatus(status, reason) {
            const prev = evidence;
            const state = classifyEvidence(status, isSignedIn(), navigator.onLine);
            auth.transition(state);
            if (state !== prev) {
                log(`evidence: status classify reason=${reason} status=${status} -> ${state}`);
            }
            return state;
        },

        isSignedIn,

        async signIn() {
            localStorage.removeItem('oneplay_music_redirect_result');
            localStorage.removeItem('oneplay_music_redirect_attempt');
            const codeVerifier = base64UrlEncode(crypto.getRandomValues(new Uint8Array(32)));
            const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(codeVerifier));
            const codeChallenge = base64UrlEncode(new Uint8Array(digest));
            sessionStorage.setItem('code_verifier', codeVerifier);

            const params = new URLSearchParams({
                client_id: CLIENT_ID,
                response_type: 'code',
                redirect_uri: redirectUri(),
                scope: GRAPH_SCOPES,
                code_challenge: codeChallenge,
                code_challenge_method: 'S256',
            });
            const url = `${AUTHORIZE_URL}?${params}`;
            log(`signIn: redirect_uri=${redirectUri()} scope=${GRAPH_SCOPES}`);
            location.href = url;
        },

        async signOut(onClear) {
            libraryRequests.abort();
            try { await onClear(); }
            catch (error) {
                libraryRequests = new AbortController();
                throw error;
            }
            const sentinel = `null: logged out ${new Date().toLocaleString()}`;
            localStorage.setItem('access_token', sentinel);
            localStorage.setItem('refresh_token', sentinel);
        },

        async handleOauthRedirect() {
            const params = new URLSearchParams(window.location.search);
            const code = params.get('code');
            const error = params.get('error');
            const errorSummary = error && /^[a-z_]{1,64}$/.test(error) ? error : error ? 'authorization_failed' : null;

            // Exchange code for tokens if we got one
            const authResult = code === null ? undefined : await (async () => {
                const codeVerifier = sessionStorage.getItem('code_verifier');
                sessionStorage.removeItem('code_verifier');
                if (!codeVerifier) return {ok: false, error: 'exchangeCodeForToken: missing code_verifier'} as const;
                return exchangeCodeForToken(code, codeVerifier);
            })();

            const isAutoRedirect = localStorage.getItem('oneplay_music_redirect_attempt') !== null;

            if (authResult && !authResult.ok) {
                logError(`oauth redirect code exchange failure: ${authResult.error}`);
                window.history.replaceState(null, '', window.location.pathname);
                return { error: authResult.error };
            } else if (authResult) {
                localStorage.setItem('access_token', authResult.value.accessToken);
                localStorage.setItem('refresh_token', authResult.value.refreshToken);
                // Record when tokens were last refreshed via redirect (lineage tracking).
                // INVARIANT: oneplay_music_auth_lineage_time is checked by shouldAutoRedirect to
                // skip re-auth when tokens are still fresh (>3hrs remaining of 24hr lifetime).
                localStorage.setItem('oneplay_music_auth_lineage_time', String(Date.now()));
                localStorage.removeItem('oneplay_music_redirect_result');
                localStorage.removeItem('oneplay_music_redirect_attempt');
            } else if (isAutoRedirect && errorSummary) {
                // Auto-redirect returned an error. If it's login_required or
                // interaction_required, that just means the Entra session cookies
                // are absent — not a real error. Record it so we don't retry.
                const isExpected = error === 'login_required' || error === 'interaction_required';
                if (isExpected) {
                    localStorage.setItem('oneplay_music_redirect_result', 'interaction_required');
                    // The sticky result blocks future auto-redirects; keep the
                    // attempt timestamp out of the cooldown path so a manual
                    // sign-in can immediately restore normal behavior.
                    localStorage.removeItem('oneplay_music_redirect_attempt');
                    log(`auto-redirect: ${error} (suppressed, Entra session absent)`);
                    window.history.replaceState(null, '', window.location.pathname);
                    return { error: null };
                }
            }
            window.history.replaceState(null, '', window.location.pathname);
            return { error: errorSummary };
        },

        async attemptSilentRedirect() {
            const admitted = libraryRequests.signal;
            admitted.throwIfAborted();
            localStorage.setItem('oneplay_music_redirect_attempt', String(Date.now()));
            const codeVerifier = base64UrlEncode(crypto.getRandomValues(new Uint8Array(32)));
            const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(codeVerifier));
            const codeChallenge = base64UrlEncode(new Uint8Array(digest));
            admitted.throwIfAborted();
            sessionStorage.setItem('code_verifier', codeVerifier);

            const params = new URLSearchParams({
                client_id: CLIENT_ID,
                response_type: 'code',
                redirect_uri: redirectUri(),
                scope: GRAPH_SCOPES,
                prompt: 'none',
                code_challenge: codeChallenge,
                code_challenge_method: 'S256',
            });
            log(`attemptSilentRedirect: redirect_uri=${redirectUri()} scope=${GRAPH_SCOPES} prompt=none`);
            location.href = `${AUTHORIZE_URL}?${params}`;
        },

        onEvidenceChange: () => {},
    };

    return auth;
}

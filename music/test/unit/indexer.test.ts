import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { buildIndex, isCurrentIndex, type MusicDriveItem, type MusicData, type IndexResult } from '../../src/indexer.js';
import { type AuthFetch, type AuthFetchOptions } from '../../src/auth.js';
import { createOneDriveProvider } from '../../src/onedrive-provider.js';

function success(result: IndexResult) {
    assert(result.ok, JSON.stringify(result.ok ? undefined : result.error));
    return result.value;
}

function failure(result: IndexResult) {
    assert(!result.ok);
    return result.error;
}

type Step =
    | 'success'
    | 'load-fail'
    | 'stack-only-load-fail'
    | 'nonok-text-read-fail'
    | 'invalid-json'
    | 'missing-responses';

const ROOT_DRIVE_ITEM: MusicDriveItem = {
    id: 'root-folder',
    name: 'Music',
    size: 1,
    lastModifiedDateTime: '2026-01-01T00:00:00Z',
    cTag: 'ctag',
    eTag: 'etag',
    folder: { childCount: 0 },
};

function buildSuccessBatchResponse(options?: AuthFetchOptions): Response {
    const raw = typeof options?.body === 'string' ? options.body : '{"requests":[]}';
    const parsed = JSON.parse(raw) as { requests?: Array<{ id?: string }> };
    const responses = (parsed.requests ?? []).map((req) => {
        const id = String(req.id ?? '');
        if (id.startsWith('children-')) return { id, status: 200, headers: {}, body: { value: [] } };
        if (id.startsWith('cache-')) return { id, status: 404, headers: {}, body: {} };
        if (id.startsWith('write-')) return { id, status: 200, headers: {}, body: {} };
        return { id, status: 200, headers: {}, body: {} };
    });
    return new Response(
        JSON.stringify({ responses }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
    );
}

function createScriptedAuthFetch(steps: readonly Step[]): { authFetch: AuthFetch; getCallCount: () => number } {
    let callCount = 0;
    const authFetch: AuthFetch = async (_url, _retryOn429, options): Promise<Response> => {
        const step = steps[Math.min(callCount, steps.length - 1)];
        callCount++;
        if (step === 'success') return buildSuccessBatchResponse(options);
        if (step === 'load-fail') {
            return {
                ok: true,
                status: 200,
                statusText: 'OK',
                text: () => Promise.reject(new TypeError('Load failed')),
            } as unknown as Response;
        }
        if (step === 'stack-only-load-fail') {
            return {
                ok: true,
                status: 200,
                statusText: 'OK',
                text: () => {
                    const err = new TypeError('');
                    err.stack = '@https://unto.me/oneplay/music/dist/indexer.js:336:32';
                    return Promise.reject(err);
                },
            } as unknown as Response;
        }
        if (step === 'nonok-text-read-fail') {
            return {
                ok: false,
                status: 500,
                statusText: 'Internal Server Error',
                text: () => Promise.reject(new TypeError('Load failed')),
            } as unknown as Response;
        }
        if (step === 'invalid-json') return new Response('not json', { status: 200 });
        return new Response(JSON.stringify({ unexpected: true }), { status: 200 });
    };
    return { authFetch, getCallCount: () => callCount };
}

describe('buildIndex poison-pill retries', () => {
    it('retries on load-family failure and then succeeds', async () => {
        const scripted = createScriptedAuthFetch(['load-fail', 'success', 'success']);
        const data = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary'));
        assert.equal(data.count, 0);
        assert.equal(scripted.getCallCount(), 3);
    });

    it('retries on stack-only load-family failure and then succeeds', async () => {
        const scripted = createScriptedAuthFetch(['stack-only-load-fail', 'success', 'success']);
        const data = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary'));
        assert.equal(data.count, 0);
        assert.equal(scripted.getCallCount(), 3);
    });

    it('resets poison after successful batches between failures', async () => {
        const scripted = createScriptedAuthFetch([
            'success', 'load-fail',
            'success', 'load-fail',
            'success', 'load-fail',
            'success', 'success',
        ]);
        const data = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary'));
        assert.equal(data.count, 0);
        assert.equal(scripted.getCallCount(), 8);
    });

    it('gives up after poison reaches 3 with no intervening success', async () => {
        const scripted = createScriptedAuthFetch(['load-fail', 'load-fail', 'load-fail']);
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary')).kind, 'unreadable');
        assert.equal(scripted.getCallCount(), 3);
    });

    it('retries non-load failures and gives up at poison 3', async () => {
        const scripted = createScriptedAuthFetch(['missing-responses']);
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary')).kind, 'invalid');
        assert.equal(scripted.getCallCount(), 3);
    });

    it('reports the HTTP failure independently of an unreadable error body', async () => {
        const scripted = createScriptedAuthFetch(['nonok-text-read-fail', 'nonok-text-read-fail', 'nonok-text-read-fail']);
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary')).kind, 'http');
        assert.equal(scripted.getCallCount(), 3);
    });

    it('retries invalid json failures and gives up at poison 3', async () => {
        const scripted = createScriptedAuthFetch(['invalid-json']);
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, scripted.authFetch, 'drive', 'primary')).kind, 'invalid');
        assert.equal(scripted.getCallCount(), 3);
    });
});

it('uses build 251 root and flattened subtree paths and writes identical UTF-8/base64 payloads', async () => {
    const folder = (id: string, name: string) => ({ ...ROOT_DRIVE_ITEM, id, name });
    const children: Record<string, unknown[]> = {
        'root-folder': [folder('parent', 'A'), folder('flat', 'A_B')],
        parent: [folder('nested', 'B')], nested: [{ id: 'track', name: 'Été 東京.mp3', file: {}, size: 1 }], flat: [],
    };
    const names: Record<string, string> = {
        'root-folder': 'index.json', parent: 'A.json', flat: 'A_B.json', nested: 'A_B.json',
    };
    for (const namespace of ['primary', 'share-123', '']) {
        const prefix = namespace ? namespace + '/' : '';
        const listings: string[] = [];
        const reads = new Set<string>();
        const writes = new Set<string>();
        const fetch: AuthFetch = async (url, _retry, options) => {
            assert(url.endsWith('/$batch'));
            const { requests } = JSON.parse(String(options?.body));
            return Response.json({ responses: requests.map((r: {
                id: string; method: string; url: string; body: string; headers: Record<string, string>;
            }) => {
                const id = r.id.slice(r.id.indexOf('-') + 1);
                if (r.id.startsWith('children-')) {
                    listings.push(id);
                    assert.equal(new URL(r.url, 'https://graph.microsoft.com').searchParams.get('$top'), '10000');
                    return { id: r.id, status: 200, body: { value: children[id],
                        '@odata.nextLink': 'https://graph.microsoft.com/v1.0/unused-page' } };
                }
                assert.equal(r.url, '/me/drive/special/approot:/' + prefix + names[id] + ':/content');
                if (r.method === 'GET') {
                    reads.add(id);
                    return { id: r.id, status: 404 };
                }
                assert.equal(r.method, 'PUT');
                assert.deepEqual(r.headers, { 'Content-Type': 'text/plain' });
                writes.add(id);
                if (id === 'nested') {
                    const payload = {
                        kind: 'MusicData', schemaVersion: 1, size: 1, lastModifiedDateTime: '2026-01-01T00:00:00Z',
                        cTag: 'ctag', eTag: 'etag', folder: { id: 'nested', children: { 'Été 東京.mp3': { id: 'track' } } },
                        count: 1,
                    };
                    assert.equal(r.body, Buffer.from(JSON.stringify(payload), 'utf8').toString('base64'));
                }
                return { id: r.id, status: 200 };
            }) });
        };
        const result = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', namespace));
        assert.equal(result.schemaVersion, 1);
        assert.equal(result.count, 1);
        assert.deepEqual(listings.sort(), Object.keys(children).sort());
        assert.deepEqual(reads, new Set(Object.keys(names)));
        assert.deepEqual(writes, reads);
    }
});

it('opens an existing build 251 root without visiting descendants or rewriting the cloud cache', async () => {
    const cached: MusicData = {
        kind: 'MusicData', schemaVersion: 1, size: ROOT_DRIVE_ITEM.size,
        lastModifiedDateTime: 'older', cTag: 'older', eTag: 'older',
        folder: { id: ROOT_DRIVE_ITEM.id, children: { Album: { id: 'album', children: { 'Café.mp3': { id: 'song' } } } } },
        count: 1,
    };
    let batches = 0;
    let follows = 0;
    const fetch: AuthFetch = async (url, _retry, options) => {
        batches++;
        assert(url.endsWith('/$batch'));
        const { requests } = JSON.parse(String(options?.body));
        assert.deepEqual(requests.map((r: { method: string; id: string }) => [r.method, r.id]),
            [['GET', 'children-root-folder'], ['GET', 'cache-root-folder']]);
        assert.equal(requests[1].url, '/me/drive/special/approot:/primary/index.json:/content');
        return Response.json({ responses: [
            { id: 'children-root-folder', status: 200, body: { value: [{ id: 'album', name: 'Album', folder: {} }] } },
            { id: 'cache-root-folder', status: 302, headers: { Location: 'https://cdn.example/index' } },
        ] });
    };
    const provider = createOneDriveProvider(fetch, async () => {
        follows++;
        return Response.json(cached);
    });
    const result = success(await provider.buildAndCacheIndex(ROOT_DRIVE_ITEM, () => {}, 'drive'));
    assert.deepEqual(result, cached);
    assert.equal(batches, 1);
    assert.equal(follows, 1);
    assert(isCurrentIndex(cached, { ...ROOT_DRIVE_ITEM, id: 'other' }));
    assert(!isCurrentIndex({ ...cached, schemaVersion: 3 }, ROOT_DRIVE_ITEM));
    assert(!isCurrentIndex(cached, { ...ROOT_DRIVE_ITEM, size: 2 }));
});

it('invalid, unavailable, and malformed optional caches do not block a complete children listing', async () => {
    for (const cache of [
        { status: 302, headers: { Location: 'https://cdn.example/?sig=private' } },
        { status: 302, headers: {} },
        { status: 200, headers: { 'content-type': 'application/json' }, body: 'invalid-base64-!?' },
        { status: 503, headers: { 'Retry-After': '0' } },
    ]) {
        let calls = 0;
        const fetch: AuthFetch = async (url, _retry, options) => {
            calls++;
            assert(url.endsWith('/$batch'));
            const { requests } = JSON.parse(String(options?.body));
            return Response.json({ responses: requests.map(({ id }: { id: string }) => id.startsWith('cache-')
                ? { id, ...cache } : { id, status: 200, body: { value: [{ name: 'track.mp3', id: 'track', file: {}, size: 1 }] } }) });
        };
        const index = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary',
            async () => new Response('sig=private', { headers: { 'Content-Type': 'application/json' } })));
        assert.equal(calls, 2);
        assert.equal(index.count, 1);
        assert.equal(index.folder.children['track.mp3'].id, 'track');
    }
});

it('bounds sustained envelope and subrequest throttling without enabling unbounded transport retries', async () => {
    for (const envelope of [true, false]) {
        let attempts = 0;
        const fetch: AuthFetch = async (_url, retry, options) => {
            attempts++;
            assert.equal(retry, false);
            assert(options?.signal);
            return envelope
                ? new Response(null, { status: 503, headers: { 'Retry-After': '0' } })
                : Response.json({ responses: [{ id: 'children-root-folder', status: 429, headers: { 'Retry-After': '0' } }] });
        };
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary')).kind, 'throttled');
        assert.equal(attempts, 3);
    }
});

it('cancels both throttle backoff and an outstanding credential-free cache follow', async () => {
    for (const backoff of [true, false]) {
        const cancel = new AbortController();
        let calls = 0;
        const fetch: AuthFetch = async () => {
            calls++;
            if (backoff) {
                setImmediate(() => cancel.abort());
                return new Response(null, { status: 429, headers: { 'Retry-After': '30' } });
            }
            return Response.json({ responses: [{ id: 'cache-root-folder', status: 302,
                headers: { Location: 'https://cdn.example/content' } }] });
        };
        const follow = (_url: string, signal: AbortSignal): Promise<Response> => new Promise((_, reject) => {
            signal.addEventListener('abort', () => reject(signal.reason), { once: true });
            cancel.abort();
        });
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', follow, cancel.signal)).kind, 'cancelled');
        assert.equal(calls, 1);
    }
});

it('drains a dispatched cache write through its response body before disconnect completes', async () => {
    const cancel = new AbortController();
    let bodyRead = false;
    const fetch: AuthFetch = async (_url, _retry, options) => {
        const { requests } = JSON.parse(String(options?.body));
        if (!requests.some((r: { method: string }) => r.method === 'PUT')) return buildSuccessBatchResponse(options);
        cancel.abort();
        assert.equal(options?.signal?.aborted, false, 'an accepted cloud write must finish before DELETE');
        const response = buildSuccessBatchResponse(options);
        const read = response.text.bind(response);
        response.text = async () => {
            const body = await read();
            bodyRead = true;
            return body;
        };
        return response;
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, cancel.signal)).kind, 'cancelled');
    assert(bodyRead);
});

/** Allow either ordering of the lifecycle and transport callbacks without sleeping. */
class TestVisibility extends EventTarget {
    hidden = false;
    setHidden(hidden: boolean): void {
        this.hidden = hidden;
        this.dispatchEvent(new Event('visibilitychange'));
    }
}

it('replays only an interrupted mixed batch, once per hide, with fresh deadlines', async () => {
    const view = new TestVisibility();
    const bodies: string[] = [];
    const signals = new Set<AbortSignal>();
    const fetch: AuthFetch = async (_url, _retry, options) => {
        const body = String(options?.body);
        bodies.push(body);
        signals.add(options!.signal!);
        const response = buildSuccessBatchResponse(options);
        if (bodies.length === 1) {
            // Nine starts fill the second batch. Their writes share the third with the last folder.
            const page = await response.json();
            page.responses[0].body.value = Array.from({length: 10}, (_, i) => ({
                id: String(i), name: String(i), size: 0, folder: {},
            }));
            return Response.json(page);
        }
        if (bodies.length === 3) {
            response.text = async () => {
                view.setHidden(true);
                view.setHidden(false);
                throw new TypeError('stream interrupted after headers');
            };
        }
        if (bodies.length === 5) {
            view.setHidden(true);
            view.setHidden(false);
            response.text = async () => { throw new DOMException('Stream aborted', 'AbortError'); };
        }
        if (bodies.length === 4) {
            view.setHidden(true);
            setImmediate(() => view.setHidden(false));
            return new Response(null, {status: 504});
        }
        return response;
    };
    const data = success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view));
    assert.equal(Object.keys(data.folder.children).length, 10);
    assert.equal(bodies.length, 8);
    assert.equal(signals.size, bodies.length);
    assert.match(bodies[2], /write-/);
    assert.match(bodies[2], /children-9/);
    assert.equal(bodies[2], bodies[3]);
    assert.equal(bodies[2], bodies[4]);
    assert.equal(bodies[2], bodies[5]);
});

it('accepts hidden success, retries synthetic network loss on wake and never reuses an old hide', async () => {
    for (const status of [503, 504]) {
        const view = new TestVisibility();
        view.setHidden(true);
        let calls = 0;
        const fetch: AuthFetch = async (_url, _retry, options) => {
            calls++;
            if (calls === 1) return buildSuccessBatchResponse(options);
            if (calls === 2) {
                setImmediate(() => view.setHidden(false));
                return new Response(null, { status, statusText: 'unrelated', headers: {'Retry-After': '0'} });
            }
            assert(!view.hidden);
            return new Response(null, {status: 504});
        };
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind, 'http');
        assert.equal(calls, 5); // One wake replay, then three foreground failures.
    }
});

it('disconnect cancels a hidden retry without waiting for wake or dispatching another write', async () => {
    const view = new TestVisibility();
    const cancel = new AbortController();
    let calls = 0;
    const fetch: AuthFetch = async (_url, _retry, options) => {
        if (++calls === 1) return buildSuccessBatchResponse(options);
        view.setHidden(true);
        setImmediate(() => cancel.abort());
        return new Response(null, {status: 504});
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, cancel.signal, view)).kind, 'cancelled');
    view.setHidden(false);
    assert.equal(calls, 2);
});

it('a hidden document still honors real server throttling, access errors and invalid JSON', async () => {
    for (const status of [503, 403, 200]) {
        const view = new TestVisibility();
        view.setHidden(true);
        let calls = 0;
        const fetch: AuthFetch = async () => {
            calls++;
            if (status === 503) setImmediate(() => view.setHidden(false));
            return new Response('invalid', { status, headers: { 'Retry-After': '0' } });
        };
        assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind,
            status === 503 ? 'throttled' : status === 403 ? 'http' : 'invalid');
        assert.equal(calls, 3);
    }
});

it('a lock during server backoff cannot excuse a later foreground timeout', async () => {
    const view = new TestVisibility();
    let calls = 0;
    const fetch: AuthFetch = async () => {
        if (++calls === 1) {
            // The response resolves before these timer events. The zero-second
            // Retry-After resumes the same logical request on the next timer.
            setTimeout(() => { view.setHidden(true); view.setHidden(false); }, 0);
            return new Response(null, { status: 429, headers: { 'Retry-After': '0' } });
        }
        return new Response(null, {status: 504});
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind, 'http');
    assert.equal(calls, 4);
});

it('replays an expired deadline only for an interrupted exchange in either wake order', async t => {
    const original = AbortSignal.timeout;
    for (const wakeFirst of [true, false]) {
        const view = new TestVisibility();
        const expired = new AbortController();
        let issued = 0;
        t.mock.method(AbortSignal, 'timeout', (ms: number) => ++issued === 1 ? expired.signal : original(ms));
        let calls = 0;
        const fetch: AuthFetch = async (_url, _retry, options) => {
            if (++calls === 1) {
                view.setHidden(true);
                if (wakeFirst) view.setHidden(false);
                expired.abort(new Error('not the word timeout'));
                if (!wakeFirst) setImmediate(() => view.setHidden(false));
                throw new Error('wrongAccount');
            }
            assert(!view.hidden);
            return buildSuccessBatchResponse(options);
        };
        success(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view));
        assert.equal(calls, 3);
    }
});

it('deadline during ordinary backoff stops immediately even if visibility changed', async t => {
    const deadline = new AbortController();
    t.mock.method(AbortSignal, 'timeout', () => deadline.signal);
    const view = new TestVisibility();
    let calls = 0;
    const fetch: AuthFetch = async () => {
        calls++;
        setImmediate(() => { view.setHidden(true); deadline.abort(); });
        return new Response(null, {status: 503});
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind, 'deadline');
    assert.equal(calls, 1);
});

it('logs an interrupted 503 whose original deadline expires before replay', async t => {
    const messages: string[] = [];
    t.mock.method(console, 'log', (message: string) => messages.push(message));
    const deadline = new AbortController();
    t.mock.method(AbortSignal, 'timeout', () => deadline.signal);
    const view = new TestVisibility();
    const fetch: AuthFetch = async () => {
        view.setHidden(true);
        view.setHidden(false);
        setImmediate(() => deadline.abort());
        return new Response(null, {status: 503});
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind, 'deadline');
    assert.equal(messages.length, 2);
    assert.match(messages[0], /interrupted batch kind=throttled status=503 backoffMs=10000 hidden=false .*deadlineAborted=false/);
    assert.match(messages[1], /batch timeout phase=backoff status=503 backoffMs=10000 elapsedMs=\d+ wallRemainingMs=\d+ deadlineAborted=true/);
});

it('nested interrupted 503 honors backoff and the three-exchange limit', async t => {
    const view = new TestVisibility();
    const delays: number[] = [];
    t.mock.method(globalThis, 'setTimeout', (fn: () => void, ms: number) => {
        delays.push(ms);
        return setImmediate(fn);
    });
    let calls = 0;
    const fetch: AuthFetch = async () => {
        calls++;
        view.setHidden(true);
        setImmediate(() => view.setHidden(false));
        return Response.json({responses: [{id: 'children-root-folder', status: 503, headers: {'Retry-After': '4'}}]});
    };
    assert.equal(failure(await buildIndex(ROOT_DRIVE_ITEM, () => {}, fetch, 'drive', 'primary', undefined, undefined, view)).kind, 'throttled');
    assert.deepEqual(delays, [4000, 4000]);
    assert.equal(calls, 3);
});

it('rejects missing, duplicate, unknown or malformed required listings as invalid data', async () => {
    const item = {id: 'children-root-folder', status: 200, body: {value: []}};
    for (const responses of [[], [item, item], [item, {...item, id: 'unknown'}], [{...item, body: {}}], [{...item, body: {value: [null]}}]]) {
        const result = await buildIndex(ROOT_DRIVE_ITEM, () => {}, async () => Response.json({responses}), 'drive', 'primary');
        assert.equal(failure(result).kind, 'invalid');
    }
});

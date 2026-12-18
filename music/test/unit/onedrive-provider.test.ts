import { it } from 'node:test';
import assert from 'node:assert/strict';
import { createOneDriveProvider } from '../../src/onedrive-provider.js';
import type { AuthFetchOptions } from '../../src/auth.js';

it('reads and writes existing primary app documents and separates absence from failed reads', async () => {
    let response = new Response('{"version":1}');
    const calls: Array<{ url: string; retry: boolean; options?: AuthFetchOptions }> = [];
    const { documents } = createOneDriveProvider(async (url, retry, options) => {
        calls.push({ url, retry, options });
        return response;
    });
    const loaded = await documents.read('favorites.json');
    assert.deepEqual(loaded, {ok: true, value: {version: 1}});
    const text = '{"version":1}';
    response = new Response(null, { status: 204 });
    assert((await documents.write('favorites.json', text)).ok);
    const path = 'https://graph.microsoft.com/v1.0/me/drive/special/approot:/favorites.json:/content';
    assert.deepEqual(calls, [
        { url: path, retry: false, options: undefined },
        { url: path, retry: false, options: { method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: text } },
    ]);
    response = new Response(null, { status: 404 });
    assert.deepEqual(await documents.read('shares.json'), {ok: true, value: null});
    response = Response.json(null);
    assert.deepEqual(await documents.read('shares.json'), {ok: false, error: 'invalid'});
    response = new Response(null, { status: 503 });
    assert.deepEqual(await documents.read('shares.json'), {ok: false, error: 503});
    response = new Response();
    response.text = async () => { throw new Error('private body'); };
    assert.deepEqual(await documents.read('shares.json'), {ok: false, error: 'unreadable'});
});

it('downloads the complete CDN body with the original signal and no Graph credentials', async () => {
    const signal = new AbortController().signal;
    const url = 'https://audio.example/recording';
    const { media } = createOneDriveProvider(async (request, retry, options) => {
        assert.match(request, /drives\/drive%20id\/items\/item%2Fid\?\$select=@microsoft\.graph\.downloadUrl$/);
        assert.equal(retry, false);
        assert.deepEqual(options, { signal });
        return Response.json({ '@microsoft.graph.downloadUrl': url });
    }, undefined, async (request, options) => {
        assert.equal(request, url);
        assert.equal(options?.signal, signal);
        assert.equal(new Headers(options?.headers).has('Authorization'), false);
        assert.notEqual(options?.credentials, 'include');
        return new Response(new Blob(['complete'], { type: 'audio/mpeg' }));
    });
    const result = await media.download('drive id', 'item/id', signal);
    assert(result.ok);
    assert.equal(await result.value.text(), 'complete');
});

it('uses the encoded link when share metadata has no usable ID', async () => {
    const link = 'https://share.example/link';
    const token = 'u!' + Buffer.from(link).toString('base64url');
    let metadata = Response.json({ id: 'graph-id' });
    const provider = createOneDriveProvider(async () => metadata);
    assert.deepEqual(await provider.readShareIdentity(link), {ok: true, value: { shareId: 'graph-id', token }});
    for (const response of [Response.json(null), Response.json({}), new Response('malformed')]) {
        metadata = response;
        assert.deepEqual(await provider.readShareIdentity(link), {ok: true, value: { shareId: token, token }});
    }
});

it('reports a foreign stream abort as a live share failure', async () => {
    const aborted = new DOMException('Body read canceled', 'AbortError');
    const metadata = new Response();
    metadata.text = async () => { throw aborted; };
    const provider = createOneDriveProvider(async () => metadata);
    assert.equal((await provider.readShareIdentity('https://share.example/link')).ok, false);
});

it('keeps missing media, returned errors and body failures distinct', async () => {
    let metadata = Response.json({});
    let content = new Response(null, { status: 404 });
    const signal = new AbortController().signal;
    const { media } = createOneDriveProvider(async () => metadata, undefined, async () => content);
    assert.deepEqual(await media.download('drive', 'song', signal), {ok: false, error: 'unavailable'});
    metadata = new Response(null, { status: 401 });
    assert.deepEqual(await media.download('drive', 'song', signal), {ok: false, error: 401});
    metadata = Response.json({ '@microsoft.graph.downloadUrl': 'https://audio.example/item' });
    assert.deepEqual(await media.download('drive', 'song', signal), {ok: false, error: 404});
    metadata = Response.json({ '@microsoft.graph.downloadUrl': 'https://audio.example/item' });
    content = new Response();
    const failure = new TypeError('Failed to fetch body');
    content.blob = async () => { throw failure; };
    assert.deepEqual(await media.download('drive', 'song', signal), {ok: false, error: 503});
});

it('carries Retry-After from both download metadata and signed content', async () => {
    const throttled = () => new Response(null, {status: 429, headers: {'Retry-After': '7'}});
    for (const metadata of [throttled(), Response.json({'@microsoft.graph.downloadUrl': 'https://audio.example/item'})]) {
        const {media} = createOneDriveProvider(async () => metadata, undefined, async () => throttled());
        assert.deepEqual(await media.download('drive', 'song', new AbortController().signal),
            {ok: false, error: {status: 429, retryAfterMs: 7000}});
    }
});

it('never mistakes account throttle or timeout for rejection of credentials', async () => {
    for (const status of [408, 429, 503, 504, 401]) {
        const provider = createOneDriveProvider(async () => new Response(null, {status, statusText: 'Misleading'}));
        assert.equal(await provider.fetchAccountInfo(), status === 401 ? 'auth' : 'network');
    }
});

import { readGraphJsonResult, retryAfterMs, type AuthFetch, type AuthFetchOptions } from './auth.js';
import { buildIndex, type AccountInfo, type IndexProgress, type MusicDriveItem } from './indexer.js';
import { log, logError } from './logger.js';
import type { BrowserMedia, PrimaryStore, MediaFailure, Result } from './provider.js';

const graph = 'https://graph.microsoft.com/v1.0';
const appRoot = `${graph}/me/drive/special/approot:`;
const folderFields = 'name,id,cTag,eTag,size,lastModifiedDateTime,folder';
const maxUrlLifetimeMs = 60 * 60_000;

/** A namespace belongs to the share link, independently of its current connection record. */
const shareCacheNamespace = (shareId: string): string => 'share-' + encodeURIComponent(shareId);

const appDocumentUrl = (name: string): string => `${appRoot}/${encodeURIComponent(name)}:/content`;

/** Keep Graph and signed CDN throttle hints without retaining the signed response. */
function mediaHttpFailure(response: Response): MediaFailure {
    if (response.status !== 429) return response.status;
    const ms = retryAfterMs(response.headers);
    return ms ? {status: 429, retryAfterMs: ms} : 429;
}

function decodeTempauth(url: string): number | undefined {
    try {
        const tempauth = new URL(url).searchParams.get('tempauth');
        if (!tempauth) return undefined;
        for (const part of tempauth.split('.')) {
            try {
                const normalized = part.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((part.length + 3) % 4);
                const raw = atob(normalized);
                const decoded = decodeURIComponent(raw.split('').map(c => '%' + c.charCodeAt(0).toString(16).padStart(2, '0')).join(''));
                const obj = JSON.parse(decoded);
                const exp = parseInt(obj?.exp, 10);
                if (!isNaN(exp)) return exp * 1000;
            } catch { continue; }
        }
    } catch { /* invalid URL */ }
    return undefined;
}

function encodeShareUrlToken(url: string): string {
    const b64 = btoa(url).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
    return `u!${b64}`;
}

/** Graph responses can contain reusable share links. Only the stage and HTTP status enter diagnostics. */
function logAddFromUrlResponse(step: string, response: Response): void {
    const write = response.ok ? log : logError;
    write(`shares:addFromUrl:${step} status=${response.status}`);
}

async function extractGraphErrorMessage(
    response: Response,
    fallback: string,
): Promise<string> {
    try {
        const parsed = await response.clone().json() as {
            readonly error?: { readonly message?: unknown };
        };
        const message = parsed.error?.message;
        return typeof message === 'string' && message.trim() ? message : fallback;
    } catch {
        return fallback;
    }
}

/** Bind Graph I/O to the transport for this app document, including native redirect proof. */
export function createOneDriveProvider(
    authFetch: AuthFetch,
    followContent?: (url: string, signal: AbortSignal) => Promise<Response>,
    fetchContent: typeof fetch = (url, init) => fetch(url, init),
) {
    const documents: PrimaryStore = {
        async read(name, signal) {
            const response = await authFetch(appDocumentUrl(name), false, signal ? { signal } : undefined);
            if (response.status === 404) return {ok: true, value: null};
            if (!response.ok) return {ok: false, error: response.status};
            const body = await readGraphJsonResult(response, name.replace(/\.json$/, '') + ':onedrive-load');
            if (!body.ok) return body;
            // A JSON null is invalid data. Only HTTP 404 confirms absence.
            return body.value && typeof body.value === 'object' ? body : {ok: false, error: 'invalid'};
        },
        async write(name, text, signal) {
            const response = await authFetch(appDocumentUrl(name), false, {
                method: 'PUT',
                headers: { 'Content-Type': 'application/json' },
                body: text,
                ...(signal && { signal }),
            });
            return response.ok ? {ok: true, value: undefined} : {ok: false, error: response.status};
        },
    };

    /** Resolve a fresh capability with the caller's timeout or cancellation. */
    async function readDownloadUrl(driveId: string, itemId: string, operation: string, options: AuthFetchOptions): Promise<Result<string, MediaFailure>> {
        const response = await authFetch(
            `${graph}/drives/${encodeURIComponent(driveId)}/items/${encodeURIComponent(itemId)}?$select=@microsoft.graph.downloadUrl`,
            false, options,
        );
        if (options.signal?.aborted) return {ok: false, error: 'cancelled'};
        if (!response.ok) return {ok: false, error: options.signal ? mediaHttpFailure(response) : response.status};
        const data = await readGraphJsonResult(response, operation);
        if (options.signal?.aborted) return {ok: false, error: 'cancelled'};
        if (!data.ok) return data;
        if (!data.value || typeof data.value !== 'object' || Array.isArray(data.value)) return {ok: false, error: 'invalid'};
        const url = data.value['@microsoft.graph.downloadUrl'];
        if (url == null || url === '') return {ok: false, error: 'unavailable'};
        return typeof url === 'string' ? {ok: true, value: url} : {ok: false, error: 'invalid'};
    }

    const media: BrowserMedia = {
        async playbackUrl(driveId, itemId) {
            const found = await readDownloadUrl(driveId, itemId, 'playback URL', { timeoutMs: 15_000 });
            if (!found.ok) return found;
            const url = found.value;
            const limit = Date.now() + maxUrlLifetimeMs;
            const expiresAt = Math.min(decodeTempauth(url) ?? limit, limit);
            return {ok: true, value: { url, expiresAt }};
        },
        async download(driveId, itemId, signal) {
            const found = await readDownloadUrl(driveId, itemId, 'download URL', { signal });
            if (!found.ok) return found;
            // Only the signed URL is sent to the CDN. The body can fail after HTTP 200.
            try {
                const response = await fetchContent(found.value, { signal });
                if (signal.aborted) return {ok: false, error: 'cancelled'};
                if (!response.ok) return {ok: false, error: mediaHttpFailure(response)};
                const blob = await response.blob();
                return signal.aborted ? {ok: false, error: 'cancelled'} : {ok: true, value: blob};
            } catch {
                return {ok: false, error: signal.aborted ? 'cancelled' : 503};
            }
        },
    };

    return {
        documents,
        media,

        /** Timeout or throttle cannot establish that the account requires sign-in. */
        async fetchAccountInfo(signal?: AbortSignal): Promise<AccountInfo | 'auth' | 'network'> {
            const response = await authFetch(`${graph}/me/drive?$select=id,owner`, false, { signal });
            if (!response.ok) {
                logError(`fetchAccountInfo: ${response.status}`);
                return response.status >= 400 && response.status < 500 && response.status !== 408 && response.status !== 429
                    ? 'auth' : 'network';
            }
            const data = await readGraphJsonResult(response, 'account details');
            if (!data.ok || typeof data.value?.id !== 'string' || !data.value.id) return 'network';
            return { driveId: data.value.id, displayName: data.value.owner?.user?.displayName ?? 'OneDrive' };
        },

        /** Keep the native account proof on the original response. */
        probeMusicFolder: (signal?: AbortSignal) => authFetch(`${graph}/me/drive/special/music?$select=${folderFields}`, false,
            { cache: 'no-store', signal }), // Recursive size can change without a new folder ETag.
        probeShareRoot: (driveId: string, rootItemId: string, signal?: AbortSignal) => authFetch(
            `${graph}/drives/${encodeURIComponent(driveId)}/items/${encodeURIComponent(rootItemId)}?$select=${folderFields}`,
            false, { cache: 'no-store', signal }), // Recursive size can change without a new folder ETag.

        /** Run the existing schema-1 builder with the bound batch and redirect transport. */
        buildAndCacheIndex: (item: MusicDriveItem, onProgress: (progress: IndexProgress) => void,
            driveId: string, shareId?: string, signal?: AbortSignal) =>
            buildIndex(item, onProgress, authFetch, driveId,
                shareId === undefined ? 'primary' : shareCacheNamespace(shareId), followContent, signal, globalThis.document),

        deleteShareCache: (shareId: string) => authFetch(
            `${appRoot}/${shareCacheNamespace(shareId)}`, false,
            { method: 'DELETE', timeoutMs: 30_000 }),

        /** Retain Graph's redemption preference for identity. The caller checks duplicates and opens its proof ticket before requesting the folder. */
        async readShareIdentity(url: string, signal?: AbortSignal): Promise<Result<{shareId: string; token: string}, string>> {
            const token = encodeShareUrlToken(url);
            const response = await authFetch(
                `${graph}/shares/${token}?$select=id`,
                false,
                { headers: { Prefer: 'redeemSharingLink' }, signal },
            );
            logAddFromUrlResponse('meta', response);
            if (!response.ok) return {ok: false, error: await extractGraphErrorMessage(response,
                `Cannot open share URL (${response.status})`)};
            const meta = await readGraphJsonResult(response, 'share identity');
            // An optional Graph ID can be absent, but a failed transfer cannot verify the link.
            if (!meta.ok && meta.error === 'unreadable') return {ok: false, error: 'Cannot open share URL'};
            const id = meta.ok ? meta.value?.id : undefined;
            return {ok: true, value: { shareId: typeof id === 'string' && id ? id : token, token }};
        },

        /** Keep Graph's rejection text for the listener and the original response for native access proof. */
        async redeemShareFolder(token: string, signal?: AbortSignal): Promise<Result<{
            driveId: string; rootItemId: string; name: string; response: Response;
        }, string>> {
            const itemR = await authFetch(
                `${graph}/shares/${token}/driveItem?$select=id,name,folder,root,parentReference,createdBy`,
                false,
                { headers: { Prefer: 'redeemSharingLink' }, signal },
            );
            logAddFromUrlResponse('driveItem', itemR);
            if (!itemR.ok) return {ok: false, error: await extractGraphErrorMessage(itemR,
                `Cannot read shared item (${itemR.status})`)};
            const result = await readGraphJsonResult(itemR, 'share item');
            if (!result.ok) return {ok: false, error: 'Cannot read shared item'};
            const item = result.value;
            if (!item?.folder) return {ok: false, error: 'Only folder shares are supported'};
            const driveId = item.parentReference?.driveId;
            if (typeof driveId !== 'string' || !driveId) return {ok: false, error: 'Share missing driveId'};

            let rootItem = item;
            let rootResponse = itemR;
            const isWholeDriveShare = item.root !== undefined && item.root !== null;
            if (isWholeDriveShare) {
                const musicR = await authFetch(
                    `${graph}/drives/${encodeURIComponent(driveId)}/special/music?$select=id,name,folder,createdBy`,
                    false, { signal },
                );
                logAddFromUrlResponse('special-music', musicR);
                if (!musicR.ok) return {ok: false, error: await extractGraphErrorMessage(musicR,
                    'Whole-drive share must expose Music folder')};
                const music = await readGraphJsonResult(musicR, 'shared music folder');
                if (!music.ok || !music.value?.folder) return {ok: false, error: 'Music special folder is not accessible'};
                rootResponse = musicR;
                rootItem = music.value;
            }
            if (typeof rootItem?.id !== 'string' || !rootItem.id) return {ok: false, error: 'Share missing folder ID'};

            const ownerName = typeof rootItem?.createdBy?.user?.displayName === 'string'
                ? rootItem.createdBy.user.displayName : undefined;
            const name = isWholeDriveShare
                ? (ownerName || rootItem.name || item.name || 'Shared Music')
                : (item.name || 'Shared Music');
            return {ok: true, value: { driveId, rootItemId: rootItem.id, name, response: rootResponse }};
        },
    };
}

export type OneDriveProvider = ReturnType<typeof createOneDriveProvider>;

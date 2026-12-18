/** Expected outcomes are explicit. Diagnostics never select a branch. */
export type Result<T, E> = {ok: true; value: T} | {ok: false; error: E};

/** Only a confirmed missing document returns a successful null. */
export interface PrimaryStore {
    read(name: string, signal?: AbortSignal): Promise<Result<object | null, number | 'unreadable' | 'invalid'>>;
    write(name: string, text: string, signal?: AbortSignal): Promise<Result<void, number>>;
}

/** A valid lookup with no URL invalidates a cached link. Network or decoding failures do not. */
export type MediaFailure = number | 'unavailable' | 'unreadable' | 'invalid' | 'cancelled'
    | {status: 429; retryAfterMs: number};
export interface BrowserMedia {
    /** expiresAt is an absolute timestamp in epoch milliseconds. */
    playbackUrl(driveId: string, itemId: string): Promise<Result<{ url: string; expiresAt?: number }, MediaFailure>>;
    download(driveId: string, itemId: string, signal: AbortSignal): Promise<Result<Blob, MediaFailure>>;
}

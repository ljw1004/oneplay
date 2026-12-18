import Foundation
import MSAL
import Network
import UIKit
import OSLog

/// Only bounded codes cross the page boundary. Underlying SDK and HTTP errors can contain signed URLs.
enum NativeAccountError: String, LocalizedError {
    case interactionRequired, cancelled, wrongAccount, unbound, invalidRequest, unavailable, cleanupPending, forbidden, transient, timeout, unavailableOffline, missingRecording
    var errorDescription: String? { rawValue }

    var retryable: Bool { self == .transient || self == .timeout }

    /// Only for failures returned by MSAL and URLSession. OnePlay returns its decisions directly.
    static func foreign(_ error: Error) -> Self {
        let ns = error as NSError
        // An SDK can cancel a live transfer. Only the owning task or the sign-in sheet
        // can establish that the listener actually cancelled the operation.
        if Task.isCancelled { return .cancelled }
        if error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) { return .transient }
        if (error as? URLError)?.code == .timedOut { return .timeout }
        if let url = error as? URLError, [.cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                                           .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed].contains(url.code) { return .transient }
        if ns.domain == MSALErrorDomain {
            if let status = ns.userInfo[MSALHTTPResponseCodeKey] as? NSNumber,
               [408, 429].contains(status.intValue) || (500..<600).contains(status.intValue) { return .transient }
            if let cause = ns.userInfo[NSUnderlyingErrorKey] as? NSError, cause.domain == NSURLErrorDomain {
                let underlying = foreign(cause)
                if underlying.retryable { return underlying }
            }
            switch ns.code {
            case MSALError.interactionRequired.rawValue: return .interactionRequired
            case MSALError.userCanceled.rawValue: return .cancelled
            default: break
            }
        }
        return .unavailable
    }
}

/// Persist the two identities together. A pending record forbids access to every account store until deletion finishes.
struct AccountRecord: Codable, Equatable {
    let homeID: String
    let driveID: String
    var cleanupPending: Bool
    var firstSignIn: Date? = nil
    var cleanupTheme: String? = nil

    func save(to file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// A replacement identifies the Graph grant that the CDN rejected, including after an HTTP redirect.
enum MediaLookup: Sendable {
    case reuse(MediaLocation? = nil), replace(MediaLocation), fresh, force
}

@MainActor final class NativeAccount {
    private let identity: NativeIdentity
    let diagnostics: NativeDiagnostics
    // Only the most recent signed resources are retained, exclusively in this account's memory.
    private var mediaLocations = [(drive: String, item: String, media: MediaLocation)]()
    private var previousExpiry: Date?
    private let recordFile: URL
    private var record: AccountRecord?
    private var playbackRoot: URL { recordFile.deletingLastPathComponent().appendingPathComponent("Playback") }

    /// Only a locally bound, admitted account can open its session.
    func openPlaybackStore() throws -> PlaybackStore? {
        guard let record, !record.cleanupPending else { return nil }
        return try PlaybackStore(root: playbackRoot, home: record.homeID, drive: record.driveID)
    }

    var cleanupPending: Bool { record?.cleanupPending == true }
    var cleanupTheme: String? { cleanupPending ? record?.cleanupTheme : nil }
    private var generation = 0
    private enum DriveProof: Equatable { case unchecked, verified(token: String), mismatch }
    private var shareProof = UUID().uuidString
    private var driveProof = DriveProof.unchecked {
        didSet { if driveProof != oldValue { shareProof = UUID().uuidString } }
    }
    private var proofGeneration = 0
    /// A probe may reach JS just before MSAL loses the verified account. Require its
    /// original proof again when admitting that probe's share-access decision.
    var currentShareProof: String? {
        guard case .verified = driveProof, record != nil, !cleanupPending else { return nil }
        return shareProof
    }
    typealias DownloadFile = (URLRequest) async throws -> (URLResponse, FileHandle)
    private let downloadFile: DownloadFile
    private let path: NWPathMonitor?
    private var routeInterfaces: Set<NWInterface.InterfaceType>?
    // A debug tap simulates failed silent acquisition for this process and account only.
    private var debugRequiresInteraction = false
    private var offline = false
    private var evidence = "no-evidence"
    var onNetworkPathChange: (() -> Void)?
    private(set) var mediaRequests = [UUID: IndexedTrack]()
    var onMediaRequestChange: (() -> Void)?
    var onEvidenceChange: ((String) -> Void)?

    private var signInTask: Task<Result<[String: Any], NativeAccountError>, Never>?
    private var silentTask: Task<Void, Never>?
    private typealias Renewal = Result<(IdentityGrant, Bool), NativeAccountError>
    private var tokenWaiters: [UUID: CheckedContinuation<Renewal, Never>] = [:]
    private var requests: [UUID: Task<[String: Any], Error>] = [:]
    private var chunks: [UUID: (file: FileHandle, remaining: UInt64)] = [:]
    private var follows: [String: Date] = [:]

    /// Network.framework provides the current path safely to the media worker on each cache miss.
    var unmeteredWiFi: @Sendable () -> Bool {
        { [path] in
            guard let route = path?.currentPath else { return false }
            return route.status == .satisfied && route.usesInterfaceType(.wifi) && !route.isExpensive && !route.isConstrained
        }
    }

    var routeIsOffline: Bool { offline }

    var snapshot: [String: Any] {
        ["driveID": (cleanupPending ? nil : record?.driveID) as Any? ?? NSNull(), "evidence": evidence]
    }

    convenience init() throws {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
        try self.init(recordFile: directory.appendingPathComponent("OnePlayAccount.json"),
                      path: NWPathMonitor(), downloadFile: GraphTransport().download)
    }

    init(recordFile: URL, identity: NativeIdentity? = nil, path: NWPathMonitor? = nil, downloadFile: @escaping DownloadFile) throws {
        self.path = path
        diagnostics = NativeDiagnostics(file: recordFile.deletingLastPathComponent().appendingPathComponent("NativeDiagnostics.json"))
        self.recordFile = recordFile
        self.identity = try identity ?? EntraIdentity(diagnostics: diagnostics)
        self.downloadFile = downloadFile
        do { record = try JSONDecoder().decode(AccountRecord.self, from: Data(contentsOf: recordFile)) }
        catch CocoaError.fileReadNoSuchFile { record = nil }
        if let record, record.homeID.isEmpty || record.driveID.isEmpty { throw NativeAccountError.unavailable }
        path?.pathUpdateHandler = { [weak self] path in
            let down = path.status == .unsatisfied
            let interfaces = Set(path.availableInterfaces.map(\.type).filter(path.usesInterfaceType))
            Task { @MainActor in
                self?.updateNetworkPath(offline: down, interfaces: interfaces)
                self?.onNetworkPathChange?()
            }
        }
        path?.start(queue: DispatchQueue(label: "me.unto.oneplay.music.network-path"))
    }

    deinit { path?.cancel() }

    /// iOS can report the same cellular route again while a Graph request is in flight.
    /// Only losing connectivity or changing the active transport invalidates its drive proof.
    func updateNetworkPath(offline down: Bool, interfaces: Set<NWInterface.InterfaceType>) {
        let changedRoute = routeInterfaces.map { $0 != interfaces } ?? false
        routeInterfaces = interfaces
        guard down != offline || changedRoute else { return }
        offline = down
        invalidateDriveProof(driveProof == .mismatch ? .mismatch : .unchecked)
        setEvidence(down ? "evidence:not-online" : driveProof == .mismatch ? "evidence:signed-out" : "no-evidence")
    }

    /// Follows and spools belong to this page's confirmed account. Invalidation releases their capabilities
    /// synchronously; an in-flight operation must also check its generation before handing bytes to WebKit.
    private func invalidateDriveProof(_ next: DriveProof) {
        proofGeneration += 1
        driveProof = next
        if next == .mismatch { mediaLocations.removeAll() }
        follows.removeAll()
        chunks.removeAll()
    }

    /// Use the real auth-failure path so older Graph replies lose their proof before the UI sees the lock.
    func requireInteractiveReconnectForDebug() throws {
        guard record != nil, !cleanupPending else { throw NativeAccountError.unbound }
        guard signInTask == nil, !debugRequiresInteraction else { return }
        debugRequiresInteraction = true
        diagnostics.record("Debug: simulating interactionRequired until interactive reconnect")
        invalidateProofAndPublishSignedOut()
    }

    private func invalidateProofAndPublishSignedOut() {
        if driveProof != .mismatch { invalidateDriveProof(.unchecked) }
        setEvidence("evidence:signed-out")
    }

    private func setEvidence(_ observed: String) {
        // Route changes can establish offline status while the simulated challenge is pending.
        let value = debugRequiresInteraction ? (offline ? "evidence:not-online" : "evidence:signed-out") : observed
        guard evidence != value else { return }
        evidence = value
        onEvidenceChange?(value)
    }

    /// Check both guards after every asynchronous admission decision and before exposing a result.
    private func admissionFailure(_ epoch: Int, proof: Int? = nil) -> NativeAccountError? {
        if Task.isCancelled || cleanupPending || generation != epoch { return .cancelled }
        guard let proof else { return nil }
        if driveProof == .mismatch { return .wrongAccount }
        return proof != proofGeneration ? .transient : nil
    }

    /// One SDK call can serve several library and player requests. Each waiter can leave immediately.
    /// The callback itself may still write Keychain, so sign-out separately waits for silentTask.
    private func acquireSilent(home: String, force: Bool) async -> Result<IdentityGrant, NativeAccountError> {
        let epoch = generation
        if let failure = admissionFailure(epoch) { return .failure(failure) }
        guard !debugRequiresInteraction else { return .failure(.interactionRequired) }
        let id = UUID()
        let outcome: Renewal = await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if Task.isCancelled { waiter.resume(returning: .failure(.cancelled)); return }
                tokenWaiters[id] = waiter
                guard silentTask == nil else { return }
                silentTask = Task {
                    let available = UIApplication.shared.isProtectedDataAvailable
                    let mode = force ? "forced" : "ordinary"
                    if force { diagnostics.record("MSAL silent forced start protectedData=\(available)") }
                    let begin = ProcessInfo.processInfo.systemUptime
                    let result = await identity.acquireSilent(home: home, force: force)
                    switch result {
                    case .success(let grant):
                        Logger(subsystem: "me.unto.oneplay.music", category: "Playback").info("MSAL acquireSilent forced=\(force) durationMs=\(Int((ProcessInfo.processInfo.systemUptime-begin)*1000))")
                        // A later expiry distinguishes an ordinary renewal from a cache hit in this process.
                        let advanced = previousExpiry.flatMap { old in grant.expiresOn.map { $0 > old } } ?? false
                        if force || advanced || previousExpiry == nil {
                            diagnostics.record("MSAL silent \(mode) ok expiryAdvanced=\(advanced) expiresInSeconds=\(grant.expiresOn.map { String(Int($0.timeIntervalSinceNow)) } ?? "unknown") protectedData=\(available)->\(UIApplication.shared.isProtectedDataAvailable)")
                        }
                        previousExpiry = grant.expiresOn
                    case .failure(let cause):
                        diagnostics.record("MSAL silent \(mode) failed protectedData=\(available)->\(UIApplication.shared.isProtectedDataAvailable) result=\(cause.rawValue)")
                    }
                    let subscribers = tokenWaiters.values
                    tokenWaiters.removeAll()
                    silentTask = nil
                    for subscriber in subscribers { subscriber.resume(returning: result.map { ($0, force) }) }
                }
            }
        } onCancel: {
            Task { @MainActor in self.tokenWaiters.removeValue(forKey: id)?.resume(returning: .failure(.cancelled)) }
        }
        if let failure = admissionFailure(epoch) { return .failure(failure) }
        switch outcome {
        case .failure(let cause): return .failure(cause)
        case .success(let (grant, wasForced)):
            return force && !wasForced ? await acquireSilent(home: home, force: true) : .success(grant)
        }
    }

    /// Bind a drive using a fresh direct Graph response. No library write is admitted on the strength of a cached token alone.
    private func readDriveID(token: String, wifiOnly: Bool = false) async -> Result<String, NativeAccountError> {
        var request = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/drive?$select=id")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if wifiOnly { request.requireUnmeteredWiFi() }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (response, file): (HTTPURLResponse, FileHandle)
        switch await download(request, timeoutMs: 30_000) {
        case .failure(let cause): return .failure(cause)
        case .success(let reply): (response, file) = reply
        }
        let status = response.statusCode
        guard response.url.map(GraphTransport.isGraph) == true else { return .failure(.unavailable) }
        if status == 401 { return .failure(.interactionRequired) }
        if status == 504 { return .failure(.timeout) }
        if status == 408 || status == 429 || status >= 500 { return .failure(.transient) }
        guard status == 200, let data = try? file.readToEnd(),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else { return .failure(.unavailable) }
        return .success(id)
    }

    /// A grant and its drive proof belong to the same account and path generation. Validate both after every callback.
    private func acquireVerifiedGrant(force: Bool, rejectedAuthorization: String? = nil,
                                      wifiOnly: Bool = false) async -> Result<IdentityGrant, NativeAccountError> {
        guard let record, !cleanupPending else { return .failure(.unbound) }
        let epoch = generation
        let proof = proofGeneration
        var forceRenewal = force
        var retryDrive = true
        while true {
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            let result = await acquireSilent(home: record.homeID, force: forceRenewal)
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            guard case .success(let grant) = result else { return result }
            guard grant.homeID == record.homeID else { return .failure(.wrongAccount) }
            // Another request may already have forced a replacement for this rejected bearer.
            if !forceRenewal && "Bearer " + grant.accessToken == rejectedAuthorization {
                forceRenewal = true
                continue
            }
            if driveProof == .verified(token: grant.accessToken) { return result }
            let drive = await readDriveID(token: grant.accessToken, wifiOnly: wifiOnly)
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            switch drive {
            case .failure(.interactionRequired) where retryDrive:
                diagnostics.record("Graph drive verification HTTP 401; forcing renewal")
                retryDrive = false
                forceRenewal = true
            case .failure(let cause): return .failure(cause)
            case .success(let id):
                guard verifyDrive(id) else { return .failure(.wrongAccount) }
                driveProof = .verified(token: grant.accessToken)
                return result
            }
        }
    }

    /// A contradiction fences queued writes and later responses until explicit reconnect.
    private func verifyDrive(_ id: String) -> Bool {
        if id == record?.driveID { return true }
        invalidateDriveProof(.mismatch)
        setEvidence("evidence:signed-out")
        return false
    }

    /// The interactive sheet is reachable only from an explicit sign-in. A cached pairing tries silent acquisition first.
    func signIn(presenting presenter: UIViewController) async -> Result<[String: Any], NativeAccountError> {
        guard !cleanupPending else { return .failure(.cleanupPending) }
        if let signInTask { return await signInTask.value }
        let expected = record
        let epoch = generation
        var stage = "resume"
        let task = Task { @MainActor () -> Result<[String: Any], NativeAccountError> in
            if expected != nil {
                invalidateDriveProof(.unchecked)
                let proof = proofGeneration
                let grant = await acquireVerifiedGrant(force: false)
                if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
                switch grant {
                case .success:
                    setEvidence("evidence:signed-in")
                    return .success(snapshot)
                case .failure(.interactionRequired): break
                case .failure(let cause): return .failure(cause)
                }
            }
            if let failure = admissionFailure(epoch) { return .failure(failure) }
            stage = "microsoft"
            diagnostics.record("MSAL interactive start")
            let result: IdentityGrant
            let interactive = await identity.acquireInteractive(home: expected?.homeID, presenting: presenter)
            if let failure = admissionFailure(epoch) { return .failure(failure) }
            switch interactive {
            case .failure(let cause): return .failure(cause)
            case .success(let grant): result = grant
            }
            guard expected == nil || expected?.homeID == result.homeID else { return .failure(.wrongAccount) }
            let proof = proofGeneration
            stage = "drive"
            let drive: String
            let verification = await readDriveID(token: result.accessToken)
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            switch verification {
            case .failure(let cause): return .failure(cause)
            case .success(let id): drive = id
            }
            if expected != nil && !verifyDrive(drive) { return .failure(.wrongAccount) }
            let binding = AccountRecord(homeID: result.homeID, driveID: drive, cleanupPending: false,
                                        firstSignIn: expected?.firstSignIn ?? Date())
            stage = "save"
            do { try binding.save(to: recordFile) }
            catch { return .failure(.unavailable) }
            previousExpiry = result.expiresOn
            diagnostics.record("Sign-in paired successfully")
            record = binding
            debugRequiresInteraction = false
            driveProof = .verified(token: result.accessToken)
            setEvidence("evidence:signed-in")
            return .success(snapshot)
        }
        signInTask = task
        defer { signInTask = nil }
        let outcome = await task.value
        if case .failure(let cause) = outcome, epoch == generation {
            diagnostics.record("Sign-in failed stage=\(stage) result=\(cause.rawValue)")
        }
        return outcome
    }

    /// Commit the marker before the first await. A failed write also keeps the running session closed.
    func beginSignOut(theme: String? = nil) throws {
        guard var binding = record else { throw NativeAccountError.unbound }
        generation += 1
        debugRequiresInteraction = false
        mediaLocations.removeAll()
        driveProof = .unchecked
        binding.cleanupPending = true
        if let theme, ["light", "dark", "auto"].contains(theme) { binding.cleanupTheme = theme }
        record = binding
        defer {
            detachView()
            setEvidence("evidence:signed-out")
        }
        try binding.save(to: recordFile)
    }

    /// Repeatable after a kill at any instruction. Drop the marker last, only after every private store was cleared.
    func finishCleanup(clearExternalState: () async throws -> Void) async throws {
        guard cleanupPending else { return }
        // Drain cancelled URLSession requests and their spool parsing before clearing the document's store.
        for request in Array(requests.values) { _ = await request.result }
        try await clearExternalState()
        _ = await signInTask?.result
        await silentTask?.value
        try identity.removePrivateAccounts()
        do { try FileManager.default.removeItem(at: playbackRoot) }
        catch CocoaError.fileNoSuchFile { }
        try diagnostics.clear()
        previousExpiry = nil
        try FileManager.default.removeItem(at: recordFile)
        record = nil
        setEvidence(offline ? "evidence:not-online" : "no-evidence")
    }

    /// Cancel operations of the departing page. Native playback has its own lifetime.
    func detachView() {
        if let signInTask {
            signInTask.cancel()
            identity.cancelInteractive()
        }
        for task in requests.values { task.cancel() }
        chunks.removeAll()
        follows.removeAll()
    }

    func abort(id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        requests[uuid]?.cancel()
        chunks[uuid] = nil
    }

    /// JS acknowledges each chunk by requesting its successor. The last read releases the unlinked spool.
    func readChunk(id: String) throws -> [String: Any] {
        guard !cleanupPending, let uuid = UUID(uuidString: id), let chunk = chunks[uuid] else { throw NativeAccountError.invalidRequest }
        do {
            let size = Int(min(UInt64(GraphTransport.chunkSize), chunk.remaining))
            let bytes = try chunk.file.read(upToCount: size) ?? Data()
            guard !bytes.isEmpty else { throw NativeAccountError.unavailable }
            let remaining = chunk.remaining - UInt64(bytes.count)
            chunks[uuid] = remaining == 0 ? nil : (chunk.file, remaining)
            return ["body": bytes.base64EncodedString(), "done": remaining == 0]
        } catch { chunks[uuid] = nil; throw error }
    }

    /// Actual responses are evidence. A denied shared item leaves the account signed in.
    private func observe(status: Int, authenticated: Bool, authFailure: Bool = false) {
        // Repeated simulated 401s must not invalidate an interactive drive verification in flight.
        guard !debugRequiresInteraction else { return }
        if authFailure {
            invalidateProofAndPublishSignedOut()
        } else if evidence == "evidence:signed-out" && (!authenticated || status >= 500) {
            // An outstanding content grant or a network fault cannot prove that MSAL recovered.
            return
        } else if status < 500 {
            setEvidence("evidence:signed-in")
        } else {
            setEvidence(offline ? "evidence:not-online" : "no-evidence")
        }
    }

    private typealias Download = Result<(HTTPURLResponse, FileHandle), NativeAccountError>
    private typealias Fetch = Result<(HTTPURLResponse, FileHandle, String?), NativeAccountError>

    /// One request policy for JS library work and the locked player. Retrying a 401 always keeps the same home account.
    private func fetchFile(_ request: URLRequest, graph: Bool, retry: Bool, forceRefresh: Bool = false,
                           timeoutMs: Int?, proof: Int, track: IndexedTrack? = nil) async -> Fetch {
        let epoch = generation
        var force = forceRefresh
        var rejectedAuthorization: String?
        while true {
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            var current = request
            var sentProof: String?
            if graph {
                let renewal = await acquireVerifiedGrant(force: force, rejectedAuthorization: rejectedAuthorization, wifiOnly: !request.allowsCellularAccess)
                if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
                let grant: IdentityGrant
                switch renewal {
                case .failure(let cause): return .failure(cause)
                case .success(let currentGrant): grant = currentGrant
                }
                current.setValue("Bearer " + grant.accessToken, forHTTPHeaderField: "Authorization")
                if driveProof == .verified(token: grant.accessToken) { sentProof = currentShareProof }
                force = false
            }
            // Mark only the item metadata request. Token acquisition, retries and the audition hold have separate lifetimes.
            let result: Download
            do {
                let id = UUID()
                if let track { mediaRequests[id] = track; onMediaRequestChange?() }
                defer { if track != nil { mediaRequests[id] = nil; onMediaRequestChange?() } }
                result = await download(current, timeoutMs: timeoutMs)
            }
            let (response, file): (HTTPURLResponse, FileHandle)
            switch result {
            case .failure(let cause): return .failure(cause)
            case .success(let reply): (response, file) = reply
            }
            if let failure = admissionFailure(epoch, proof: proof) { return .failure(failure) }
            let status = response.statusCode
            let rejected = graph && status == 401 && response.url.map(GraphTransport.isGraph) == true
            if rejectedAuthorization != nil { diagnostics.record("Graph 401 replay HTTP \(status)") }
            if rejected && rejectedAuthorization == nil {
                diagnostics.record("Graph HTTP 401; retrying with verified credentials")
                rejectedAuthorization = current.value(forHTTPHeaderField: "Authorization")
                continue
            }
            if retry && (status == 429 || status == 503) {
                observe(status: status, authenticated: graph && response.url.map(GraphTransport.isGraph) == true)
                do { try await Task.sleep(for: .seconds(status == 429 ? 2 : 10)) }
                catch { return .failure(.cancelled) }
                continue
            }
            return .success((response, file, sentProof))
        }
    }

    /// URLSession's native timeout is an inactivity limit. Also enforce the caller's elapsed deadline during streaming.
    private func download(_ request: URLRequest, timeoutMs: Int?) async -> Download {
        let transfer: @Sendable () async -> Download = { [downloadFile] in
            do {
                let (response, file) = try await downloadFile(request)
                guard let http = response as? HTTPURLResponse else { return .failure(.unavailable) }
                return .success((http, file))
            } catch { return .failure(.foreign(error)) }
        }
        guard let timeoutMs else { return await transfer() }
        return await withTaskGroup(of: Download.self) { group in
            group.addTask(operation: transfer)
            group.addTask {
                do { try await Task.sleep(for: .milliseconds(timeoutMs)) }
                catch { return .failure(.cancelled) }
                return .failure(.timeout)
            }
            defer { group.cancelAll() }
            return await group.next()!
        }
    }

    /// Only this view can reuse a live batch Location. Two subrequests may legitimately name the same content.
    func request(message: [String: Any]) async throws -> [String: Any] {
        guard !cleanupPending, record != nil, let rawID = message["id"] as? String, let id = UUID(uuidString: rawID),
              requests[id] == nil, chunks[id] == nil, let rawURL = message["url"] as? String, let url = URL(string: rawURL)
        else { throw NativeAccountError.invalidRequest }
        let follow = message["follow"] as? Bool == true
        guard GraphTransport.isHTTPS(url),
              follow ? (follows[rawURL] ?? .distantPast) > Date() : GraphTransport.isGraph(url)
        else { throw NativeAccountError.invalidRequest }
        let method = (message["method"] as? String ?? "GET").uppercased()
        guard follow ? method == "GET" : ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"].contains(method)
        else { throw NativeAccountError.invalidRequest }
        let timeout = message["timeoutMs"] as? Int
        guard timeout.map({ $0 >= 0 }) ?? true else { throw NativeAccountError.invalidRequest }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !follow {
            if message["cache"] as? String == "no-store" { request.cachePolicy = .reloadIgnoringLocalCacheData }
            let disallowed = ["authorization", "proxy-authorization", "cookie", "host", "content-length", "connection", "transfer-encoding"]
            for (key, value) in message["headers"] as? [String: String] ?? [:] {
                guard !disallowed.contains(key.lowercased()), !key.contains(where: \.isNewline),
                      !value.contains(where: \.isNewline) else { throw NativeAccountError.invalidRequest }
                request.setValue(value, forHTTPHeaderField: key)
            }
            if let body = message["body"] as? String { request.httpBody = Data(body.utf8) }
        }
        let retry = message["retryOn429"] as? Bool == true
        let epoch = generation
        let proof = proofGeneration
        let task = Task { @MainActor () throws -> [String: Any] in
            // A cancelled or retired page may never publish evidence. A foreign cancellation
            // on a live request is simply a failed transport.
            @MainActor func failure(_ kind: NativeAccountError) throws -> [String: Any] {
                guard admissionFailure(epoch) == nil else { throw CancellationError() }
                let auth = kind == .interactionRequired || kind == .wrongAccount || kind == .unbound
                let status = auth ? 401 : kind == .timeout ? 504 : 503
                if proof == proofGeneration { observe(status: status, authenticated: false, authFailure: auth) }
                return ["status": status, "statusText": auth ? kind.rawValue : kind == .timeout ? "Request timed out" : "Cannot make request",
                        "headers": auth ? ["X-OnePlay-Account-Error": kind.rawValue] : [:], "body": ""]
            }
            let result = await fetchFile(request, graph: !follow, retry: retry, timeoutMs: timeout, proof: proof)
            let (response, file, sentProof): (HTTPURLResponse, FileHandle, String?)
            switch result {
            case .failure(let cause): return try failure(cause)
            case .success(let value): (response, file, sentProof) = value
            }
            if let cause = admissionFailure(epoch, proof: proof) { return try failure(cause) }
            let authenticated = !follow && response.url.map(GraphTransport.isGraph) == true
            let rejected = authenticated && response.statusCode == 401
            // A replay on a retired bearer cannot sign out its successfully renewed replacement.
            if rejected && sentProof != currentShareProof { throw CancellationError() }
            do {
                if !follow, method == "GET", url.path == "/v1.0/me/drive", response.statusCode == 200 {
                    // Shared sync fetches owner + ID after the admission probe. Verify the exact value entering its cache.
                    guard response.url.map(GraphTransport.isGraph) == true, let data = try file.readToEnd(),
                          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let drive = object["id"] as? String else { return try failure(.unavailable) }
                    guard verifyDrive(drive) else { return try failure(.wrongAccount) }
                    try file.seek(toOffset: 0)
                }
                if !follow, url.path == "/v1.0/$batch", method == "POST", response.statusCode == 200,
                   response.url.map(GraphTransport.isGraph) == true {
                    // Decode only the batch envelope, off the main actor. User data inside each body is opaque.
                    let locations = try await Task.detached { try GraphTransport.contentLocations(in: file) }.value
                    if let cause = admissionFailure(epoch, proof: proof) { return try failure(cause) }
                    let now = Date()
                    follows = follows.filter { $0.value > now }
                    for location in locations { follows[location] = now.addingTimeInterval(120) }
                }
                let size = try file.seekToEnd()
                try file.seek(toOffset: 0)
                var headers: [String: String] = [:]
                for (name, value) in response.allHeaderFields {
                    if let name = name as? String, !["set-cookie", "x-oneplay-account-error", "x-oneplay-account-proof"].contains(name.lowercased()) {
                        headers[name] = String(describing: value)
                    }
                }
                if authenticated, method == "GET", sentProof == currentShareProof, [200, 403, 404].contains(response.statusCode) {
                    headers["X-OnePlay-Account-Proof"] = sentProof
                }
                if rejected { headers["X-OnePlay-Account-Error"] = NativeAccountError.interactionRequired.rawValue }
                // URLSession exposes no wire reason phrase. A localized label outside HTTP's byte range would invalidate Response.
                let statusText = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
                var reply: [String: Any] = ["status": response.statusCode,
                    "statusText": statusText.utf8.allSatisfy { $0 < 128 } ? statusText : "", "headers": headers]
                observe(status: response.statusCode, authenticated: authenticated, authFailure: rejected)
                if size <= GraphTransport.chunkSize {
                    reply["body"] = (try file.readToEnd() ?? Data()).base64EncodedString()
                } else {
                    chunks[id] = (file, size)
                    reply["chunked"] = true
                }
                return reply
            } catch { return try failure(.unavailable) }
        }
        requests[id] = task
        defer { requests[id] = nil }
        return try await task.value
    }

    /// Metadata, signed URL and version come from the same live Graph response. The player owns all media bytes.
    func media(driveID: String, itemID: String, lookup: MediaLookup = .reuse(), wifiOnly: Bool = false) async -> Result<MediaLocation, NativeAccountError> {
        let epoch = generation
        if let cause = admissionFailure(epoch) { return .failure(cause) }
        guard driveProof != .mismatch else { return .failure(.wrongAccount) }
        guard record != nil else { return .failure(.unbound) }
        let matches: ((drive: String, item: String, media: MediaLocation)) -> Bool = { $0.drive == driveID && $0.item == itemID }
        let index = mediaLocations.firstIndex(where: matches)
        let known = index.map { mediaLocations[$0].media }
        let forceRefresh: Bool
        switch lookup {
        case .reuse(let admitted):
            // An active reader can outlive the recent list. Even a rejected URL still identifies
            // its retained blocks; its first miss will come back through .replace.
            if let media = known ?? admitted, !media.accessDenied {
                if let index { mediaLocations.append(mediaLocations.remove(at: index)) }
                return .success(media)
            }
            forceRefresh = false
        case .replace(let rejected):
            if let known, known !== rejected, !known.isRejected { return .success(known) }
            forceRefresh = false
        case .fresh:
            forceRefresh = false
        case .force:
            forceRefresh = true
        }
        // Match the PWA lookup. Mixing ordinary fields into this $select can omit the download URL.
        let component = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        guard !driveID.isEmpty, !itemID.isEmpty,
              let drive = driveID.addingPercentEncoding(withAllowedCharacters: component),
              let item = itemID.addingPercentEncoding(withAllowedCharacters: component),
              let url = URL(string: "https://graph.microsoft.com/v1.0/drives/\(drive)/items/\(item)?$select=@microsoft.graph.downloadUrl")
        else { return .failure(.invalidRequest) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if wifiOnly { request.requireUnmeteredWiFi() }
        let proof = proofGeneration
        let result = await fetchFile(request, graph: true, retry: false, forceRefresh: forceRefresh, timeoutMs: 30_000,
                                     proof: proof, track: IndexedTrack(driveId: driveID, itemId: itemID))
        if let cause = admissionFailure(epoch, proof: proof) { return .failure(cause) }
        let (response, file, sentProof): (HTTPURLResponse, FileHandle, String?)
        switch result {
        case .failure(let cause):
            if cause == .interactionRequired { observe(status: 401, authenticated: false, authFailure: true) }
            return .failure(cause)
        case .success(let reply): (response, file, sentProof) = reply
        }
        guard response.url.map(GraphTransport.isGraph) == true else { return .failure(.unavailable) }
        // A late denial refers to the bearer used for this request. It cannot revoke a
        // newly verified grant or invalidate a signed URL admitted under that grant.
        if [401, 403, 404, 410].contains(response.statusCode), sentProof != currentShareProof { return .failure(.transient) }
        observe(status: response.statusCode, authenticated: true, authFailure: response.statusCode == 401)
        if response.statusCode == 504 { return .failure(.timeout) }
        if response.statusCode == 408 || response.statusCode == 429 || response.statusCode >= 500 { return .failure(.transient) }
        if [403, 404, 410].contains(response.statusCode) {
            // A seek or an early successor may still hold this grant after its worker retires.
            if case .replace(let rejected) = lookup { rejected.markAccessDenied() }
            known?.markAccessDenied()
            mediaLocations.first(where: matches)?.media.markAccessDenied()
            mediaLocations.removeAll(where: matches)
            return .failure(.forbidden)
        }
        if response.statusCode == 401 { return .failure(.interactionRequired) }
        guard response.statusCode == 200,
              let data = try? file.readToEnd(),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              fields["id"] as? String == itemID,
              let tag = fields["eTag"] as? String, !tag.isEmpty,
              let size = fields["size"] as? Int64, size >= 0,
              let raw = fields["@microsoft.graph.downloadUrl"] as? String, let location = URL(string: raw),
              GraphTransport.isHTTPS(location) else { return .failure(.unavailable) }
        let media = MediaLocation(url: location, etag: tag, size: size)
        mediaLocations.removeAll(where: matches)
        if mediaLocations.count >= 16 { mediaLocations.removeFirst() }
        mediaLocations.append((driveID, itemID, media))
        return .success(media)
    }
}

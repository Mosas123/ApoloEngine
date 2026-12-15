import Foundation
import Darwin
import CryptoKit
import AetherLibavformat
import AetherLibavutil

/// Synchronous, seekable byte source for FFmpeg's custom AVIO.
///
/// Reads go through `URLSession` with `Range` requests, one 1 MB window at a
/// time, so FFmpeg can start after the first chunk instead of waiting for the
/// whole file. Servers that ignore `Range` (200 with the full body) are
/// served from memory. Live/segmented streams are out of scope.
/// Cancels only the active range fetch. It is intentionally separate from
/// `FiniteReadCancellation`, which retires the whole source lifetime.
final class InFlightReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (id: UInt64, task: URLSessionDataTask, wake: @Sendable () -> Void)?
    private var cancelledIDs: Set<UInt64> = []
    private var nextID: UInt64 = 0
    private var generation: UInt64 = 0

    func register(task: URLSessionDataTask, wake: @escaping @Sendable () -> Void) -> UInt64 {
        lock.lock()
        nextID &+= 1
        let id = nextID
        current = (id, task, wake)
        lock.unlock()
        return id
    }

    func finish(_ id: UInt64) {
        lock.lock()
        if current?.id == id { current = nil }
        cancelledIDs.remove(id)
        lock.unlock()
    }

    func isCancelled(_ id: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledIDs.contains(id)
    }

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func cancelCurrent() {
        lock.lock()
        guard let active = current else {
            lock.unlock()
            return
        }
        current = nil
        cancelledIDs.insert(active.id)
        generation &+= 1
        lock.unlock()
        active.wake()
        active.task.cancel()
    }
}

private struct HTTPReadCancelled: Error {}

final class HTTPStream: @unchecked Sendable {
    private let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let boundedDelegate: B06BoundedDelegate?
    private let spoolBudget: B06SpoolBudget
    private let transferBudget: B06TransferBudget
    private let diagnostics: AudioDiagnostics?
    private let cancellation: FiniteReadCancellation?
    private let readCancellation = InFlightReadCancellation()
    private let chunkSize = 1 << 20
    private let lock = NSLock()

    struct OriginalRepresentation: Equatable, Sendable {
        let length: Int
        let digest: Data
        let responseURL: URL
    }

    private var observedInitialRange = false
    private var originalRepresentation: OriginalRepresentation?
    private var totalSize: Int64?

    var originalRepresentationMetadata: OriginalRepresentation? {
        lock.lock()
        defer { lock.unlock() }
        return originalRepresentation
    }

    // Narrow support for RFC 9530 SHA-256 on the entire, identity-coded
    // representation. A range's Content-Digest cannot identify the asset.
    static func parseOriginalRepresentation(_ response: HTTPURLResponse, total: Int64?) -> OriginalRepresentation? {
        guard response.statusCode == 206, let url = response.url,
              url.scheme?.lowercased() == "https", let total,
              total > 0, total <= (16 << 20),
              (response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity") == "identity",
              let field = response.value(forHTTPHeaderField: "Repr-Digest")?.trimmingCharacters(in: .whitespaces),
              field.hasPrefix("sha-256=:"), field.hasSuffix(":"), field.utf8.count == 54,
              let digest = Data(base64Encoded: String(field.dropFirst(9).dropLast())),
              digest.count == 32 else { return nil }
        return .init(length: Int(total), digest: digest, responseURL: url)
    }

    // Called under lock on the AVIO owner queue. Only the original zero-based
    // range can establish identity. Later accepted ranges must agree.
    private func recordOriginalRange(_ representation: OriginalRepresentation?, start: Int64) {
        if !observedInitialRange {
            observedInitialRange = true
            originalRepresentation = start == 0 ? representation : nil
        } else if representation != originalRepresentation {
            originalRepresentation = nil
        }
    }
    private var cache = Data()
    private var cacheStart: Int64 = 0
    private var fullData: Data?
    private var spool: B06DiskSpool?
    private var loadError: Error?
    private var position: Int64 = 0
    private var previousResponseURL: URL?
    // Serial AVIO owner; only the private result crosses into completion.
    private var prefetched: PrefetchedRange?
    private var prefetchLength: Int64 = 1 << 20

    init(
        url: URL,
        headers: [String: String],
        configuration: URLSessionConfiguration = .default,
        diagnostics: AudioDiagnostics? = nil,
        cancellation: FiniteReadCancellation? = nil,
        spoolBudget: B06SpoolBudget = .shared,
        transferBudget: B06TransferBudget = .shared
    ) {
        self.url = url
        self.headers = headers
        self.diagnostics = diagnostics
        self.cancellation = cancellation
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        self.spoolBudget = spoolBudget
        self.transferBudget = transferBudget
        if cancellation?.boundedReceiveEnabled == true {
            let delegate = B06BoundedDelegate()
            boundedDelegate = delegate
            // #286/#303: avoid a default-QoS delegate feeding a user-initiated
            // synchronous AVIO reader. Preserve serial delegate delivery.
            let delegateQueue = OperationQueue()
            delegateQueue.name = "apolo.http.bounded.delegate"
            delegateQueue.maxConcurrentOperationCount = 1
            delegateQueue.qualityOfService = .userInitiated
            session = URLSession(configuration: configuration, delegate: delegate,
                                 delegateQueue: delegateQueue)
        } else {
            boundedDelegate = nil
            session = URLSession(configuration: configuration)
        }
    }

    deinit {
        discardPrefetch()
        session.invalidateAndCancel()
    }

    /// Cancels only the in-flight range fetch; the source remains open and
    /// reusable for a subsequent seek/read.
    func cancelInFlightRead() {
        readCancellation.cancelCurrent()
    }

    /// True when the transport failed (as opposed to a clean end of file).
    var hasError: Bool {
        if cancellation?.isCancelled == true { return true }
        lock.lock()
        defer { lock.unlock() }
        return loadError != nil
    }

    func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard count > 0 else { return 0 }

        lock.lock()
        let start = position
        lock.unlock()

        guard ensureData(at: start, needed: count) else {
            cancellation?.tracePhase("read.noData")
            return 0
        }

        // Disk I/O stays on the serial AVIO owner, outside the token lock.
        // Only the final bounded copy and cursor publication are admitted.
        lock.lock()
        let disk = spool
        lock.unlock()
        if let disk {
            do {
                let amount = min(count, chunkSize, disk.length - Int(start))
                guard amount > 0 else { return 0 }
                let bytes = try disk.read(at: start, count: amount)
                guard bytes.count == amount else { throw URLError(.cannotDecodeContentData) }
                if let cancellation, !cancellation.beginActive() { return 0 }
                defer { cancellation?.endActive() }
                lock.lock()
                defer { lock.unlock() }
                bytes.withUnsafeBytes { raw in
                    buffer.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: amount)
                }
                position += Int64(amount)
                return amount
            } catch {
                fail(error)
                return 0
            }
        }
        // Linearize synchronous byte copy against cancellation, not AVIO ownership.
        if let cancellation, !cancellation.beginActive() {
            fail(URLError(.cancelled))
            return 0
        }
        defer { cancellation?.endActive() }
        lock.lock()
        defer { lock.unlock() }

        if let fullData {
            guard start < Int64(fullData.count) else { return 0 }
            let available = Int(fullData.count) - Int(start)
            let toCopy = min(count, available)
            fullData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                buffer.update(
                    from: base.advanced(by: Int(start))
                        .assumingMemoryBound(to: UInt8.self),
                    count: toCopy
                )
            }
            position += Int64(toCopy)
            return toCopy
        }

        let offset = Int(start - cacheStart)
        guard offset >= 0, offset < cache.count else { return 0 }
        let available = cache.count - offset
        let toCopy = min(count, available)
        cache.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            buffer.update(
                from: base.advanced(by: offset)
                    .assumingMemoryBound(to: UInt8.self),
                count: toCopy
            )
        }
        position += Int64(toCopy)
        return toCopy
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        guard cancellation?.isCancelled != true else { return -1 }
        let code = whence & ~0x20000

        if code == 0x10000 {
            ensureSize()
            if let cancellation, !cancellation.beginActive() { return -1 }
            defer { cancellation?.endActive() }
            lock.lock()
            defer { lock.unlock() }
            return totalSize ?? 0
        }

        let base: Int64
        switch code {
        case 0:
            base = 0
        case 1:
            lock.lock()
            base = position
            lock.unlock()
        case 2:
            ensureSize()
            lock.lock()
            base = totalSize ?? 0
            lock.unlock()
        default:
            return -1
        }

        let target = base + offset
        guard target >= 0 else { return -1 }
        if let cancellation, !cancellation.beginActive() { return -1 }
        lock.lock()
        if let totalSize, target > totalSize {
            lock.unlock()
            cancellation?.endActive()
            return -1
        }
        let changed = target != position
        position = target
        lock.unlock()
        cancellation?.endActive()
        // An unrelated seek retires the speculative task outside both locks.
        if changed && prefetched?.offset != target { discardPrefetch() }
        return target
    }

    private func ensureData(at start: Int64, needed: Int) -> Bool {
        if cancellation?.isCancelled == true {
            discardPrefetch()
            fail(URLError(.cancelled))
            return false
        }
        lock.lock()
        if loadError != nil {
            lock.unlock()
            return false
        }
        if let spool {
            let ok = start < Int64(spool.length)
            lock.unlock()
            return ok
        }
        if let fullData {
            let ok = start < Int64(fullData.count)
            lock.unlock()
            return ok
        }
        // AVIO permits short reads. Consume the valid cached suffix before
        // asking the server for more bytes, especially at a partial final range.
        // Never turn a transport error into EOF; the loadError guard above wins.
        if start >= cacheStart,
           start - cacheStart < Int64(cache.count) {
            lock.unlock()
            return true
        }
        if let totalSize, start >= totalSize {
            lock.unlock()
            return false
        }
        lock.unlock()
        return fetch(from: start)
    }

    private func ensureSize() {
        lock.lock()
        let known = totalSize != nil || fullData != nil || spool != nil
        lock.unlock()
        if known { return }
        _ = fetch(from: 0)
    }

    // A brief CDN hiccup must not permanently poison the FFmpeg byte stream.
    // Retry the exact same Range; the read position only moves after bytes
    // have been copied to the decoder. Never retry authorization failures.
    private static let maxTransientRetries = 2

    private func fetch(from start: Int64) -> Bool {
        let prefetchGeneration = readCancellation.currentGeneration
        if promotePrefetch(at: start) { return true }
        if readCancellation.currentGeneration != prefetchGeneration { return false }
        if cancellation?.isCancelled == true {
            fail(URLError(.cancelled))
            return false
        }
        lock.lock()
        let knownSize = totalSize
        lock.unlock()
        let (unboundedEnd, overflow) = start.addingReportingOverflow(Int64(chunkSize) - 1)
        guard start >= 0, !overflow, knownSize.map({ start < $0 }) ?? true else {
            fail(URLError(.badServerResponse))
            return false
        }
        let end = knownSize.map { min(unboundedEnd, $0 - 1) } ?? unboundedEnd
        for attempt in 0...Self.maxTransientRetries {
            if attempt > 0 {
                // This is FFmpeg's synchronous AVIO worker, not the main actor.
                Thread.sleep(forTimeInterval: Double(attempt) * 0.15)
            }

            // Existing backoff is bounded to 300 ms; no request after cancel.
            if cancellation?.isCancelled == true {
                fail(URLError(.cancelled))
                return false
            }
            let requestStarted = DispatchTime.now().uptimeNanoseconds
            switch requestRange(from: start, through: end) {
            case .failure(let error):
                if error is HTTPReadCancelled {
                    diagnostics?.emit("http.range.cancelled start=\(start)")
                    return false
                }
                cancellation?.tracePhase("fetch.failure.enter")
                diagnostics?.emit(
                    "http.range start=\(start) status=networkError "
                        + "errorCode=\((error as NSError).code) bytes=0 "
                        + "attempt=\(attempt + 1) ms=\(AudioDiagnostics.elapsedMs(since: requestStarted))"
                )
                if attempt < Self.maxTransientRetries,
                   Self.isTransientNetworkError(error) {
                    continue
                }
                cancellation?.tracePhase("fetch.failure.beforeStore")
                fail(error)
                cancellation?.tracePhase("fetch.failure.afterStore")
                return false

            case .success(let (http, data, disk)):
                diagnostics?.emit(
                    "http.range start=\(start) status=\(http.statusCode) "
                        + "bytes=\(disk?.length ?? data.count) attempt=\(attempt + 1) "
                        + "ms=\(AudioDiagnostics.elapsedMs(since: requestStarted))"
                )
                let parsedRange = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range"))
                diagnostics?.emit(
                    "http.range.bounds start=\(start) end=\(end) knownTotal=\(knownSize ?? -1) "
                        + "responseStart=\(parsedRange?.start ?? -1) responseEnd=\(parsedRange?.end ?? -1) "
                        + "responseTotal=\(parsedRange?.total ?? -1) status=\(http.statusCode)"
                )
                if http.statusCode == 400 {
                    let mime = http.mimeType?.lowercased()
                    let kind = mime == "text/html" ? "html" : mime == "application/json" ? "json" : "other"
                    let digest = SHA256.hash(data: data.prefix(4096)).map { String(format: "%02x", $0) }.joined()
                    diagnostics?.emit("http.range.refused mime=\(kind) sampled=\(min(data.count, 4096)) sha256=\(digest)")
                }
                let finalURL = http.url
                lock.lock()
                let samePrevious = finalURL != nil && finalURL == previousResponseURL
                previousResponseURL = finalURL
                lock.unlock()
                diagnostics?.emit("http.range.identity samePrevious=\(samePrevious) redirected=\(finalURL != nil && finalURL != url)")
                switch http.statusCode {
                case 206:
                    guard let range = parsedRange, range.start == start,
                       range.end >= range.start, range.end <= end,
                       !data.isEmpty, Int64(data.count) - 1 == range.end - range.start,
                       (range.total.map { range.end < $0 } ?? true) else {
                        fail(URLError(.badServerResponse))
                        return false
                    }
                    let representation = url.scheme?.lowercased() == "https"
                        ? Self.parseOriginalRepresentation(http, total: range.total) : nil
                    if let cancellation, !cancellation.beginActive() {
                        fail(URLError(.cancelled))
                        return false
                    }
                    lock.lock()
                    if let oldSize = totalSize,
                       let newSize = range.total,
                       oldSize != newSize {
                        lock.unlock()
                        cancellation?.endActive()
                        fail(URLError(.badServerResponse))
                        return false
                    }
                    totalSize = range.total ?? totalSize
                    recordOriginalRange(representation, start: start)
                    cacheStart = range.start
                    cache = data
                    lock.unlock()
                    cancellation?.endActive()
                    if let total = range.total {
                        schedulePrefetch(start: range.end + 1, total: total, responseURL: http.url)
                    }
                    return true

                case 200:
                    // Some small files ignore Range. Preserve the existing
                    // compatibility path; these responses contain the full file.
                    if let cancellation, !cancellation.beginActive() {
                        fail(URLError(.cancelled))
                        return false
                    }
                    defer { cancellation?.endActive() }
                    lock.lock()
                    if boundedDelegate != nil, let oldSize = totalSize,
                       oldSize != Int64(disk?.length ?? data.count) {
                        lock.unlock()
                        fail(URLError(.badServerResponse))
                        return false
                    }
                    observedInitialRange = true
                    originalRepresentation = nil
                    spool = disk
                    fullData = disk == nil ? data : nil
                    totalSize = Int64(disk?.length ?? data.count)
                    cacheStart = 0
                    cache = disk == nil ? data : Data()
                    lock.unlock()
                    return true

                case 408, 500, 502, 503, 504:
                    if attempt < Self.maxTransientRetries { continue }
                    fail(URLError(.badServerResponse))
                    return false

                default:
                    // 401/403/404/410/416 and other nontransient responses:
                    // do not repeatedly request an expired or rejected URL.
                    fail(URLError(.badServerResponse))
                    return false
                }
            }
        }
        fail(URLError(.badServerResponse))
        return false
    }

    private static func isTransientNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case URLError.Code.timedOut.rawValue,
             URLError.Code.networkConnectionLost.rawValue,
             URLError.Code.cannotConnectToHost.rawValue:
            return true
        default:
            return false
        }
    }

    private func rangeRequest(from start: Int64, through end: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(
            "bytes=\(start)-\(end)",
            forHTTPHeaderField: "Range"
        )

        if boundedDelegate != nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return request
    }

    // One result per registered task, shared by demand and speculation.
    private func makeRangeFetch(start: Int64, end: Int64, speculative: Bool)
        -> (URLSessionDataTask, FetchResult, DispatchSemaphore) {
        let result = FetchResult(start: start, end: end, speculative: speculative, budget: spoolBudget,
                                 transferBudget: transferBudget,
                                 boundedSpeculative: boundedDelegate != nil && speculative)
        let request = rangeRequest(from: start, through: end)
        if let boundedDelegate {
            let task = session.dataTask(with: request)
            boundedDelegate.register(task, result)
            return (task, result, result.done)
        }
        let task = session.dataTask(with: request) { data, response, error in
            result.set(data: data, response: response, error: error)
        }
        return (task, result, result.done)
    }

    private func removeRangeFetch(_ task: URLSessionDataTask, result: FetchResult, abort: Error? = nil) {
        boundedDelegate?.remove(task)
        if let abort { result.finish(abort) }
    }

    // Reuses #321's one-window algorithm, with #320/#335's actual token.
    // There is one registered task per source: demand takes or discards the
    // speculative slot before registering another request.
    private func schedulePrefetch(start: Int64, total: Int64, responseURL: URL?) {
        guard let cancellation, cancellation.prefetchEnabled,
              prefetched == nil, start >= 0, start < total, let responseURL else { return }
        let length = min(prefetchLength, total - start)
        let (task, result, waiter) = makeRangeFetch(start: start, end: start + length - 1, speculative: true)
        let started: Bool
        if let wake = result.speculativeWake {
            started = cancellation.start(task, wake: { wake.signal() })
        } else {
            started = cancellation.start(task, waiter: waiter)
        }
        guard started else {
            removeRangeFetch(task, result: result, abort: URLError(.cancelled))
            return
        }
        prefetched = PrefetchedRange(offset: start, length: length, total: total,
                                     responseURL: responseURL, result: result,
                                     waiter: waiter, task: task)
        diagnostics?.emit("http.prefetch.launch start=\(start) bytes=\(length)")
    }

    private func discardPrefetch() {
        guard let slot = prefetched else { return }
        prefetched = nil
        prefetchLength = Int64(chunkSize)
        slot.task.cancel()
        cancellation?.finish(slot.task)
        removeRangeFetch(slot.task, result: slot.result, abort: URLError(.cancelled))
        diagnostics?.emit("http.prefetch.discard start=\(slot.offset)")
    }

    private func promotePrefetch(at start: Int64) -> Bool {
        guard let slot = prefetched else { return false }
        guard slot.offset == start, let cancellation else {
            discardPrefetch()
            return false
        }
        prefetched = nil
        let readTicket = readCancellation.register(task: slot.task) {
            if let speculative = slot.result.speculativeWake {
                speculative.signal()
            } else {
                slot.waiter.signal()
            }
        }
        defer { readCancellation.finish(readTicket) }
        cancellation.tracePhase("prefetch.beforeWait")
        let deadline = DispatchTime.now() + 5
        let ready = (slot.result.speculativeWake?.wait(timeout: deadline)
                     ?? slot.waiter.wait(timeout: deadline)) == .success
        cancellation.tracePhase("prefetch.afterWait")
        if readCancellation.isCancelled(readTicket) {
            cancellation.finish(slot.task)
            removeRangeFetch(slot.task, result: slot.result, abort: URLError(.cancelled))
            return false
        }
        // The token owns Foundation cancellation when it retires the source.
        // Do not call task.cancel() again on the awakened AVIO reader.
        // An independent speculative timeout still retires its own task.
        if !ready && !cancellation.isCancelled {
            cancellation.tracePhase("prefetch.beforeTimeoutCancel")
            slot.task.cancel()
            cancellation.tracePhase("prefetch.afterTimeoutCancel")
        }
        cancellation.tracePhase("prefetch.beforeFinish")
        cancellation.finish(slot.task)
        cancellation.tracePhase("prefetch.afterFinish")
        let cancelled = cancellation.isCancelled
        cancellation.tracePhase("prefetch.beforeRemove")
        removeRangeFetch(slot.task, result: slot.result,
                         abort: cancelled ? URLError(.cancelled) : (!ready ? URLError(.timedOut) : nil))
        cancellation.tracePhase("prefetch.afterRemove")
        if cancelled {
            cancellation.tracePhase("prefetch.cancelObserved")
            return false
        }
        let fetched = slot.result.value()
        guard ready, fetched.error == nil,
              let http = fetched.response as? HTTPURLResponse,
              http.statusCode == 206, http.url == slot.responseURL,
              let data = fetched.data, Int64(data.count) == slot.length,
              let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
              range.start == start, range.end == start + slot.length - 1,
              range.total == slot.total else {
            prefetchLength = Int64(chunkSize)
            diagnostics?.emit("http.prefetch.fallback start=\(start)")
            return false
        }
        let representation = url.scheme?.lowercased() == "https"
            ? Self.parseOriginalRepresentation(http, total: range.total) : nil
        guard cancellation.beginActive() else { return false }
        lock.lock()
        let valid = totalSize == slot.total && loadError == nil
        if valid {
            recordOriginalRange(representation, start: start)
            cacheStart = start
            cache = data
        }
        lock.unlock()
        cancellation.endActive()
        guard valid else { return false }
        diagnostics?.emit("http.prefetch.hit start=\(start) bytes=\(data.count)")
        if cancellation.expandedPrefetch {
            prefetchLength = min(prefetchLength * 2, 4 << 20)
        }
        schedulePrefetch(start: range.end + 1, total: slot.total, responseURL: slot.responseURL)
        return true
    }

    private func requestRange(
        from start: Int64, through end: Int64
    ) -> Result<(HTTPURLResponse, Data, B06DiskSpool?), Error> {
        let (task, result, semaphore) = makeRangeFetch(start: start, end: end, speculative: false)
        let readTicket = readCancellation.register(task: task) {
            semaphore.signal()
        }
        defer { readCancellation.finish(readTicket) }
        if let cancellation {
            guard cancellation.start(task, waiter: semaphore) else {
                removeRangeFetch(task, result: result, abort: URLError(.cancelled))
                return .failure(URLError(.cancelled))
            }
        } else {
            task.resume()
        }
        defer {
            cancellation?.tracePhase("request.beforeFinish")
            cancellation?.finish(task)
            cancellation?.tracePhase("request.afterFinish")
            removeRangeFetch(task, result: result)
        }

        cancellation?.tracePhase("request.beforeWait")
        let wait = semaphore.wait(timeout: .now() + 60)
        cancellation?.tracePhase("request.afterWait")
        // A per-read cancellation wakes the waiter without retiring the
        // lifetime token. The caller (seek/stop) owns the retry/seek decision.
        if readCancellation.isCancelled(readTicket) {
            removeRangeFetch(task, result: result, abort: URLError(.cancelled))
            return .failure(HTTPReadCancelled())
        }
        // Cancellation wakes the waiter directly, even if Foundation has not
        // delivered completion. A late result is private to this request.
        if cancellation?.isCancelled == true {
            cancellation?.tracePhase("request.cancelObserved")
            removeRangeFetch(task, result: result, abort: URLError(.cancelled))
            return .failure(URLError(.cancelled))
        }
        if wait == .timedOut {
            task.cancel()
            removeRangeFetch(task, result: result, abort: URLError(.timedOut))
            return .failure(URLError(.timedOut))
        }

        let fetched = result.value()
        if let error = fetched.error {
            return .failure(error)
        }
        guard let http = fetched.response as? HTTPURLResponse,
              let data = fetched.data else {
            return .failure(URLError(.badServerResponse))
        }
        return .success((http, data, fetched.spool))
    }

    private func fail(_ error: Error) {
        lock.lock()
        if loadError == nil {
            loadError = error
        }
        lock.unlock()
    }

    /// `"bytes 0-1048575/5000000"` -> (start: 0, total: 5000000).
    static func parseContentRange(
        _ value: String?
    ) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let value else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let halves = parts[1].split(separator: "/")
        guard halves.count == 2 else { return nil }
        let bounds = halves[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0, end >= start else { return nil }
        if halves[1] == "*" { return (start, end, nil) }
        guard let total = Int64(halves[1]), total > end else { return nil }
        return (start, end, total)
    }
}

/// Adapted from the #320 laboratory token. One finite source, one serial
/// reader. No AVIO/decoder ownership crosses this boundary. The owner must
/// cancel before queuing teardown. Engine/host wiring is a later increment.
final class FiniteReadCancellation: @unchecked Sendable {
    /// Nanoseconds at which the last cancellation wake was delivered. Test-only
    /// observability for the bounded-prefetch gate; nil before the first cancel.
    private(set) var lastCancelWakeAt: UInt64?
    private let lock = NSLock()
    private var cancelled = false
    private var active: (task: URLSessionDataTask, wake: @Sendable () -> Void)?
    private let trace: (@Sendable (String, UInt64) -> Void)?

    // Optional numeric phase observer for the focused cancellation regression.
    // No observer is invoked while the token or stream lock is held.
    let prefetchEnabled: Bool
    let boundedReceiveEnabled: Bool
    let expandedPrefetch: Bool

    init(prefetchEnabled: Bool = false, boundedReceiveEnabled: Bool = false, expandedPrefetch: Bool = false,
         trace: (@Sendable (String, UInt64) -> Void)? = nil) {
        self.prefetchEnabled = prefetchEnabled
        self.boundedReceiveEnabled = boundedReceiveEnabled
        self.expandedPrefetch = expandedPrefetch && boundedReceiveEnabled
        self.trace = trace
    }

    func tracePhase(_ phase: String) {
        guard let trace else { return }
        trace(phase, DispatchTime.now().uptimeNanoseconds)
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = active
        active = nil
        lock.unlock()
        // Never execute Foundation cancellation while holding our token lock.
        // Signal first so the reader does not depend on completion delivery.
        if let pending {
            tracePhase("cancel.beforeSignal")
            pending.wake()
            let wokeAt = DispatchTime.now().uptimeNanoseconds
            lock.lock()
            lastCancelWakeAt = wokeAt
            lock.unlock()
            tracePhase("cancel.afterSignal")
            pending.task.cancel()
            tracePhase("cancel.afterTaskCancel")
        }
    }

    func start(_ task: URLSessionDataTask, waiter: DispatchSemaphore) -> Bool {
        start(task, wake: { waiter.signal() })
    }

    func start(_ task: URLSessionDataTask, wake: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        guard !cancelled, active == nil else {
            lock.unlock()
            task.cancel()
            return false
        }
        active = (task, wake)
        task.resume()
        lock.unlock()
        return true
    }

    func finish(_ task: URLSessionDataTask) {
        lock.lock()
        if active?.task === task { active = nil }
        lock.unlock()
    }

    // Only synchronous cache publication/byte copying. No network wait,
    // diagnostic callbacks or decoder destruction under this lock.
    func beginActive() -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return false
        }
        return true
    }

    func endActive() { lock.unlock() }
}

private struct PrefetchedRange {
    let offset: Int64
    let length: Int64
    let total: Int64
    let responseURL: URL
    let result: FetchResult
    let waiter: DispatchSemaphore
    let task: URLSessionDataTask
}

// Experimental #337 bounded-prefetch wake: a sticky, one-shot group shared
// by completion and cancellation. Unlike a counting semaphore, repeated
// notifications cannot accumulate credits. No network calls under its lock.
private final class B06SpeculativeWake: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var signalled = false

    init() { group.enter() }

    // Balance the enter even when a never-started task is discarded.
    deinit { signal() }

    func signal() {
        lock.lock()
        guard !signalled else { lock.unlock(); return }
        signalled = true
        lock.unlock()
        group.leave()
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        let result = group.wait(timeout: timeout)
        return result
    }
}

// Adapted from #252/#257: application-owned incremental accumulator.
// The default completion-body path remains unchanged unless opted in.
private final class FetchResult: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    let speculativeWake: B06SpeculativeWake?
    private let lock = NSLock()
    private let start: Int64
    private let end: Int64
    private let speculative: Bool
    private let budget: B06SpoolBudget
    private let transferBudget: B06TransferBudget
    private var reservedTransfer = 0
    private var body = Data()
    private var spool: B06DiskSpool?
    private var response: URLResponse?
    private var error: Error?
    private var completed = false
    private var rejected = false
    private var expected: Int64 = -1
    private var limit = 0
    private var accepted = 0

    init(start: Int64, end: Int64, speculative: Bool, budget: B06SpoolBudget,
         transferBudget: B06TransferBudget, boundedSpeculative: Bool) {
        self.start = start; self.end = end; self.speculative = speculative; self.budget = budget
        self.transferBudget = transferBudget
        speculativeWake = boundedSpeculative ? B06SpeculativeWake() : nil
    }

    deinit {
        if reservedTransfer > 0 { transferBudget.release(reservedTransfer) }
    }

    private func reserveTransfer(_ n: Int) -> Bool {
        guard n > 0, reservedTransfer == 0 else { return true }
        guard transferBudget.reserve(n) else {
            error = URLError(.resourceUnavailable)
            rejected = true
            return false
        }
        reservedTransfer = n
        return true
    }

    // Completion handler for the unchanged, non-opt-in path.
    func set(data: Data?, response: URLResponse?, error: Error?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        body = data ?? Data()
        self.response = response
        self.error = error ?? (data == nil ? URLError(.badServerResponse) : nil)
        completed = true
        lock.unlock()
        speculativeWake?.signal()
        done.signal()
    }

    func header(_ raw: URLResponse) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed, !rejected, let http = raw as? HTTPURLResponse else {
            rejected = true; return false
        }
        response = http
        switch http.statusCode {
        case 206:
            guard let range = HTTPStream.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                  range.start == start, range.end <= end,
                  range.end - range.start < 4 << 20 else {
                rejected = true; return false
            }
            expected = range.end - range.start + 1
            limit = Int(expected)
            if http.expectedContentLength >= 0 && http.expectedContentLength != expected {
                rejected = true; return false
            }
            guard reserveTransfer(limit) else { return false }
        case 200:
            // A speculative request must never download a whole resource.
            guard !speculative else { rejected = true; return false }
            expected = http.expectedContentLength
            if expected >= 0 && expected <= 2 << 20 {
                limit = 2 << 20
                let amount = expected >= 0 ? min(limit, Int(expected)) : limit
                guard reserveTransfer(amount) else { return false }
            } else {
                limit = 16 << 20
                guard expected <= Int64(limit) else { rejected = true; return false }
                do { spool = try B06DiskSpool(budget: budget) }
                catch { self.error = error; rejected = true; return false }
            }
        default:
            // Keep the existing numeric 400 diagnostic sample, never its
            // entire response body; do not poison retryable status handling.
            limit = 4096
        }
        return true
    }

    func receive(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed, !rejected, let http = response as? HTTPURLResponse else { return false }
        if http.statusCode != 200 && http.statusCode != 206 {
            let room = max(0, limit - body.count)
            if room > 0 { body.append(contentsOf: chunk.prefix(room)) }
            return true
        }
        guard chunk.count <= limit - accepted else {
            rejected = true; body = Data(); spool = nil; return false
        }
        if let spool {
            do { try spool.append(chunk) }
            catch { self.error = error; rejected = true; self.spool = nil; return false }
        } else {
            body.append(chunk)
        }
        accepted += chunk.count
        return true
    }

    func finish(_ error: Error?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        if self.error == nil { self.error = error }
        if !rejected, self.error == nil, let http = response as? HTTPURLResponse,
           http.statusCode == 200 || http.statusCode == 206 {
            if accepted == 0 || (expected >= 0 && Int64(accepted) != expected) {
                rejected = true
            }
        }
        if rejected { self.error = self.error ?? URLError(.badServerResponse) }
        if self.error != nil { body = Data(); spool = nil }
        let release = reservedTransfer
        reservedTransfer = 0
        lock.unlock()
        transferBudget.release(release)
        speculativeWake?.signal()
        done.signal()
    }

    func value() -> (data: Data?, response: URLResponse?, error: Error?, spool: B06DiskSpool?) {
        lock.lock(); defer { lock.unlock() }
        return (body, response, error, spool)
    }
}

// Same task registry as the #252 prototype. No callback owns the stream or AVIO.
private final class B06BoundedDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int: FetchResult] = [:]
    func register(_ task: URLSessionTask, _ result: FetchResult) {
        lock.lock(); pending[task.taskIdentifier] = result; lock.unlock()
    }
    func remove(_ task: URLSessionTask) {
        lock.lock(); pending.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }
    private func lookup(_ task: URLSessionTask) -> FetchResult? {
        lock.lock(); defer { lock.unlock() }; return pending[task.taskIdentifier]
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(lookup(dataTask)?.header(response) == true ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if lookup(dataTask)?.receive(data) != true { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lookup(task)?.finish(error)
    }
}

private struct B06SpoolQuotaError: Error {}

// B06 in-flight/wire budget: caps response bytes resident in memory across
// concurrent demand and speculative requests. It is a logical budget, not a
// physical RSS measurement; spooled bytes are covered by B06SpoolBudget.
final class B06TransferBudget: @unchecked Sendable {
    static let shared = B06TransferBudget(limit: 8 << 20)
    let limit: Int
    private let lock = NSLock()
    private var used = 0, peak = 0, denied = 0
    init(limit: Int) { precondition(limit > 0); self.limit = limit }
    func reserve(_ n: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard n >= 0, n <= limit - used else { denied += 1; return false }
        used += n; peak = max(peak, used); return true
    }
    func release(_ n: Int) {
        guard n > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        precondition(n <= used)
        used -= n
    }
    func snapshot() -> (used: Int, peak: Int, denied: Int) {
        lock.lock(); defer { lock.unlock() }
        return (used, peak, denied)
    }
}

// #258/#259 reservation ledger, process-local, not physical disk allocation.
// Failed cleanup keeps its reservation. No scan or recursive deletion.
final class B06SpoolBudget: @unchecked Sendable {
    static let shared = B06SpoolBudget(limit: 12 << 20)
    let limit: Int
    private let lock = NSLock()
    private var used = 0, peak = 0, denied = 0, cleanupFailures = 0
    private struct Retired {
        let identity: B06SpoolIdentity
        let bytes: Int
    }
    private var retired: [URL: Retired] = [:]
    init(limit: Int) { precondition(limit > 0); self.limit = limit }
    func reserve(_ n: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard n >= 0, n <= limit - used else { denied += 1; return false }
        used += n; peak = max(peak, used); return true
    }
    fileprivate func retireOrRelease(_ url: URL, identity: B06SpoolIdentity, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        precondition(bytes >= 0 && bytes <= used && retired[url] == nil)
        if Self.unlinkOwned(url, identity) { used -= bytes }
        else { retired[url] = Retired(identity: identity, bytes: bytes); cleanupFailures += 1 }
    }
    fileprivate func recordCleanupFailure() { lock.lock(); cleanupFailures += 1; lock.unlock() }
    // Only closed registered files; never remove unknown paths.
    func recoverRetired() -> Int {
        lock.lock(); defer { lock.unlock() }
        var count = 0
        for (url, entry) in Array(retired) {
            if Self.unlinkOwned(url, entry.identity) {
                used -= entry.bytes; retired.removeValue(forKey: url); count += 1
            }
        }
        return count
    }
    func snapshot() -> (used: Int, peak: Int, denied: Int, cleanupFailures: Int, retired: Int) {
        lock.lock(); defer { lock.unlock() }
        return (used, peak, denied, cleanupFailures, retired.count)
    }
    private static func unlinkOwned(_ url: URL, _ identity: B06SpoolIdentity) -> Bool {
        guard (try? B06SpoolIdentity.fromPath(url.path)) == identity,
              url.path.withCString({ Darwin.unlink($0) }) == 0 else { return false }
        _ = url.deletingLastPathComponent().path.withCString { Darwin.rmdir($0) }
        return true
    }
}

// #259 single-link file identity, private exclusively managed directory.
fileprivate struct B06SpoolIdentity: Equatable {
    let device: Int64
    let inode: UInt64
    private init(_ info: stat) throws {
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw URLError(.cannotRemoveFile)
        }
        device = Int64(info.st_dev); inode = UInt64(info.st_ino)
    }
    static func fromFD(_ fd: Int32) throws -> Self {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { throw URLError(.cannotOpenFile) }
        return try Self(info)
    }
    static func fromPath(_ path: String) throws -> Self {
        var info = stat()
        guard path.withCString({ Darwin.lstat($0, &info) }) == 0 else { throw URLError(.cannotOpenFile) }
        return try Self(info)
    }
}

// #257 spool with #258 reserve-before-write and #259 checked unlink.
// Exclusive creation, no mmap or full-file Data load. Owner transfers only
// after completion; no concurrent AVIO close from the cancellation caller.
private final class B06DiskSpool: @unchecked Sendable {
    private let url: URL
    private let file: FileHandle
    private let identity: B06SpoolIdentity
    private let budget: B06SpoolBudget
    private var reserved = 0
    private(set) var length = 0
    init(budget: B06SpoolBudget) throws {
        self.budget = budget
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b06-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("body")
        let fd = path.path.withCString { Darwin.open($0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600)) }
        guard fd >= 0 else {
            _ = directory.path.withCString { Darwin.rmdir($0) }
            throw URLError(.cannotCreateFile)
        }
        do {
            identity = try B06SpoolIdentity.fromFD(fd)
        } catch {
            _ = Darwin.close(fd)
            _ = path.path.withCString { Darwin.unlink($0) }
            _ = directory.path.withCString { Darwin.rmdir($0) }
            throw error
        }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        url = path
    }
    func append(_ data: Data) throws {
        guard budget.reserve(data.count) else { throw B06SpoolQuotaError() }
        reserved += data.count
        try file.write(contentsOf: data)
        length += data.count
    }
    func read(at offset: Int64, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        return try file.read(upToCount: count) ?? Data()
    }
    deinit {
        do {
            try file.close()
            budget.retireOrRelease(url, identity: identity, bytes: reserved)
        } catch { budget.recordCleanupFailure() }
    }
}

// G2.2 experimental identity/snapshot oracle extracted from #298–299.
// Caller supplies independent trusted digest and a dedicated finite token.
// Logical snapshot cap, not a total RSS/wire/time cap. Never reopen remote
// bytes based on this verdict. No automatic renewal or host adoption here.
enum FiniteSourceIdentity {
    enum IdentityVerdict: String {
        case match, mismatch, missingDigest, sizeMismatch, overBudget, readFailure
    }

    struct IdentityObservation {
        let verdict: IdentityVerdict
        let bytes: Int
        let snapshot: Data?

        fileprivate init(verdict: IdentityVerdict, bytes: Int, snapshot: Data? = nil) {
            self.verdict = verdict
            self.bytes = bytes
            self.snapshot = snapshot
        }
    }

    static func observeIdentity(
        url: URL, headers: [String: String] = [:], configuration: URLSessionConfiguration,
        cancellation: FiniteReadCancellation, expectedLength: Int, expectedDigest: Data?,
        byteBudget: Int = 16 << 20
    ) -> IdentityObservation {
        guard let expectedDigest, expectedDigest.count == 32 else {
            return .init(verdict: .missingDigest, bytes: 0)
        }
        guard expectedLength > 0, expectedLength <= min(byteBudget, 16 << 20) else {
            return .init(verdict: .overBudget, bytes: 0)
        }
        guard cancellation.boundedReceiveEnabled, !cancellation.prefetchEnabled, !cancellation.isCancelled else {
            return .init(verdict: .readFailure, bytes: 0)
        }
        let stream = HTTPStream(url: url, headers: headers, configuration: configuration,
                                cancellation: cancellation)
        let size = stream.seek(offset: 0, whence: 0x10000)
        guard !stream.hasError else { return .init(verdict: .readFailure, bytes: 0) }
        guard size == Int64(expectedLength) else {
            return .init(verdict: .sizeMismatch, bytes: 0)
        }
        var hash = SHA256()
        var snapshot = Data()
        snapshot.reserveCapacity(expectedLength)
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        var received = 0
        while received < expectedLength {
            let requested = min(bytes.count, expectedLength - received)
            let n = bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: requested)
            }
            guard n > 0, n <= requested, !stream.hasError else {
                return .init(verdict: .readFailure, bytes: received)
            }
            let chunk = Data(bytes.prefix(n))
            hash.update(data: chunk)
            snapshot.append(chunk)
            received += n
        }
        let end = bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 1)
        }
        guard end == 0, !stream.hasError else {
            return .init(verdict: .readFailure, bytes: received)
        }
        let match = Data(hash.finalize()) == expectedDigest
        guard cancellation.beginActive() else {
            return .init(verdict: .readFailure, bytes: received)
        }
        defer { cancellation.endActive() }
        return .init(verdict: match ? .match : .mismatch, bytes: received,
                     snapshot: match ? snapshot : nil)
    }

    // Experimental escaping ownership. Only a verified immutable snapshot
    // can create this lease; the decoder owner must close before removing it.
    final class LocalFileLease: @unchecked Sendable {
        let url: URL
        private let directory: URL
        private let lock = NSLock()
        private var removed = false

        fileprivate init(url: URL, directory: URL) {
            self.url = url
            self.directory = directory
        }

        // The lease's owner serializes decoder access. Failed removal is
        // retryable; no successful close is reported until deletion succeeds.
        func close() throws {
            lock.lock()
            defer { lock.unlock() }
            guard !removed else { return }
            do {
                try FileManager.default.removeItem(at: directory)
            } catch let error as NSError {
                guard error.domain == NSCocoaErrorDomain,
                      error.code == NSFileNoSuchFileError else { throw error }
            }
            removed = true
        }

        deinit { try? close() }
    }

    // Only this error means a temporary directory may remain. Callers
    // must not reuse their resource reservation after uncertain cleanup.
    struct LeaseCleanupFailure: Error {
        let directory: URL
        let underlying: Error
    }

    static func leaseVerifiedLocalFile(
        _ observation: IdentityObservation, ext: String,
        cancellation: FiniteReadCancellation
    ) throws -> LocalFileLease {
        guard observation.verdict == .match, let bytes = observation.snapshot,
              bytes.count == observation.bytes, !bytes.isEmpty, bytes.count <= 16 << 20,
              ["flac", "wav"].contains(ext) else { throw ApoloError.readFailed(code: -5) }
        guard !cancellation.isCancelled else { throw CancellationError() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("g22-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("snapshot").appendingPathExtension(ext)
        let lease = LocalFileLease(url: file, directory: directory)
        do {
            try bytes.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            guard try Data(contentsOf: file) == bytes else { throw ApoloError.readFailed(code: -5) }
            guard cancellation.beginActive() else { throw CancellationError() }
            defer { cancellation.endActive() }
            return lease
        } catch {
            let original = error
            do { try lease.close() }
            catch { throw LeaseCleanupFailure(directory: directory, underlying: error) }
            throw original
        }
    }

    // Reuse #299's scoped local handoff, for synchronous finite decoding only.
    // Body must close decoder/source before returning; no escaping file owner.
    // Private directory models remote mutation, not a hostile local writer.
    static func withVerifiedLocalFile<T>(
        _ observation: IdentityObservation, ext: String,
        cancellation: FiniteReadCancellation,
        _ body: (URL) throws -> T
    ) throws -> T {
        guard observation.verdict == .match, let bytes = observation.snapshot,
              bytes.count == observation.bytes, !bytes.isEmpty, bytes.count <= 16 << 20,
              ["flac", "wav"].contains(ext) else { throw ApoloError.readFailed(code: -5) }
        guard !cancellation.isCancelled else { throw CancellationError() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("g22-verified-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("snapshot").appendingPathExtension(ext)
        let result: T
        do {
            try bytes.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            guard try Data(contentsOf: file) == bytes else { throw ApoloError.readFailed(code: -5) }
            guard !cancellation.isCancelled else { throw CancellationError() }
            result = try body(file)
            guard !cancellation.isCancelled else { throw CancellationError() }
        } catch {
            // Report cleanup failure rather than silently leaking the copy.
            try FileManager.default.removeItem(at: directory)
            throw error
        }
        try FileManager.default.removeItem(at: directory)
        guard cancellation.beginActive() else { throw CancellationError() }
        defer { cancellation.endActive() }
        return result
    }


}

/// Owns the `AVIOContext`, its read buffer and the stream behind it.
final class HTTPTransport: @unchecked Sendable {
    private var avio: UnsafeMutablePointer<AVIOContext>?
    private var stream: HTTPStream?

    init?(stream: HTTPStream) {
        let bufferSize = 32 * 1024
        guard let buffer = av_malloc(bufferSize) else { return nil }
        let opaque = Unmanaged.passRetained(stream).toOpaque()
        guard let context = avio_alloc_context(
            buffer.assumingMemoryBound(to: UInt8.self),
            Int32(bufferSize),
            0,
            opaque,
            httpReadPacket,
            nil,
            httpSeek
        ) else {
            av_free(buffer)
            Unmanaged<HTTPStream>.fromOpaque(opaque).release()
            return nil
        }
        context.pointee.seekable = 1
        avio = context
        self.stream = stream
    }

    var context: UnsafeMutablePointer<AVIOContext>? {
        avio
    }

    var originalRepresentationMetadata: HTTPStream.OriginalRepresentation? {
        stream?.originalRepresentationMetadata
    }

    func cancelPendingRead() {
        stream?.cancelInFlightRead()
    }

    func close() {
        guard let avio else { return }
        let buffer = avio.pointee.buffer
        let opaque = avio.pointee.opaque
        var pointer: UnsafeMutablePointer<AVIOContext>? = avio
        avio_context_free(&pointer)
        self.avio = nil
        if let buffer {
            av_free(buffer)
        }
        if let opaque {
            Unmanaged<HTTPStream>.fromOpaque(opaque).release()
        }
        stream = nil
    }

    deinit {
        close()
    }
}

private let httpReadPacket: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UInt8>?,
    Int32
) -> Int32 = { opaque, buffer, size in
    guard let opaque, let buffer, size > 0 else { return 0 }
    let stream = Unmanaged<HTTPStream>
        .fromOpaque(opaque)
        .takeUnretainedValue()
    let read = stream.read(into: buffer, count: Int(size))
    if read > 0 {
        return Int32(read)
    }
    // The AVIO contract wants AVERROR_EOF, not 0. A failed download is EIO.
    return stream.hasError ? -5 : -541_478_725
}

private let httpSeek: @convention(c) (
    UnsafeMutableRawPointer?,
    Int64,
    Int32
) -> Int64 = { opaque, offset, whence in
    guard let opaque else { return -1 }
    let stream = Unmanaged<HTTPStream>
        .fromOpaque(opaque)
        .takeUnretainedValue()
    return stream.seek(offset: offset, whence: whence)
}

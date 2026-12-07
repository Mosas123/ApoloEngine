import Foundation
import CryptoKit
import AetherLibavformat
import AetherLibavutil

/// Synchronous, seekable byte source for FFmpeg's custom AVIO.
///
/// Reads go through `URLSession` with `Range` requests, one 1 MB window at a
/// time, so FFmpeg can start after the first chunk instead of waiting for the
/// whole file. Servers that ignore `Range` (200 with the full body) are
/// served from memory. Live/segmented streams are out of scope.
final class HTTPStream: @unchecked Sendable {
    private let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let diagnostics: AudioDiagnostics?
    private let cancellation: FiniteReadCancellation?
    private let chunkSize = 1 << 20
    private let lock = NSLock()

    private var totalSize: Int64?
    private var cache = Data()
    private var cacheStart: Int64 = 0
    private var fullData: Data?
    private var loadError: Error?
    private var position: Int64 = 0
    private var previousResponseURL: URL?
    // Serial AVIO owner; only the private result crosses into completion.
    private var prefetched: PrefetchedRange?
    private var prefetchSeekTarget: Int64?

    init(
        url: URL,
        headers: [String: String],
        configuration: URLSessionConfiguration = .default,
        diagnostics: AudioDiagnostics? = nil,
        cancellation: FiniteReadCancellation? = nil
    ) {
        self.url = url
        self.headers = headers
        self.diagnostics = diagnostics
        self.cancellation = cancellation
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        session = URLSession(configuration: configuration)
    }

    deinit {
        discardPrefetch()
        session.invalidateAndCancel()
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
        defer { cancellation?.endActive() }
        lock.lock()
        if let totalSize, target > totalSize {
            lock.unlock()
            return -1
        }
        let changed = target != position
        position = target
        lock.unlock()
        // The token lock must be released before finish/cancel of a slot.
        // Defer is still installed above, so discard lazily at the next miss;
        // a seek outside the slot cannot promote its bytes.
        if changed { prefetchSeekTarget = target }
        return target
    }

    private func ensureData(at start: Int64, needed: Int) -> Bool {
        if let target = prefetchSeekTarget {
            prefetchSeekTarget = nil
            if prefetched?.offset != target { discardPrefetch() }
        }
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
        let known = totalSize != nil || fullData != nil
        lock.unlock()
        if known { return }
        _ = fetch(from: 0)
    }

    // A brief CDN hiccup must not permanently poison the FFmpeg byte stream.
    // Retry the exact same Range; the read position only moves after bytes
    // have been copied to the decoder. Never retry authorization failures.
    private static let maxTransientRetries = 2

    private func fetch(from start: Int64) -> Bool {
        if promotePrefetch(at: start) { return true }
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

            case .success(let (http, data)):
                diagnostics?.emit(
                    "http.range start=\(start) status=\(http.statusCode) "
                        + "bytes=\(data.count) attempt=\(attempt + 1) "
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
                    fullData = data
                    totalSize = Int64(data.count)
                    cacheStart = 0
                    cache = data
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

        return request
    }

    // Reuses #321's one-window algorithm, with #320/#335's actual token.
    // There is one registered task per source: demand takes or discards the
    // speculative slot before registering another request.
    private func schedulePrefetch(start: Int64, total: Int64, responseURL: URL?) {
        guard let cancellation, cancellation.prefetchEnabled,
              prefetched == nil, start >= 0, start < total, let responseURL else { return }
        let length = min(Int64(chunkSize), total - start)
        let result = FetchResult()
        let waiter = DispatchSemaphore(value: 0)
        let request = rangeRequest(from: start, through: start + length - 1)
        let task = session.dataTask(with: request) { data, response, error in
            result.set(data: data, response: response, error: error)
            waiter.signal()
        }
        guard cancellation.start(task, waiter: waiter) else { return }
        prefetched = PrefetchedRange(offset: start, length: length, total: total,
                                     responseURL: responseURL, result: result,
                                     waiter: waiter, task: task)
        diagnostics?.emit("http.prefetch.launch start=\(start) bytes=\(length)")
    }

    private func discardPrefetch() {
        guard let slot = prefetched else { return }
        prefetched = nil
        slot.task.cancel()
        cancellation?.finish(slot.task)
        diagnostics?.emit("http.prefetch.discard start=\(slot.offset)")
    }

    private func promotePrefetch(at start: Int64) -> Bool {
        guard let slot = prefetched else { return false }
        guard slot.offset == start, let cancellation else {
            discardPrefetch()
            return false
        }
        prefetched = nil
        cancellation.tracePhase("prefetch.beforeWait")
        let ready = slot.waiter.wait(timeout: .now() + 5) == .success
        cancellation.tracePhase("prefetch.afterWait")
        if !ready || cancellation.isCancelled { slot.task.cancel() }
        cancellation.finish(slot.task)
        if cancellation.isCancelled { return false }
        let fetched = slot.result.value()
        guard ready, fetched.error == nil,
              let http = fetched.response as? HTTPURLResponse,
              http.statusCode == 206, http.url == slot.responseURL,
              let data = fetched.data, Int64(data.count) == slot.length,
              let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
              range.start == start, range.end == start + slot.length - 1,
              range.total == slot.total else {
            diagnostics?.emit("http.prefetch.fallback start=\(start)")
            return false
        }
        guard cancellation.beginActive() else { return false }
        lock.lock()
        let valid = totalSize == slot.total && loadError == nil
        if valid {
            cacheStart = start
            cache = data
        }
        lock.unlock()
        cancellation.endActive()
        guard valid else { return false }
        diagnostics?.emit("http.prefetch.hit start=\(start) bytes=\(data.count)")
        schedulePrefetch(start: range.end + 1, total: slot.total, responseURL: slot.responseURL)
        return true
    }

    private func requestRange(
        from start: Int64, through end: Int64
    ) -> Result<(HTTPURLResponse, Data), Error> {
        let request = rangeRequest(from: start, through: end)
        let result = FetchResult()
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            result.set(data: data, response: response, error: error)
            semaphore.signal()
        }
        if let cancellation {
            guard cancellation.start(task, waiter: semaphore) else {
                return .failure(URLError(.cancelled))
            }
        } else {
            task.resume()
        }
        defer {
            cancellation?.tracePhase("request.beforeFinish")
            cancellation?.finish(task)
            cancellation?.tracePhase("request.afterFinish")
        }

        cancellation?.tracePhase("request.beforeWait")
        let wait = semaphore.wait(timeout: .now() + 60)
        cancellation?.tracePhase("request.afterWait")
        // Cancellation wakes the waiter directly, even if Foundation has not
        // delivered completion. A late result is private to this request.
        if cancellation?.isCancelled == true {
            cancellation?.tracePhase("request.cancelObserved")
            return .failure(URLError(.cancelled))
        }
        if wait == .timedOut {
            task.cancel()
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
        return .success((http, data))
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
    private let lock = NSLock()
    private var cancelled = false
    private var active: (task: URLSessionDataTask, waiter: DispatchSemaphore)?
    private let trace: (@Sendable (String, UInt64) -> Void)?

    // Optional numeric phase observer for the focused cancellation regression.
    // No observer is invoked while the token or stream lock is held.
    let prefetchEnabled: Bool

    init(prefetchEnabled: Bool = false, trace: (@Sendable (String, UInt64) -> Void)? = nil) {
        self.prefetchEnabled = prefetchEnabled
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
            pending.waiter.signal()
            tracePhase("cancel.afterSignal")
            pending.task.cancel()
            tracePhase("cancel.afterTaskCancel")
        }
    }

    func start(_ task: URLSessionDataTask, waiter: DispatchSemaphore) -> Bool {
        lock.lock()
        guard !cancelled, active == nil else {
            lock.unlock()
            task.cancel()
            return false
        }
        active = (task, waiter)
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

private final class FetchResult: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var response: URLResponse?
    private var error: Error?

    func set(data: Data?, response: URLResponse?, error: Error?) {
        lock.lock()
        self.data = data
        self.response = response
        self.error = error
        lock.unlock()
    }

    func value() -> (data: Data?, response: URLResponse?, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (data, response, error)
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

import Foundation
import os

/// Minimal Range-aware HTTP fetcher that:
/// * always injects Bilibili's required UA + Referer
/// * uses a `default` URLSession (so iOS keeps it alive briefly when the
///   app drops to background, which combined with the `audio` background
///   mode keeps lock-screen audio playing without stalling)
/// * exposes a "race multiple URLs in parallel, take the first one whose
///   *Range probe* succeeds" primitive, mirroring the previous AVURLAsset
///   race so the new HLS proxy keeps the same CDN-selection guarantees.
final class ProxyURLLoader: @unchecked Sendable {
    static let shared = ProxyURLLoader()

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .default) {
        let cfg = configuration
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        cfg.httpAdditionalHeaders = BiliHTTP.headers
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: cfg)
    }

    struct RangeResponse {
        var data: Data
        let totalBytes: Int64?     // total resource size if Content-Range was present
        let statusCode: Int
        var validator: String? = nil
    }

    static func validatedRange(_ response: HTTPURLResponse, request: ClosedRange<UInt64>) throws -> Int64 {
        if response.statusCode == 200 { throw ProxyLoaderError.unsupportedRange }
        guard response.statusCode == 206 else {
            throw ProxyLoaderError.httpStatus(response.statusCode, host: response.url?.host ?? "?")
        }
        let parts = response.value(forHTTPHeaderField: "Content-Range")?.lowercased()
            .split(whereSeparator: { " -/".contains($0) }) ?? []
        guard parts.count == 4, parts[0] == "bytes",
              let first = UInt64(parts[1]), first == request.lowerBound,
              let last = UInt64(parts[2]), let size = Int64(parts[3]), size > 0,
              last == min(UInt64(size - 1), request.upperBound), first <= last else {
            throw ProxyLoaderError.invalidRange
        }
        return size
    }

    func fetch(url: URL, range: ClosedRange<UInt64>, priority: Float = URLSessionTask.highPriority,
               onReceive: (@Sendable (Int) -> Void)? = nil) async throws -> RangeResponse {
        try Task.checkCancellation()
        if url.isFileURL { return try fetchFile(url: url, range: range) }
        var req = URLRequest(url: url)
        req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: req)
        task.priority = priority
        let receiver = RangeReceiver(range: range, onReceive: onReceive)
        task.delegate = receiver
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let result = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    receiver.start(task, continuation: continuation)
                }
            } onCancel: { receiver.cancel(task) }
            try Task.checkCancellation()
            MediaNetwork.shared.record(url, elapsed: ProcessInfo.processInfo.systemUptime - start, bytes: result.data.count)
            return result
        } catch {
            try Task.checkCancellation()
            MediaNetwork.shared.record(url, elapsed: 0, bytes: 0)
            throw error
        }
    }

    func read(_ resource: MediaResource, urls: [URL], range: Range<Int64>,
              retain: Bool, automatic: Bool, onReceive: (@Sendable (Int) -> Void)? = nil) async throws -> Data {
        try await MediaByteStore.shared.read(resource, range: range, retain: retain) { [self] missing in
            var last: Error = ProxyLoaderError.allCandidatesFailed
            let candidates = automatic ? MediaNetwork.shared.rank(urls) : urls

            func fetchCandidate(_ url: URL, _ requested: Range<Int64>) async throws -> Data {
                let response = try await fetch(
                    url: url,
                    range: UInt64(requested.lowerBound)...UInt64(requested.upperBound - 1),
                    priority: retain ? URLSessionTask.highPriority : URLSessionTask.lowPriority,
                    onReceive: onReceive
                )
                guard response.totalBytes == resource.size,
                      resource.validator == nil || response.validator == resource.validator || automatic else {
                    throw ProxyLoaderError.invalidRange
                }
                return response.data
            }

            // BiCoBiCo keeps the current route alive while probing a second
            // route and only hands over after a candidate prefix is ready.
            // The local proxy cannot splice two TCP streams directly, so we
            // apply the same bounded probe at the next media range boundary.
            // Only a short window after a real stall enables this extra
            // request, keeping normal playback's traffic unchanged.
            if automatic,
               candidates.count > 1,
               MediaNetwork.shared.shouldProbeAlternateRoutes {
                let probeLength = min(Int64(256 * 1024), Int64(missing.count))
                let probeRange = missing.lowerBound..<(missing.lowerBound + probeLength)
                do {
                    let race = try await raceProbe(
                        urls: Array(candidates.prefix(2)),
                        range: UInt64(probeRange.lowerBound)...UInt64(probeRange.upperBound - 1),
                        automatic: true
                    )
                    guard race.totalBytes == resource.size,
                          resource.validator == nil || race.validator == resource.validator || automatic else {
                        throw ProxyLoaderError.invalidRange
                    }
                    if let original = candidates.first, original != race.winnerURL {
                        AppLog.info("player", "卡顿后切换媒体线路", metadata: [
                            "from": Self.displayHost(original),
                            "to": Self.displayHost(race.winnerURL),
                            "probeBytes": String(race.data.count),
                        ])
                    }
                    // The race did not feed the loading meter because a
                    // losing request may have delivered bytes as well. Count
                    // only the winner's accepted prefix.
                    onReceive?(race.data.count)
                    if probeRange.upperBound == missing.upperBound {
                        return race.data
                    }
                    let tailRange = probeRange.upperBound..<missing.upperBound
                    var tailCandidates = [race.winnerURL]
                    tailCandidates.append(contentsOf: candidates.filter { $0 != race.winnerURL })
                    for candidate in tailCandidates {
                        do {
                            let tail = try await fetchCandidate(candidate, tailRange)
                            var combined = race.data
                            combined.append(tail)
                            return combined
                        } catch {
                            try Task.checkCancellation()
                            last = error
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    last = error
                }
            }

            for url in candidates {
                do {
                    return try await fetchCandidate(url, missing)
                } catch {
                    try Task.checkCancellation()
                    last = error
                }
            }
            throw last
        }
    }

    private func fetchFile(url: URL, range: ClosedRange<UInt64>?) throws -> RangeResponse {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = Int64(values.fileSize ?? 0)
        guard fileSize > 0 else {
            throw ProxyLoaderError.emptyFile(url.path)
        }
        let lower: UInt64
        let upper: UInt64
        if let range {
            lower = range.lowerBound
            upper = min(range.upperBound, UInt64(fileSize - 1))
            guard lower <= upper else {
                throw ProxyLoaderError.invalidRange
            }
        } else {
            lower = 0
            upper = UInt64(fileSize - 1)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: lower)
        let length = Int(upper - lower + 1)
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw ProxyLoaderError.invalidRange
        }
        return RangeResponse(data: data, totalBytes: fileSize, statusCode: range == nil ? 200 : 206)
    }

    /// Start one request. Only a slow automatic selection warrants a second
    /// concurrent probe. After a failed pair try the remaining hosts in order.
    func raceProbe(urls: [URL], range: ClosedRange<UInt64>, automatic: Bool = true,
                   onReceive: (@Sendable (Int) -> Void)? = nil) async throws -> ProbeRaceOutcome {
        let candidates = automatic ? MediaNetwork.shared.rank(urls) : urls
        let started = ProcessInfo.processInfo.systemUptime
        var attempts: [String] = []
        var last: Error = ProxyLoaderError.allCandidatesFailed
        var ignoredRange = false
        let width = automatic && MediaNetwork.shared.mode != .constrained ? 2 : 1
        for index in stride(from: 0, to: candidates.count, by: width) {
            try Task.checkCancellation()
            typealias Attempt = (URL, Int, Result<RangeResponse, Error>)
            let winner = await withTaskGroup(of: Attempt.self, returning: ProbeRaceOutcome?.self) { group in
                for (slot, url) in candidates.dropFirst(index).prefix(width).enumerated() {
                    group.addTask { [self] in
                        do {
                            if slot > 0 { try await Task.sleep(for: .milliseconds(180)) }
                            let start = ProcessInfo.processInfo.systemUptime
                            let response = try await fetch(url: url, range: range, onReceive: onReceive)
                            return (url, Int((ProcessInfo.processInfo.systemUptime - start) * 1000), .success(response))
                        } catch { return (url, 0, .failure(error)) }
                    }
                }
                for await (url, elapsed, result) in group {
                    switch result {
                    case .success(let response):
                        group.cancelAll()
                        attempts.append("\(Self.displayHost(url)) \(elapsed)ms ok")
                        return ProbeRaceOutcome(winnerURL: url, winnerElapsedMs: elapsed,
                            raceMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000),
                            data: response.data, totalBytes: response.totalBytes, attempts: attempts,
                            validator: response.validator)
                    case .failure(let error):
                        if case ProxyLoaderError.unsupportedRange = error { ignoredRange = true }
                        last = error
                        attempts.append("\(Self.displayHost(url)) \(Self.debugSummary(of: error))")
                    }
                }
                return nil
            }
            if let winner { return winner }
        }
        try Task.checkCancellation()
        if ignoredRange { throw ProxyLoaderError.unsupportedRange }
        throw last
    }

    static func debugSummary(of error: Error) -> String {
        if let proxy = error as? ProxyLoaderError, let s = proxy.errorDescription {
            return s
        }
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code) \(ns.localizedDescription)"
    }

    static func displayHost(_ url: URL) -> String {
        url.isFileURL ? "local-file" : (url.host ?? "?")
    }
}

struct ProbeRaceOutcome {
    let winnerURL: URL
    let winnerElapsedMs: Int
    let raceMs: Int
    var data: Data
    let totalBytes: Int64?
    let attempts: [String]
    var validator: String? = nil
}

enum ProxyLoaderError: Error, LocalizedError {
    case unexpectedResponse
    case httpStatus(Int, host: String)
    case allCandidatesFailed
    case emptyFile(String)
    case unsupportedRange
    case invalidRange

    var errorDescription: String? {
        switch self {
        case .unexpectedResponse:
            return "上游返回了非 HTTP 响应"
        case .httpStatus(let code, let host):
            return "上游返回 HTTP \(code) (\(host))"
        case .allCandidatesFailed:
            return "所有候选 CDN 均失败"
        case .emptyFile(let path):
            return "本地文件为空: \(path)"
        case .unsupportedRange: return "服务器不支持分段请求"
        case .invalidRange:
            return "媒体分段范围或文件版本不一致"
        }
    }
}

/// Reject ignored ranges before buffering an entire video. URLSession delivers
/// all callbacks for a task on its serial delegate queue.
private final class RangeReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let range: ClosedRange<UInt64>
    private var result: ProxyURLLoader.RangeResponse?
    private var error: Error?
    private var expected = 0
    private var completion: CheckedContinuation<ProxyURLLoader.RangeResponse, Error>?
    private enum State { case pending, running, cancelled }
    private let state = OSAllocatedUnfairLock(initialState: State.pending)

    private let onReceive: (@Sendable (Int) -> Void)?

    init(range: ClosedRange<UInt64>, onReceive: (@Sendable (Int) -> Void)?) {
        self.range = range
        self.onReceive = onReceive
    }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<ProxyURLLoader.RangeResponse, Error>) {
        // A cancelled suspended URLSessionTask can deliver its completion
        // before the continuation exists. Only start or cancel after installing it.
        let cancelled = state.withLock { state in
            completion = continuation
            if state == .cancelled { return true }
            state = .running
            return false
        }
        if cancelled { task.cancel() } else { task.resume() }
    }

    func cancel(_ task: URLSessionDataTask) {
        let running = state.withLock { state in
            defer { state = .cancelled }
            return state == .running
        }
        if running { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw ProxyLoaderError.unexpectedResponse }
            let size = try ProxyURLLoader.validatedRange(http, request: range)
            expected = Int(min(UInt64(size - 1), range.upperBound) - range.lowerBound + 1)
            let etag = http.value(forHTTPHeaderField: "ETag").flatMap { $0.hasPrefix("W/") ? nil : $0 }
            result = .init(data: Data(), totalBytes: size, statusCode: 206,
                           validator: etag ?? http.value(forHTTPHeaderField: "Last-Modified"))
            completionHandler(.allow)
        } catch {
            self.error = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let count = result?.data.count, count + data.count <= expected else {
            error = ProxyLoaderError.invalidRange
            dataTask.cancel()
            return
        }
        result?.data.append(data)
        onReceive?(data.count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { completion = nil }
        if let failure = self.error ?? error { completion?.resume(throwing: failure) }
        else if let result, result.data.count == expected { completion?.resume(returning: result) }
        else { completion?.resume(throwing: ProxyLoaderError.invalidRange) }
    }
}

import Foundation
import Network
import CryptoKit
import os
#if canImport(UIKit)
import UIKit
#endif

/// A shared policy keeps retained player pages and the offline queue within one budget.
final class MediaNetwork: @unchecked Sendable {
    static let shared = MediaNetwork()
    /// Posted after the active interface or path status changes. A listener
    /// being alive does not mean its existing upstream TCP connections are
    /// still usable after Wi‑Fi/cellular handoff.
    static let pathDidChangeNotification = Notification.Name("IbiliMediaNetworkPathDidChange")
    enum Mode {
        case wifi, metered, constrained
        var cacheBytes: Int { (self == .wifi ? 64 : self == .metered ? 32 : 16) << 20 }
        var forwardSeconds: Double { self == .wifi ? 25 : self == .metered ? 10 : 5 }
        var historySeconds: Double { self == .wifi ? 90 : self == .metered ? 45 : 20 }
        var downloadLimit: Int { self == .wifi ? 6 : self == .metered ? 2 : 1 }
    }

    private struct State {
        var mode = Mode.metered
        var scores: [String: Double] = [:]
        var waiting = Set<UUID>()
        var activeUntil: TimeInterval = 0
        var pathSignature: String?
        var alternateProbeUntil: TimeInterval = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let mode: Mode = path.isConstrained ? .constrained :
                (path.isExpensive || path.usesInterfaceType(.cellular) ? .metered : .wifi)
            let interfaces = [
                "wifi=\(path.usesInterfaceType(.wifi))",
                "cellular=\(path.usesInterfaceType(.cellular))",
                "wired=\(path.usesInterfaceType(.wiredEthernet))",
            ].joined(separator: ",")
            let signature = "\(String(describing: path.status))|\(path.isExpensive)|\(path.isConstrained)|\(interfaces)"
            let changed = self?.state.withLock { state -> Bool in
                let changed = state.pathSignature != nil && state.pathSignature != signature
                state.pathSignature = signature
                state.mode = mode
                state.scores.removeAll()
                return changed
            } ?? false
            if changed, path.status == .satisfied {
                NotificationCenter.default.post(name: Self.pathDidChangeNotification, object: nil,
                                                userInfo: ["status": String(describing: path.status)])
            }
            Task { await MediaByteStore.shared.trim(to: mode.cacheBytes) }
        }
        monitor.start(queue: DispatchQueue(label: "ibili.media.path"))
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: nil) { _ in
            Task { await MediaByteStore.shared.trim(to: 0) }
        }
        #endif
    }

    var mode: Mode { state.withLock { $0.mode } }
    var downloadLimit: Int {
        state.withLock {
            if !$0.waiting.isEmpty { return 1 }
            let playing = $0.activeUntil > ProcessInfo.processInfo.systemUptime
            return playing ? max(1, $0.mode.downloadLimit / 2) : $0.mode.downloadLimit
        }
    }

    func waiting(_ id: UUID, _ waiting: Bool) {
        state.withLock {
            if waiting { $0.waiting.insert(id) } else { $0.waiting.remove(id) }
        }
    }

    func waitForConnection() async throws {
        try await Task.sleep(for: .seconds(1))
        while monitor.currentPath.status != .satisfied {
            try await Task.sleep(for: .seconds(1))
        }
    }

    func waitUntilSatisfied(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if monitor.currentPath.status == .satisfied { return true }
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return false }
        }
        return monitor.currentPath.status == .satisfied
    }

    func playbackDemand() {
        state.withLock { $0.activeUntil = ProcessInfo.processInfo.systemUptime + 4 }
    }

    /// A stalled AVPlayer item does not necessarily mean that the current
    /// CDN request failed. The socket can remain open while delivering bytes
    /// too slowly. Keep a short probe window so the next media range can
    /// compare another candidate before committing to the old route again.
    func notePlaybackStall() {
        state.withLock { state in
            state.alternateProbeUntil = max(
                state.alternateProbeUntil,
                ProcessInfo.processInfo.systemUptime + 20
            )
        }
    }

    var shouldProbeAlternateRoutes: Bool {
        state.withLock { state in
            state.mode == .wifi
                && state.alternateProbeUntil > ProcessInfo.processInfo.systemUptime
        }
    }

    func rank(_ urls: [URL]) -> [URL] {
        state.withLock { state in
            urls.enumerated().sorted {
                let a = state.scores[$0.element.host ?? ""] ?? 0.7
                let b = state.scores[$1.element.host ?? ""] ?? 0.7
                return a == b ? $0.offset < $1.offset : a < b
            }.map(\.element)
        }
    }

    func record(_ url: URL, elapsed: Double, bytes: Int) {
        guard let host = url.host else { return }
        // Compare time per MiB for large transfers, latency for small probes.
        let cost = bytes == 0 ? 8 : min(8, elapsed / max(0.25, Double(bytes) / 1048576))
        state.withLock {
            let old = $0.scores[host] ?? cost
            $0.scores[host] = bytes == 0 ? cost : old * 0.6 + cost * 0.4
        }
    }
}

struct MediaResource: Hashable, Codable, Sendable {
    let path: String
    let size: Int64
    let validator: String?
    let prefix: String

    init(url: URL, size: Int64, validator: String?, head: Data) {
        // Without a validator, keep separate entries when
        // URLs rotate. Never persist the query string in the checkpoint.
        path = validator == nil ? Self.digest(Data(url.absoluteString.utf8)) : url.path
        self.size = size
        self.validator = validator
        prefix = Self.digest(head.prefix(4096))
    }

    static func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }
}

/// Exclusive upper bounds internally. Identical and partially overlapping requests
/// share work. A cancelled prefetch cannot cancel a still-needed player read.
actor MediaByteStore {
    static let shared = MediaByteStore()
    typealias Fetch = @Sendable (Range<Int64>) async throws -> Data
    private struct Key: Hashable {
        let resource: MediaResource
        let range: Range<Int64>
    }
    private struct Block {
        let data: Data
        var accessed: TimeInterval
    }
    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var consumers: [UUID: CheckedContinuation<Data, Error>]
        var retain: Bool
    }
    private struct DiskBlock {
        let file: URL
        let digest: String
    }
    private var blocks: [Key: Block] = [:]
    private var disk: [Key: DiskBlock] = [:]
    private var flights: [Key: Flight] = [:]
    private var bytes = 0
    private let limit: Int?
    init(limit: Int? = nil) { self.limit = limit }

    func publish(_ resource: MediaResource, range: Range<Int64>, file: URL, digest: String) {
        disk[Key(resource: resource, range: range)] = DiskBlock(file: file, digest: digest)
    }

    func unpublish(_ file: URL) {
        disk = disk.filter { $0.value.file != file }
    }

    func seed(_ resource: MediaResource, data: Data) {
        insert(data, key: Key(resource: resource, range: 0..<Int64(data.count)))
    }

    func trim(to target: Int) {
        while bytes > target, let key = blocks.min(by: { $0.value.accessed < $1.value.accessed })?.key {
            bytes -= blocks.removeValue(forKey: key)!.data.count
        }
    }

    private func insert(_ data: Data, key: Key) {
        let budget = limit ?? MediaNetwork.shared.mode.cacheBytes
        guard !data.isEmpty, data.count <= budget else { return }
        bytes -= blocks.removeValue(forKey: key)?.data.count ?? 0
        trim(to: budget - data.count)
        blocks[key] = Block(data: data, accessed: ProcessInfo.processInfo.systemUptime)
        bytes += data.count
    }

    func read(_ resource: MediaResource, range: Range<Int64>, retain: Bool,
              fetch: @escaping Fetch) async throws -> Data {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= resource.size else {
            throw ProxyLoaderError.invalidRange
        }
        var result = Data()
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            try Task.checkCancellation()
            let now = ProcessInfo.processInfo.systemUptime
            let history = MediaNetwork.shared.mode.historySeconds
            let end = range.upperBound
            var next = end
            func match(_ key: Key) -> Bool {
                guard key.resource == resource else { return false }
                if key.range.lowerBound > cursor { next = min(next, key.range.lowerBound) }
                return key.range.contains(cursor)
            }
            let key: Key
            let data: Data
            if let cached = blocks.keys.first(where: { now - blocks[$0]!.accessed <= history && match($0) }) {
                blocks[cached]?.accessed = now
                key = cached
                data = blocks[cached]!.data
            } else if retain, let saved = disk.keys.first(where: match), let record = disk[saved] {
                do {
                    data = try await BlockingWorkQueue.files.run {
                        let handle = try FileHandle(forReadingFrom: record.file)
                        defer { try? handle.close() }
                        try handle.seek(toOffset: UInt64(saved.range.lowerBound))
                        let piece = try handle.read(upToCount: saved.range.count) ?? Data()
                        guard MediaResource.digest(piece) == record.digest else { throw ProxyLoaderError.invalidRange }
                        return piece
                    }
                    key = saved
                    insert(data, key: saved)
                } catch {
                    try Task.checkCancellation()
                    disk[saved] = nil
                    continue
                }
            } else {
                key = flights.keys.first(where: match) ?? Key(resource: resource, range: cursor..<next)
                data = try await join(key, retain: retain, fetch: fetch)
            }
            let upper = min(key.range.upperBound, end)
            let start = data.startIndex + Int(cursor - key.range.lowerBound)
            if cursor == range.lowerBound, upper == end, data.count == range.count { return data }
            result.append(data[start..<(start + Int(upper - cursor))])
            cursor = upper
        }
        return result
    }

    private func join(_ key: Key, retain: Bool, fetch: @escaping Fetch) async throws -> Data {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.consumers[waiter] = continuation
                    if retain { flights[key]?.retain = true }
                    return
                }
                let id = UUID()
                let task = Task {
                    do {
                        let data = try await fetch(key.range)
                        guard data.count == key.range.count else { throw ProxyLoaderError.invalidRange }
                        finish(key, id: id, result: .success(data))
                    } catch { finish(key, id: id, result: .failure(error)) }
                }
                flights[key] = Flight(id: id, task: task, consumers: [waiter: continuation], retain: retain)
            }
        } onCancel: {
            Task { await self.leave(key, waiter: waiter) }
        }
    }

    private func leave(_ key: Key, waiter: UUID) {
        guard let consumer = flights[key]?.consumers.removeValue(forKey: waiter) else { return }
        consumer.resume(throwing: CancellationError())
        if flights[key]?.consumers.isEmpty == true { flights.removeValue(forKey: key)?.task.cancel() }
    }

    private func finish(_ key: Key, id: UUID, result: Result<Data, Error>) {
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        if flight.retain, case .success(let data) = result { insert(data, key: key) }
        for consumer in flight.consumers.values { consumer.resume(with: result) }
    }
}

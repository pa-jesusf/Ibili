import Foundation

actor SponsorBlockRepository {
    typealias Fetch = @Sendable (SponsorVideoKey, TaskPriority) async throws -> SponsorAnnotations
    typealias FetchLabels = @Sendable (String) async throws -> SponsorLabelBucket
    @MainActor private static var repositories: [String: SponsorBlockRepository] = [:]

    @MainActor static func forServer(_ server: String) -> SponsorBlockRepository {
        forServers([server])
    }

    @MainActor static func forServers(_ servers: [String]) -> SponsorBlockRepository {
        var seen = Set<String>()
        let normalized = servers.compactMap { value -> String? in
            guard let normalized = SponsorServer.normalize(value), seen.insert(normalized).inserted else { return nil }
            return normalized
        }
        let selected = normalized.isEmpty ? [SponsorServer.community] : normalized
        let key = selected.joined(separator: "\n")
        if let existing = repositories[key] { return existing }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let primary = selected[0]
        let folder = selected.count == 1 && primary == SponsorServer.community
            ? "Ibili/SponsorSegments"
            : "Ibili/SponsorServers/\(SponsorServer.digest(key))"
        let repo = SponsorBlockRepository(directory: caches.appendingPathComponent(folder), server: primary,
            fetchLabels: { prefix in
                await Self.fetchLabels(prefix: prefix, servers: selected)
            },
            fetch: { key, priority in
                try await Self.fetchAnnotations(key: key, servers: selected, priority: priority)
            })
        repositories[key] = repo
        return repo
    }

    nonisolated private static func fetchAnnotations(key: SponsorVideoKey, servers: [String], priority: TaskPriority) async throws -> SponsorAnnotations {
        let results = await withTaskGroup(of: Result<SponsorAnnotations, Error>.self, returning: [Result<SponsorAnnotations, Error>].self) { group in
            for server in servers {
                group.addTask {
                    do {
                        return .success(try await CoreClient.shared.fetchSponsorAnnotations(key, server: server, priority: priority))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var values: [Result<SponsorAnnotations, Error>] = []
            for await value in group { values.append(value) }
            return values
        }
        let annotations = results.compactMap { if case .success(let value) = $0 { return value } else { return nil } }
        guard !annotations.isEmpty else {
            throw results.compactMap { if case .failure(let error) = $0 { return error } else { return nil } }.first
                ?? CoreError(category: "network", message: "所有空降助手来源均不可用", code: nil)
        }
        return merge(annotations)
    }

    nonisolated private static func fetchLabels(prefix: String, servers: [String]) async -> SponsorLabelBucket {
        let results = await withTaskGroup(of: Result<SponsorLabelBucket, Error>.self, returning: [Result<SponsorLabelBucket, Error>].self) { group in
            for server in servers {
                group.addTask {
                    do { return .success(try await CoreClient.shared.fetchSponsorLabels(prefix: prefix, server: server)) }
                    catch { return .failure(error) }
                }
            }
            var values: [Result<SponsorLabelBucket, Error>] = []
            for await value in group { values.append(value) }
            return values
        }
        var labels: [String: SponsorVideoLabel] = [:]
        var hasSupported = false
        var hasMissing = false
        for result in results {
            guard case .success(let bucket) = result else { continue }
            switch bucket.status {
            case .supported:
                hasSupported = true
                for label in bucket.labels ?? [] { labels[label.bvid] = label }
            case .missing: hasMissing = true
            case .unsupported: break
            }
        }
        if hasSupported {
            return SponsorLabelBucket(status: labels.isEmpty ? .missing : .supported,
                                      labels: labels.values.sorted { $0.bvid < $1.bvid })
        }
        return SponsorLabelBucket(status: hasMissing ? .missing : .unsupported, labels: nil)
    }

    /// Merge equivalent marks from independent services. A duplicate UUID is
    /// always the same annotation. Mirrors that generated a new UUID for an
    /// overlapping range are merged only when most of the shorter range is
    /// covered, preserving neighboring marks with the same category.
    nonisolated static func merge(_ values: [SponsorAnnotations]) -> SponsorAnnotations {
        var segments: [SponsorSegment] = []
        var fullLabel: SponsorCategory?
        for value in values {
            if let category = value.fullLabel {
                if category == .sponsor || fullLabel == nil { fullLabel = category }
            }
            for incoming in value.segments where incoming.start.isFinite && incoming.end.isFinite && incoming.end > incoming.start {
                if let duplicate = segments.firstIndex(where: { $0.id == incoming.id && $0.cid == incoming.cid }) {
                    let current = segments[duplicate]
                    segments[duplicate] = SponsorSegment(id: current.id, cid: current.cid,
                        category: current.category,
                        start: min(current.start, incoming.start), end: max(current.end, incoming.end),
                        videoDuration: max(current.videoDuration, incoming.videoDuration))
                    continue
                }
                if let overlap = segments.firstIndex(where: { current in
                    guard current.cid == incoming.cid, current.category == incoming.category else { return false }
                    let shared = min(current.end, incoming.end) - max(current.start, incoming.start)
                    let shorter = min(current.end - current.start, incoming.end - incoming.start)
                    return shared > 0 && shorter > 0 && shared / shorter >= 0.6
                }) {
                    let current = segments[overlap]
                    segments[overlap] = SponsorSegment(id: current.id, cid: current.cid,
                        category: current.category,
                        start: min(current.start, incoming.start), end: max(current.end, incoming.end),
                        videoDuration: max(current.videoDuration, incoming.videoDuration))
                } else {
                    segments.append(incoming)
                }
            }
        }
        segments.sort {
            if $0.start == $1.start { return $0.end < $1.end }
            return $0.start < $1.start
        }
        return SponsorAnnotations(segments: segments, fullLabel: fullLabel)
    }

    private let server: String
    private let fetchLabels: FetchLabels?
    private var buckets: [String: (labels: [SponsorVideoLabel]?, expires: Date)] = [:]
    private var labelFlight: (id: UUID, prefix: String, task: Task<SponsorLabelBucket, Error>)?
    // nil once a valid labels response has confirmed support.
    private var unconfirmedMisses: Int? = 0
    private var nextProbe = Date.distantPast
    static let offlineFileName = "sponsor_segments.json"
    private let store: SponsorCacheStore
    private var activeLabelLookups = 0
    private let fetch: Fetch
    private var memory: [SponsorVideoKey: SponsorSnapshot] = [:]
    private var flights: [SponsorVideoKey: (id: UUID, task: Task<SponsorSnapshot, Error>)] = [:]
    private var epoch = 0

    init(directory: URL, server: String = SponsorServer.community, fetchLabels: FetchLabels? = nil,
         fetch: @escaping Fetch) {
        self.server = server
        self.fetchLabels = fetchLabels
        store = SponsorCacheStore(directory: directory)
        self.fetch = fetch
    }

    func cached(_ key: SponsorVideoKey, offlineDirectory: URL? = nil) async -> SponsorSnapshot? {
        guard key.isValid else { return nil }
        if offlineDirectory == nil, let value = memory[key] { return value }
        let expected = epoch
        let disk = await store.read(key, offlineDirectory: offlineDirectory)
        guard epoch == expected else { return nil }
        if offlineDirectory == nil, let current = memory[key] { return current }
        if offlineDirectory == nil, let disk { memory[key] = disk }
        return disk
    }

    func label(for card: SponsorVideoKey) async -> SponsorCategory? {
        guard card.hasValidBVID else { return nil }
        // Bound background work for visible badges. Waiting rows
        // cancel on reuse; playback refreshes bypass this limit.
        while activeLabelLookups >= 2 {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        activeLabelLookups += 1
        defer { activeLabelLookups -= 1 }

        if let labels = await prefixLabels(for: card.bvid) {
            return labels.first { $0.bvid == card.bvid }?.category
        }
        // No bulk endpoint: only show explicit full labels already synced during playback.
        // Scrolling must not issue a detail + segment request for every visible card.
        guard card.isValid else { return nil }
        return await cached(card)?.fullLabel
    }

    // Some compatible servers return 404 for an empty prefix. That response only
    // describes this prefix. A 405/501 explicitly disables the route for the server.
    private func prefixLabels(for bvid: String) async -> [SponsorVideoLabel]? {
        guard let fetchLabels else { return nil }
        let prefix = String(SponsorServer.digest(bvid).prefix(4))
        let expected = epoch
        while !Task.isCancelled, epoch == expected {
            if let bucket = buckets[prefix], bucket.expires > Date() { return bucket.labels }
            guard Date() >= nextProbe else { return nil }
            if labelFlight == nil {
                labelFlight = (UUID(), prefix, Task { try await fetchLabels(prefix) })
            }
            guard let flight = labelFlight else { return nil }
            let result = await flight.task.result
            if labelFlight?.id == flight.id {
                labelFlight = nil
                switch result {
                case .success(let bucket) where bucket.status != .unsupported:
                    if bucket.status == .supported {
                        unconfirmedMisses = nil
                    } else if let misses = unconfirmedMisses {
                        unconfirmedMisses = misses + 1
                        // An undefined route can also return 404 for every prefix.
                        if misses >= 1 { nextProbe = Date().addingTimeInterval(60) }
                    }
                    if buckets.count >= 512, let oldest = buckets.min(by: { $0.value.expires < $1.value.expires })?.key {
                        buckets[oldest] = nil
                    }
                    let labels = unconfirmedMisses == nil ? (bucket.labels ?? []) : nil
                    buckets[flight.prefix] = (labels, Date().addingTimeInterval(3600))
                case .success:
                    buckets.removeAll()
                    unconfirmedMisses = 0
                    nextProbe = Date().addingTimeInterval(3600)
                case .failure:
                    nextProbe = Date().addingTimeInterval(60)
                }
            }
        }
        return nil
    }

    func refresh(_ key: SponsorVideoKey, priority: TaskPriority = .userInitiated) async throws -> SponsorSnapshot {
        guard key.isValid else { throw CoreError(category: "invalid_argument", message: "无效的视频标识", code: nil) }
        if let flight = flights[key] { return try await flight.task.value }
        let expected = epoch
        let id = UUID()
        let fetch = self.fetch
        let task = Task {
            let annotations = try await fetch(key, priority)
            return SponsorSnapshot(server: server, schemaVersion: 2, key: key, fetchedAt: Date(), segments: annotations.segments,
                                  fullLabel: annotations.fullLabel)
        }
        flights[key] = (id, task)
        do {
            let result = try await task.value
            if expected == epoch, flights[key]?.id == id {
                memory[key] = result
                flights[key] = nil
                // Cache capacity is bounded independently of the number of played videos.
                if memory.count > 500 {
                    let oldest = memory.min { $0.value.fetchedAt < $1.value.fetchedAt }?.key
                    if let oldest { memory[oldest] = nil }
                }
                await store.write(result, epoch: expected)
            }
            return result
        } catch {
            if flights[key]?.id == id { flights[key] = nil }
            throw error
        }
    }

    func pin(_ snapshot: SponsorSnapshot, to directory: URL) async {
        await store.pin(snapshot, to: directory)
    }

    func cachedInMemory(_ key: SponsorVideoKey) -> SponsorSnapshot? { memory[key] }

    func clear() async {
        epoch += 1
        labelFlight?.task.cancel()
        labelFlight = nil
        buckets.removeAll()
        unconfirmedMisses = 0
        nextProbe = .distantPast
        memory.removeAll()
        // Old readers may still finish, but cannot restore the cleared cache.
        flights.removeAll()
        store.invalidate(to: epoch)
        await store.clear()
    }
}

/// File IO stays off the main actor. The lock also protects clear/write ordering
/// across actor suspension points; stale in-flight results cannot resurrect files.
private final class SponsorCacheStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var epoch = 0
    private var writesSincePrune = 0
    init(directory: URL) { self.directory = directory }
    func invalidate(to value: Int) { lock.lock(); epoch = value; lock.unlock() }

    func read(_ key: SponsorVideoKey, offlineDirectory: URL?) async -> SponsorSnapshot? {
        let url = offlineDirectory?.appendingPathComponent(SponsorBlockRepository.offlineFileName)
            ?? directory.appendingPathComponent(key.fileName)
        return try? await BlockingWorkQueue.files.run(priority: .utility) {
            let data = try Data(contentsOf: url)
            guard data.count <= 2_000_000 else { throw CocoaError(.fileReadCorruptFile) }
            let snapshot = try JSONDecoder().decode(SponsorSnapshot.self, from: data)
            guard (1...2).contains(snapshot.schemaVersion), snapshot.key == key else { throw CocoaError(.fileReadCorruptFile) }
            return snapshot
        }
    }

    func write(_ snapshot: SponsorSnapshot, epoch expected: Int) async {
        _ = try? await BlockingWorkQueue.files.run(priority: .utility) { [self] in
            lock.lock(); defer { lock.unlock() }
            guard epoch == expected else { return }
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent(snapshot.key.fileName), options: .atomic)
            writesSincePrune += 1
            if writesSincePrune >= 32 {
                writesSincePrune = 0
                let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                    .filter { $0.pathExtension == "json" }
                if urls.count > 500 {
                    let ordered = urls.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                        .sorted { $0.1 < $1.1 }
                    for (url, _) in ordered.prefix(urls.count - 500) { try? fm.removeItem(at: url) }
                }
            }
        }
    }

    func pin(_ snapshot: SponsorSnapshot, to target: URL) async {
        _ = try? await BlockingWorkQueue.files.run(priority: .utility) {
            // A deleted offline download must not be recreated by a late response.
            guard FileManager.default.fileExists(atPath: target.appendingPathComponent("metadata.json").path) else { return }
            try JSONEncoder().encode(snapshot).write(to: target.appendingPathComponent(SponsorBlockRepository.offlineFileName), options: .atomic)
        }
    }

    func clear() async {
        _ = try? await BlockingWorkQueue.files.run(priority: .utility) { [self] in
            lock.lock(); defer { lock.unlock() }
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }
}

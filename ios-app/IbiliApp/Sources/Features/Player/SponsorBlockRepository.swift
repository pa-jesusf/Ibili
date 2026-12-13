import Foundation

actor SponsorBlockRepository {
    typealias Fetch = @Sendable (SponsorVideoKey, TaskPriority) async throws -> SponsorAnnotations
    typealias FetchLabels = @Sendable (String) async throws -> SponsorLabelBucket
    @MainActor private static var repositories: [String: SponsorBlockRepository] = [:]

    @MainActor static func forServer(_ server: String) -> SponsorBlockRepository {
        if let existing = repositories[server] { return existing }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let folder = server == SponsorServer.community ? "Ibili/SponsorSegments"
            : "Ibili/SponsorServers/\(SponsorServer.digest(server))"
        let repo = SponsorBlockRepository(directory: caches.appendingPathComponent(folder), server: server,
            fetchLabels: { try await CoreClient.shared.fetchSponsorLabels(prefix: $0, server: server) },
            fetch: { try await CoreClient.shared.fetchSponsorAnnotations($0, server: server, priority: $1) })
        repositories[server] = repo
        return repo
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

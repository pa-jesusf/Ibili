import Foundation

/// Link resolution and the introduction share full details, scoped to credentials.
/// Explicit refresh always bypasses this short-lived cache.
@MainActor
final class VideoDetailRepository {
    static let shared = VideoDetailRepository(
        load: { aid, bvid in
            try await CoreClient.shared.perform { try $0.videoOverview(aid: aid, bvid: bvid) }
        },
        loadTags: { aid in
            try await CoreClient.shared.perform(priority: .utility) { try $0.videoTags(aid: aid) }
        }
    )

    private struct Cached {
        let id = UUID()
        var value: VideoViewDTO
        let date: Date
        var tags: Task<[String], Never>?
    }
    private struct Flight { let id: UUID; let sequence: UInt64; let task: Task<VideoViewDTO, Error> }
    private var nextSequence: UInt64 = 0
    private var committedSequence: [Int64: UInt64] = [:]
    private var cached: [Cached] = []
    private var flights: [String: Flight] = [:]
    private var session: UUID?
    private let generation: () -> UUID
    private let load: (Int64, String) async throws -> VideoViewDTO

    private let loadTags: ((Int64) async throws -> [String])?

    init(generation: @escaping () -> UUID = { CoreClient.shared.sessionGeneration },
         load: @escaping (Int64, String) async throws -> VideoViewDTO,
         loadTags: ((Int64) async throws -> [String])? = nil) {
        self.generation = generation
        self.load = load
        self.loadTags = loadTags
    }

    func detail(aid: Int64, bvid: String, force: Bool = false) async throws -> VideoViewDTO {
        let result = try await overview(aid: aid, bvid: bvid, force: force)
        return try await includingTags(result)
    }

    /// Only a matching cache entry may absorb a late enrichment. Link-only
    /// consumers never start the optional request or wait on this task.
    func includingTags(_ overview: VideoViewDTO) async throws -> VideoViewDTO {
        try Task.checkCancellation()
        guard let loadTags, overview.tags.isEmpty, overview.aid > 0 else { return overview }
        let requestedSession = generation()
        guard requestedSession == session else { throw CancellationError() }
        let matches: (Cached) -> Bool = {
            $0.value.aid == overview.aid && $0.value.bvid == overview.bvid
        }
        guard let index = cached.firstIndex(where: matches) else { return overview }
        let id = cached[index].id
        let task = cached[index].tags ?? Task { (try? await loadTags(overview.aid)) ?? [] }
        cached[index].tags = task
        let tags = await task.value
        try Task.checkCancellation()
        guard generation() == requestedSession else { throw CancellationError() }
        // Eviction during a slow optional request must not discard an offline
        // snapshot. A newer revision of this video still supersedes this one.
        if let current = cached.firstIndex(where: matches) {
            guard cached[current].id == id else { throw CancellationError() }
            cached[current].value.tags = tags
        }
        var value = overview
        value.tags = tags
        return value
    }

    func overview(aid: Int64, bvid: String, force: Bool = false) async throws -> VideoViewDTO {
        try Task.checkCancellation()
        guard aid > 0 || !bvid.isEmpty else {
            throw CoreError(category: "invalid_argument", message: "缺少视频标识", code: nil)
        }
        let current = generation()
        if session != current { session = current; cached.removeAll(); flights.removeAll(); committedSequence.removeAll() }
        defer {
            // Keep ordering evidence while any older alias may still complete.
            if flights.isEmpty {
                let retained = Set(cached.map { $0.value.aid })
                committedSequence = committedSequence.filter { retained.contains($0.key) }
            }
        }
        cached.removeAll { Date().timeIntervalSince($0.date) >= 30 }
        let matches: (Cached) -> Bool = { entry in
            (aid <= 0 || aid == entry.value.aid) && (bvid.isEmpty || bvid == entry.value.bvid)
        }
        if force { cached.removeAll(where: matches) }
        else if let entry = cached.first(where: matches) { return entry.value }
        let key = bvid.isEmpty ? "av:\(aid)" : "bv:\(bvid)"
        let flight: Flight
        if !force, let running = flights[key] { flight = running }
        else {
            nextSequence &+= 1
            flight = Flight(id: UUID(), sequence: nextSequence, task: Task { [load] in try await load(aid, bvid) })
            flights[key] = flight
        }
        do {
            let value = try await flight.task.value
            guard generation() == current else { throw CancellationError() }
            if flights[key]?.id == flight.id {
                flights[key] = nil
                if (committedSequence[value.aid] ?? 0) > flight.sequence {
                    throw CancellationError()
                }
                committedSequence[value.aid] = flight.sequence
                cached.removeAll { $0.value.aid == value.aid }
                cached.append(Cached(value: value, date: Date()))
                if cached.count > 12 { cached.removeFirst(cached.count - 12) }
            }
            try Task.checkCancellation()
            return value
        } catch {
            if session == current, flights[key]?.id == flight.id { flights[key] = nil }
            throw error
        }
    }
}

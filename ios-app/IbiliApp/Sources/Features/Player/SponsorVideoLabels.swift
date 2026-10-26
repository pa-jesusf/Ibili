import Foundation
import CryptoKit

struct SponsorVideoLabel: Codable, Equatable, Sendable {
    let bvid: String
    let category: SponsorCategory
}

/// Shared by native collection cells and SwiftUI rows. One prefix response can
/// answer multiple videos; positive and empty responses both expire after an hour.
actor SponsorVideoLabelRepository {
    typealias Fetch = @Sendable (String) async throws -> [SponsorVideoLabel]
    static let shared = SponsorVideoLabelRepository(
        file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ibili/SponsorVideoLabels.json"),
        fetch: { try await CoreClient.shared.fetchSponsorLabels(prefix: $0) }
    )
    struct Block: Codable {
        let fetchedAt: Date
        let labels: [SponsorVideoLabel]
    }
    private let file: URL?
    private let fetch: Fetch
    private var blocks: [String: Block] = [:]
    private var flights: [String: (id: UUID, task: Task<Block, Error>)] = [:]
    private var readTask: Task<[String: Block], Never>?
    private var loaded = false
    private var writeTask: Task<Void, Never>?
    private var retryAfter = Date.distantPast

    init(file: URL? = nil, fetch: @escaping Fetch) {
        self.file = file
        self.fetch = fetch
    }

    static func prefix(for bvid: String) -> String? {
        guard bvid.count == 12, bvid.hasPrefix("BV"),
              bvid.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return SHA256.hash(data: Data(bvid.utf8)).prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    func label(for bvid: String, now: Date = Date()) async -> SponsorCategory? {
        guard let prefix = Self.prefix(for: bvid) else { return nil }
        await load()
        let cached = blocks[prefix]
        if let cached, (0..<3600).contains(now.timeIntervalSince(cached.fetchedAt)) {
            return cached.labels.first { $0.bvid == bvid }?.category
        }
        guard now >= retryAfter else { return cached?.labels.first { $0.bvid == bvid }?.category }
        let task: Task<Block, Error>
        while flights[prefix] == nil && flights.count >= 12 {
            do { try await Task.sleep(nanoseconds: 100_000_000) }
            catch { return cached?.labels.first { $0.bvid == bvid }?.category }
            guard now >= retryAfter else { return cached?.labels.first { $0.bvid == bvid }?.category }
        }
        guard !Task.isCancelled else { return cached?.labels.first { $0.bvid == bvid }?.category }
        let id: UUID
        if let existing = flights[prefix] {
            task = existing.task
            id = existing.id
        } else {
            let fetch = self.fetch
            id = UUID()
            task = Task { Block(fetchedAt: now, labels: try await fetch(prefix)) }
            flights[prefix] = (id, task)
        }
        do {
            let result = try await task.value
            guard flights[prefix]?.id == id else { return result.labels.first { $0.bvid == bvid }?.category }
            flights[prefix] = nil
            blocks[prefix] = result
            if blocks.count > 512, let oldest = blocks.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                blocks[oldest] = nil
            }
            scheduleWrite()
            return result.labels.first { $0.bvid == bvid }?.category
        } catch {
            if flights[prefix]?.id == id { flights[prefix] = nil }
            // Service downtime must not turn scrolling into repeated retries.
            retryAfter = now.addingTimeInterval(60)
            return cached?.labels.first { $0.bvid == bvid }?.category
        }
    }

    private func load() async {
        guard !loaded else { return }
        if readTask == nil {
            let file = self.file
            readTask = Task {
                guard let file else { return [:] }
                return (try? await BlockingWorkQueue.files.run(priority: .utility) {
                    let data = try Data(contentsOf: file)
                    guard data.count < 2_000_000 else { return [String: Block]() }
                    return try JSONDecoder().decode([String: Block].self, from: data)
                }) ?? [:]
            }
        }
        let disk = await readTask?.value ?? [:]
        guard !loaded else { return }
        blocks = disk
        loaded = true
        readTask = nil
    }

    private func scheduleWrite() {
        guard file != nil, writeTask == nil else { return }
        writeTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await persist()
        }
    }

    private func persist() async {
        guard let file else { return }
        let snapshot = blocks
        // Serial file queue keeps an older snapshot from overwriting a newer one.
        _ = try? await BlockingWorkQueue.files.run(priority: .utility) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        }
        writeTask = nil
    }
}

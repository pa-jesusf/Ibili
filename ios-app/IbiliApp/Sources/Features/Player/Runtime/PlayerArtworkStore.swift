import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// AVKit and Now Playing frequently ask for the same artwork at the same time.
actor PlayerArtworkStore {
    typealias Loader = @Sendable (URL) async -> Data?
    private let remote: Loader
    private let cache = NSCache<NSURL, NSData>()
    private var pending: [URL: Task<Data?, Never>] = [:]

    init(remote: @escaping Loader) {
        self.remote = remote
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 16
    }

    func load(from urlString: String) async -> Data? {
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return nil }
        if url.isFileURL {
            // A new offline download may reuse the old cover's path.
            return try? await BlockingWorkQueue.files.run { try Data(contentsOf: url) }
        }
        if let cached = cache.object(forKey: url as NSURL) { return cached as Data }
        if let task = pending[url] { return await task.value }

        let task = Task { [remote] in await remote(url) }
        pending[url] = task
        let data = await task.value
        pending[url] = nil
        if let data, data.count <= cache.totalCostLimit {
            cache.setObject(data as NSData, forKey: url as NSURL, cost: data.count)
        }
        return data
    }

    #if canImport(UIKit)
    static let shared = PlayerArtworkStore { url in
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            return try await BlockingWorkQueue.images.run(priority: .utility) {
                UIImage(data: data)?.pngData()
            }
        } catch {
            return nil
        }
    }
    #endif
}

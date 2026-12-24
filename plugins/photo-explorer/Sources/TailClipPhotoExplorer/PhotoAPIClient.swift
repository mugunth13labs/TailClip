import Foundation

public class PhotoAPIClient {
    private var host: String
    private var port: Int
    private var token: String
    private let session: URLSession

    public init(host: String, port: Int, tokenPath: String) {
        self.host = host
        self.port = port
        
        let tokenContent = (try? String(contentsOfFile: tokenPath, encoding: .utf8)) ?? ""
        self.token = tokenContent.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    public func updateConnection(host: String, port: Int, tokenPath: String) {
        self.host = host
        self.port = port
        let tokenContent = (try? String(contentsOfFile: tokenPath, encoding: .utf8)) ?? ""
        self.token = tokenContent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url
    }

    public func authorizedRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    public func fetchAlbumsResponse(completion: @escaping (AlbumsResponse?) -> Void) {
        guard let url = makeURL(path: "/photos/albums") else {
            completion(nil)
            return
        }
        let task = session.dataTask(with: authorizedRequest(url: url)) { data, response, error in
            guard let data = data, error == nil,
                  let albumsResponse = try? JSONDecoder().decode(AlbumsResponse.self, from: data) else {
                completion(nil)
                return
            }
            completion(albumsResponse)
        }
        task.resume()
    }

    public func fetchAlbums(completion: @escaping ([AlbumInfo]?) -> Void) {
        fetchAlbumsResponse { response in
            completion(response?.albums)
        }
    }

    public func fetchIndexPage(bucketId: String? = nil, mediaType: String? = nil, sinceModifiedMs: Int64? = nil, cursor: String? = nil, limit: Int = 500, completion: @escaping ([MediaItem]?, String?, Bool) -> Void) {
        var queryItems: [URLQueryItem] = []
        if let s = sinceModifiedMs, s > 0 {
            queryItems.append(URLQueryItem(name: "since_modified_ms", value: String(s)))
        }
        if let bucketId = bucketId, !bucketId.isEmpty {
            queryItems.append(URLQueryItem(name: "bucket_id", value: bucketId))
        }
        if let mediaType = mediaType, !mediaType.isEmpty {
            queryItems.append(URLQueryItem(name: "media_type", value: mediaType))
        }
        if let cursor = cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        queryItems.append(URLQueryItem(name: "limit", value: String(limit)))

        guard let url = makeURL(path: "/photos/index", queryItems: queryItems) else {
            completion(nil, nil, false)
            return
        }

        let task = session.dataTask(with: authorizedRequest(url: url)) { data, response, error in
            guard let data = data, error == nil else {
                completion(nil, nil, false)
                return
            }
            
            struct IndexResponse: Codable {
                let items: [MediaItem]
                let nextCursor: String?
                let hasMore: Bool?

                enum CodingKeys: String, CodingKey {
                    case items
                    case nextCursor = "next_cursor"
                    case hasMore = "has_more"
                }
            }

            if let res = try? JSONDecoder().decode(IndexResponse.self, from: data) {
                let hasMore = res.hasMore ?? false
                completion(res.items, res.nextCursor, hasMore)
            } else if let items = try? JSONDecoder().decode([MediaItem].self, from: data) {
                completion(items, nil, false)
            } else {
                completion(nil, nil, false)
            }
        }
        task.resume()
    }

    public func fetchIndex(sinceModifiedMs: Int64, cursor: String?, completion: @escaping ([MediaItem]?, String?) -> Void) {
        fetchIndexPage(sinceModifiedMs: sinceModifiedMs, cursor: cursor) { items, nextCursor, _ in
            completion(items, nextCursor)
        }
    }

    public func fetchThumbs(ids: [Int64], size: Int = 320, completion: @escaping ([ThumbBatchRecord]) -> Void) {
        guard !ids.isEmpty, let url = makeURL(path: "/photos/thumbs") else {
            completion([])
            return
        }

        var request = authorizedRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        struct Body: Codable {
            let ids: [Int64]
            let size: Int
        }

        request.httpBody = try? JSONEncoder().encode(Body(ids: ids, size: size))

        let task = session.dataTask(with: request) { data, response, error in
            guard let data = data, error == nil else {
                completion([])
                return
            }
            let records = ThumbBatchRecord.parseBatch(from: data)
            completion(records)
        }
        task.resume()
    }

    public func mediaURL(id: Int64) -> URL? {
        return makeURL(path: "/photos/media", queryItems: [URLQueryItem(name: "id", value: String(id))])
    }
}

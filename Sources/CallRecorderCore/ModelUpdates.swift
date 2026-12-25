import Foundation

/// One model file exactly as the host publishes it.
public struct RemoteModelFile: Codable, Equatable, Sendable {
    public let fileName: String
    public let bytes: Int64
    /// Empty when the host publishes no SHA-256 for this file.
    public let sha256: String
    /// The name the file has in the host's repository, which is what a small file is published
    /// with: a Git blob hash of the contents rather than a SHA-256.
    public let blobID: String?

    public init(fileName: String, bytes: Int64, sha256: String, blobID: String? = nil) {
        self.fileName = fileName
        self.bytes = bytes
        self.sha256 = sha256
        self.blobID = blobID
    }
}

/// The published file list for one model repository.
public struct ModelHostMetadata: Equatable, Sendable {
    public let revision: String
    public let files: [String: RemoteModelFile]

    public init(revision: String, files: [String: RemoteModelFile]) {
        self.revision = revision
        self.files = files
    }

    /// The metadata endpoint for one repository, asking the host to include file sizes and
    /// hashes. Without `blobs=true` the response omits both.
    public static func url(repository: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "huggingface.co"
        components.path = "/api/models/\(repository)"
        components.queryItems = [URLQueryItem(name: "blobs", value: "true")]
        return components.url!
    }

    /// Parses the host's repository description.
    ///
    /// Files without a published SHA-256 are left out, so a later comparison reports
    /// cannotVerify instead of offering an unverifiable download.
    public static func parse(_ data: Data) throws -> ModelHostMetadata {
        let decoder = JSONDecoder()
        let document = try decoder.decode(HostDocument.self, from: data)
        var files: [String: RemoteModelFile] = [:]
        for sibling in document.siblings {
            guard let size = sibling.size else { continue }
            // A host hashes what it publishes one of two ways. A large file it stores for the
            // download carries a SHA-256; a small file carries only the name it has in the
            // repository, which is a Git blob hash of the contents. Both decide the file, so a
            // listing that offers either is kept.
            let hash = sibling.lfs?.sha256 ?? ""
            let blobID = sibling.blobId ?? ""
            guard !hash.isEmpty || !blobID.isEmpty else { continue }
            files[sibling.rfilename] = RemoteModelFile(
                fileName: sibling.rfilename,
                bytes: size,
                sha256: hash,
                blobID: blobID.isEmpty ? nil : blobID
            )
        }
        return ModelHostMetadata(revision: document.sha, files: files)
    }

    private struct HostDocument: Decodable {
        let sha: String
        let siblings: [Sibling]

        struct Sibling: Decodable {
            let rfilename: String
            let size: Int64?
            let lfs: LargeFile?
            /// What the file is called in the host's repository: a Git blob SHA-1 of the contents.
            let blobId: String?
        }

        struct LargeFile: Decodable {
            let sha256: String?
        }
    }
}

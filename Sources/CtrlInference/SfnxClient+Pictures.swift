import CryptoKit
import CtrlCore
import Foundation

/// The pictures a server keeps for this client. Each one is sent once, and later requests name it by its id.
struct KeptPictures {
    enum Kept {
        case id(String)
        /// The server did not take it, so it goes along whole each time.
        case refused
    }

    var pictures: [SHA256Digest: Kept] = [:]
    /// Whether the server takes ids, and when it was asked.
    var answer: (takesIDs: Bool, at: Date)?
}

extension OpenAIClient {
    /// The ids of the pictures in `messages`, after sending the server those it does not have. A picture without an id goes along whole.
    func pictureIDs(for messages: [ChatMessage], options: ChatRequestOptions) async throws -> [SHA256Digest: String] {
        var pictures: [SHA256Digest: Data] = [:]
        for case .user(let parts) in messages {
            for case .imageJPEG(let data) in parts { pictures[SHA256.hash(data: data)] = data }
        }
        guard !pictures.isEmpty, await takesPictureIDs(model: options.model) else { return [:] }
        let known = keptPictures.withLock { $0.pictures }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (key, picture) in pictures where known[key] == nil {
                group.addTask {
                    let kept = try await self.upload(picture, silenceLimitSeconds: options.silenceLimitSeconds)
                    self.keptPictures.withLock { $0.pictures[key] = kept }
                }
            }
            try await group.waitForAll()
        }
        return keptPictures.withLock { state in
            pictures.keys.reduce(into: [:]) { ids, key in
                if case .id(let id) = state.pictures[key] { ids[key] = id }
            }
        }
    }

    /// The server may have deleted these, or may no longer take ids at all.
    func forgetPictures(_ ids: [SHA256Digest: String]) {
        keptPictures.withLock { state in
            for key in ids.keys { state.pictures[key] = nil }
            state.answer = nil
        }
    }

    func stopNamingPictures() {
        keptPictures.withLock { $0.answer = (false, Date()) }
    }

    /// Several servers have `/files` but take no picture from it in a chat, and some would leave it out without a word. One that looks its
    /// pictures up says so when asked for one that isn't there. Only servers in the user's own network are asked: a provider would keep
    /// pictures of the user's screen. It is asked again every minute, as another version may be running there by then.
    private func takesPictureIDs(model: String) async -> Bool {
        guard APIEndpointAuth.isLocalOrLANHost(baseURL) else { return false }
        let answer = keptPictures.withLock { $0.answer }
        if let answer, answer.at.timeIntervalSinceNow > -60 { return answer.takesIDs }
        let tookIDs = answer?.takesIDs == true
        guard var takesIDs = await hasFiles() else { return tookIDs }
        if takesIDs, !tookIDs { takesIDs = await missesUnknownPicture(model: model) }
        if Task.isCancelled { return false }
        keptPictures.withLock { $0.answer = (takesIDs, Date()) }
        if takesIDs != tookIDs {
            CtrlLogger.shared.info("inference", takesIDs ? "The server keeps pictures: each one is sent once" : "The server no longer keeps pictures")
        }
        return takesIDs
    }

    /// nil: no answer came, or a garbled one.
    private func hasFiles() async -> Bool? {
        var request = URLRequest(url: endpoint("files"), timeoutInterval: 10)
        applyAuthorization(to: &request)
        guard let (_, response) = try? await performData(request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func missesUnknownPicture(model: String) async -> Bool {
        let question: JSONValue = .object([
            "model": .string(model),
            "max_tokens": .int(1),
            "messages": .array([.object([
                "role": .string("user"),
                "content": .array([Self.namedPicture(id: "file-000000000000000000000000")]),
            ])]),
        ])
        var request = URLRequest(url: endpoint("chat/completions"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = try? JSONEncoder().encode(question)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthorization(to: &request)
        guard let (body, response) = try? await performData(request), let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 400 && Refusal(body)?.code == "file_not_found"
    }

    /// A chat completion's `image_url` takes no id; its `file` part does.
    static func namedPicture(id: String) -> JSONValue {
        .object(["type": .string("file"), "file": .object(["file_id": .string(id)])])
    }

    private func upload(_ picture: Data, silenceLimitSeconds: TimeInterval) async throws -> KeptPictures.Kept {
        let boundary = "ctrl-\(UUID().uuidString)"
        var form = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"purpose\"\r\n\r\nvision\r\n".utf8)
        form += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"screen.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        form += picture
        form += Data("\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: endpoint("files"), timeoutInterval: silenceLimitSeconds)
        request.httpMethod = "POST"
        request.httpBody = form
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuthorization(to: &request)

        struct Uploaded: Decodable {
            let id: String
            let bytes: Int
        }
        let (body, response) = try await performData(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status), let file = try? JSONDecoder().decode(Uploaded.self, from: body), file.bytes == picture.count else {
            let answer = String(decoding: body.prefix(300), as: UTF8.self)
            CtrlLogger.shared.warn("inference", "The server did not keep a picture, so it goes along whole: HTTP \(status): \(answer)")
            return .refused
        }
        return .id(file.id)
    }
}

/// What a server says is wrong with a request.
private struct Refusal: Decodable {
    let param: String?
    let code: String?

    init?(_ body: Data) {
        struct Envelope: Decodable { let error: Refusal }
        guard let refusal = try? JSONDecoder().decode(Envelope.self, from: body).error else { return nil }
        self = refusal
    }
}

extension InferenceError {
    /// Whether the server refused the request for a picture's id, and not for anything else in it.
    var refusesPictureID: Bool {
        guard case .httpStatus(400, let body) = self, let refusal = Refusal(Data(body.utf8)) else { return false }
        return refusal.code == "file_not_found" || refusal.param?.hasSuffix("file_id") == true
    }
}

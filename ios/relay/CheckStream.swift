// Compiled by check-stream.mjs on a Mac. Only synthetic bytes and localhost.
import Foundation

@main
private enum CheckStream {
    @MainActor
    static func main() async throws {
        guard let port = UInt16(CommandLine.arguments[1]),
              let url = URL(string: "http://127.0.0.1:\(port)/v1/dictate"),
              let upload = AstraUpload(url: url, send: send) else { throw URLError(.badURL) }
        defer { upload.cancel() }

        var pcm = Data()
        // Exceed the pipe capacity over several writes. Each block must reach
        // the receiver before we produce the next one or finish the request.
        for index in 1...6 {
            let block = Data(repeating: UInt8(index), count: 16_384)
            pcm.append(block)
            try upload.append(block)
            let receipt = await Task.detached { readLine() }.value
            guard receipt == String(pcm.count) else { throw URLError(.cannotParseResponse) }
        }
        pcm.append(Data(repeating: 7, count: 256))
        let result = try await upload.finish(pcm: pcm, verbatim: true, allowed: { true })
        guard result == Data(#"{"text":"complete"}"#.utf8) else { throw URLError(.badServerResponse) }

        guard let phrases = AstraUpload(url: url, mode: .phrases(verbatim: false), send: send) else {
            throw URLError(.badURL)
        }
        defer { phrases.cancel() }
        let first = Data(repeating: 7, count: 32_000) + Data(count: 22_400)
        try phrases.append(first)
        // The server only sends this test receipt from the inference callback.
        // Waiting for it here proves the request started before Stop.
        let receipt = await Task.detached { readLine() }.value
        guard receipt == "phrase" else { throw URLError(.cannotParseResponse) }
        let complete = first + Data(repeating: 19, count: 16_000)
        let joined = try await phrases.finish(pcm: complete, verbatim: false, allowed: { true })
        let reply = try JSONDecoder().decode(Response.self, from: joined)
        guard reply.text == "First. Last.", reply.phrases["early"] == 1, reply.phrases["calls"] == 2
        else { throw URLError(.badServerResponse) }

        guard let work = AstraUpload(url: url, work: .search, send: send) else { throw URLError(.badURL) }
        defer { work.cancel() }
        let longClip = Data(repeating: 5, count: 999_104) // 31.222 s, beyond the ordinary cap
        try work.append(longClip.prefix(16_384))
        let data = try await work.finish(pcm: longClip, verbatim: false, allowed: { true })
        let resultWithContext = try JSONDecoder().decode(WorkResponse.self, from: data)
        guard resultWithContext.context, resultWithContext.text == "Long clip." else { throw URLError(.badServerResponse) }
    }

    private struct Response: Decodable {
        let text: String
        let phrases: [String: Int]
    }

    private struct WorkResponse: Decodable {
        let text: String
        let context: Bool
    }

    @MainActor
    private static func send(_ request: URLRequest) async throws -> Data {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

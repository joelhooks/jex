// Compiled by check-stream.mjs on a Mac. Only synthetic bytes and localhost.
import Foundation

@main
private enum CheckStream {
    @MainActor
    static func main() async throws {
        guard let port = UInt16(CommandLine.arguments[1]),
              let url = URL(string: "http://127.0.0.1:\(port)/v1/dictate"),
              let upload = AstraUpload(url: url, send: { request in
                  let session = URLSession(configuration: .ephemeral)
                  defer { session.invalidateAndCancel() }
                  let (data, response) = try await session.data(for: request)
                  guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                      throw URLError(.badServerResponse)
                  }
                  return data
              }) else { throw URLError(.badURL) }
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
    }
}

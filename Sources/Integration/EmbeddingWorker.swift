import Foundation

/// The `typstedit embed-worker` side of the out-of-process embeddings.
///
/// Reads one JSON request per line from stdin — `{"seq": n, "texts": […],
/// "spec": {…}}` to embed, or `{"seq": n, "pdf": "/path/to.pdf", "key": "…",
/// "spec": {…}}` to convert a PDF into index passages — and writes one JSON
/// reply per line to the reserved stdout: `{"seq": n, "vectors": [[…], …]}`,
/// `{"seq": n, "passages": {…}}` or `{"seq": n, "error": "…"}`.
///
/// Both kinds run here for the same reason: the app must never do the model's
/// or PDFKit's heavy work on the thread that draws its windows.
///
/// EOF on stdin ends the process (the app closed or cancelled the pass).
/// The process is a plain CLI child: no SwiftUI app starts, so it never
/// appears in the Dock, ⌘-Tab or Mission Control.
enum EmbeddingWorker {
    /// A PDF import needs no AI in the index path, but the whole pipeline is
    /// otherwise the same code the app runs for an interactive import.
    static func main(output: ProtocolOutput) -> Never {
        // Read fd 0 directly with raw `read()` syscalls rather than through
        // `FileHandle.standardInput`: the process is spawned with its stdin
        // as a pipe whose data may already be sitting in the buffer when the
        // reader starts (the parent writes the first request right after
        // spawn). Foundation's standard-input handle carries dispatch
        // machinery that can consume buffered bytes independently of
        // `read(upToCount:)`, so the worker's first line was silently lost
        // when the request raced the loop startup. A plain `read(2)` on the
        // file descriptor sees those bytes every time — this is exactly how
        // C tools read their stdin.
        let inputFD: Int32 = 0

        // Requests are handled one at a time: the app keeps one in flight,
        // and a pass mixes PDFs and embeddings, so serial order keeps the
        // work in the order the app asked for it.
        Task { @MainActor in
            while let line = readLineFromFD(inputFD) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let reply = await handle(trimmed)
                output.write(reply)
            }
            exit(0)
        }
        dispatchMain()
    }

    /// Handles one request line and returns the reply line. Synchronous per
    /// request: the app keeps one request in flight at a time, and a busy
    /// local model queues requests server-side anyway.
    private static func handle(_ line: String) async -> String {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sequence = json["seq"] as? Int else {
            return reply(sequence: -1, error: "the request could not be parsed")
        }

        let spec = (json["spec"] as? [String: Any]).flatMap(EmbeddingWorkerSpec.from)
        guard let provider = spec?.makeProvider() else {
            return reply(sequence: sequence, error: "the request did not carry a usable embedding model")
        }

        // A PDF conversion request: the heavy part of indexing a PDF, run
        // with PDFKit here instead of in the app.
        if let pdfPath = json["pdf"] as? String, let key = json["key"] as? String {
            do {
                let passages = try await RAGManager.preparePDF(URL(fileURLWithPath: pdfPath), key: key)
                return reply(sequence: sequence, passages: passages)
            } catch {
                return reply(sequence: sequence, error: error.localizedDescription)
            }
        }

        guard let texts = json["texts"] as? [String] else {
            return reply(sequence: sequence, error: "the request could not be parsed")
        }
        do {
            // One batched request where the provider supports it (the
            // same batching rule `EmbeddingBatcher` applies in-process),
            // with the array-batch fallback handled by the provider's own
            // default implementation when a server rejects arrays.
            let embedded = try await provider.getEmbeddings(for: texts)
            guard embedded.count == texts.count else {
                throw EmbeddingError.generationFailed
            }
            // JSONSerialization writes null for nil, which parses back as
            // NSNull on the client; encode failed vectors as empty arrays
            // instead, which the client maps back to nil.
            return reply(sequence: sequence, vectors: embedded)
        } catch {
            return reply(sequence: sequence, error: error.localizedDescription)
        }
    }

    private static func reply(sequence: Int, vectors: [[Float]]) -> String {
        encodedLine(["seq": sequence, "vectors": vectors])
    }

    private static func reply(sequence: Int, passages: RAGManager.PreparedPassages) -> String {
        encodedLine(["seq": sequence, "passages": passages.json])
    }

    private static func reply(sequence: Int, error: String) -> String {
        // If even this fails to encode, a bare newline is a parse error on
        // the client, which fails that request without hanging.
        encodedLine(["seq": sequence, "error": error]) ?? "\n"
    }

    private static func encodedLine(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              var line = String(data: data, encoding: .utf8) else { return "\n" }
        line += "\n"
        return line
    }

    /// Reads one newline-terminated line from file descriptor `fd`, or nil
    /// at EOF. Raw `read(2)` calls, no Foundation pipe machinery: see
    /// `main(output:)` for why that matters when the request already sits
    /// in the pipe buffer when the loop starts. Reads at most 8 MB per
    /// line: a batch of passages is far under that, and a corrupted stream
    /// then cannot grow the buffer without bound.
    private static func readLineFromFD(_ fd: Int32) -> String? {
        var buffer = [UInt8]()
        buffer.reserveCapacity(4096)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while buffer.count < 8 * 1024 * 1024 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if let newline = buffer.firstIndex(of: 0x0A) {
                return String(bytes: buffer[0..<newline], encoding: .utf8)
            }
        }
        return nil
    }
}

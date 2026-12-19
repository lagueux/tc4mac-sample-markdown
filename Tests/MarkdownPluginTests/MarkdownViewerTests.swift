import Foundation
@testable import MarkdownPlugin
import TCPluginSDK
import Testing

private struct GatedViewer: ViewerPlugin {
    let wrapped = MarkdownViewer()
    let entered: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>

    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority {
        await wrapped.priority(forFileAt: url, prefix: prefix)
    }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        entered.yield()
        entered.finish()
        for await _ in release {}
        return try await wrapped.render(fileAt: url, options: options)
    }
}

private final class PipeHarness: @unchecked Sendable {
    private let hostToPlugin = Pipe()
    private let pluginToHost = Pipe()
    private let readQueue = DispatchQueue(label: "markdown-plugin-tests.pipe-read")

    init() {
        _ = fcntl(hostToPlugin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func start(_ server: PluginServer) -> Task<Void, Never> {
        let input = hostToPlugin.fileHandleForReading
        let output = pluginToHost.fileHandleForWriting
        return Task {
            await server.run(input: input, output: output)
        }
    }

    func send<T: Encodable>(id: Int, method: String, value: T) throws {
        let request = PluginWire.Request(
            id: id, method: method, payload: try PluginWire.encode(value))
        let framed = try PluginWire.checkedFrame(try PluginWire.encode(request))
        try hostToPlugin.fileHandleForWriting.write(contentsOf: framed)
    }

    func readResponse() async throws -> PluginWire.Response {
        let handle = pluginToHost.fileHandleForReading
        return try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                do {
                    func readExact(_ count: Int) throws -> Data {
                        var data = Data()
                        while data.count < count {
                            let chunk = try handle.read(upToCount: count - data.count) ?? Data()
                            if chunk.isEmpty { throw PluginError.failed("unexpected EOF") }
                            data.append(chunk)
                        }
                        return data
                    }
                    let length = try PluginWire.frameLength(try readExact(4))
                    let response = try PluginWire.decode(
                        PluginWire.Response.self, from: try readExact(length))
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func finish(_ serverTask: Task<Void, Never>) async {
        try? hostToPlugin.fileHandleForWriting.close()
        await serverTask.value
        try? hostToPlugin.fileHandleForReading.close()
        try? pluginToHost.fileHandleForWriting.close()
        try? pluginToHost.fileHandleForReading.close()
    }
}

@Suite("Markdown viewer plugin", .timeLimit(.minutes(1)))
struct MarkdownViewerTests {
    @Test("priority prefers markdown extensions, falls back on heading prefix, declines others")
    func priorities() async {
        let viewer = MarkdownViewer()
        for ext in ["md", "MD", "markdown", "mdown"] {
            let url = URL(filePath: "/tmp/doc.\(ext)")
            #expect(await viewer.priority(forFileAt: url, prefix: Data()) == .preferred)
        }
        let readme = URL(filePath: "/tmp/README")
        #expect(await viewer.priority(
            forFileAt: readme, prefix: Data("# Heading\nbody".utf8)) == .fallback)
        #expect(await viewer.priority(
            forFileAt: readme, prefix: Data("plain text".utf8)) == .decline)
    }

    @Test("render returns HTML for both Lister and Quick View")
    func renderMarkdownFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sample-\(UUID().uuidString).md")
        try Data("# Hello\n\nSome **bold** text.".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let viewer = MarkdownViewer()
        for options in [ViewerOptions(), .quickView] {
            let content = try await viewer.render(fileAt: url, options: options)
            guard case .html(let html) = content else {
                Issue.record("expected .html, got \(content)")
                return
            }
            #expect(html.contains("<h1>Hello</h1>"))
            #expect(html.contains("<strong>bold</strong>"))
        }
    }

    @Test("render throws notFound for a missing file")
    func renderMissingFile() async {
        let missing = URL(filePath: "/tmp/missing-\(UUID().uuidString).md")
        let viewer = MarkdownViewer()
        await #expect(throws: PluginError.notFound(missing.path(percentEncoded: false))) {
            _ = try await viewer.render(fileAt: missing, options: [])
        }
    }

    @Test("viewer and renderer throw CancellationError when the task is cancelled")
    func renderHonorsCancellation() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancel-\(UUID().uuidString).md")
        try Data("# Heading\n\nParagraph.".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let viewer = MarkdownViewer()

        let viewerTask = Task<ViewerContent, Error> {
            started.continuation.yield()
            started.continuation.finish()
            for await _ in release.stream {}
            return try await viewer.render(fileAt: url, options: [])
        }
        for await _ in started.stream {}
        viewerTask.cancel()
        release.continuation.finish()
        await #expect(throws: CancellationError.self) {
            _ = try await viewerTask.value
        }

        let startedRenderer = AsyncStream.makeStream(of: Void.self)
        let releaseRenderer = AsyncStream.makeStream(of: Void.self)
        let rendererTask = Task<String, Error> {
            startedRenderer.continuation.yield()
            startedRenderer.continuation.finish()
            for await _ in releaseRenderer.stream {}
            return try MarkdownRenderer.render("# Heading\n\nParagraph.")
        }
        for await _ in startedRenderer.stream {}
        rendererTask.cancel()
        releaseRenderer.continuation.finish()
        await #expect(throws: CancellationError.self) {
            _ = try await rendererTask.value
        }
    }

    @Test("PluginServer serves hello, priority, render and errors over pipes")
    func pluginServerRoundTrip() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wire-\(UUID().uuidString).md")
        try Data("# Wire\n\nWorks.".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let harness = PipeHarness()
        let serverTask = harness.start(PluginServer(
            id: "com.tc4mac.sample.markdown",
            displayName: "Markdown viewer (sample)",
            viewer: MarkdownViewer()))

        try harness.send(
            id: 1,
            method: PluginWire.Method.hello,
            value: PluginWire.HostHello(hostVersion: "1.0", services: 3))
        let helloReply = try await harness.readResponse()
        #expect(helloReply.error == nil)
        let hello = try PluginWire.decode(
            PluginWire.Hello.self, from: try #require(helloReply.payload))
        #expect(hello.id == "com.tc4mac.sample.markdown")
        #expect(hello.displayName == "Markdown viewer (sample)")
        #expect(hello.sdkVersion == PluginWire.sdkVersion)

        try harness.send(
            id: 2,
            method: PluginWire.Method.viewerPriority,
            value: PluginPayload.ViewFile(path: url.path(percentEncoded: false), prefix: Data()))
        let priorityReply = try await harness.readResponse()
        #expect(priorityReply.error == nil)
        let priority = try PluginWire.decode(
            PluginPayload.ViewPriority.self, from: try #require(priorityReply.payload))
        #expect(priority.priority == ViewerPriority.preferred.rawValue)

        try harness.send(
            id: 3,
            method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(
                path: url.path(percentEncoded: false), prefix: Data(),
                options: ViewerOptions.quickView.rawValue))
        let renderReply = try await harness.readResponse()
        #expect(renderReply.error == nil)
        let rendered = try PluginWire.decode(
            PluginPayload.ViewContent.self, from: try #require(renderReply.payload))
        #expect(rendered.kind == "html")
        #expect(rendered.text?.contains("<h1>Wire</h1>") == true)

        try harness.send(
            id: 4,
            method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: "/tmp/no-such-\(UUID().uuidString).md", prefix: Data()))
        let missingReply = try await harness.readResponse()
        #expect(missingReply.error?.kind == .notFound)

        await harness.finish(serverTask)
    }

    @Test("a host cancel stops viewer.render with cancelled and the server keeps serving")
    func pluginServerCancelsRender() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wire-cancel-\(UUID().uuidString).md")
        try Data("# Cancel\n\nBody.".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let entered = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer { release.continuation.finish() }
        let viewer = GatedViewer(entered: entered.continuation, release: release.stream)

        let harness = PipeHarness()
        let serverTask = harness.start(PluginServer(
            id: "com.tc4mac.sample.markdown",
            displayName: "Markdown viewer (sample)",
            viewer: viewer))

        try harness.send(
            id: 1,
            method: PluginWire.Method.hello,
            value: PluginWire.HostHello(hostVersion: "1.0", services: 3))
        _ = try await harness.readResponse()

        try harness.send(
            id: 2,
            method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: url.path(percentEncoded: false), prefix: Data()))
        for await _ in entered.stream {}

        try harness.send(
            id: 3,
            method: PluginWire.Method.cancel,
            value: PluginPayload.Cancel(id: 2))

        let cancelledReply = try await harness.readResponse()
        #expect(cancelledReply.id == 2)
        #expect(cancelledReply.isFinal)
        #expect(cancelledReply.error?.kind == .cancelled)

        try harness.send(
            id: 4,
            method: PluginWire.Method.viewerPriority,
            value: PluginPayload.ViewFile(path: url.path(percentEncoded: false), prefix: Data()))
        let priorityReply = try await harness.readResponse()
        #expect(priorityReply.id == 4)
        #expect(priorityReply.error == nil)

        await harness.finish(serverTask)
    }

    @Test("manifest passes SDK 3 installation validation")
    func manifestValidation() {
        let manifest = PluginManifest(
            id: "com.tc4mac.sample.markdown",
            displayName: "Markdown viewer (sample)",
            version: "1.0.0",
            minHostVersion: "0.1.0",
            types: [.viewer],
            extensions: ["md", "markdown", "mdown"])
        #expect(manifest.validationIssue(for: .installation) == nil)
    }
}

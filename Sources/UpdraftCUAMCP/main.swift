import Foundation

// updraft-cua-mcp: MCP stdio server exposing the Updraft CUA engine.
// Lifecycle: when the client goes away (stdin EOF) or we get SIGTERM/SIGINT/SIGHUP, close the engine first —
// that releases the accessibility switches it turned on in other apps — then exit.
let server = MCPServer()
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler {
        Task { await server.shutdown(); exit(0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { exit(0) }   // never hang on the way out
    }
    src.resume()
    signalSources.append(src)
}
await server.run()
await server.shutdown()
exit(0)

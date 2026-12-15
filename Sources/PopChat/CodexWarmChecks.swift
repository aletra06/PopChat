import Foundation

/// With a fixture, the wire reply identifies the process, thread, and settings.
/// The live variant uses two short, independent turns and no conversation store.
func runCodexWarmChecks(executable: URL?, model: String) async {
    var log = CheckLog()
    let live = executable == nil
    let server = CodexAppServerClient.WarmServer(idleTimeout: live ? 900 : 0.5)
    struct Reply {
        var text = ""
        var cold = false
        var error: String?
        var pid: String { String(text.prefix(while: { $0.isNumber })) }
    }

    func send(_ prompt: String, _ model: String, search: Bool = false,
              effort: String = "low", timeout: TimeInterval = 30) async -> Reply {
        let config = ProviderConfig(baseURL: "", apiKey: "", model: model,
                                    reasoningEffort: effort, kind: .codexAppServer)
        var reply = Reply()
        var receivedText = false
        let start = DispatchTime.now().uptimeNanoseconds
        for await event in CodexAppServerClient.run(
            history: [.init(role: "user", content: .text(prompt))], config: config,
            webSearch: search, executableOverride: executable, warmServer: server,
            inactivityTimeout: timeout
        ) {
            switch event {
            case .status(let status):
                if status.hasPrefix("Starting Codex") { reply.cold = true }
                if status.hasPrefix("Waiting for") && live {
                    print("setup-ms=\((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)")
                }
            case .partial(let text) where live && !receivedText && !text.isEmpty:
                receivedText = true
                print("first-text-ms=\((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)")
            case .done(let answer): reply.text = answer
            case .error(let error): reply.error = error
            default: break
            }
        }
        if let error = reply.error, prompt != "stall" { print(error) }
        return reply
    }

    let search = live && CommandLine.arguments.contains("--with-search")
    server.prepare(webSearch: search, executableOverride: executable)
    server.prepare(webSearch: search, executableOverride: executable)
    if live {
        try? await Task.sleep(for: .seconds(2))
        for word in ["blue", "green"] {
            let reply = await send("Reply with only the word \(word).", model, search: search)
            log.check("warm \(model) reply: \(word)", !reply.cold && reply.text.lowercased().contains(word), reply.text)
        }
    } else {
        let first = await send("first", "sol")
        let pid = first.pid
        log.check("send joins startup", !first.cold && first.text == "\(pid) 1 sol low disabled", first.text)
        let second = await send("slow", "astra", effort: "high")
        log.check("same process, fresh thread and model, no stale text or mid-turn expiry",
                  second.text == "\(pid) 2 astra high disabled", second.text)
        server.prepare(webSearch: true, executableOverride: executable)
        let third = await send("exit", "astra", search: true)
        log.check("search change replaces the child", !third.cold && third.pid != pid
                  && third.text.hasSuffix(" 1 astra low live"), third.text)
        let recovered = await send("recover", "sol", search: true)
        log.check("dead idle server falls back before sending", recovered.cold
                  && recovered.text.hasSuffix(" 1 sol low live"), recovered.text)
        let stalled = await send("stall", "sol", search: true, timeout: 0.25)
        log.check("watchdog stops a reused server", stalled.error?.contains("stopped responding") == true)
        let restart = await send("restart", "sol", search: true)
        log.check("stalled process is discarded", restart.cold && !restart.pid.isEmpty)
        // Cancel from inside the stream once the fixture is blocked. The
        // next send must have a different process and no pending events.
        let cancelled = Task {
            let config = ProviderConfig(baseURL: "", apiKey: "", model: "sol",
                                        reasoningEffort: "low", kind: .codexAppServer)
            var reused = false
            for await event in CodexAppServerClient.run(
                history: [.init(role: "user", content: .text("stall"))], config: config,
                webSearch: true, executableOverride: executable, warmServer: server, inactivityTimeout: 3
            ) {
                if case .partial(let text) = event {
                    reused = text.hasPrefix(restart.pid + " ")
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            return reused
        }
        let reused = await cancelled.value
        let afterStop = await send("after-stop", "sol", search: true)
        log.check("Stop discards the active server", reused && afterStop.cold && !afterStop.pid.isEmpty
                  && afterStop.pid != restart.pid)
        try? await Task.sleep(for: .milliseconds(850))
        let expired = await send("expired", "sol", search: true)
        log.check("idle expiry", expired.cold && !expired.pid.isEmpty && expired.pid != afterStop.pid)
        server.reset()
        let reset = await send("reset", "sol", search: true)
        log.check("provider change drops standby", reset.cold && !reset.pid.isEmpty && reset.pid != expired.pid)
    }
    server.reset()
    log.finish()
}

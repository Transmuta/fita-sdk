import Foundation

/// The user's flags. Fita is the one that decides (`POST /v1/flags`); here is the last answer, in memory and in
/// `flags.json` for 24 h, so that the app opens without internet with the same variants. With consent pending,
/// nothing goes to disk.
struct Flags {
    struct Answer: Equatable {
        let variant: String
        let value: String
    }

    /// What the flags keep inside `Scope`.
    struct State {
        fileprivate var answers: [String: Answer] = [:]
        fileprivate var loaded = false
        fileprivate var closed = false
        /// Counts the fetches: the answer to an old fetch (the user changed in the middle) is thrown away.
        fileprivate var generation = 0
        /// The wait before the next attempt, if the current one fails; zero, the last one worked.
        fileprivate var backoff: TimeInterval = 0
        fileprivate var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
        fileprivate var waiterSeq = 0
        /// When each exposure (flag, user and variant) last went out.
        fileprivate var exposed: [String: Date] = [:]

        /// The user changed: the answers still apply, and `ready` waits for theirs.
        mutating func personChanged() {
            loaded = false
        }

        /// Empties the `ready` wait and returns whoever was waiting, to be woken outside the lock.
        fileprivate mutating func takeWaiters() -> [CheckedContinuation<Bool, Never>] {
            defer { waiters = [:] }
            return Array(waiters.values)
        }

        /// Whether the exposure goes out: once per flag, user and variant every 24 h, like the other device SDKs.
        fileprivate mutating func expose(_ key: String, _ now: Date) -> Bool {
            if let last = exposed[key], (0...Flags.ttl).contains(now.timeIntervalSince(last)) { return false }
            if exposed.count >= Flags.maxExposed { exposed = [:] }
            exposed[key] = now
            return true
        }

        fileprivate mutating func arrived(_ answers: [String: Answer]) -> [CheckedContinuation<Bool, Never>] {
            self.answers = answers
            loaded = true
            return takeWaiters()
        }
    }

    /// A flag's answer and what to do with it.
    struct Decision {
        let answer: Answer
        /// The first time of this variant with this user today: the exposure goes out.
        var expose = false
        /// The variant is another one: the crash's scope needs it.
        var changed = false
    }

    private static let ttl: TimeInterval = 24 * 60 * 60
    private static let maxExposed = 10_000
    /// The cap on the wait between attempts.
    private static let maxBackoff: TimeInterval = 60

    let config: Config
    let scope: Locked<Scope>
    let disk: Disk
    let transport: Transport
    let guardian: Guard
    let now: @Sendable () -> Date

    private var file: URL { config.directory.appendingPathComponent("flags.json") }

    // MARK: - Deciding

    /// The saved answer, or `nil` if the flag did not come. After `close`, it keeps answering with the last one:
    /// what the app shows does not go back in the middle of use.
    func decide(_ name: String) -> Decision? {
        let now = now()
        return scope.withLock { scope in
            guard let answer = scope.flags.answers[name] else { return nil }
            var decision = Decision(answer: answer)
            if scope.flags.closed { return decision }
            decision.changed = scope.consulted.updateValue(answer.variant, forKey: name) != answer.variant
            if scope.consent == .granted {
                decision.expose = scope.flags.expose("\(name)\u{0}\(scope.subject)\u{0}\(answer.variant)", now)
            }
            return decision
        }
    }

    // MARK: - Fetching

    /// Takes the ones saved for the current user, if they still apply, and asks Fita for its own.
    func load() {
        let (generation, key, useCache) = scope.withLock { scope in
            scope.flags.generation += 1
            scope.flags.backoff = 0
            return (scope.flags.generation, self.key(scope), scope.consent == .granted)
        }
        if useCache, let saved = readSaved(key) { _ = accept(saved, generation: generation) }
        ask(generation)
    }

    /// Whose the saved answers are.
    private func key(_ scope: Scope) -> String { "\(config.env):\(scope.subject)" }

    /// One attempt. Does nothing if the user changed (their fetch has already gone out) or if the SDK turned off.
    private func ask(_ generation: Int) {
        let question = scope.withLock { scope -> (key: String, person: [(String, JSON)])? in
            guard generation == scope.flags.generation, !scope.flags.closed else { return nil }
            var person: [(String, JSON)] = [("id", .string(scope.subject))]
            if let email = scope.person?.email { person.append(("email", .string(email))) }
            if let company = scope.person?.company { person.append(("company", .string(company))) }
            if let properties = scope.person?.properties() { person.append(("properties", properties)) }
            person.append(("device", .string("app")))
            return (key(scope), person)
        }
        guard let question else { return }
        let body = JSON.object([("env", .string(config.env)), ("context", .object(question.person))])
        transport.send(config.post("/v1/flags", body.text)) { result in
            if answered(result, generation: generation, key: question.key) {
                scope.withLock { $0.flags.backoff = 0 }
            } else {
                askLater(generation)
            }
        }
    }

    /// Tries again in 1, 2, 4 s… up to 60 s, like the Android and Flutter SDKs.
    private func askLater(_ generation: Int) {
        let wait = scope.withLock { scope -> TimeInterval? in
            guard generation == scope.flags.generation, !scope.flags.closed else { return nil }
            scope.flags.backoff = min(Flags.maxBackoff, scope.flags.backoff == 0 ? 1 : scope.flags.backoff * 2)
            return scope.flags.backoff
        }
        guard let wait else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + wait) { ask(generation) }
    }

    /// `true` if repeating is no use: the answer arrived, or Fita rejected it.
    private func answered(_ result: SendResult, generation: Int, key: String) -> Bool {
        switch result {
        case .ok(let data):
            guard let body = JSON.parse(data), let flags = body["flags"] else { return false }
            let answers = Flags.parse(flags)
            _ = accept(answers, generation: generation, saving: key)
        case .retry:
            return false
        case .refused(let status, _) where status == 401 || status == 403:
            guardian.warn("flags", "the flags were rejected (\(status)): check the public key and the plan.")
        case .refused(let status, _) where (300..<400).contains(status):
            guardian.warn(
                "flags", "the address answered with a redirect (\(status)), which the SDK does not follow; check the host")
        case .refused:
            break
        }
        return true
    }

    /// Replaces the answers and wakes whoever is waiting. `false` if the user changed in the middle (the new fetch
    /// applies) or if the SDK has already turned off. With `key`, they also go to disk, and the write enters the
    /// queue before anyone knows they arrived: whoever turns the SDK off right away waits for it.
    private func accept(_ answers: [String: Answer], generation: Int, saving key: String? = nil) -> Bool {
        let saved = key.map { document(answers, key: $0) }
        let waiting = scope.withLock { scope -> [CheckedContinuation<Bool, Never>]? in
            guard generation == scope.flags.generation, !scope.flags.closed else { return nil }
            if let saved, scope.consent == .granted { disk.write(saved, to: file) }
            return scope.flags.arrived(answers)
        }
        guard let waiting else { return false }
        for waiter in waiting { waiter.resume(returning: true) }
        return true
    }

    /// The `{"flag": {"variant": "on", "value": ""}}` of the answer. What has no variant is left out.
    static func parse(_ json: JSON) -> [String: Answer] {
        var out: [String: Answer] = [:]
        for (name, answer) in json.members ?? [] {
            guard let variant = answer["variant"]?.string else { continue }
            out[name] = Answer(variant: variant, value: answer["value"]?.string ?? "")
        }
        return out
    }

    // MARK: - The disk

    private func readSaved(_ key: String) -> [String: Answer]? {
        guard let saved = JSONFile.read(file), saved["key"]?.string == key, let at = saved["at"]?.number,
            (0..<Flags.ttl).contains(now().timeIntervalSince1970 - at)
        else { return nil }
        return saved["flags"].map(Flags.parse)
    }

    private func document(_ answers: [String: Answer], key: String) -> JSON {
        let flags = answers.sorted { $0.key < $1.key }.map { name, answer -> (String, JSON) in
            (name, .object([("variant", .string(answer.variant)), ("value", .string(answer.value))]))
        }
        return .object([("key", .string(key)), ("at", .double(now().timeIntervalSince1970)), ("flags", .object(flags))])
    }

    /// Deletes the ones saved on the device. The ones in memory still apply.
    func forget() {
        disk.remove(file)
    }

    // MARK: - Waiting

    func ready(timeout: TimeInterval) async -> Bool {
        guard let id = ticket() else { return isLoaded }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            guard wait(id, continuation) else {
                continuation.resume(returning: true)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout.safeDelay) { timedOut(id) }
        }
    }

    private var isLoaded: Bool { scope.withLock { $0.flags.loaded } }

    /// A place in the wait, or `nil` if there is nothing to wait for (they have arrived, or the SDK turned off).
    private func ticket() -> Int? {
        scope.withLock { scope in
            guard !scope.flags.loaded, !scope.flags.closed else { return nil }
            scope.flags.waiterSeq += 1
            return scope.flags.waiterSeq
        }
    }

    /// Keeps whoever is waiting; `false` if the flags arrived in the meantime.
    private func wait(_ id: Int, _ continuation: CheckedContinuation<Bool, Never>) -> Bool {
        scope.withLock { scope in
            if scope.flags.loaded { return false }
            scope.flags.waiters[id] = continuation
            return true
        }
    }

    private func timedOut(_ id: Int) {
        let (waiter, loaded) = scope.withLock { ($0.flags.waiters.removeValue(forKey: id), $0.flags.loaded) }
        waiter?.resume(returning: loaded)
    }

    /// Fetches and writes nothing more, and releases whoever is waiting.
    func close() {
        let waiting = scope.withLock { scope in
            scope.flags.closed = true
            return scope.flags.takeWaiters()
        }
        for waiter in waiting { waiter.resume(returning: false) }
    }
}

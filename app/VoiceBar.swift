// VoiceBar — menu bar app that speaks Claude Code events.
//
// bin/hook drops JSON events into <project>/spool/. This app polls that folder,
// filters by the enabled toggle and mode, optionally summarizes via Gemini,
// speaks via ElevenLabs or Google Gemini TTS (falls back to the system voice) and plays one item at a time.

import AVFoundation
import SwiftUI

let projectDir = Bundle.main.bundleURL.deletingLastPathComponent()
let configURL = projectDir.appendingPathComponent("config/config.json")
let spoolURL = projectDir.appendingPathComponent("spool")
let logURL = projectDir.appendingPathComponent("voicebar.log")

func vlog(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: logURL)
    }
}

struct Config: Codable {
    var enabled = true
    var mode = "full"  // "full" | "end"
    var voiceId = "21m00Tcm4TlvDq8ikWAM"
    var modelId = "eleven_flash_v2_5"
    var elevenlabsApiKey = ""
    var geminiApiKey = ""
    var agentVoices = true  // subagents speak with voices from agentVoicePool
    var agentVoicePool: [String] = []
    var engine = "elevenlabs"  // "elevenlabs" | "google" (Gemini TTS, uses geminiApiKey) | "system" (macOS voice)
    var systemVoiceId = ""  // AVSpeechSynthesisVoice identifier; "" = system default
    var systemVoicePool: [String] = []
    var googleVoiceId = "Kore"
    var googleVoicePool: [String] = []
    var googleTtsModel = "gemini-3.8-flash-lite-tts"
    var summaryModel = "gemini-2.5-flash-lite"
    var summarize = true  // off = speak long final messages in full
    var subagentMode = "full"  // "full" | "result" (final message only) | "off"
    var greeting = true  // say hello at launch
}

struct Event: Codable {
    var sessionId: String
    var agentId: String?  // set when a subagent triggered the event
    var agentType: String?
    var kind: String  // intermediate | final | permission | bash_error
    var text: String
    var ts: Double
}

struct Voice: Codable, Hashable {
    var voiceId: String
    var name: String
}

func snakeDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}

func snakeEncoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.keyEncodingStrategy = .convertToSnakeCase
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return e
}

// File values over defaults, so a config written before a field existed still loads.
func loadConfig() -> Config {
    let defaults = (try? JSONSerialization.jsonObject(with: snakeEncoder().encode(Config()))) as? [String: Any] ?? [:]
    let file = (try? Data(contentsOf: configURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
    let merged = defaults.merging(file) { $1 }
    return (try? JSONSerialization.data(withJSONObject: merged)).flatMap { try? snakeDecoder().decode(Config.self, from: $0) } ?? Config()
}

// Launch greeting: time of day + weekday, random line, "welcome back" on a relaunch the same day.
func greeting(at date: Date = Date(), returning: Bool) -> String {
    if returning {
        return ["Welcome back. Let's pick up where we left off.", "Back online. Where were we?"].randomElement()!
    }
    let hour = Calendar.current.component(.hour, from: date)
    let hello = hour < 5 || hour >= 23 ? "Burning the midnight oil? I'm here."
        : hour < 12 ? "Good morning." : hour < 18 ? "Good afternoon." : "Good evening."
    var lines = [
        "I'm ready when you are. Let's do some serious work.",
        "Voice is on. Let's build something good today.",
        "All systems go. What are we tackling first?",
    ]
    switch Calendar.current.component(.weekday, from: date) {  // 1 = Sunday
    case 2: lines += ["New week, clean slate. Let's set the pace.", "Monday. Let's get the hard thing done first."]
    case 6: lines += ["It's Friday. Let's ship something before the weekend.", "Friday. Small, safe changes, and then we celebrate."]
    case 1, 7: lines += ["Weekend session? Respect. Let's make it count."]
    default: break
    }
    return hello + " " + lines.randomElement()!
}

// Installed macOS voices, English and Dutch only (the full list is ~180 entries).
let systemVoices: [Voice] = AVSpeechSynthesisVoice.speechVoices()
    .filter { $0.language.hasPrefix("en") || $0.language.hasPrefix("nl") }
    .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
    .map { v in
        // Enhanced/premium voices already say so in their name, e.g. "Daniel (Enhanced)".
        Voice(voiceId: v.identifier, name: "\(v.name) \u{2013} \(v.language)")
    }

// Gemini TTS prebuilt voices (fixed list, no API to fetch them).
let googleVoices: [Voice] = """
    Achernar Achird Algenib Algieba Alnilam Aoede Autonoe Callirrhoe Charon Despina Enceladus Erinome \
    Fenrir Gacrux Iapetus Kore Laomedeia Leda Orus Pulcherrima Puck Rasalgethi Sadachbia Sadaltager \
    Schedar Sulafat Umbriel Vindemiatrix Zephyr Zubenelgenubi
    """.split(separator: " ").map { Voice(voiceId: String($0), name: String($0)) }

@MainActor
final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    @Published var config: Config { didSet { saveConfig() } }
    @Published var voices: [Voice] = []
    @Published var googleTtsModels: [String] = []
    @Published var summaryModels: [String] = []
    @Published var isSpeaking = false
    @Published var isPaused = false
    @Published var nowSpeaking: String?
    @Published var queued = 0
    @Published var loading: String?  // set while a summarize/TTS request is in flight

    private var queue: [Event] = []
    private var working = false
    private var generation = 0  // bumped by clear() so in-flight items get dropped
    private var lastText: [String: String] = [:]
    private var agentVoice: [String: String] = [:]  // agent_id -> voice_id
    private var nextPoolIndex = 0
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()
    private var finish: (() -> Void)?

    override init() {
        config = loadConfig()
        super.init()
        synth.delegate = self
        try? FileManager.default.createDirectory(at: spoolURL, withIntermediateDirectories: true)
        drainSpool(drop: true)  // never replay events from before launch
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            Task { @MainActor in self.drainSpool(drop: false) }
        }
        Task { await loadVoices() }
        Task { await loadGoogleModels() }
        if config.greeting && config.enabled {
            let last = UserDefaults.standard.object(forKey: "lastGreeting") as? Date
            UserDefaults.standard.set(Date(), forKey: "lastGreeting")
            let text = greeting(returning: last.map(Calendar.current.isDateInToday) ?? false)
            Task {
                // ponytail: fixed wait for the network at login; if TTS still fails, play() uses the system voice.
                try? await Task.sleep(for: .seconds(3))
                queue.append(Event(sessionId: "app", kind: "greeting", text: text, ts: Date().timeIntervalSince1970))
                drainSpool(drop: false)  // starts the worker
            }
        }
    }

    private func saveConfig() {
        try? snakeEncoder().encode(config).write(to: configURL)
    }

    // MARK: spool

    private func drainSpool(drop: Bool) {
        let files = (try? FileManager.default.contentsOfDirectory(at: spoolURL, includingPropertiesForKeys: nil)) ?? []
        for url in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let event = (try? Data(contentsOf: url)).flatMap { try? snakeDecoder().decode(Event.self, from: $0) }
            try? FileManager.default.removeItem(at: url)
            vlog("spool \(url.lastPathComponent): \(event.map { "\($0.kind), age \(Int(Date().timeIntervalSince1970 - $0.ts))s" } ?? "UNREADABLE")\(drop ? ", dropped (startup)" : "")")
            guard !drop, let event, config.enabled else { continue }
            guard Date().timeIntervalSince1970 - event.ts < 30 else { continue }
            guard event.kind != "intermediate" || config.mode == "full" else { continue }
            guard event.agentId == nil || event.kind != "intermediate" || config.subagentMode == "full" else { continue }
            // "off" silences everything a subagent emits (final, bash_error) except permission prompts, which need the user.
            guard event.agentId == nil || event.kind == "permission" || config.subagentMode != "off" else { continue }
            let key = event.sessionId + (event.agentId ?? "")
            guard lastText[key] != event.text else { continue }
            lastText[key] = event.text
            queue.append(event)
            queued = queue.count
            vlog("queued \(event.agentType ?? "main") \(event.kind) (\(event.text.count) chars), queue=\(queue.count), working=\(working)")
        }
        if !working && !queue.isEmpty {
            working = true  // set before the Task starts, or the next poll spawns a second worker
            Task { await work() }
        }
    }

    private func work() async {
        defer { working = false }
        while !queue.isEmpty {
            let event = queue.removeFirst()
            queued = queue.count
            let gen = generation
            var text = event.text
            if config.summarize && event.kind == "final" && text.count > 200 {
                loading = "Summarizing…"
                text = await summarize(text) ?? text
            }
            let system = config.engine == "system"
            let voiceId = voice(for: event)
            let name = voiceName(voiceId)
            vlog("speaking \(text.count) chars, \(event.agentType ?? "main"), voice \(name)")
            if !system { loading = "Generating speech…" }
            let audio = system ? nil : config.engine == "google" ? await googleTTS(text, voice: voiceId) : await tts(text, voiceId: voiceId)
            loading = nil
            if !system { vlog("tts \(audio == nil ? "failed, using system voice" : "ok")") }
            guard gen == generation, config.enabled else { continue }
            nowSpeaking = "\(event.agentType ?? "Main"): \(text.count > 40 ? text.prefix(40) + "…" : text)"
            await play(audio, fallbackText: text, systemVoiceId: system ? voiceId : config.systemVoiceId)
            nowSpeaking = nil
        }
    }

    func voiceName(_ id: String) -> String {
        engineVoices.first { $0.voiceId == id }?.name ?? (id.isEmpty ? "macOS default" : id)
    }

    var engineVoices: [Voice] {
        ["system": systemVoices, "google": googleVoices][config.engine] ?? voices
    }

    // Main voice and subagent pool of the selected engine.
    var mainVoice: Binding<String> {
        switch config.engine {
        case "system": return Binding { self.config.systemVoiceId } set: { self.config.systemVoiceId = $0 }
        case "google": return Binding { self.config.googleVoiceId } set: { self.config.googleVoiceId = $0 }
        default: return Binding { self.config.voiceId } set: { self.config.voiceId = $0 }
        }
    }

    var voicePool: Binding<[String]> {
        switch config.engine {
        case "system": return Binding { self.config.systemVoicePool } set: { self.config.systemVoicePool = $0 }
        case "google": return Binding { self.config.googleVoicePool } set: { self.config.googleVoicePool = $0 }
        default: return Binding { self.config.agentVoicePool } set: { self.config.agentVoicePool = $0 }
        }
    }

    private func voice(for event: Event) -> String {
        let pool = voicePool.wrappedValue
        guard let agent = event.agentId, config.agentVoices, !pool.isEmpty else {
            return mainVoice.wrappedValue
        }
        let key = config.engine + ":" + agent  // an agent keeps its voice per engine
        if let v = agentVoice[key] { return v }
        let v = pool[nextPoolIndex % pool.count]
        nextPoolIndex += 1
        agentVoice[key] = v
        return v
    }

    // MARK: playback

    private func play(_ audio: Data?, fallbackText: String, systemVoiceId: String) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            finish = { c.resume() }
            isSpeaking = true
            if let audio, let p = try? AVAudioPlayer(data: audio) {
                player = p
                p.delegate = self
                p.play()
            } else {
                if audio != nil { vlog("audio not playable, using system voice") }
                let u = AVSpeechUtterance(string: fallbackText)
                u.voice = AVSpeechSynthesisVoice(identifier: systemVoiceId)  // nil for "" = default
                synth.speak(u)
            }
        }
        player = nil
        isSpeaking = false
        isPaused = false
    }

    private func done() {
        vlog("done")
        let f = finish
        finish = nil
        f?()
    }

    func togglePause() {
        if isPaused {
            player?.play()
            synth.continueSpeaking()
        } else {
            player?.pause()
            synth.pauseSpeaking(at: .immediate)
        }
        isPaused.toggle()
    }

    func skip() {
        player?.stop()
        synth.stopSpeaking(at: .immediate)
        done()
    }

    func clear() {
        generation += 1
        queue.removeAll()
        queued = 0
        skip()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.done() }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.done() }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.done() }
    }

    // MARK: APIs

    private func tts(_ text: String, voiceId: String) async -> Data? {
        guard !config.elevenlabsApiKey.isEmpty else { return nil }
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue(config.elevenlabsApiKey, forHTTPHeaderField: "xi-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "text": text, "model_id": config.modelId,
            "voice_settings": ["stability": 0.5, "similarity_boost": 0.75],
        ])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode ?? 0 < 300, data.count > 1024 else { return nil }
        return data
    }

    private func googleTTS(_ text: String, voice: String) async -> Data? {
        guard !config.geminiApiKey.isEmpty else { return nil }
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue(config.geminiApiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": config.googleTtsModel,
            "input": [["type": "user_input", "content": [["type": "text", "text": text]]]],
            "response_format": ["type": "audio"],
            "generation_config": ["speech_config": [["voice": voice]]],
        ])
        // Response: steps[type=model_output].content[type=audio].data = base64 WAV, or raw 16-bit mono PCM
        // (mime audio/L16, sample_rate field) from the gemini-2.5 TTS models.
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code < 300 else {
            vlog("google tts HTTP \(code): \(String(data: data.prefix(300), encoding: .utf8) ?? "")")
            return nil
        }
        let steps = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["steps"] as? [[String: Any]] ?? []
        let audio = steps.filter { $0["type"] as? String == "model_output" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .last { $0["type"] as? String == "audio" }
        guard let pcm = (audio?["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
        return pcm.starts(with: Data("RIFF".utf8)) ? pcm : wav(pcm, rate: audio?["sample_rate"] as? Int ?? 24000)
    }

    // 44-byte WAV header around 16-bit mono PCM so AVAudioPlayer can play it.
    private func wav(_ pcm: Data, rate: Int) -> Data {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8) + le(UInt32(36 + pcm.count)) + Data("WAVEfmt ".utf8)
        d += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(rate)) + le(UInt32(rate * 2)) + le(UInt16(2)) + le(UInt16(16))
        return d + Data("data".utf8) + le(UInt32(pcm.count)) + pcm
    }

    private func summarize(_ text: String) async -> String? {
        guard !config.geminiApiKey.isEmpty else { return nil }
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(config.summaryModel):generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue(config.geminiApiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let system = """
            You compress text into a short, spoken summary.
            Plain text only. No quotes, no markdown, no preamble like "Summary:".
            Capture the most actionable signal. Be concise but complete.
            """
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "system_instruction": ["parts": [["text": system]]],
            "contents": [["parts": [["text": "Summarize this text: \(text.prefix(100_000))"]]]],
            "generationConfig": ["temperature": 0.2, "maxOutputTokens": 1024],
        ])
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parts = ((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]],
              let out = parts.first?["text"] as? String, !out.isEmpty else { return nil }
        return out
    }

    func loadVoices() async {
        guard !config.elevenlabsApiKey.isEmpty else { return }
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/voices")!)
        req.setValue(config.elevenlabsApiKey, forHTTPHeaderField: "xi-api-key")
        struct Resp: Codable { var voices: [Voice] }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let r = try? snakeDecoder().decode(Resp.self, from: data) else { return }
        voices = r.voices.sorted { $0.name < $1.name }
    }

    func loadGoogleModels() async {
        guard !config.geminiApiKey.isEmpty else { return }
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")!)
        req.setValue(config.geminiApiKey, forHTTPHeaderField: "x-goog-api-key")
        struct Model: Codable { var name: String; var supportedGenerationMethods: [String]? }
        struct Resp: Codable { var models: [Model] }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let r = try? JSONDecoder().decode(Resp.self, from: data) else { return }
        let names = r.models.filter { $0.supportedGenerationMethods?.contains("generateContent") ?? false }
            .map { $0.name.replacingOccurrences(of: "models/", with: "") }
            .filter { $0.hasPrefix("gemini") }.sorted()
        googleTtsModels = names.filter { $0.hasSuffix("-tts") || $0.contains("-tts-") }
        // Text models only; skip ones that can't summarize (image, transcribe, robotics, ...).
        summaryModels = names.filter { n in !["tts", "image", "transcribe", "robotics", "computer-use", "omni"].contains { n.contains($0) } }
    }
}

@main
struct VoiceBarApp: App {
    @StateObject private var s = Speaker()

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    var icon: String {
        !s.config.enabled ? "speaker.slash" : s.isSpeaking ? "speaker.wave.3.fill" : s.loading != nil ? "hourglass" : "speaker.wave.2"
    }

    var body: some Scene {
        MenuBarExtra("Claude Voice", systemImage: icon) {
            if s.isSpeaking {
                Text("Speaking \(s.nowSpeaking ?? "")\(s.queued > 0 ? " · \(s.queued) queued" : "")")
                Button(s.isPaused ? "Resume" : "Pause") { s.togglePause() }
                Button("Skip") { s.skip() }
                Button("Stop & clear queue") { s.clear() }
            } else if let loading = s.loading {
                Text("\(loading)\(s.queued > 0 ? " · \(s.queued) queued" : "")")
                Button("Stop & clear queue") { s.clear() }
            } else {
                Text(s.config.enabled ? "Idle" : "Muted")
            }

            Divider()
            Toggle("Speaking enabled", isOn: Binding(
                get: { s.config.enabled },
                set: { s.config.enabled = $0; if !$0 { s.clear() } }))
            Divider()

            Section("Main agent") {
                Picker("Speak: \(s.config.mode == "full" ? "Everything" : "Final answer only")", selection: $s.config.mode) {
                    Text("Everything").tag("full")
                    Text("Final answer only").tag("end")
                }
                if s.config.engine == "system" {
                    Picker("Voice: \(s.voiceName(s.config.systemVoiceId))", selection: $s.config.systemVoiceId) {
                        Text("System default").tag("")
                        ForEach(systemVoices, id: \.voiceId) { Text($0.name).tag($0.voiceId) }
                    }
                } else if s.config.engine == "google" {
                    Picker("Voice: \(s.config.googleVoiceId)", selection: $s.config.googleVoiceId) {
                        ForEach(googleVoices, id: \.voiceId) { Text($0.name).tag($0.voiceId) }
                    }
                } else {
                    Picker("Voice: \(s.voiceName(s.config.voiceId))", selection: $s.config.voiceId) {
                        if !s.voices.contains(where: { $0.voiceId == s.config.voiceId }) {
                            Text(s.voices.isEmpty ? "Current (no voice list, check API key)" : "Current").tag(s.config.voiceId)
                        }
                        ForEach(s.voices, id: \.voiceId) { Text($0.name).tag($0.voiceId) }
                    }
                }
            }

            Section("Subagents") {
                Picker("Speak: \(["full": "Everything", "result": "Only result", "off": "Off"][s.config.subagentMode] ?? s.config.subagentMode)",
                       selection: $s.config.subagentMode) {
                    Text("Everything").tag("full")
                    Text("Only result").tag("result")
                    Text("Off").tag("off")
                }
                if s.config.subagentMode != "off" {
                    let pool = s.voicePool
                    let own = s.config.agentVoices && !pool.wrappedValue.isEmpty
                    Menu(own ? "Voices: \(pool.wrappedValue.count) own voices" : "Voices: same as main") {
                        Toggle("Own voice per subagent", isOn: $s.config.agentVoices)
                        if s.config.agentVoices {
                            Divider()
                            ForEach(s.engineVoices, id: \.voiceId) { v in poolToggle(v, pool: pool) }
                        }
                    }
                }
            }

            Section("Voice engine") {
                Picker("Engine: \(["system": "macOS voice", "google": "Google Gemini"][s.config.engine] ?? "ElevenLabs")", selection: $s.config.engine) {
                    Text("ElevenLabs").tag("elevenlabs")
                    Text("Google Gemini").tag("google")
                    Text("macOS voice").tag("system")
                }
                if s.config.engine == "elevenlabs" {
                    Button("Refresh voices") { Task { await s.loadVoices() } }
                }
                if s.config.engine == "google" {
                    modelPicker("Voice model", selection: $s.config.googleTtsModel, models: s.googleTtsModels)
                }
            }

            if !s.config.geminiApiKey.isEmpty {
                Section("Summaries") {
                    Toggle("Summarize long answers", isOn: $s.config.summarize)
                    if s.config.summarize {
                        modelPicker("Summary model", selection: $s.config.summaryModel, models: s.summaryModels)
                    }
                }
            }

            Divider()
            Toggle("Greet on launch", isOn: $s.config.greeting)
            SettingsButton()
            Button("Quit") { NSApp.terminate(nil) }
        }

        Settings { KeysView(s: s) }
    }
}

func modelPicker(_ label: String, selection: Binding<String>, models: [String]) -> some View {
    Picker("\(label): \(selection.wrappedValue)", selection: selection) {
        if !models.contains(selection.wrappedValue) {
            Text(models.isEmpty ? "Current (no model list, check API key)" : "Current").tag(selection.wrappedValue)
        }
        ForEach(models, id: \.self) { Text($0).tag($0) }
    }
}

func poolToggle(_ v: Voice, pool: Binding<[String]>) -> some View {
    Toggle(v.name, isOn: Binding(
        get: { pool.wrappedValue.contains(v.voiceId) },
        set: { on in
            pool.wrappedValue.removeAll { $0 == v.voiceId }
            if on { pool.wrappedValue.append(v.voiceId) }
        }))
}

// Needs its own View to read openSettings from the environment.
struct SettingsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            NSApp.activate(ignoringOtherApps: true)  // menu bar apps open windows behind others otherwise
            openSettings()
        }
    }
}

// Plain class instead of @State: @State is a macro in the macOS 27 SDK and the
// Command Line Tools ship without the SwiftUIMacros plugin, so it won't build without Xcode.
final class KeysForm: ObservableObject {
    @Published var elevenlabs = ""
    @Published var gemini = ""
    @Published var status = ""
}

struct KeysView: View {
    @ObservedObject var s: Speaker
    @StateObject private var f = KeysForm()

    var body: some View {
        Form {
            SecureField("ElevenLabs API key", text: $f.elevenlabs)
            SecureField("Gemini API key (summaries + Google voice)", text: $f.gemini)
            HStack {
                Text(f.status).foregroundStyle(.secondary)
                Spacer()
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440)
        .onAppear {
            f.elevenlabs = s.config.elevenlabsApiKey
            f.gemini = s.config.geminiApiKey
            f.status = ""
        }
    }

    private func save() {
        s.config.elevenlabsApiKey = f.elevenlabs.trimmingCharacters(in: .whitespacesAndNewlines)
        s.config.geminiApiKey = f.gemini.trimmingCharacters(in: .whitespacesAndNewlines)
        f.status = "Checking…"
        Task {
            s.voices = []
            await s.loadVoices()
            await s.loadGoogleModels()
            f.status = s.voices.isEmpty ? "Saved, but ElevenLabs didn't accept the key." : "Saved. \(s.voices.count) voices loaded."
        }
    }
}

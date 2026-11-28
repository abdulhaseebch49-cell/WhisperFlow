import AppKit
import AVFoundation
import Carbon
import Speech
import SwiftUI

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("WhisperFlow")
let accent = Color(red: 0.03, green: 0.39, blue: 0.30)
enum Phase { case idle, setup, permission, recording, transcribing }

// One private subprocess per selected model. All pipe access is serialized.
final class VoiceWorker {
    private let queue = DispatchQueue(label: "WhisperFlow.decoder", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var loaded = ""
    private var cpuOnly = false

    private func reset() {
        try? input?.close()
        if let process, process.isRunning { process.terminate() }
        try? output?.close()
        process = nil; input = nil; output = nil; loaded = ""
    }
    private func start(_ model: String) throws {
        if loaded == model, process?.isRunning == true { return }
        reset()
        let child = Process(), requests = Pipe(), replies = Pipe()
        child.executableURL = support.appendingPathComponent("env/bin/python")
        child.arguments = ["-B", "-u", Bundle.main.resourceURL!.appendingPathComponent("engine.py").path, "serve", model, support.path]
        if cpuOnly {
            var environment = ProcessInfo.processInfo.environment
            environment["WHISPERFLOW_CPU_ONLY"] = "1"
            child.environment = environment
        }
        child.standardInput = requests; child.standardOutput = replies
        child.standardError = FileHandle.nullDevice
        try child.run()
        process = child; loaded = model
        input = requests.fileHandleForWriting; output = replies.fileHandleForReading
    }
    func warm(_ model: String?) {
        queue.async {
            if let model { try? self.start(model) } else { self.reset() }
        }
    }
    private func request(model: String, url: URL, language: String) throws -> Data {
        try start(model)
        var message = try JSONEncoder().encode(["audio":url.path, "language":language])
        message.append(10)
        try input!.write(contentsOf: message)
        var reply = Data()
        while reply.last != 10 {
            let chunk = output!.availableData
            guard !chunk.isEmpty else { throw CocoaError(.fileReadUnknown) }
            reply.append(chunk)
        }
        return reply
    }
    func transcribe(model: String, url: URL, language: String, completion: @escaping (Result<Data, Error>) -> Void) {
        queue.async {
            let result = Result<Data, Error> {
                do { return try self.request(model:model,url:url,language:language) }
                catch {
                    self.cpuOnly = true
                    self.reset()
                    return try self.request(model:model,url:url,language:language)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

final class Studio: NSObject, ObservableObject, AVAudioRecorderDelegate {
    static let shared = Studio()
    @Published var phase: Phase = .idle
    @Published var model = UserDefaults.standard.string(forKey: "model") ?? "base" {
        didSet { UserDefaults.standard.set(model, forKey: "model"); message = ""; warmModel() }
    }
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "auto" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    @Published var insert = UserDefaults.standard.object(forKey: "insert") as? Bool ?? false {
        didSet { UserDefaults.standard.set(insert, forKey: "insert") }
    }
    @Published var transcript = ""
    @Published var message = ""
    @Published var seconds = 0
    @Published var levels = Array(repeating: CGFloat(0.03), count: 55)
    let worker = VoiceWorker()
    func warmModel() { worker.warm(ready && model != "system" ? model : nil) }
    @Published var showReader = false
    var savedTranscript = ""
    var recorder: AVAudioRecorder?
    var speech: SFSpeechRecognitionTask?
    var speechRecognizer: SFSpeechRecognizer?
    var timer: Timer?
    var clip: URL?
    var focus: AXUIElement?
    var targetPID: pid_t?
    var onState: (() -> Void)?
    var reveal: (() -> Void)?
    var ready: Bool { model == "system" || (FileManager.default.fileExists(atPath: support.appendingPathComponent("ready-" + model).path) && FileManager.default.isExecutableFile(atPath: support.appendingPathComponent("env/bin/python").path)) }
    var busy: Bool { phase != .idle }
    func state(_ value: Phase, _ description: String) {
        phase = value; message = description; onState?()
    }
    func run(_ executable: URL, _ args: [String], done: @escaping (Result<Data, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            let output = Pipe()
            let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            FileManager.default.createFile(atPath: log.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: log) }
            do {
                let errors = try FileHandle(forWritingTo: log)
                defer { try? errors.close() }
                process.executableURL = executable; process.arguments = args
                process.standardOutput = output; process.standardError = errors
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    let detail = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last.map(String.init) ?? "Engine exited unexpectedly."
                    throw NSError(domain: "WhisperFlow", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
                }
                DispatchQueue.main.async { done(.success(data)) }
            } catch { DispatchQueue.main.async { done(.failure(error)) } }
        }
    }
    func prepare() {
        guard !busy else { return }
        state(.setup, "Downloading the engine and voice model. Keep this window open.")
        let cache = support.appendingPathComponent("models")
        let repo = model == "turbo" ? "models--mobiuslabsgmbh--faster-whisper-large-v3-turbo" : "models--Systran--faster-whisper-" + model
        let blobs = cache.appendingPathComponent(repo).appendingPathComponent("blobs")
        let downloadTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.phase == .setup else { return }
            let files = (try? FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let size = files.filter { $0.lastPathComponent.hasSuffix(".incomplete") }.compactMap {
                try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize
            }.reduce(0, +)
            if size > 0 { self.message = "Downloading model data · " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) + " received" }
        }
        let resources = Bundle.main.resourceURL!
        run(URL(fileURLWithPath: "/bin/bash"), [resources.appendingPathComponent("prepare.sh").path, support.path, model, resources.appendingPathComponent("engine.py").path]) { result in
            downloadTimer.invalidate()
            switch result {
            case .success: self.warmModel(); self.state(.idle, "Model ready. You can now dictate offline.")
            case .failure(let error): self.state(.idle, "Setup failed. Check your internet connection and retry. " + error.localizedDescription)
            }
        }
    }
    func focusedElement() -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func toggle(shortcut: Bool = false) {
        if phase == .recording { stop(); return }
        guard !busy else { return }
        guard ready else { reveal?(); message = "Download the selected model first, or choose Built-in for English."; return }
        targetPID = shortcut ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        if targetPID == ProcessInfo.processInfo.processIdentifier { targetPID = nil }
        focus = insert && targetPID != nil && AXIsProcessTrusted() ? focusedElement() : nil
        state(.permission, "Checking microphone access…")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else { self.state(.idle, "Allow WhisperFlow in System Settings → Privacy & Security → Microphone."); self.reveal?(); return }
                if self.model == "system" {
                    SFSpeechRecognizer.requestAuthorization { auth in DispatchQueue.main.async {
                        guard auth == .authorized else { self.state(.idle, "Allow Speech Recognition in Privacy & Security, or select a Whisper model."); self.reveal?(); return }
                        guard let recognition = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognition.supportsOnDeviceRecognition, recognition.isAvailable else {
                            self.state(.idle, "On-device English is unavailable. Download a Whisper model under Voice model."); self.reveal?(); return
                        }
                        self.speechRecognizer = recognition; self.start()
                    } }
                } else { self.start() }
            }
        }
    }
    func start() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        clip = url
        do {
            let rec = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
            recorder = rec; rec.delegate = self; rec.isMeteringEnabled = true
            guard rec.record() else { throw NSError(domain: "", code: 1, userInfo: [NSLocalizedDescriptionKey:"Check your microphone in Sound settings."]) }
            seconds = 0; levels = Array(repeating: 0.03, count: 55)
            state(.recording, "Listening. Press the shortcut again to finish.")
            timer = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak self] _ in
                guard let self, let rec = self.recorder else { return }
                rec.updateMeters(); self.seconds = Int(rec.currentTime)
                self.levels.removeFirst(); self.levels.append(max(0.03, CGFloat(pow(10, rec.averagePower(forChannel: 0) / 32))))
            }
        } catch { finish("", error.localizedDescription) }
    }
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { if self.phase == .recording && self.recorder === recorder { self.finish("", error?.localizedDescription ?? "Recording interrupted. Try again.") } }
    }
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard self.phase == .recording, self.recorder === recorder else { return }
            if flag { self.stop() }
            else { self.finish("", "Recording was interrupted. Check your input device and try again.") }
        }
    }
    func stop() {
        guard let url = clip else { return }
        timer?.invalidate(); recorder?.stop(); recorder = nil
        state(.transcribing, "Transcribing on your Mac…")
        if model == "system", let recognition = speechRecognizer {
            let req = SFSpeechURLRecognitionRequest(url: url)
            req.requiresOnDeviceRecognition = true; req.shouldReportPartialResults = false; req.addsPunctuation = true
            speech = recognition.recognitionTask(with: req) { result, error in DispatchQueue.main.async {
                guard self.clip == url else { return }
                if let result, result.isFinal { self.finish(result.bestTranscription.formattedString, "") }
                else if let error { self.finish("", error.localizedDescription) }
            } }
            return
        }
        worker.transcribe(model:model, url:url, language:language) { result in
            do {
                let data = try result.get()
                struct Output: Decodable { let text: String?; let error: String? }
                let output = try JSONDecoder().decode(Output.self, from: data)
                self.finish(output.text ?? "", output.error ?? "")
            } catch { self.finish("", "Transcription failed. " + error.localizedDescription) }
        }
    }
    func finish(_ text: String, _ error: String) {
        timer?.invalidate(); timer = nil; recorder?.stop(); recorder = nil; speech = nil; speechRecognizer = nil
        if let clip { try? FileManager.default.removeItem(at: clip) }; clip = nil
        defer { targetPID = nil; focus = nil }
        guard !text.isEmpty else { state(.idle, error.isEmpty ? "No speech detected. Try recording closer to the microphone." : error); reveal?(); return }
        transcript += (transcript.isEmpty ? "" : "\n\n") + text
        if targetPID != nil {
            if insert, targetPID == NSWorkspace.shared.frontmostApplication?.processIdentifier,
               let focus, let current = focusedElement(), CFEqual(focus, current),
               AXUIElementSetAttributeValue(current, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                state(.idle, "Inserted at your cursor."); return
            }
            copy(text); state(.idle, "Dictation copied. Press ⌘V to paste.")
        } else { state(.idle, "Transcription complete.") }
    }
    func copy(_ text: String) { let pb = NSPasteboard.general; pb.clearContents(); pb.setString(text, forType: .string) }
    func save() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Dictation.txt"; panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do { try transcript.write(to: url, atomically: true, encoding: .utf8); savedTranscript = transcript; message = "Transcript saved." }
            catch { message = error.localizedDescription }
        }
    }
}

struct Desk: View {

    @ObservedObject var studio: Studio
    private let ink = Color(red: 0.10, green: 0.16, blue: 0.14)
    private let muted = Color(red: 0.30, green: 0.36, blue: 0.33)
    private let paper = Color(red: 0.975, green: 0.971, blue: 0.944)
    private let mint = Color(red: 0.72, green: 0.97, blue: 0.78)
    private var live: Bool { studio.phase == .recording }
    private var stateTitle: String {
        switch studio.phase {
        case .recording: return "Listening"
        case .transcribing: return "Transcribing"
        case .permission: return "Checking access"
        case .setup: return "Preparing your model"
        case .idle: return studio.ready ? "Ready to record" : "Set up dictation"
        }
    }
    private var actionTitle: String {
        switch studio.phase {
        case .idle: return studio.ready ? "Record voice" : "Download model"
        case .recording: return "Stop & transcribe"
        case .permission: return "Checking…"
        case .transcribing: return "Transcribing…"
        case .setup: return "Downloading…"
        }
    }
    private var recorder: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Circle().fill(live ? Color.orange : mint).frame(width: 8, height: 8)
                    Text(stateTitle).font(.system(size: 15, weight: .medium))
                }.foregroundColor(.white)
                Text(String(format: "%02d:%02d",studio.seconds/60,studio.seconds%60))
                    .font(.system(size: 47, weight: .light, design: .monospaced)).foregroundColor(.white)
                Button {
                    if studio.ready { studio.toggle() } else { studio.prepare() }
                } label: {
                    HStack {
                        if studio.busy && !live { ProgressView().controlSize(.small) }
                        else { Image(systemName: live ? "stop.fill" : studio.ready ? "mic.fill" : "arrow.down.circle") }
                        Text(actionTitle)
                    }.font(.system(size: 14, weight: .semibold)).padding(.horizontal, 17)
                     .frame(height: 37).foregroundColor(ink).background(mint, in: Capsule())
                }.buttonStyle(.plain).disabled(studio.busy && !live)
            }
            Spacer(minLength: 0)
            Canvas { context, size in
                let w = size.width, h = size.height
                let count = studio.levels.count
                for i in 0..<count {
                    let t = CGFloat(i) / CGFloat(count-1)
                    let envelope = 0.06 + 0.9 * pow(abs(sin(t * CGFloat.pi)),1.5) * abs(cos(t*8.5))
                    let shape = envelope * (0.2 + 0.8 * abs(sin(t * 23.0 + 0.35)))
                    let level = live ? min(1,studio.levels[i]) : shape
                    let length = 2 + level * (h-4)
                    let step = w / CGFloat(count)
                    let rect = CGRect(x: CGFloat(i)*step, y: (h-length)/2, width: max(1.5,step*0.53), height: length)
                    context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(mint.opacity(live ? 0.96 : 0.5 + 0.4*t)))
                }
            }.frame(maxWidth: 330).frame(height: 105).accessibilityHidden(true)
        }.padding(.horizontal, 25).padding(.vertical, 19)
         .background(LinearGradient(colors:[Color(red: 0.065, green: 0.17, blue: 0.135),Color(red: 0.09, green: 0.29, blue: 0.225)], startPoint:.leading,endPoint:.trailing), in: RoundedRectangle(cornerRadius:19))
    }
    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Image(systemName:"waveform").font(.system(size:22, weight:.semibold)).foregroundColor(mint)
                    .frame(width:42,height:42).background(ink,in:RoundedRectangle(cornerRadius:13))
                Text("WhisperFlow").font(.system(size:32, weight:.medium, design:.serif))
                Spacer()
                Label("⌃ ⌥ Space", systemImage:"keyboard").font(.system(size:13,design:.monospaced))
                    .padding(.horizontal,11).padding(.vertical,7).background(.white,in:Capsule())
                    .help("Control–Option–Space starts or stops dictation.")
            }
            Button { studio.showReader = true } label: {
                HStack(spacing: 14) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 21, weight: .semibold)).foregroundColor(.white)
                        .frame(width: 43, height: 43).background(ink, in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("PDF or Text to Audio").font(.system(size: 20, weight: .bold))
                        Text("Import a PDF or paste text to create a recording.")
                            .font(.system(size: 13))
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.headline)
                }.foregroundColor(ink).padding(.horizontal, 18).padding(.vertical, 11)
                .background(mint, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(ink.opacity(0.28)))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("PDF or Text to Audio")
                .sheet(isPresented:$studio.showReader) {
                    Reader()
                }
            recorder
            HStack(spacing:18) {
                Picker("Voice model",selection:$studio.model) {
                    Text("Base · fast").tag("base"); Text("Small · balanced").tag("small")
                    Text("Turbo · higher accuracy").tag("turbo"); Text("Built-in · English").tag("system")
                }
                if studio.model != "system" {
                    Picker("Language",selection:$studio.language) {
                        Text("Auto-detect").tag("auto"); Text("Urdu · اردو").tag("ur"); Text("English").tag("en"); Text("Hindi · हिन्दी").tag("hi")
                    }
                }
                Spacer(minLength:0)
            }.disabled(studio.busy)
            if !studio.message.isEmpty || !studio.ready {
                Text(studio.message.isEmpty ? "Download this model once to use it offline." : studio.message)
                    .font(.callout).foregroundColor(muted).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text("Transcript").font(.system(size:24,weight:.medium,design:.serif))
                    Spacer()
                    Button { studio.copy(studio.transcript); studio.message = "Transcript copied." } label: { Label("Copy",systemImage:"doc.on.doc") }
                    Button { studio.save() } label: { Label("Save .txt",systemImage:"square.and.arrow.down") }
                }.buttonStyle(.bordered)
                 .environment(\.isEnabled, !studio.transcript.isEmpty)
                Divider()
                ZStack(alignment:.topLeading) {
                    TextEditor(text:$studio.transcript).font(.system(size:17)).scrollContentBackground(.hidden)
                    if studio.transcript.isEmpty {
                        Text("Your dictation will appear here.").font(.system(size:16)).foregroundColor(muted)
                            .padding(.leading,5).allowsHitTesting(false)
                    }
                }.frame(minHeight:64)
            }.padding(18).background(.white,in:RoundedRectangle(cornerRadius:15))
             .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(ink.opacity(0.13)))
            HStack {
                Label("Insert at cursor",systemImage:"text.cursor").font(.system(size:14,weight:.medium))
                Spacer()
                Toggle("Insert at cursor",isOn:$studio.insert).labelsHidden().toggleStyle(.switch)
                    .onChange(of:studio.insert) { enabled in
                        if enabled && !AXIsProcessTrusted() {
                            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
                            studio.message = "Allow Accessibility for direct insertion, or press ⌘V after dictating."
                        }
                    }
            }.help("When dictating with the shortcut, insert directly into the focused text field.")
        }.padding(24).frame(minWidth:670,minHeight:540).background(paper).foregroundColor(ink).preferredColorScheme(.light).tint(accent)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let studio = Studio.shared
    var window: NSWindow!
    var item: NSStatusItem!
    var hotKey: EventHotKeyRef?
    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        studio.warmModel()
        let menu = NSMenu()
        let appItem = NSMenuItem(); menu.addItem(appItem)
        let appMenu = NSMenu(); appMenu.addItem(withTitle: "Quit WhisperFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"); appItem.submenu = appMenu
        let editItem = NSMenuItem(); menu.addItem(editItem); let edit = NSMenu(title: "Edit")
        for (title, selector, key) in [("Undo","undo:","z"),("Cut","cut:","x"),("Copy","copy:","c"),("Paste","paste:","v"),("Select All","selectAll:","a")] { edit.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key) }
        editItem.submenu = edit; NSApp.mainMenu = menu
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 830, height: 650), styleMask: [.titled,.closable,.resizable,.miniaturizable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua); window.contentMinSize = NSSize(width: 670, height: 540); window.delegate = self; window.title = "WhisperFlow"; window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Desk(studio: studio)); window.center()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self; item.button?.action = #selector(show)
        studio.reveal = { [weak self] in self?.show() }
        studio.onState = { [weak self] in self?.updateMenu() }; updateMenu()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _,_,_ in Studio.shared.toggle(shortcut: true); return noErr }, 1, &type, nil, nil)
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x57464C57, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr { studio.message = "Shortcut is in use. Use the recording button." }
        show()
    }
    @objc func show() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { show(); return true }
    func updateMenu() {
        item.button?.image = NSImage(systemSymbolName: studio.phase == .recording ? "record.circle.fill" : "waveform", accessibilityDescription: "Open WhisperFlow")
        item.button?.title = studio.phase == .recording ? " REC" : (studio.phase == .transcribing ? " …" : "")
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let unsaved = !studio.transcript.isEmpty && studio.transcript != studio.savedTranscript
        guard studio.busy || unsaved else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = studio.busy ? "Quit during this operation?" : "Quit with unsaved text?"
        alert.informativeText = studio.busy ? "Stay in WhisperFlow to finish the current operation." : "Stay to save your transcript, or quit and discard the draft."
        alert.addButton(withTitle: "Stay in WhisperFlow")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        studio.recorder?.stop()
        if let clip = studio.clip { try? FileManager.default.removeItem(at: clip) }
    }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

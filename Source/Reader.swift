import SwiftUI
import AppKit
import AVFoundation
import Vision
import PDFKit
import UniformTypeIdentifiers

final class ReaderState: NSObject, ObservableObject, NSSpeechSynthesizerDelegate {
    static let shared = ReaderState()
    struct VoiceOption: Identifiable {
        let id: NSSpeechSynthesizer.VoiceName
        let label: String
        let name: String?
        let language: String
        let female: Bool
        let demo: String
    }
    lazy var voices = NSSpeechSynthesizer.availableVoices.map { id in
        let attrs = NSSpeechSynthesizer.attributes(forVoice: id)
        let name = attrs[.name] as? String
        return VoiceOption(id: id, label: (name ?? id.rawValue) + " · " + (attrs[.localeIdentifier] as? String ?? ""), name: name,
                           language: Locale(identifier: attrs[.localeIdentifier] as? String ?? "").languageCode ?? "",
                           female: (attrs[.gender] as? String) == "VoiceGenderFemale" || ["Moira","Samantha","Karen","Lekha","Anna","Tessa"].contains(name ?? ""),
                           demo: attrs[.demoText] as? String ?? "")
    }
    @Published var favorites = Set(UserDefaults.standard.stringArray(forKey: "favoriteVoiceIDs") ?? []) {
        didSet { UserDefaults.standard.set(Array(favorites).sorted(), forKey: "favoriteVoiceIDs") }
    }
    func choose(_ id: NSSpeechSynthesizer.VoiceName) {
        let resume = listening
        voice = id
        if resume { listen() }
    }
    var previous: (text: String, voice: NSSpeechSynthesizer.VoiceName, rate: Int, audio: Data)?
    @Published var text = ""
    @Published var voice = NSSpeechSynthesizer.defaultVoice
    @Published var speed = 1.0 {
        didSet { speaker?.rate = Float(wordsPerMinute) }
    }
    var wordsPerMinute: Int { Int((180 * speed).rounded()) }
    @Published var message = ""
    @Published var busy = false
    @Published private(set) var listening = false
    private var speaker: NSSpeechSynthesizer?

    func stopListening() {
        speaker?.delegate = nil
        speaker?.stopSpeaking()
        speaker = nil
        listening = false
    }

    func listen(sample: String? = nil) {
        stopListening()
        guard let synthesizer = NSSpeechSynthesizer(voice: voice) else {
            message = "This voice is unavailable. Choose another reading voice."
            return
        }
        speaker = synthesizer
        synthesizer.delegate = self
        synthesizer.rate = Float(wordsPerMinute)
        listening = synthesizer.startSpeaking(sample ?? text)
        if !listening {
            stopListening()
            message = "Playback could not start. Choose another reading voice."
        }
    }

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        DispatchQueue.main.async {
            guard self.speaker === sender else { return }
            self.speaker = nil
            self.listening = false
        }
    }
}
struct Reader: View {
    @ObservedObject var model = ReaderState.shared
    @Environment(\.dismiss) private var dismiss
    private let plum = Color(red: 0.27, green: 0.15, blue: 0.39)
    private let teal = Color(red: 0.02, green: 0.35, blue: 0.34)
    private func voiceBox(_ title: String, _ icon: String, _ tint: Color, _ voices: [ReaderState.VoiceOption]) -> some View {
        Menu {
            if voices.isEmpty { Text("Star a reading voice to add it here.") }
            ForEach(voices) { option in
                Button(option.label) { model.choose(option.id) }
            }
        } label: {
            Label(title, systemImage: icon).font(.headline).frame(maxWidth: .infinity)
                .padding(.vertical, 9).foregroundColor(tint)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
        }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
    }

    private var voiceLibrary: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                voiceBox("Female", "mic.fill", plum, model.voices.filter { $0.female })
                voiceBox("English", "globe", teal, model.voices.filter { $0.language == "en" })
                voiceBox("German", "globe.europe.africa.fill", .indigo, model.voices.filter { $0.language == "de" })
                voiceBox("Favorites", "star.fill", .brown, model.voices.filter { model.favorites.contains($0.id.rawValue) })
            }
            HStack {
                if let moira = model.voices.first(where: { $0.name == "Moira" }) {
                    Button { model.choose(moira.id) } label: { Label("Moira · Irish English", systemImage: "music.note") }
                }
                Spacer()
                Button {
                    let demo = model.voices.first { $0.id == model.voice }?.demo ?? ""
                    model.listen(sample: demo.isEmpty ? "Hello, this is a voice preview." : demo)
                } label: { Label("Preview", systemImage: "speaker.wave.2") }
            }
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Image(systemName: "waveform").font(.title2).foregroundColor(.white)
                    .frame(width: 44, height: 44).background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 13))
                Text("Text to recording").font(.system(size: 28, weight: .semibold, design: .serif)).foregroundColor(.white)
                Spacer()
                Button {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.pdf]
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    model.busy = true
                    model.message = "Reading PDF…"
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let words = try readPDF(url)
                            DispatchQueue.main.async {
                                model.text += (model.text.isEmpty ? "" : "\n\n") + words
                                model.message = "Imported " + url.lastPathComponent
                                model.busy = false
                            }
                        } catch {
                            DispatchQueue.main.async {
                                model.message = "Could not read this PDF. " + error.localizedDescription
                                model.busy = false
                            }
                        }
                    }
                } label: {
                    Label("Import PDF…", systemImage: "doc.badge.plus").font(.headline)
                        .padding(.horizontal, 14).padding(.vertical, 9).foregroundColor(plum)
                        .background(Color(red: 1, green: 0.88, blue: 0.72), in: Capsule())
                }.buttonStyle(.plain).disabled(model.busy)
            }.padding(17).background(LinearGradient(colors: [plum, Color(red: 0.48, green: 0.24, blue: 0.49)], startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 17))
            VStack(alignment: .leading, spacing: 10) {
            Text("Paste text below, or import a PDF (including scanned pages).")
            TextEditor(text:$model.text).font(.system(size: 15)).scrollContentBackground(.hidden)
                .padding(10).frame(minHeight:120).background(.white, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(plum.opacity(0.23)))
            }.padding(14).background(Color(red: 0.96, green: 0.93, blue: 0.98), in: RoundedRectangle(cornerRadius: 14))
            voiceLibrary
            HStack(spacing: 10) {
            Image(systemName: "speaker.wave.2.fill").foregroundColor(teal)
            Picker("Reading voice",selection:$model.voice) {
                ForEach(model.voices) { voice in
                    Text(voice.label).tag(voice.id)
                }
            }
            Picker("Speed", selection: $model.speed) {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Text(speed.formatted() + "×").tag(speed)
                }
            }.fixedSize()
            }.padding(12).background(Color(red: 0.89, green: 0.96, blue: 0.94), in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Image(systemName: "star.circle.fill").font(.title).foregroundColor(.brown)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Favorite voices").font(.headline)
                    Text(model.favorites.contains(model.voice.rawValue) ? "Selected voice is saved" : "Save the selected reading voice").font(.caption)
                }
                Spacer()
                Button {
                    let id = model.voice.rawValue
                    if model.favorites.contains(id) { model.favorites.remove(id) }
                    else { model.favorites.insert(id) }
                } label: {
                    Label(model.favorites.contains(model.voice.rawValue) ? "Remove from Favorites" : "Add to Favorites", systemImage: model.favorites.contains(model.voice.rawValue) ? "star.fill" : "star")
                        .font(.headline).padding(.horizontal, 14).padding(.vertical, 8)
                        .foregroundColor(.white).background(Color(red: 0.42, green: 0.24, blue: 0.05), in: Capsule())
                }.buttonStyle(.plain)
            }.padding(10).background(Color(red: 1, green: 0.93, blue: 0.76), in: RoundedRectangle(cornerRadius: 12))
            HStack {
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            Spacer()
            Button {
                if model.listening { model.stopListening() } else { model.listen() }
            } label: {
                Label(model.listening ? "Stop" : "Listen", systemImage: model.listening ? "stop.fill" : "play.fill")
                    .font(.headline).padding(.horizontal, 18).padding(.vertical, 10)
                    .foregroundColor(.white).background(plum, in: Capsule())
            }.buttonStyle(.plain).disabled(!model.listening && (model.busy || model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            Button {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "Reading.aiff"
                panel.allowedContentTypes = [.aiff]
                guard panel.runModal() == .OK, let dest = panel.url else { return }
                let content = model.text, voice = model.voice, rate = model.wordsPerMinute
                let name = model.voices.first { $0.id == voice }?.name
                let cached = model.previous.flatMap { $0.text == content && $0.voice == voice && $0.rate == rate ? $0.audio : nil }
                model.busy = true; model.message = "Reading your text aloud into an audio file…"
                DispatchQueue.global(qos:.userInitiated).async {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at:folder) }
                    do {
                        if let cached = cached {
                            try cached.write(to: dest, options: .atomic)
                            DispatchQueue.main.async { model.busy = false; model.message = "Recording saved to " + dest.path }
                            return
                        }
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                        let input = folder.appendingPathComponent("reading.txt"), output = folder.appendingPathComponent("reading.aiff")
                        try content.write(to:input,atomically:true,encoding:.utf8)
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath:"/usr/bin/say")
                        process.arguments = (name.map { ["-v",$0] } ?? []) + ["-r",String(rate),"-f",input.path,"-o",output.path]
                        try process.run(); process.waitUntilExit()
                        guard process.terminationStatus == 0, try AVAudioFile(forReading:output).length > 0 else { throw CocoaError(.fileReadCorruptFile) }
                        let audio = try Data(contentsOf: output, options: .mappedIfSafe)
                        try audio.write(to:dest,options:.atomic)
                        DispatchQueue.main.async { model.previous = audio.count <= 32 * 1024 * 1024 ? (content, voice, rate, audio) : nil; model.busy = false; model.message = "Recording saved to " + dest.path }
                    } catch { DispatchQueue.main.async { model.busy = false; model.message = "Recording could not be saved. Try another installed voice. " + error.localizedDescription } }
                }
            } label: {
                Label(model.busy ? "Working…" : "Save audio…", systemImage: "waveform.badge.plus")
                    .font(.headline).padding(.horizontal, 17).padding(.vertical, 10)
                    .foregroundColor(.white).background(teal, in: Capsule())
            }.buttonStyle(.plain).opacity(model.busy || model.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? 0.52 : 1).disabled(model.busy || model.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            if !model.message.isEmpty { Text(model.message).font(.callout) }
        }.padding(22).frame(minWidth:620,minHeight:420).background(Color(red: 1, green: 0.985, blue: 0.965)).environment(\.colorScheme, .light).onDisappear { model.stopListening() }
    }
}


func readPDF(_ url: URL) throws -> String {
    guard let pdf = PDFDocument(url: url), !pdf.isLocked else { throw CocoaError(.fileReadNoPermission) }
    var pages = [String]()
    for index in 0..<pdf.pageCount {
        guard let page = pdf.page(at: index) else { continue }
        let text = try autoreleasepool { () throws -> String in
            if let words = page.string, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return words }
            let bounds = page.bounds(for: .cropBox)
            guard bounds.width > 0, bounds.height > 0 else { return "" }
            let scale = 2200 / max(bounds.width, bounds.height)
            let thumbnail = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .cropBox)
            guard let image = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }
        if !text.isEmpty { pages.append(text) }
    }
    guard !pages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
    return pages.joined(separator: "\n\n")
}

import Foundation
import AppKit
import Combine

enum TranslationEngine: String, CaseIterable, Identifiable {
    case google = "google"
    case translateGemma = "translategemma"

    var id: String { rawValue }
}

class TranscriptionService: ObservableObject {
    @Published var isTranscribing: Bool = false
    @Published var transcribedText: String = ""
    @Published var detectedLanguage: String = ""
    @Published var statusMessage: String = Localization.shared.t(.statusReadyToTranscribe)
    @Published var errorMessage: String?
    @Published var copiedFeedback: Bool = false
    private static let selectedLanguageKey = "VoiceDrop.selectedSpokenLanguage"
    private static let translationEngineKey = "VoiceDrop.translationEngine"

    @Published var selectedModel: String = "large-v3-turbo"
    @Published var selectedLanguage: String {
        didSet {
            UserDefaults.standard.set(selectedLanguage, forKey: Self.selectedLanguageKey)
        }
    }

    @Published var translationEngine: TranslationEngine {
        didSet {
            UserDefaults.standard.set(translationEngine.rawValue, forKey: Self.translationEngineKey)
        }
    }
    @Published var isLocalTranslatorCached: Bool = false
    @Published var isLocalTranslatorLoaded: Bool = false
    @Published var isLocalTranslatorLoading: Bool = false

    @Published var isTranslating: Bool = false
    @Published var translatedText: String = ""
    @Published var targetTranslateLanguage: String = "en"
    @Published var copiedTranslatedFeedback: Bool = false

    let modelKeys = ["large-v3-turbo", "tiny"]
    let languageKeys = ["auto", "en", "ru", "de", "es", "fr"]
    let translateTargetKeys = ["en", "ru", "de", "es", "fr", "zh-CN"]

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.selectedLanguageKey) ?? "auto"
        self.selectedLanguage = ["auto", "en", "ru", "de", "es", "fr"].contains(saved) ? saved : "auto"

        let cached = Self.hasCachedTranslateGemma()
        self.isLocalTranslatorCached = cached

        if let savedEngineRaw = UserDefaults.standard.string(forKey: Self.translationEngineKey),
           let savedEngine = TranslationEngine(rawValue: savedEngineRaw) {
            self.translationEngine = savedEngine
        } else {
            self.translationEngine = cached ? .translateGemma : .google
        }
    }

    deinit {
        stopLocalTranslatorWorker()
    }

    static func hasCachedTranslateGemma() -> Bool {
        let hfHub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: hfHub,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        for dir in entries where dir.lastPathComponent.hasPrefix("models--") && dir.lastPathComponent.lowercased().contains("translategemma") {
            let snapshotsDir = dir.appendingPathComponent("snapshots", isDirectory: true)
            guard let snaps = try? FileManager.default.contentsOfDirectory(
                at: snapshotsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for snap in snaps {
                let config = snap.appendingPathComponent("config.json")
                if FileManager.default.fileExists(atPath: config.path),
                   let files = try? FileManager.default.contentsOfDirectory(atPath: snap.path),
                   files.contains(where: { $0.hasSuffix(".safetensors") }) {
                    return true
                }
            }
        }
        return false
    }

    func translateTargetShortName(for key: String) -> String {
        switch key {
        case "en": return "EN"
        case "ru": return "RU"
        case "de": return "DE"
        case "es": return "ES"
        case "fr": return "FR"
        case "zh-CN": return "ZH"
        default: return key.uppercased()
        }
    }

    func modelDisplayName(for key: String, lang: AppLanguage = Localization.shared.currentLanguage) -> String {
        switch key {
        case "large-v3-turbo":
            return lang == .en ? "Whisper large-v3-turbo (Local Saved Model)" : "Whisper large-v3-turbo (Сохраненная локальная модель)"
        case "tiny":
            return lang == .en ? "Whisper tiny (Fast & Lightweight)" : "Whisper tiny (Быстрая легковесная модель)"
        default:
            return key
        }
    }

    func languageDisplayName(for key: String, lang: AppLanguage = Localization.shared.currentLanguage) -> String {
        switch key {
        case "auto":
            return lang == .en ? "Auto-detect" : "Автоопределение"
        case "ru":
            return lang == .en ? "Russian (RU)" : "Русский (RU)"
        case "en":
            return lang == .en ? "English (EN)" : "English (EN)"
        case "de":
            return "Deutsch"
        case "es":
            return "Español"
        case "fr":
            return "Français"
        default:
            return key
        }
    }

    private var currentProcess: Process?
    private var translateProcess: Process?
    private var translateInputPipe: Pipe?
    private var translateOutputHandle: FileHandle?
    private var translateReadBuffer = Data()
    private let translateQueue = DispatchQueue(label: "VoiceDrop.TranslateWorker", qos: .userInitiated)

    private func findPythonExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/share/uv/tools/whisper-ctranslate2/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/opt/anaconda3/bin/python3",
            "\(home)/anaconda3/bin/python3",
            "\(home)/miniconda3/bin/python3",
            "/usr/bin/python3"
        ]

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func findTranscribeScript() -> String? {
        if let bundlePath = Bundle.main.path(forResource: "transcribe", ofType: "py") {
            return bundlePath
        }
        let devScript = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("transcribe.py").path
        if FileManager.default.fileExists(atPath: devScript) {
            return devScript
        }
        if FileManager.default.fileExists(atPath: "transcribe.py") {
            return URL(fileURLWithPath: "transcribe.py").path
        }
        return nil
    }

    func transcribe(fileURL: URL) {
        guard !isTranscribing else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let isEn = Localization.shared.currentLanguage == .en
            self.errorMessage = isEn ? "Audio file not found: \(fileURL.lastPathComponent)" : "Файл аудио не найден: \(fileURL.lastPathComponent)"
            return
        }

        guard let pythonPath = findPythonExecutable() else {
            let isEn = Localization.shared.currentLanguage == .en
            self.errorMessage = isEn ? "Python with faster-whisper not found." : "Не найден Python с faster-whisper."
            return
        }

        guard let scriptPath = findTranscribeScript() else {
            let isEn = Localization.shared.currentLanguage == .en
            self.errorMessage = isEn ? "transcribe.py script not found." : "Скрипт распознавания transcribe.py не найден."
            return
        }

        DispatchQueue.main.async {
            self.isTranscribing = true
            self.errorMessage = nil
            self.statusMessage = Localization.shared.t(.statusLoadingModel(self.selectedModel))
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let process = Process()
            self.currentProcess = process
            process.executableURL = URL(fileURLWithPath: pythonPath)
            process.arguments = [
                scriptPath,
                fileURL.path,
                self.selectedLanguage,
                self.selectedModel
            ]

            var env = ProcessInfo.processInfo.environment
            env["PYTHONUNBUFFERED"] = "1"
            process.environment = env

            let outPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = outPipe // Combine stdout and stderr to avoid pipe deadlock

            do {
                try process.run()
                DispatchQueue.main.async {
                    self.statusMessage = Localization.shared.t(.statusTranscribing)
                }

                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                let rawOutput = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                // Locate JSON line (the last line containing { ... })
                var jsonString: String?
                let lines = rawOutput.components(separatedBy: .newlines)
                for line in lines.reversed() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
                        jsonString = trimmed
                        break
                    }
                }

                if let jStr = jsonString, let jData = jStr.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: jData, options: []) as? [String: Any] {
                    if let error = json["error"] as? String {
                        DispatchQueue.main.async {
                            self.isTranscribing = false
                            self.errorMessage = error
                            self.statusMessage = Localization.shared.currentLanguage == .en ? "Transcription error" : "Ошибка распознавания"
                        }
                        return
                    }

                    let text = (json["text"] as? String) ?? ""
                    let lang = (json["language"] as? String) ?? ""

                    DispatchQueue.main.async {
                        self.isTranscribing = false
                        self.transcribedText = text
                        self.translatedText = ""
                        self.detectedLanguage = lang
                        if lang.lowercased() == "en" {
                            self.targetTranslateLanguage = "ru"
                        } else if !lang.isEmpty {
                            self.targetTranslateLanguage = "en"
                        }
                        self.statusMessage = Localization.shared.t(.statusSuccess(lang))
                    }
                } else if !rawOutput.isEmpty {
                    DispatchQueue.main.async {
                        self.isTranscribing = false
                        self.transcribedText = rawOutput
                        self.statusMessage = Localization.shared.t(.statusCompleted)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.isTranscribing = false
                        let isEn = Localization.shared.currentLanguage == .en
                        self.errorMessage = isEn ? "Model returned empty text" : "Модель не вернула текст (пустой вывод)"
                        self.statusMessage = isEn ? "Empty result" : "Пустой результат"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.isTranscribing = false
                    let isEn = Localization.shared.currentLanguage == .en
                    self.errorMessage = isEn ? "Process execution failed: \(error.localizedDescription)" : "Сбой запуска процесса: \(error.localizedDescription)"
                    self.statusMessage = isEn ? "Error" : "Ошибка"
                }
            }
        }
    }

    func cancelTranscription() {
        currentProcess?.terminate()
        currentProcess = nil
        DispatchQueue.main.async {
            self.isTranscribing = false
            self.statusMessage = Localization.shared.t(.statusCancelled)
        }
    }

    func copyToClipboard() {
        guard !transcribedText.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcribedText, forType: .string)

        DispatchQueue.main.async {
            self.copiedFeedback = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedFeedback = false
        }
    }

    func translateText() {
        let source = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !isTranslating else { return }

        switch translationEngine {
        case .google:
            translateWithGoogle(source: source)
        case .translateGemma:
            translateWithLocalModel(source: source)
        }
    }

    private func findMLXPythonExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/anaconda3/bin/python3",
            "\(home)/anaconda3/bin/python3",
            "\(home)/miniconda3/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    private func findTranslateScript() -> String? {
        if let bundlePath = Bundle.main.path(forResource: "translate", ofType: "py") {
            return bundlePath
        }
        let devScript = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("translate.py").path
        if FileManager.default.fileExists(atPath: devScript) {
            return devScript
        }
        if FileManager.default.fileExists(atPath: "translate.py") {
            return URL(fileURLWithPath: "translate.py").path
        }
        return nil
    }

    private func readNextJSONLine() -> [String: Any]? {
        guard let handle = translateOutputHandle else { return nil }
        while true {
            if let newlineRange = translateReadBuffer.firstRange(of: Data([0x0A])) {
                let lineData = translateReadBuffer.subdata(in: 0..<newlineRange.lowerBound)
                translateReadBuffer.removeSubrange(0..<newlineRange.upperBound)
                if let lineStr = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !lineStr.isEmpty,
                   let data = lineStr.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return obj
                }
                continue
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                return nil
            }
            translateReadBuffer.append(chunk)
        }
    }

    private func ensureLocalTranslatorWorker() -> String? {
        if let proc = translateProcess, proc.isRunning {
            return nil
        }

        guard let pythonPath = findMLXPythonExecutable() else {
            return Localization.shared.currentLanguage == .en
                ? "Python with mlx-lm not found."
                : "Не найден Python с mlx-lm."
        }
        guard let scriptPath = findTranslateScript() else {
            return Localization.shared.currentLanguage == .en
                ? "translate.py script not found."
                : "Скрипт перевода translate.py не найден."
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [scriptPath]

        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return Localization.shared.currentLanguage == .en
                ? "Failed to start TranslateGemma worker: \(error.localizedDescription)"
                : "Не удалось запустить TranslateGemma: \(error.localizedDescription)"
        }

        self.translateProcess = proc
        self.translateInputPipe = inPipe
        self.translateOutputHandle = outPipe.fileHandleForReading
        self.translateReadBuffer = Data()

        DispatchQueue.main.async {
            self.isLocalTranslatorLoading = true
        }

        while let msg = readNextJSONLine() {
            if let status = msg["status"] as? String {
                if status == "ready" {
                    DispatchQueue.main.async {
                        self.isLocalTranslatorLoading = false
                        self.isLocalTranslatorLoaded = true
                        self.isLocalTranslatorCached = true
                    }
                    return nil
                }
            }
            if let err = msg["error"] as? String {
                stopLocalTranslatorWorker()
                return err
            }
        }

        stopLocalTranslatorWorker()
        return Localization.shared.currentLanguage == .en
            ? "TranslateGemma worker exited unexpectedly while loading."
            : "Процесс TranslateGemma завершился при загрузке."
    }

    private func stopLocalTranslatorWorker() {
        if let inPipe = translateInputPipe,
           let quitData = "{\"cmd\":\"quit\"}\n".data(using: .utf8) {
            try? inPipe.fileHandleForWriting.write(contentsOf: quitData)
        }
        translateProcess?.terminate()
        translateProcess = nil
        translateInputPipe = nil
        translateOutputHandle = nil
        translateReadBuffer = Data()
        DispatchQueue.main.async {
            self.isLocalTranslatorLoaded = false
            self.isLocalTranslatorLoading = false
        }
    }

    private func translateWithLocalModel(source: String) {
        let sourceLang = detectedLanguage.isEmpty ? selectedLanguage : detectedLanguage
        let targetLang = targetTranslateLanguage

        DispatchQueue.main.async {
            self.isTranslating = true
            self.errorMessage = nil
        }

        translateQueue.async { [weak self] in
            guard let self = self else { return }

            if let loadError = self.ensureLocalTranslatorWorker() {
                DispatchQueue.main.async {
                    self.isTranslating = false
                    self.isLocalTranslatorLoading = false
                    self.errorMessage = loadError
                }
                return
            }

            let payload: [String: Any] = [
                "text": source,
                "source_lang": sourceLang,
                "target_lang": targetLang
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                  var lineData = String(data: jsonData, encoding: .utf8)?.data(using: .utf8) else {
                DispatchQueue.main.async {
                    self.isTranslating = false
                }
                return
            }
            lineData.append(0x0A)

            do {
                try self.translateInputPipe?.fileHandleForWriting.write(contentsOf: lineData)
            } catch {
                self.stopLocalTranslatorWorker()
                DispatchQueue.main.async {
                    self.isTranslating = false
                    self.errorMessage = error.localizedDescription
                }
                return
            }

            if let response = self.readNextJSONLine() {
                if let err = response["error"] as? String {
                    DispatchQueue.main.async {
                        self.isTranslating = false
                        self.errorMessage = err
                    }
                } else if let translated = response["translated"] as? String {
                    DispatchQueue.main.async {
                        self.isTranslating = false
                        self.translatedText = translated
                    }
                } else {
                    DispatchQueue.main.async {
                        self.isTranslating = false
                    }
                }
            } else {
                self.stopLocalTranslatorWorker()
                DispatchQueue.main.async {
                    self.isTranslating = false
                    self.errorMessage = Localization.shared.currentLanguage == .en
                        ? "TranslateGemma returned no output."
                        : "TranslateGemma не вернула результат."
                }
            }
        }
    }

    private func translateWithGoogle(source: String) {

        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetTranslateLanguage),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: source)
        ]

        guard let url = components?.url else { return }

        DispatchQueue.main.async {
            self.isTranslating = true
            self.errorMessage = nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self else { return }

            if let error = error {
                DispatchQueue.main.async {
                    self.isTranslating = false
                    let isEn = Localization.shared.currentLanguage == .en
                    self.errorMessage = isEn
                        ? "Translation error: \(error.localizedDescription)"
                        : "Ошибка перевода: \(error.localizedDescription)"
                }
                return
            }

            guard let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [Any],
                  let sentences = root.first as? [Any] else {
                DispatchQueue.main.async {
                    self.isTranslating = false
                    let isEn = Localization.shared.currentLanguage == .en
                    self.errorMessage = isEn
                        ? "Failed to parse Google Translate response"
                        : "Не удалось разобрать ответ Google Translate"
                }
                return
            }

            let translated = sentences.compactMap { item -> String? in
                guard let pair = item as? [Any], let chunk = pair.first as? String else { return nil }
                return chunk
            }.joined()

            DispatchQueue.main.async {
                self.isTranslating = false
                self.translatedText = translated
            }
        }.resume()
    }

    func copyTranslatedToClipboard() {
        guard !translatedText.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(translatedText, forType: .string)

        DispatchQueue.main.async {
            self.copiedTranslatedFeedback = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedTranslatedFeedback = false
        }
    }
}

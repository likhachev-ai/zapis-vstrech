// Модель распознавания речи: один файл на 1,6 ГБ, скачивается один раз.
// Обрыв связи не страшен: докачиваем с того же места. Готовой модель считается только после сверки контрольной суммы.
import Foundation
import CryptoKit

final class ModelLoader: NSObject, URLSessionDataDelegate {
    enum State: Equatable {
        case missing
        case loading(done: Int64, waiting: Bool)
        case checking
        case ready
        case failed(String)
    }

    static let size: Int64 = 1_613_977_612
    static let sha256 = "951ed3fc1203e6a62467abb2144a96ce7eafca8fa77e3704fdb8635ff3e7f8a6"
    // Версия закреплена: файл по этому адресу не поменяется. Для проверки адрес можно подменить: -modelURL http://localhost:8000/...
    static var url: URL {
        URL(string: UserDefaults.standard.string(forKey: "modelURL")
            ?? "https://huggingface.co/mlx-community/whisper-large-v3-turbo/resolve/a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb/weights.safetensors")!
    }

    let folder: URL
    var onChange: ((State) -> Void)?
    private(set) var state: State = .missing
    private var ready: URL { folder.appendingPathComponent("weights.safetensors") }
    private var part: URL { folder.appendingPathComponent("weights.part") }

    // Всё ниже - только на очереди queue.
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private var session: URLSession?
    private var file: FileHandle?
    private var done: Int64 = 0
    private var failures = 0
    private var stopped = true
    private var lastReport = Date.distantPast
    private var activity: NSObjectProtocol?

    init(folder: URL) {
        self.folder = folder
        super.init()
        if Self.length(ready) == Self.size { state = .ready }
    }

    /// Сколько уже лежит на диске после прошлого раза.
    var savedBytes: Int64 { Self.length(part) }

    func start() {
        queue.addOperation {
            guard self.stopped, self.state != .ready else { return }
            let left = Self.size - self.savedBytes
            let home = URL(fileURLWithPath: NSHomeDirectory())
            if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < left + 1_000_000_000 {
                self.set(.failed("На диске мало места: нужно \(sizeText(left + 1_000_000_000)), свободно \(sizeText(free))."))
                return
            }
            self.stopped = false
            self.failures = 0
            self.activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Скачивание модели")
            self.connect()
        }
    }

    func stop() {
        queue.addOperation {
            guard !self.stopped else { return }
            self.finish(.missing)
        }
    }

    private func connect() {
        guard !stopped else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
            try? file?.close()
            let handle = try FileHandle(forWritingTo: part)
            done = Int64(try handle.seekToEnd())
            file = handle
        } catch {
            finish(.failed("Не получилось записать файл: \(error.localizedDescription)"))
            return
        }
        if done >= Self.size {
            check()
            return
        }
        set(.loading(done: done, waiting: failures > 0))
        session?.invalidateAndCancel()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30 // столько ждём следующий кусок, не весь файл
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.waitsForConnectivity = false
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = s
        var r = URLRequest(url: Self.url)
        if done > 0 { r.setValue("bytes=\(done)-", forHTTPHeaderField: "Range") }
        s.dataTask(with: r).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard session === self.session else { completionHandler(.cancel); return }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200, done > 0 { // сервер не умеет отдавать с середины - начинаем сначала
            try? file?.truncate(atOffset: 0)
            done = 0
        }
        completionHandler(code == 200 || code == 206 ? .allow : .cancel)
        if code != 200 && code != 206 { retry("сервер ответил \(code)") }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard session === self.session, !stopped else { return }
        do {
            try file?.write(contentsOf: data)
        } catch {
            finish(.failed("Не получилось записать файл: \(error.localizedDescription)"))
            return
        }
        done += Int64(data.count)
        failures = 0
        if Date().timeIntervalSince(lastReport) > 0.3 { set(.loading(done: done, waiting: false)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard session === self.session, !stopped else { return }
        if let e = error { retry(e.localizedDescription) } else if done >= Self.size { check() } else { retry("файл пришёл не целиком") }
    }

    // Связь рвётся - пробуем снова всё реже, примерно четверть часа. Сдались - скачанное остаётся на диске.
    private func retry(_ reason: String) {
        session?.invalidateAndCancel()
        session = nil
        failures += 1
        log("модель: \(reason), скачано \(done), попытка \(failures)")
        guard failures < 20 else {
            finish(.failed("Не получается скачать: \(reason). Скачанное сохранено, попробуйте позже или через другую сеть."))
            return
        }
        set(.loading(done: done, waiting: true))
        let pause = min(60, 2 << min(failures, 5))
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(pause)) { [weak self] in
            self?.queue.addOperation { self?.connect() }
        }
    }

    private func check() {
        set(.checking)
        try? file?.close()
        file = nil
        var hash = SHA256()
        if let h = try? FileHandle(forReadingFrom: part) {
            while let chunk = autoreleasepool(invoking: { try? h.read(upToCount: 8 << 20) }), !chunk.isEmpty { hash.update(data: chunk) }
            try? h.close()
        }
        let sum = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard sum == Self.sha256 else {
            log("модель: контрольная сумма не сошлась: \(sum)")
            try? FileManager.default.removeItem(at: part)
            finish(.failed("Файл пришёл с ошибкой. Скачайте ещё раз."))
            return
        }
        do {
            let config = folder.appendingPathComponent("config.json")
            try? FileManager.default.removeItem(at: config)
            try FileManager.default.copyItem(at: programDir.appendingPathComponent("config.json"), to: config)
            try? FileManager.default.removeItem(at: ready)
            try FileManager.default.moveItem(at: part, to: ready)
            finish(.ready)
        } catch {
            finish(.failed("Не получилось сохранить файл: \(error.localizedDescription)"))
        }
    }

    private func finish(_ s: State) {
        stopped = true
        session?.invalidateAndCancel()
        session = nil
        try? file?.close()
        file = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
        set(s)
    }

    private func set(_ s: State) {
        state = s
        lastReport = Date()
        DispatchQueue.main.async { self.onChange?(s) }
    }

    private static func length(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.size] as? Int64 ?? 0
    }
}

func sizeText(_ bytes: Int64) -> String {
    if bytes < 1_000_000_000 { return "\(bytes / 1_000_000) МБ" }
    return String(format: "%.1f", Double(bytes) / 1e9).replacingOccurrences(of: ".", with: ",") + " ГБ"
}

// Запись встреч: диктофон для звонков. Левый канал файла - микрофон (я), правый - звук компьютера (собеседники).
// Звук компьютера берётся системным захватом Core Audio (process tap, macOS 14.2+), без драйверов вроде BlackHole.
// Микрофон и захват собраны в одно агрегатное устройство, поэтому каналы идут синхронно, без дрейфа часов.
// Пока идёт запись, звук пишется кусками PCM в Application Support (переживает сбой), на «Стоп» склеивается в m4a.
import Cocoa
import SwiftUI
import AVFoundation
import CoreAudio
import AudioToolbox
import Carbon.HIToolbox

// MARK: - Пути и настройки

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let appID = "me.likhachev.zapis-vstrech"
let supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(appID, isDirectory: true)
let sessionsDir = supportDir.appendingPathComponent("sessions", isDirectory: true)
let modelDir = supportDir.appendingPathComponent("model", isDirectory: true)
let logURL = home.appendingPathComponent("Library/Logs/\(appID).log")
let defaults = UserDefaults.standard
let pageURL = URL(string: "https://likhachev.me/zametki/diktofon-s-vyzhimkoy/")!

// Внутри программы лежит свой Python с распознаванием: на Mac ничего ставить не нужно.
let programDir = Bundle.main.resourceURL!.appendingPathComponent("programma", isDirectory: true)
let pythonPath = programDir.appendingPathComponent("python/bin/python3").path

// Всё, что принадлежит человеку, - в одной папке. Не в «Документах»: они часто уходят в iCloud, а записи должны остаться на Mac.
var dataDir: URL {
    defaults.string(forKey: "dataDir").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home.appendingPathComponent("Запись встреч", isDirectory: true)
}
var recordingsDir: URL { dataDir.appendingPathComponent("Записи", isDirectory: true) }
var textsDir: URL { dataDir.appendingPathComponent("Тексты", isDirectory: true) }
var taskURL: URL { dataDir.appendingPathComponent("Задание для итогов.txt") }

func textURL(_ name: String) -> URL { textsDir.appendingPathComponent(name + ".txt") }
func summaryURL(_ name: String) -> URL { textsDir.appendingPathComponent(name + " - итоги.txt") }

/// Папка человека и задание для итогов. Задание можно править; удалили - вернётся исходное.
/// Папку видит только хозяин: в домашнюю на Mac могут заглянуть и другие пользователи этого компьютера.
func prepareFolders() {
    if !fm.fileExists(atPath: dataDir.path) {
        try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: textsDir, withIntermediateDirectories: true)
    if !fm.fileExists(atPath: taskURL.path) { try? fm.copyItem(at: programDir.appendingPathComponent("zadanie.txt"), to: taskURL) }
}

// Подписи в расшифровке: имя человека - микрофон, «Собеседник» - звук звонка.
var micLabel: String {
    let name = defaults.string(forKey: "myName") ?? NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
    return name.isEmpty ? "Я" : name
}
let systemLabel = "Собеседник"
let aggregateUIDPrefix = "\(appID).aggregate"
let languages = [("Русский", "ru"), ("Английский", "en"), ("Определять самой", "")]
var language: String { defaults.string(forKey: "language") ?? "ru" }
let isTestRun = CommandLine.arguments.contains { $0.hasPrefix("--selftest") }

func log(_ text: String) {
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    let line = "\(stamp) \(text)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(data)
        try? h.close()
    } else {
        try? data.write(to: logURL)
    }
}

// MARK: - Core Audio: свойства устройств

enum RecError: LocalizedError {
    case coreAudio(String, OSStatus)
    case noMic
    case layout(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .coreAudio(let what, let st): return "Не получилось: \(what) (код \(st))"
        case .noMic: return "Не нашёл микрофон. Подключите его или выберите другой в списке."
        case .layout(let s): return "Звук пришёл в неожиданном виде: \(s)"
        case .empty: return "Запись пустая - звук не успел записаться."
        }
    }
}

func caCheck(_ st: OSStatus, _ what: String) throws {
    if st != noErr { throw RecError.coreAudio(what, st) }
}

func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var a = address(sel, scope)
    var size = UInt32(MemoryLayout<T>.size)
    var value = initial
    let st = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    return st == noErr ? value : nil
}

func readString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = address(sel)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>?
    let st = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    guard st == noErr, let s = value else { return nil }
    return s.takeRetainedValue() as String
}

func readIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var a = address(sel, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

// Сколько каналов в каждом потоке устройства - ровно так придут буферы в IOProc.
func channelsPerBuffer(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [Int] {
    var a = address(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return [] }
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map { Int($0.mNumberChannels) }
}

struct Mic: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

func listMics() -> [Mic] {
    readIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { id in
        guard channelsPerBuffer(id, kAudioObjectPropertyScopeInput).reduce(0, +) > 0,
              let uid = readString(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(aggregateUIDPrefix),
              let name = readString(id, kAudioObjectPropertyName) else { return nil }
        return Mic(id: id, uid: uid, name: name)
    }
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID? {
    guard let id = readValue(AudioObjectID(kAudioObjectSystemObject), sel, AudioDeviceID(0)), id != 0 else { return nil }
    return id
}

// MARK: - Кусок записи на диске (PCM в CAF: заголовок обновляется на ходу, файл читается и после сбоя)

final class SegmentWriter {
    let url: URL
    let rate: Double
    private(set) var frames: Int64 = 0 // сколько кадров записано: по нему время отметок в итоговом файле
    private var file: ExtAudioFileRef?

    init(url: URL, rate: Double) throws {
        self.url = url
        self.rate = rate
        var fileFormat = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var ref: ExtAudioFileRef?
        try caCheck(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileCAFType, &fileFormat, nil, AudioFileFlags.eraseFile.rawValue, &ref), "создать файл записи")
        guard let f = ref else { throw RecError.coreAudio("создать файл записи", -1) }
        var client = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        do {
            try caCheck(ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client), "настроить формат записи")
            try caCheck(ExtAudioFileWriteAsync(f, 0, nil), "подготовить запись") // первый вызов выделяет буферы, дальше можно из аудиопотока
        } catch {
            ExtAudioFileDispose(f)
            throw error
        }
        file = f
    }

    func write(_ list: UnsafePointer<AudioBufferList>, frames count: UInt32) {
        guard let f = file else { return }
        if ExtAudioFileWriteAsync(f, count, list) == noErr { frames += Int64(count) }
    }

    var seconds: Double { Double(frames) / rate }

    func close() {
        if let f = file { ExtAudioFileDispose(f) }
        file = nil
    }
}

// MARK: - Захват: микрофон + звук компьютера в одном агрегатном устройстве

final class Capture {
    struct Levels { var mic: Float = 0; var sys: Float = 0 }

    private let queue = DispatchQueue(label: "zapis.capture", qos: .userInteractive)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var rate: Double = 48000
    private(set) var micName = ""
    private(set) var micUID = ""
    private var micBuffers = 0 // первые N входных буферов агрегата - микрофон, остальные - захват системы
    var isRunning: Bool { procID != nil }

    // Всё ниже трогается из аудиопотока - под замком.
    private let lock = NSLock()
    private var writer: SegmentWriter?
    private var levels = Levels()
    private var startTime: CFAbsoluteTime = 0
    private var gotCallback = false
    private var lastCallback: CFAbsoluteTime = 0
    private var lastSystemSound: CFAbsoluteTime = 0
    private var bufferPeaks = [Float](repeating: 0, count: 16)

    private var capacity = 0
    private var micBuf: UnsafeMutablePointer<Float>?
    private var sysBuf: UnsafeMutablePointer<Float>?
    private let outList = AudioBufferList.allocate(maximumBuffers: 2)
    private let callbackPeaks = UnsafeMutablePointer<Float>.allocate(capacity: 16)

    func start(preferredUID: String) throws {
        let mics = listMics()
        guard let mic = mics.first(where: { $0.uid == preferredUID && !preferredUID.isEmpty })
                ?? defaultDevice(kAudioHardwarePropertyDefaultInputDevice).flatMap({ id in mics.first { $0.id == id } })
                ?? mics.first else { throw RecError.noMic }
        let micLayout = channelsPerBuffer(mic.id, kAudioObjectPropertyScopeInput)
        guard !micLayout.isEmpty else { throw RecError.noMic }
        micName = mic.name
        micUID = mic.uid

        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tap.uuid = UUID()
        tap.name = "Запись встреч"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        do {
            try caCheck(AudioHardwareCreateProcessTap(tap, &tapID), "включить захват звука компьютера")
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Запись встреч",
                kAudioAggregateDeviceUIDKey: "\(aggregateUIDPrefix).\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: mic.uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: mic.uid]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tap.uuid.uuidString]],
            ]
            try caCheck(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggID), "собрать микрофон и звук компьютера вместе")

            // Агрегат собирается не мгновенно: ждём, пока в нём появится поток захвата.
            var layout = channelsPerBuffer(aggID, kAudioObjectPropertyScopeInput)
            for _ in 0..<40 where layout.count <= micLayout.count {
                usleep(50_000)
                layout = channelsPerBuffer(aggID, kAudioObjectPropertyScopeInput)
            }
            guard layout.count > micLayout.count else { throw RecError.layout("нет потока звука компьютера: \(layout)") }
            for stream in readIDs(aggID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) {
                var fmt = AudioStreamBasicDescription()
                fmt = readValue(stream, kAudioStreamPropertyVirtualFormat, fmt) ?? fmt
                guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mBitsPerChannel == 32 else {
                    throw RecError.layout("формат потока \(fmt.mFormatID) / \(fmt.mBitsPerChannel) бит")
                }
            }
            micBuffers = micLayout.count
            rate = readValue(aggID, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
            guard rate >= 8000 else { throw RecError.layout("частота \(rate)") }

            lock.lock()
            levels = Levels()
            bufferPeaks = [Float](repeating: 0, count: 16)
            gotCallback = false
            lock.unlock()

            var proc: AudioDeviceIOProcID?
            try caCheck(AudioDeviceCreateIOProcIDWithBlock(&proc, aggID, queue) { [weak self] _, input, _, _, _ in
                self?.process(input)
            }, "подключиться к звуку")
            procID = proc
            try caCheck(AudioDeviceStart(aggID, proc), "запустить запись звука")
            // Отсчёт сторожа - после старта: при первом запуске macOS держит его, пока человек отвечает на запрос доступа.
            lock.lock()
            startTime = CFAbsoluteTimeGetCurrent()
            lastSystemSound = startTime
            lock.unlock()
            log("захват: микрофон «\(mic.name)» \(micLayout), агрегат \(layout), \(Int(rate)) Гц")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if aggID != kAudioObjectUnknown, let p = procID {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
        }
        procID = nil
        queue.sync {} // дожидаемся последнего блока со звуком
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Подключить новый кусок записи (или nil - отключить). Возвращает прежний, его нужно закрыть.
    func attach(_ w: SegmentWriter?) -> SegmentWriter? {
        lock.lock(); defer { lock.unlock() }
        let old = writer
        writer = w
        return old
    }

    func takeLevels() -> Levels {
        lock.lock(); defer { lock.unlock() }
        let l = levels
        levels = Levels()
        return l
    }

    /// Звук перестал приходить: 3 с тишины после того, как шёл, или 8 с без единого блока после запуска.
    var isStalled: Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        return gotCallback ? now - lastCallback > 3 : now - startTime > 8
    }

    /// Частота агрегата сменилась на лету (другая программа переключила микрофон) - кусок надо пересоздать,
    /// иначе он запишется с чужой частотой в заголовке и проиграется не с той скоростью.
    var rateChanged: Bool {
        guard aggID != kAudioObjectUnknown, let r = readValue(aggID, kAudioDevicePropertyNominalSampleRate, Float64(0)), r > 0 else { return false }
        return abs(r - rate) > 1
    }

    /// Секунды, записанные в текущий кусок.
    var writtenSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return writer?.seconds ?? 0
    }

    var secondsSinceSystemSound: Double {
        lock.lock(); defer { lock.unlock() }
        return CFAbsoluteTimeGetCurrent() - lastSystemSound
    }

    /// Пики по входным буферам с начала захвата - для журнала: видно, в каком буфере что звучало.
    var peaksSummary: String {
        lock.lock(); defer { lock.unlock() }
        return bufferPeaks.prefix(8).enumerated().map { "\($0.offset):\(String(format: "%.3f", $0.element))" }.joined(separator: " ")
    }

    private func ensureCapacity(_ frames: Int) {
        guard frames > capacity else { return }
        micBuf?.deallocate()
        sysBuf?.deallocate()
        capacity = max(frames, 4096)
        micBuf = .allocate(capacity: capacity)
        sysBuf = .allocate(capacity: capacity)
    }

    // Сводит все каналы группы буферов в один моно-канал, возвращает пик.
    private func mixDown(_ list: UnsafeMutableAudioBufferListPointer, _ range: Range<Int>, into out: UnsafeMutablePointer<Float>, frames: Int) -> Float {
        out.update(repeating: 0, count: frames)
        var channels = 0
        for i in range {
            let b = list[i]
            guard let data = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let ch = max(1, Int(b.mNumberChannels))
            for f in 0..<min(frames, Int(b.mDataByteSize) / (4 * ch)) { // короткий буфер - остаток остаётся тишиной
                var s: Float = 0
                for c in 0..<ch { s += data[f * ch + c] }
                out[f] += s
            }
            channels += ch
        }
        guard channels > 0 else { return 0 }
        let k = 1 / Float(channels)
        var peak: Float = 0
        for f in 0..<frames {
            out[f] *= k
            peak = max(peak, abs(out[f]))
        }
        return peak
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard micBuffers > 0, list.count >= micBuffers else { return }
        // Длину блока задаёт микрофон: поток звука компьютера может прийти пустым или короче, голос терять нельзя.
        var frames = Int.max
        for i in 0..<micBuffers { frames = min(frames, Int(list[i].mDataByteSize) / (4 * max(1, Int(list[i].mNumberChannels)))) }
        guard frames > 0, frames != .max else { return }
        ensureCapacity(frames)
        guard let mic = micBuf, let sys = sysBuf else { return }
        let micPeak = mixDown(list, 0..<micBuffers, into: mic, frames: frames)
        let sysPeak = mixDown(list, micBuffers..<list.count, into: sys, frames: frames)

        let buffers = min(list.count, 16)
        for i in 0..<buffers {
            var p: Float = 0
            if let data = list[i].mData?.assumingMemoryBound(to: Float.self) {
                for j in 0..<Int(list[i].mDataByteSize) / 4 { p = max(p, abs(data[j])) }
            }
            callbackPeaks[i] = p
        }

        outList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: mic)
        outList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: sys)

        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        gotCallback = true
        lastCallback = now
        if sysPeak > 0.0005 { lastSystemSound = now }
        levels.mic = max(levels.mic, micPeak)
        levels.sys = max(levels.sys, sysPeak)
        for i in 0..<buffers { bufferPeaks[i] = max(bufferPeaks[i], callbackPeaks[i]) }
        writer?.write(outList.unsafePointer, frames: UInt32(frames))
        lock.unlock()
    }
}

// MARK: - Сессия записи: куски на диске + описание

struct SessionInfo: Codable {
    var title: String
    var started: Date
    var pid: Int32
    var micNames: [String] = []
    var reconnects: [String] = []
    var participants: [String]? = nil
    var marks: [Double]? = nil // секунды от начала итогового файла

    var baseName: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm" // так файлы в папке сами встают по порядку
        return f.string(from: started) + " " + (title.isEmpty ? "Встреча" : title)
    }
}

final class Session {
    let dir: URL
    var info: SessionInfo
    private var segmentIndex = 0

    init(title: String, participants: [String]) throws {
        dir = sessionsDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        info = SessionInfo(title: title, started: Date(), pid: getpid(), participants: participants)
        save()
    }

    func nextSegmentURL() -> URL {
        segmentIndex += 1
        return dir.appendingPathComponent(String(format: "seg-%03d.caf", segmentIndex))
    }

    func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(info).write(to: dir.appendingPathComponent("session.json"), options: .atomic)
    }

    static func load(_ dir: URL) -> SessionInfo? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: dir.appendingPathComponent("session.json"))).flatMap { try? dec.decode(SessionInfo.self, from: $0) }
    }

    static func segments(in dir: URL) -> [URL] {
        ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("seg-") && $0.pathExtension == "caf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

// Склеивает куски (могут быть с разной частотой - после смены микрофона) в один m4a 48 кГц стерео.
func mergeSegments(_ segments: [URL], to out: URL) throws -> Double {
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000.0,
                                   AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96000]
    let dst = try AVAudioFile(forWriting: out, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let target = dst.processingFormat
    var written: AVAudioFramePosition = 0
    let chunk: AVAudioFrameCount = 32768
    for url in segments {
        guard let src = try? AVAudioFile(forReading: url), src.length > 0 else {
            log("кусок \(url.lastPathComponent) пустой или не читается - пропускаю")
            continue
        }
        let sf = src.processingFormat
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: sf, frameCapacity: chunk) else { continue }
        if sf.sampleRate == target.sampleRate && sf.channelCount == target.channelCount {
            while src.framePosition < src.length {
                try src.read(into: inBuf, frameCount: chunk)
                if inBuf.frameLength == 0 { break }
                try dst.write(from: inBuf)
                written += AVAudioFramePosition(inBuf.frameLength)
            }
            continue
        }
        guard let conv = AVAudioConverter(from: sf, to: target),
              let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(chunk) * target.sampleRate / sf.sampleRate) + 4096)
        else { continue }
        var finished = false
        while true {
            var err: NSError?
            let status = conv.convert(to: outBuf, error: &err) { _, st in
                if finished || src.framePosition >= src.length {
                    finished = true
                    st.pointee = .endOfStream
                    return nil
                }
                do { try src.read(into: inBuf, frameCount: chunk) } catch { finished = true }
                if finished || inBuf.frameLength == 0 {
                    finished = true
                    st.pointee = .endOfStream
                    return nil
                }
                st.pointee = .haveData
                return inBuf
            }
            if status == .error { throw err ?? RecError.layout("пересчёт частоты") }
            if outBuf.frameLength > 0 {
                try dst.write(from: outBuf)
                written += AVAudioFramePosition(outBuf.frameLength)
            }
            if status == .endOfStream || (finished && outBuf.frameLength == 0) { break }
        }
    }
    if #available(macOS 15.0, *) { dst.close() }
    return Double(written) / target.sampleRate
}

func uniqueDestination(base: String) -> URL {
    var name = base
    var n = 2
    func taken(_ name: String) -> Bool {
        fm.fileExists(atPath: recordingsDir.appendingPathComponent(name + ".m4a").path) || fm.fileExists(atPath: textURL(name).path)
    }
    while taken(name) {
        name = "\(base) (\(n))"
        n += 1
    }
    return recordingsDir.appendingPathComponent(name + ".m4a")
}

/// Сессия → готовый m4a + описание рядом (<имя>.json: каналы, участники, отметки - его читает rasshifrovka.py). Папка сессии удаляется.
func finalizeSession(_ dir: URL, recovered: Bool, to explicit: URL? = nil) throws -> (URL, Double) {
    let attrs = try? fm.attributesOfItem(atPath: dir.path)
    let info = Session.load(dir) ?? SessionInfo(title: "", started: attrs?[.creationDate] as? Date ?? Date(), pid: 0)
    let segments = Session.segments(in: dir)
    let tmp = dir.appendingPathComponent("out.m4a")
    try? fm.removeItem(at: tmp)
    let duration = try mergeSegments(segments, to: tmp)
    guard duration >= 1 else {
        try? fm.removeItem(at: dir)
        throw RecError.empty
    }
    let dest: URL
    if let e = explicit {
        dest = e
        try? fm.removeItem(at: e)
    } else {
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        dest = uniqueDestination(base: info.baseName + (recovered ? " (восстановлено)" : ""))
    }
    let participants = info.participants ?? []
    let meta: [String: Any] = [
        "recorder": "Запись встреч", "version": 1,
        "channels": ["left": "mic", "right": "system"],
        // Во встрече один на один собеседник в звонке - один человек: подписываем его по имени.
        "labels": ["mic": micLabel, "system": participants.count == 1 ? participants[0] : systemLabel],
        "participants": participants,
        "marks": (info.marks ?? []).map { ($0 * 10).rounded() / 10 },
        "mic_device": info.micNames.joined(separator: ", "),
        "title": info.title,
        "started": ISO8601DateFormatter.string(from: info.started, timeZone: .current, formatOptions: [.withInternetDateTime]),
        "duration_sec": Int(duration.rounded()),
        "reconnects": info.reconnects,
        "recovered": recovered,
    ]
    let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
    try metaData.write(to: dest.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    try fm.moveItem(at: tmp, to: dest) // описание пишется раньше: запись без него расшифровалась бы без подписей
    try? fm.removeItem(at: dir)
    log("сохранено «\(dest.lastPathComponent)», \(Int(duration)) с, кусков \(segments.count), отметок \(info.marks?.count ?? 0)\(recovered ? ", восстановлено после сбоя" : "")")
    return (dest, duration)
}

/// Команда из программы (расшифровка, итоги) в своём Python: системный и его пакеты не трогаем.
func programProcess(_ args: [String]) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: pythonPath)
    p.arguments = ["-s", "-u"] + args
    p.currentDirectoryURL = programDir
    var env = ProcessInfo.processInfo.environment
    env["PYTHONHOME"] = programDir.appendingPathComponent("python").path
    env["PYTHONPATH"] = nil
    env["PYTHONDONTWRITEBYTECODE"] = "1" // внутрь подписанной программы писать нельзя
    env["PYTHONUTF8"] = "1"
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    p.environment = env
    return p
}

func parseParticipants(_ text: String) -> [String] {
    text.split(whereSeparator: { $0 == "," || $0 == ";" })
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .prefix(12)
        .map { String($0.prefix(40)) }
}

// MARK: - Сочетание ⌃⌥M для отметки: работает, даже когда впереди окно звонка. Carbon - без разрешения «Универсальный доступ».

var markHotKeyAction: (() -> Void)?

func registerMarkHotKey() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
        DispatchQueue.main.async { markHotKeyAction?() }
        return noErr
    }, 1, &spec, nil, nil)
    var ref: EventHotKeyRef?
    let st = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x5a565354, id: 1),
                                 GetApplicationEventTarget(), 0, &ref)
    if st != noErr { log("сочетание ⌃⌥M не зарегистрировано (код \(st)) - занято другой программой?") }
}

// MARK: - Модель приложения

final class AppModel: ObservableObject {
    enum Mode { case idle, monitoring, recording }

    enum Stage: Equatable {
        case saving, saved, queued, transcribing, transcribed, summaryQueued, summarizing, summarized
        case failed(String)
    }

    struct Job: Identifiable {
        let id = UUID()
        var name: String
        var audio: URL?
        var text: URL?
        var summary: URL?
        var duration: Double = 0
        var stage: Stage = .saving
        var note = ""
        var wantTranscript = false
        var wantSummary = false
        var retry: Stage? // какой шаг повторить после ошибки
    }

    struct Notice {
        var text: String
        var settingsPane: String? = nil
    }

    @Published var mode: Mode = .idle
    @Published var paused = false
    @Published var title = ""
    @Published var participantsText = ""
    @Published var micUID = defaults.string(forKey: "micUID") ?? "" {
        didSet {
            defaults.set(micUID, forKey: "micUID")
            if mode == .monitoring && micUID != oldValue { restartCapture("сменили микрофон в списке") }
        }
    }
    @Published var autoTranscribe = defaults.object(forKey: "autoTranscribe") as? Bool ?? true {
        didSet { defaults.set(autoTranscribe, forKey: "autoTranscribe") }
    }
    // Итоги пишет Claude, текст разговора для этого уходит к нему. Поэтому сами не включаем.
    @Published var autoSummary = defaults.object(forKey: "autoSummary") as? Bool ?? false {
        didSet { defaults.set(autoSummary, forKey: "autoSummary") }
    }
    @Published var mics: [Mic] = []
    @Published var defaultMicName = ""
    @Published var activeMicName = ""
    @Published var micLevel: Float = 0
    @Published var sysLevel: Float = 0
    @Published var elapsed: TimeInterval = 0
    @Published var marks: [Double] = []
    @Published var markFlash: Double? // время последней отметки, пока горит подсказка «Отмечено»
    @Published var sysQuiet = false
    @Published var notice: Notice?
    @Published var jobs: [Job] = []
    @Published var model: ModelLoader.State = .missing
    @Published var copied: UUID? // у этой записи только что скопировали текст для ИИ
    @Published var summaryReady = false
    @Published var summaryNeedsLogin = false
    var claudePath: String?

    let loader = ModelLoader(folder: modelDir)
    var canTranscribe: Bool { model == .ready }
    var isLoadingModel: Bool {
        switch model {
        case .loading, .checking: return true
        default: return false
        }
    }
    var canSummarize: Bool { canTranscribe && summaryReady }
    var isBusy: Bool { mode != .idle || savingCount > 0 || worker != nil || isLoadingModel }
    var isWorking: Bool { worker != nil }
    var isSaving: Bool { savingCount > 0 }
    var quitting = false // программа закрывается: новые расшифровки не начинаем
    var recordedSeconds: Double { closedSeconds + capture.writtenSeconds }

    let capture = Capture()
    private var session: Session?
    private var closedSeconds = 0.0 // секунды в уже закрытых кусках текущей записи
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var ticks = 0
    private var savingCount = 0
    private var onSaved: (() -> Void)?
    private var worker: Process?
    private var deviceWork: DispatchWorkItem?
    private var captureFailedAt: Date?
    private var pendingOutputChange = false // события устройств идут пачкой, а дебаунс помнит только последнее
    private var reconnectReason: String?    // после переподключения ждём, пока звук реально пойдёт
    private var lastProgress = 0.0
    private var silentSince: Date?
    private var alarmed = false
    private var cancelRequested = false
    private var lastSummaryCheck = Date.distantPast
    private var checkingSummary = false
    private let work = DispatchQueue(label: "zapis.finalize", qos: .userInitiated)

    // MARK: запуск

    func launch() {
        try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        prepareFolders()
        log("запуск, папка записей \(recordingsDir.path)")
        refreshMics()
        listenDevices()
        loadHistory()
        markHotKeyAction = { [weak self] in self?.addMark() }
        registerMarkHotKey()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        loader.onChange = { [weak self] s in
            self?.model = s
            if s == .ready { log("модель готова") }
        }
        model = loader.state
        checkSummary(force: true)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.checkSummary(force: false) // вдруг только что вошли в Claude Code
        }
        if isTestRun { log("самопроверка: незавершённые записи не трогаю") } else { recoverSessions() }
    }

    func refreshMics() {
        mics = listMics()
        let def = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        defaultMicName = mics.first { $0.id == def }?.name ?? ""
    }

    private func listenDevices() {
        for sel in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var a = address(sel)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [weak self] _, _ in
                self?.devicesChanged(sel)
            }
        }
    }

    // Подключили или отключили наушники, сменили устройство по умолчанию - пересобираем захват (дебаунс: события идут пачкой).
    private func devicesChanged(_ sel: AudioObjectPropertySelector) {
        if sel == kAudioHardwarePropertyDefaultOutputDevice { pendingOutputChange = true }
        deviceWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let outputChanged = self.pendingOutputChange
            self.pendingOutputChange = false
            self.refreshMics()
            guard self.mode != .idle, self.capture.isRunning else { return }
            let preferredPresent = !self.micUID.isEmpty && self.mics.contains { $0.uid == self.micUID }
            let wanted = preferredPresent ? self.micUID : (defaultDevice(kAudioHardwarePropertyDefaultInputDevice).flatMap { id in self.mics.first { $0.id == id }?.uid } ?? "")
            let micGone = !self.mics.contains { $0.uid == self.capture.micUID }
            if outputChanged {
                self.restartCapture("сменился выход звука")
            } else if micGone || (!wanted.isEmpty && wanted != self.capture.micUID) {
                self.restartCapture(micGone ? "микрофон отключился" : "сменился микрофон")
            }
        }
        deviceWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: item)
    }

    private func recoverSessions() {
        let dirs = ((try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for dir in dirs {
            // Пишет другой запущенный экземпляр - не трогаем. Сверяем программу, а не только номер процесса: его могли переиспользовать.
            if let info = Session.load(dir), info.pid != getpid(), info.pid > 0,
               NSRunningApplication(processIdentifier: info.pid)?.bundleIdentifier == Bundle.main.bundleIdentifier { continue }
            if Session.segments(in: dir).isEmpty {
                try? fm.removeItem(at: dir)
            } else {
                log("найдена незавершённая запись \(dir.lastPathComponent) - восстанавливаю")
                finalize(dir, name: Session.load(dir)?.baseName ?? "Запись", recovered: true, transcribe: false, summarize: false)
            }
        }
    }

    // Последние встречи с диска: описания .json рядом с записями + тексты.
    private func loadHistory() {
        var found: [(Date, Job)] = []
        for url in (try? fm.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  meta["recorder"] as? String == "Запись встреч" else { continue }
            let base = url.deletingPathExtension().lastPathComponent
            let audio = recordingsDir.appendingPathComponent(base + ".m4a"), text = textURL(base), summary = summaryURL(base)
            var job = Job(name: base)
            job.audio = fm.fileExists(atPath: audio.path) ? audio : nil
            job.text = fm.fileExists(atPath: text.path) ? text : nil
            job.summary = fm.fileExists(atPath: summary.path) ? summary : nil
            job.duration = meta["duration_sec"] as? Double ?? 0
            guard job.audio != nil || job.text != nil || job.summary != nil else { continue }
            job.stage = job.summary != nil ? .summarized : job.text != nil ? .transcribed : .saved
            job.note = timeString(job.duration)
            let started = (meta["started"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
                ?? ((try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast)
            found.append((started, job))
        }
        jobs = found.sorted { $0.0 > $1.0 }.prefix(5).map { $0.1 }
    }

    // MARK: таймер: уровни, время, сторож

    private func tick() {
        let l = capture.takeLevels()
        let mic = meter(l.mic, previous: micLevel), sys = meter(l.sys, previous: sysLevel)
        if mic != micLevel { micLevel = mic } // каждое присваивание перерисовывает окно, в простое это лишняя работа
        if sys != sysLevel { sysLevel = sys }
        if mode == .recording { elapsed = recordedSeconds }
        ticks += 1
        guard ticks % 20 == 0 else { return }
        if let m = markFlash, paused || mode != .recording || recordedSeconds - m > 3 { markFlash = nil }
        guard mode != .idle else { return }
        if capture.isRunning {
            if capture.isStalled {
                restartCapture("звук перестал приходить")
            } else if capture.rateChanged {
                restartCapture("сменилась частота звука")
            }
            sysQuiet = capture.secondsSinceSystemSound > 20
        } else if let failed = captureFailedAt, Date().timeIntervalSince(failed) > 3 {
            restartCapture("повторная попытка")
        }
        if mode == .recording && !paused { watchProgress() }
    }

    // Запись идёт, а секунды не прибавляются - сказать об этом громко, а не «запись продолжается».
    private func watchProgress() {
        let rec = recordedSeconds
        if rec > lastProgress + 0.2 {
            lastProgress = rec
            silentSince = nil
            alarmed = false
            if let r = reconnectReason {
                notice = Notice(text: "\(r) - запись продолжается (\(capture.micName)).")
                reconnectReason = nil
            }
            return
        }
        let since = silentSince ?? Date()
        silentSince = since
        let dt = Int(Date().timeIntervalSince(since))
        guard dt >= 12 else { return }
        notice = Notice(text: "Звук не записывается уже \(dt) с. Проверьте микрофон в списке или переподключите наушники.")
        if !alarmed {
            alarmed = true
            NSApp.requestUserAttention(.criticalRequest)
            log("звук не записывается \(dt) с")
        }
    }

    private func meter(_ peak: Float, previous: Float) -> Float {
        let db = 20 * log10(max(peak, 1e-6))
        let v = Float(min(1, max(0, (db + 50) / 50)))
        let fall = previous * 0.88 // плавный спад, чтобы полоска не дёргалась
        return max(v, fall < 0.005 ? 0 : fall)
    }

    // MARK: запись

    private func withMic(_ then: @escaping () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            then()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    if ok { then() } else { self.micDenied() }
                }
            }
        default:
            micDenied()
        }
    }

    private func micDenied() {
        notice = Notice(text: "Нет доступа к микрофону. Разрешите «Запись встреч» в Настройках → Конфиденциальность → Микрофон.",
                        settingsPane: "Privacy_Microphone")
    }

    private func startCaptureIfNeeded() throws {
        guard !capture.isRunning else { return }
        try capture.start(preferredUID: micUID)
        activeMicName = capture.micName
        captureFailedAt = nil
    }

    func toggleMonitor() {
        switch mode {
        case .monitoring:
            capture.stop()
            mode = .idle
            sysQuiet = false
        case .idle:
            withMic {
                guard self.mode == .idle else { return }
                do {
                    try self.startCaptureIfNeeded()
                    self.mode = .monitoring
                    self.notice = nil
                } catch {
                    self.show(error)
                }
            }
        case .recording:
            break
        }
    }

    func toggleRecord() {
        mode == .recording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard mode != .recording else { return }
        withMic {
            guard self.mode != .recording else { return }
            do {
                try self.startCaptureIfNeeded()
                let clean = self.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self.session = try Session(title: String(clean.prefix(80)), participants: parseParticipants(self.participantsText))
                self.closedSeconds = 0
                self.lastProgress = 0
                self.silentSince = nil
                self.alarmed = false
                self.reconnectReason = nil
                try self.openSegment()
                self.elapsed = 0
                self.marks = []
                self.paused = false
                self.mode = .recording
                self.sysQuiet = false
                self.notice = nil
                self.activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Запись встречи")
                NSApp.dockTile.badgeLabel = "REC"
                log("старт записи, микрофон «\(self.capture.micName)», \(Int(self.capture.rate)) Гц")
            } catch {
                if let s = self.session { try? fm.removeItem(at: s.dir) }
                self.session = nil
                if self.mode == .idle { self.capture.stop() }
                self.show(error)
            }
        }
    }

    private func closeWriter(_ w: SegmentWriter?) {
        guard let w else { return }
        w.close()
        closedSeconds += w.seconds
    }

    private func openSegment() throws {
        guard let s = session else { return }
        let w = try SegmentWriter(url: s.nextSegmentURL(), rate: capture.rate)
        closeWriter(capture.attach(w))
        if s.info.micNames.last != capture.micName { s.info.micNames.append(capture.micName) }
        s.save()
    }

    func togglePause() {
        guard mode == .recording else { return }
        if paused {
            do {
                try openSegment()
                paused = false
                silentSince = nil
                NSApp.dockTile.badgeLabel = "REC"
                log("продолжили запись с \(timeString(recordedSeconds))")
            } catch {
                show(error)
            }
        } else {
            closeWriter(capture.attach(nil))
            paused = true
            markFlash = nil
            NSApp.dockTile.badgeLabel = "II"
            log("пауза на \(timeString(recordedSeconds))")
        }
    }

    func addMark() {
        guard mode == .recording, !paused, let s = session else { return }
        let t = recordedSeconds
        marks.append(t)
        s.info.marks = marks
        s.save()
        markFlash = t
        log("отметка \(timeString(t))")
    }

    func stopRecording(transcribe: Bool? = nil, summarize: Bool? = nil) {
        guard mode == .recording, let s = session else { return }
        closeWriter(capture.attach(nil))
        log("стоп записи, пики буферов: \(capture.peaksSummary)")
        capture.stop()
        mode = .idle
        paused = false
        session = nil
        sysQuiet = false
        markFlash = nil
        captureFailedAt = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
        NSApp.dockTile.badgeLabel = nil
        title = ""
        participantsText = ""
        let wantTranscript = transcribe ?? autoTranscribe
        finalize(s.dir, name: s.info.baseName, recovered: false, transcribe: wantTranscript,
                 summarize: wantTranscript && (summarize ?? autoSummary))
    }

    // Пересобрать захват на лету: прежний кусок закрывается, запись продолжается в новый.
    private func restartCapture(_ reason: String) {
        guard mode != .idle else { return }
        closeWriter(capture.attach(nil))
        capture.stop()
        do {
            try capture.start(preferredUID: micUID)
            activeMicName = capture.micName
            if mode == .recording {
                if !paused { try openSegment() }
                if let s = session {
                    s.info.reconnects.append("\(timeString(recordedSeconds)) \(reason)")
                    s.save()
                }
                reconnectReason = reason.prefix(1).uppercased() + reason.dropFirst()
                notice = Notice(text: "Переподключаю звук: \(reason)…")
            }
            captureFailedAt = nil
            log("перезапуск захвата: \(reason)")
        } catch {
            capture.stop() // кусок не открылся - тоже на повтор, иначе захват идёт впустую
            captureFailedAt = Date()
            notice = Notice(text: "Звук пропал (\(reason)). Пробую подключиться снова… Уже записанное сохранено.")
            log("перезапуск не удался: \(reason): \(error.localizedDescription)")
        }
    }

    private func show(_ error: Error) {
        notice = Notice(text: error.localizedDescription)
        log("ошибка: \(error.localizedDescription)")
    }

    // MARK: сохранение, расшифровка, итоги

    private func finalize(_ dir: URL, name: String, recovered: Bool, transcribe: Bool, summarize: Bool) {
        var job = Job(name: name, wantTranscript: transcribe, wantSummary: summarize)
        job.note = recovered ? "восстанавливаю запись после сбоя…" : "сохраняю…"
        let id = job.id
        jobs.insert(job, at: 0)
        let busy: [Stage] = [.saving, .queued, .transcribing, .summaryQueued, .summarizing]
        while jobs.count > 6, let i = jobs.lastIndex(where: { !busy.contains($0.stage) }) { jobs.remove(at: i) }
        savingCount += 1
        work.async {
            let result = Result { try finalizeSession(dir, recovered: recovered) }
            DispatchQueue.main.async {
                self.savingCount -= 1
                self.update(id) { j in
                    switch result {
                    case .success(let (url, duration)):
                        j.audio = url
                        j.name = url.deletingPathExtension().lastPathComponent
                        j.duration = duration
                        j.stage = j.wantTranscript && self.canTranscribe ? .queued : .saved
                        j.note = timeString(duration) + (recovered ? " · восстановлено после сбоя" : "")
                    case .failure(let e):
                        j.stage = .failed(e.localizedDescription)
                        j.note = ""
                        log("не сохранилось: \(e.localizedDescription)")
                    }
                }
                self.pump()
                if self.savingCount == 0, let cb = self.onSaved {
                    self.onSaved = nil
                    cb()
                }
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[i])
    }

    func transcribe(_ id: UUID) {
        update(id) { j in
            if j.audio != nil { j.stage = .queued }
        }
        pump()
    }

    func summarize(_ id: UUID) {
        update(id) { j in
            if j.text != nil { j.stage = .summaryQueued }
        }
        pump()
    }

    func retry(_ id: UUID) {
        update(id) { j in
            if let r = j.retry { j.stage = r }
        }
        pump()
    }

    func cancelWork() {
        if worker != nil { cancelRequested = true }
        worker?.terminate()
    }

    // Очередь: по одному шагу за раз, распознавание занимает почти всю память простого Mac.
    private func pump() {
        guard !quitting, worker == nil, let i = jobs.lastIndex(where: { $0.stage == .queued || $0.stage == .summaryQueued }) else { return }
        let id = jobs[i].id, name = jobs[i].name
        prepareFolders() // папку могли убрать, пока программа открыта
        if jobs[i].stage == .queued, let audio = jobs[i].audio {
            let minutes = max(1, Int((jobs[i].duration / 60 * 0.2).rounded()))
            jobs[i].stage = .transcribing
            jobs[i].note = "примерно \(minutes) мин, можно заниматься другим"
            log("расшифровка «\(audio.lastPathComponent)»")
            run(["rasshifrovka.py", "--model", modelDir.path, "--lang", language, audio.path, textURL(name).path], job: id) { j, error in
                if let e = error {
                    j.stage = .failed(e)
                    j.retry = .queued
                    return
                }
                j.text = textURL(name)
                j.stage = j.wantSummary && self.canSummarize ? .summaryQueued : .transcribed
                j.note = timeString(j.duration)
                if j.stage == .transcribed { self.attention() }
            }
        } else if jobs[i].stage == .summaryQueued, let text = jobs[i].text {
            jobs[i].stage = .summarizing
            jobs[i].note = "1-3 мин"
            log("итоги «\(text.lastPathComponent)»")
            run(["itogi.py", taskURL.path, text.path, summaryURL(name).path], job: id) { j, error in
                if let e = error {
                    j.stage = .failed("текст готов, итоги не получились: \(e)")
                    j.retry = .summaryQueued
                    DispatchQueue.main.async { self.checkSummary(force: true) } // вдруг вход в Claude Code слетел
                    return
                }
                j.summary = summaryURL(name)
                j.stage = .summarized
                j.note = timeString(j.duration)
                self.attention()
            }
        } else {
            jobs[i].stage = .failed("нет файла для этого шага")
        }
    }

    /// Запускает команду программы. Итог - строка «готово: …» или «ОШИБКА: …» в выводе; done получает текст ошибки или nil.
    private func run(_ args: [String], job id: UUID, done: @escaping (inout Job, String?) -> Void) {
        let p = programProcess(args)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        final class Output { var pending = Data(); var ok = false; var error: String?; var last = "" }
        let out = Output()
        let handle: (Data) -> Void = { data in
            out.pending.append(data)
            while let nl = out.pending.firstIndex(of: 0x0A) {
                let line = String(decoding: out.pending[out.pending.startIndex..<nl], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                out.pending.removeSubrange(out.pending.startIndex...nl)
                guard !line.isEmpty else { continue }
                out.last = line
                if line.hasPrefix("готово: ") { out.ok = true }
                if line.hasPrefix("ОШИБКА: ") { out.error = String(line.dropFirst("ОШИБКА: ".count)) }
            }
        }
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { DispatchQueue.main.async { handle(d) } }
        }
        p.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                handle(rest + Data([0x0A]))
                self.worker = nil
                var error = out.error
                if error == nil, proc.terminationReason == .uncaughtSignal {
                    error = self.cancelRequested ? "остановлено" : "расшифровка прервалась (сигнал \(proc.terminationStatus))"
                } else if error == nil, proc.terminationStatus != 0 || !out.ok {
                    error = out.last.isEmpty ? "работа прервалась" : out.last
                }
                self.cancelRequested = false
                self.update(id) { j in done(&j, error) }
                log("\(args[0]) закончился с кодом \(proc.terminationStatus): \(error ?? "готово")")
                self.pump()
            }
        }
        do {
            try p.run()
            worker = p
            cancelRequested = false
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            p.terminationHandler = nil
            update(id) { j in done(&j, "не запустилось: \(error.localizedDescription)") }
            log("\(args[0]) не запустился: \(error.localizedDescription)")
            DispatchQueue.main.async { self.pump() } // следующие в очереди не должны зависнуть
        }
    }

    /// Текст встречи вместе с заданием - в буфер обмена: его вставляют в любую нейросеть.
    func copyForAI(_ id: UUID) {
        prepareFolders()
        guard let url = jobs.first(where: { $0.id == id })?.text,
              let text = try? String(contentsOf: url, encoding: .utf8), let task = try? String(contentsOf: taskURL, encoding: .utf8) else {
            notice = Notice(text: "Не получилось прочитать текст встречи. Проверьте, что файл на месте.")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(task.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n=== ТЕКСТ РАЗГОВОРА ===\n\n" + text, forType: .string)
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if self.copied == id { self.copied = nil } }
    }

    private func attention() {
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    // Итоги пишет Claude Code: проверяем, стоит ли он и выполнен ли вход (без запроса к модели).
    func checkSummary(force: Bool) {
        guard !checkingSummary, force || (!summaryReady && Date().timeIntervalSince(lastSummaryCheck) > 5) else { return }
        checkingSummary = true
        lastSummaryCheck = Date()
        DispatchQueue.global(qos: .utility).async {
            let p = programProcess(["itogi.py", "--check"])
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var info: [String: Any] = [:]
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                info = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            }
            DispatchQueue.main.async {
                self.checkingSummary = false
                self.summaryReady = info["ready"] as? Bool ?? false
                self.summaryNeedsLogin = info["need_login"] as? Bool ?? false
                self.claudePath = info["claude"] as? String
                if !self.summaryReady { log("итоги через Claude недоступны: \(info["message"] as? String ?? "не получилось проверить")") }
            }
        }
    }

    /// Один раз войти в Claude Code: Терминал с командой входа, дальше браузер.
    func openClaudeLogin() {
        guard let claude = claudePath else { return }
        let script = supportDir.appendingPathComponent("vhod-claude.command")
        let body = """
        #!/bin/bash
        echo "Вход в Claude Code, чтобы «Запись встреч» сама писала итоги. Откроется браузер - подтвердите вход."
        "\(claude)" auth login
        echo
        read -r -p "Готово. Нажмите Enter и вернитесь в «Запись встреч»."
        """
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            show(error)
        }
    }

    func waitUntilSaved(_ cb: @escaping () -> Void) {
        if savingCount == 0 { cb() } else { onSaved = cb }
    }

    // Самопроверка из терминала: open "Запись встреч.app" --args --selftest /путь/файл.m4a 8
    func selfTest(out: URL, seconds: Double) {
        withMic {
            do {
                try self.startCaptureIfNeeded()
                let s = try Session(title: "selftest", participants: [])
                self.session = s
                try self.openSegment()
                self.mode = .recording
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    self.closeWriter(self.capture.attach(nil))
                    log("selftest пики буферов: \(self.capture.peaksSummary)")
                    self.capture.stop()
                    self.mode = .idle
                    self.session = nil
                    do {
                        let (url, d) = try finalizeSession(s.dir, recovered: false, to: out)
                        log("selftest ок: \(url.path), \(String(format: "%.1f", d)) с")
                    } catch {
                        log("selftest ошибка: \(error.localizedDescription)")
                    }
                    NSApp.terminate(nil)
                }
            } catch {
                log("selftest ошибка: \(error.localizedDescription)")
                NSApp.terminate(nil)
            }
        }
    }

    // Проверка всей цепочки: запись → отметка → пауза → сохранение → расшифровка → итоги.
    // Запускать с -dataDir <пустая папка>, чтобы не трогать настоящие записи. 0 секунд - взять готовую запись из этой папки.
    func selfTestPipeline(seconds: Double) {
        guard seconds > 0 else {
            if let j = jobs.first {
                update(j.id) { $0.wantSummary = true }
                transcribe(j.id)
            }
            waitForSelfTest()
            return
        }
        title = "Самопроверка"
        participantsText = "Тест"
        startRecording()
        let q = DispatchQueue.main
        q.asyncAfter(deadline: .now() + seconds * 0.4) { self.addMark() }
        q.asyncAfter(deadline: .now() + seconds * 0.5) { self.togglePause() }
        q.asyncAfter(deadline: .now() + seconds * 0.6) { self.togglePause() }
        q.asyncAfter(deadline: .now() + seconds) {
            self.stopRecording(transcribe: true, summarize: true)
            self.waitForSelfTest()
        }
    }

    private func waitForSelfTest() {
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            guard let j = self.jobs.first, !self.isSaving, self.worker == nil,
                  ![.saving, .queued, .transcribing, .summaryQueued, .summarizing].contains(j.stage) else { return }
            t.invalidate()
            log("selftest-pipeline: \(j.stage), текст \(j.text?.path ?? "-"), итоги \(j.summary?.path ?? "-"), Claude доступен: \(self.summaryReady)")
            NSApp.terminate(nil)
        }
    }
}

func timeString(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
}

// MARK: - Интерфейс

struct RecordButton: View {
    let recording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 3)
                RoundedRectangle(cornerRadius: recording ? 7 : 27, style: .continuous)
                    .fill(Color.red)
                    .frame(width: recording ? 30 : 54, height: recording ? 30 : 54)
            }
            .frame(width: 74, height: 74)
            .contentShape(Circle())
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: recording)
        }
        .buttonStyle(.plain)
        .help(recording ? "Остановить и сохранить (⌘R)" : "Начать запись (⌘R)")
    }
}

struct LevelBar: View {
    let title: String
    let level: Float
    let active: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(level > 0.94 ? Color.orange : Color.green)
                        .frame(width: active ? max(0, g.size.width * CGFloat(level)) : 0)
                }
            }
            .frame(height: 8)
        }
    }
}

struct JobRow: View {
    let job: AppModel.Job
    @ObservedObject var m: AppModel

    var stateText: String {
        switch job.stage {
        case .saving, .saved: return job.note
        case .queued: return "в очереди на расшифровку"
        case .transcribing: return "расшифровываю, \(job.note)"
        case .transcribed: return m.copied == job.id ? "скопировано - вставьте в ChatGPT, Claude или другую нейросеть" : "текст готов · \(job.note)"
        case .summaryQueued: return "текст готов, итоги в очереди"
        case .summarizing: return "Claude пишет итоги, \(job.note)"
        case .summarized: return "итоги готовы · \(job.note)"
        case .failed(let e): return e
        }
    }

    var isFailed: Bool {
        if case .failed = job.stage { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(job.name).lineLimit(1).truncationMode(.middle).help(job.name)
            HStack(alignment: .center, spacing: 8) {
                Text(stateText).font(.caption).foregroundStyle(isFailed ? Color.orange : Color.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                switch job.stage {
                case .saving:
                    ProgressView().controlSize(.small)
                case .transcribing, .summarizing:
                    ProgressView().controlSize(.small)
                    Button("Стоп") { m.cancelWork() }
                case .saved:
                    if m.canTranscribe { Button("Расшифровать") { m.transcribe(job.id) } }
                case .transcribed:
                    if let t = job.text { Button("Текст") { NSWorkspace.shared.open(t) } }
                    if m.canSummarize {
                        Button("Сделать итоги") { m.summarize(job.id) }
                            .help("Текст встречи уйдёт в Claude")
                    } else {
                        Button("Скопировать для ИИ") { m.copyForAI(job.id) }
                            .help("Текст встречи вместе с заданием. Вставьте в любую нейросеть - она напишет решения и задачи")
                    }
                case .summarized:
                    if let s = job.summary { Button("Итоги") { NSWorkspace.shared.open(s) } }
                    if let t = job.text { Button("Текст") { NSWorkspace.shared.open(t) } }
                case .failed:
                    if job.retry != nil, m.canTranscribe { Button("Ещё раз") { m.retry(job.id) } }
                    if let t = job.text { Button("Текст") { NSWorkspace.shared.open(t) } }
                case .queued, .summaryQueued:
                    EmptyView()
                }
                if let a = job.audio, job.stage != .saving {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([a])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Показать запись в Finder")
                    .accessibilityLabel("Показать запись в Finder")
                }
            }
            .controlSize(.small)
        }
    }
}

/// Пока модели нет: что скачаем, сколько весит и что без неё уже работает.
struct ModelCard: View {
    @ObservedObject var m: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch m.model {
            case .loading(let done, let waiting):
                ProgressView(value: Double(done), total: Double(ModelLoader.size))
                HStack {
                    Text(waiting ? "Связь прервалась, пробую снова. Скачано \(sizeText(done)) из \(sizeText(ModelLoader.size))"
                                 : "Скачано \(sizeText(done)) из \(sizeText(ModelLoader.size))").monospacedDigit()
                    Spacer()
                    Button("Остановить") { m.loader.stop() }.controlSize(.small)
                }
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Проверяю, что файл пришёл целым")
                }
            case .missing, .failed, .ready:
                if case .failed(let why) = m.model { Text(why).foregroundStyle(.orange) }
                Text("Чтобы превращать запись в текст, нужно один раз скачать модель распознавания речи, \(sizeText(ModelLoader.size)). Дальше она работает на этом Mac без интернета. Записывать можно уже сейчас.")
                Button(m.loader.savedBytes > 0 ? "Продолжить скачивание" : "Скачать модель") { m.loader.start() }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct ContentView: View {
    @ObservedObject var m: AppModel

    var recording: Bool { m.mode == .recording }

    var statusLine: String {
        switch m.mode {
        case .idle: return "Нажмите, чтобы начать запись"
        case .monitoring: return "Проверка звука - запись не идёт"
        case .recording: return m.paused ? "Пауза - сейчас не записывается" : "Идёт запись"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                TextField("Название встречи (необязательно)", text: $m.title)
                TextField("С кем встреча: имена через запятую", text: $m.participantsText)
                    .help("Если собеседник один, в тексте вместо «Собеседник» будет его имя")
            }
            .textFieldStyle(.roundedBorder)
            .disabled(recording)

            Picker("Микрофон", selection: $m.micUID) {
                Text(m.defaultMicName.isEmpty ? "Как в системе" : "Как в системе (\(m.defaultMicName))").tag("")
                ForEach(m.mics) { Text($0.name).tag($0.uid) }
            }
            .disabled(recording)

            HStack(spacing: 18) {
                RecordButton(recording: recording) { m.toggleRecord() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(timeString(recording ? m.elapsed : 0))
                        .font(.system(size: 32, weight: .light).monospacedDigit())
                        .foregroundStyle(recording && !m.paused ? Color.primary : Color.secondary)
                    Text(statusLine).font(.callout).foregroundStyle(m.paused ? Color.orange : Color.secondary)
                }
                Spacer()
                if recording {
                    VStack(alignment: .trailing, spacing: 6) {
                        Button { m.addMark() } label: { Label("Отметить", systemImage: "star.fill") }
                            .disabled(m.paused)
                            .help("Отметить важный момент (⌃⌥M работает и из окна звонка)")
                        Button(m.paused ? "Продолжить" : "Пауза") { m.togglePause() }
                            .help("Пауза - кусок разговора не попадёт в запись")
                    }
                }
            }

            if recording && (m.markFlash != nil || !m.marks.isEmpty) {
                Text(m.markFlash.map { "★ Отмечено \(timeString($0)) · всего отметок: \(m.marks.count)" } ?? "★ Отметок: \(m.marks.count) · ⌃⌥M - отметить")
                    .font(.caption)
                    .foregroundStyle(m.markFlash != nil ? Color.orange : Color.secondary)
            }

            VStack(spacing: 10) {
                LevelBar(title: m.mode == .idle ? "Я - микрофон" : "Я - \(m.activeMicName)", level: m.micLevel, active: m.mode != .idle)
                LevelBar(title: "Собеседники - звук компьютера", level: m.sysLevel, active: m.mode != .idle)
            }

            if m.mode != .idle && m.sysQuiet {
                Text("Звук компьютера пока тихий. Если в звонке говорят, а нижняя полоска стоит - разрешите «Запись встреч» в Настройках → Конфиденциальность → Запись экрана и системного звука.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Button("Открыть настройки") { openSettings("Privacy_ScreenCapture") }.controlSize(.small)
            }

            HStack(alignment: .top) {
                if !recording {
                    Button(m.mode == .monitoring ? "Закончить проверку" : "Проверить звук") { m.toggleMonitor() }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Расшифровать после записи", isOn: $m.autoTranscribe)
                        .disabled(!m.canTranscribe)
                        .help("Текст появится в папке «Запись встреч» → «Тексты»")
                    if m.canSummarize {
                        Toggle("Сразу сделать итоги в Claude", isOn: $m.autoSummary)
                            .disabled(!m.canTranscribe || !m.autoTranscribe)
                            .help("Решения, задачи и открытые вопросы. Текст встречи уйдёт в Claude")
                    }
                }
            }

            if !m.canTranscribe { ModelCard(m: m) }

            if m.canTranscribe && m.summaryNeedsLogin && m.claudePath != nil {
                HStack(alignment: .top) {
                    Text("На этом Mac есть Claude Code. Войдите в него один раз, и программа сможет сама писать итоги встреч.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Войти") { m.openClaudeLogin() }.controlSize(.small)
                }
            }

            if let n = m.notice {
                HStack(alignment: .top) {
                    Text(n.text).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let pane = n.settingsPane {
                        Button("Настройки") { openSettings(pane) }.controlSize(.small)
                    }
                    Button { m.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).controlSize(.small)
                }
            }

            if !m.jobs.isEmpty {
                Divider()
                Text("Последние встречи").font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(m.jobs) { JobRow(job: $0, m: m) }
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

func openSettings(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
}

// MARK: - Приложение

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let model = AppModel()
    var window: NSWindow!
    var statusItem: NSStatusItem?
    var statusTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let host = NSHostingController(rootView: ContentView(m: model))
        host.sizingOptions = [.preferredContentSize]
        window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.title = "Запись встреч"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("main")
        if !window.setFrameUsingName("main") { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.launch()

        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateStatusItem() }
        RunLoop.main.add(t, forMode: .common)
        statusTimer = t

        if defaults.string(forKey: "myName") == nil && !isTestRun {
            DispatchQueue.main.async { self.askName(first: true) }
        }

        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest"), i + 1 < args.count {
            let seconds = i + 2 < args.count ? Double(args[i + 2]) ?? 6 : 6
            model.selfTest(out: URL(fileURLWithPath: args[i + 1]), seconds: seconds)
        } else if let i = args.firstIndex(of: "--selftest-pipeline") {
            let seconds = i + 1 < args.count ? Double(args[i + 1]) ?? 15 : 15
            // ждём проверку входа в Claude Code, потом записываем
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.model.selfTestPipeline(seconds: seconds) }
        }
    }

    // Значок в строке меню, пока идёт запись: время, отметка, пауза, стоп - не выходя из окна звонка.
    private func updateStatusItem() {
        guard model.mode == .recording else {
            if let s = statusItem {
                NSStatusBar.system.removeStatusItem(s)
                statusItem = nil
            }
            return
        }
        if statusItem == nil {
            let s = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            s.menu = menu
            statusItem = s
        }
        let flash = model.markFlash != nil && !model.paused
        let symbol = flash ? "★" : (model.paused ? "❚❚" : "●")
        let color: NSColor = flash ? .systemOrange : (model.paused ? .secondaryLabelColor : .systemRed)
        let text = NSMutableAttributedString(string: symbol + " ", attributes: [.foregroundColor: color])
        text.append(NSAttributedString(string: timeString(model.elapsed),
                                       attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]))
        statusItem?.button?.attributedTitle = text
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        add("Отметить важное (⌃⌥M)", #selector(addMark), enabled: !model.paused)
        add(model.paused ? "Продолжить запись" : "Пауза", #selector(togglePause))
        add("Остановить и сохранить", #selector(toggleRecord))
        menu.addItem(.separator())
        add("Показать окно", #selector(showWindow))
    }

    private func buildMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String, _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        submenu("Запись встреч", [
            item("О программе", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Скрыть", #selector(NSApplication.hide(_:)), "h"),
            item("Выйти", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Правка", [
            item("Отменить", Selector(("undo:")), "z"),
            item("Повторить", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Вырезать", #selector(NSText.cut(_:)), "x"),
            item("Копировать", #selector(NSText.copy(_:)), "c"),
            item("Вставить", #selector(NSText.paste(_:)), "v"),
            item("Выделить всё", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("Запись", [
            item("Начать или остановить", #selector(toggleRecord), "r", target: self),
            item("Пауза или продолжить", #selector(togglePause), "p", target: self),
            item("Отметить важное (⌃⌥M)", #selector(addMark), "", target: self),
            item("Проверить звук", #selector(toggleMonitor), "t", target: self),
            .separator(),
            item("Открыть папку с записями и текстами", #selector(openFolder), "o", target: self),
        ])
        let languageMenu = NSMenuItem(title: "Язык разговора", action: nil, keyEquivalent: "")
        languageMenu.submenu = NSMenu()
        for (i, l) in languages.enumerated() {
            let choice = item(l.0, #selector(chooseLanguage), "", target: self)
            choice.tag = i
            languageMenu.submenu?.addItem(choice)
        }
        submenu("Настройки", [
            item("Моё имя в тексте…", #selector(changeName), "", target: self),
            languageMenu,
            item("Изменить задание для итогов", #selector(openTask), "", target: self),
        ])
        submenu("Окно", [
            item("Свернуть", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Закрыть", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Справка", [
            item("Описание и новые версии", #selector(openPage), "", target: self),
            item("Журнал работы", #selector(openLog), "", target: self),
        ])
        NSApp.mainMenu = main
    }

    @objc func toggleRecord() { model.toggleRecord() }
    @objc func togglePause() { model.togglePause() }
    @objc func addMark() { model.addMark() }
    @objc func toggleMonitor() { model.toggleMonitor() }
    @objc func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func openFolder() {
        prepareFolders()
        NSWorkspace.shared.open(dataDir)
    }
    @objc func openTask() {
        prepareFolders()
        NSWorkspace.shared.open(taskURL)
    }
    @objc func openLog() { NSWorkspace.shared.open(logURL) }
    @objc func openPage() { NSWorkspace.shared.open(pageURL) }
    @objc func chooseLanguage(_ sender: NSMenuItem) { defaults.set(languages[sender.tag].1, forKey: "language") }
    @objc func changeName() { askName(first: false) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(chooseLanguage) { item.state = languages[item.tag].1 == language ? .on : .off }
        return true
    }

    private func askName(first: Bool) {
        let a = NSAlert()
        a.messageText = "Как вас подписывать в тексте?"
        a.informativeText = first ? "Ваши слова программа берёт из микрофона, слова собеседника - из звука звонка.\n\nПредупреждайте собеседника, что записываете разговор." : "Имя появится в новых расшифровках."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        field.stringValue = micLabel
        a.accessoryView = field
        a.addButton(withTitle: first ? "Начать" : "Сохранить")
        if !first { a.addButton(withTitle: "Отмена") }
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        // Двоеточие отделяет имя от слов, поэтому в самом имени его быть не должно.
        let name = field.stringValue.replacingOccurrences(of: ":", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(name.isEmpty ? "Я" : String(name.prefix(40)), forKey: "myName")
    }

    // Пока идёт запись, крестик только прячет окно: запись не должна оборваться случайно.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.mode == .monitoring { model.toggleMonitor() } // крестик заканчивает проверку звука
        if model.isBusy {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.mode == .recording {
            window.makeKeyAndOrderFront(nil)
            let a = NSAlert()
            a.messageText = "Идёт запись встречи"
            a.informativeText = "Остановить запись и сохранить файл перед выходом?"
            a.addButton(withTitle: "Сохранить и выйти")
            a.addButton(withTitle: "Отмена")
            guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            model.stopRecording(transcribe: false) // процесс всё равно оборвётся вместе с программой
        }
        if model.mode == .monitoring { model.toggleMonitor() }
        if model.isWorking && !isTestRun {
            let a = NSAlert()
            a.messageText = "Работа над текстом ещё идёт"
            a.informativeText = "Если выйти, она прервётся. Запись останется, расшифровать её можно будет позже."
            a.addButton(withTitle: "Выйти")
            a.addButton(withTitle: "Отмена")
            guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        model.cancelWork()
        model.quitting = true
        if model.isSaving {
            model.waitUntilSaved { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        return .terminateNow
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

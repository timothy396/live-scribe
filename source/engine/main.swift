// livescribe: on-device live transcription with speaker separation, from the Mac microphone.
//
// Usage: livescribe <auto|en-US|zh-HK> [--standby] [--call] [--check]
// Prints one JSON line per event to stdout:
//   {"type":"status"|"error","text":...}
//   {"type":"level","v":0..1}                       ~12 a second, for the waveform
//   {"type":"partial","src":"room"|"call","text":...}   words being spoken right now
//   {"type":"final","src":...,"text":...,"speaker":N,"t":epochSeconds}   a finished line; speaker 0-9 room, 10-19 call, -1 unknown
//   {"type":"speakers","n":N}                       how many distinct voices so far
//   {"type":"spk","active":N,"talk":{"0":sec,...}}  who is speaking now (-1 none) and talk time, ~4 a second
//   {"type":"voiceprint","speaker":N,"file":path}      a voiceprint of speaker N was taken (saved if the user names them)
//   {"type":"voice","speaker":N,"name":...,"score":x}   speaker N sounds like a voice named in an earlier meeting
//   {"type":"wake","text":...}                      (--standby only) heard "Claude"; then exits
//
// Words come from Apple's on-device speech recogniser; speakers from FluidAudio's
// LS-EEND streaming diarizer (up to 10 voices). Each word is given to whoever the
// diarizer heard speaking at that moment, and runs of words by one speaker become one line.
import AVFoundation
import CoreAudio
import FluidAudio
import Foundation
import Speech

setvbuf(stdout, nil, _IOLBF, 0)
let outLock = NSLock()
var lastWords = Date()          // when somebody last said something
func emitObj(_ obj: [String: Any]) {
  if obj["type"] as? String == "final" { lastWords = Date() }
  guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
  outLock.lock(); print(s); outLock.unlock()
}
func emit(_ type: String, _ text: String) {
  emitObj(["type": type, "text": text, "t": Date().timeIntervalSince1970])
}

let args = CommandLine.arguments
let localeID = args.count > 1 && !args[1].hasPrefix("--") ? args[1] : "auto"
let standby = args.contains("--standby")
// Old copies of the Live Scribe widget (in sessions opened before 28 Nov) start an untagged
// listener and stop recordings by killing every Live Scribe process. Refuse them, so they
// cannot interrupt a recording made by the current version.
if standby && !args.contains("--tag") {
  FileHandle.standardOutput.write("{\"type\":\"error\",\"text\":\"This session runs an old Live Scribe. Restart the Claude app to update it.\"}\n".data(using: .utf8)!)
  exit(9)
}
let withCall = args.contains("--call")
func argValue(_ name: String) -> String? {
  guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
  return args[i + 1]
}
let autostopMin = Double(argValue("--autostop") ?? "20") ?? 20   // stop after this many minutes without a word (0: never)
let audioBase = argValue("--audio")   // where to keep the recording: <base>-room.wav, <base>-call.wav   // also capture what the Mac plays (Zoom, Lark...)
if args.contains("--check") {
  emit("status", "speech auth=\(SFSpeechRecognizer.authorizationStatus().rawValue) mic=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) onDevice=\(SFSpeechRecognizer(locale: Locale(identifier: localeID))?.supportsOnDeviceRecognition ?? false)")
  exit(0)
}

/// Who spoke when, in seconds since recording started.
final class SpeakerTrack {
  let offset: Int
  let src: String
  init(offset: Int, src: String) { self.offset = offset; self.src = src }
  private let q = DispatchQueue(label: "speakers")
  private var finalized: [(Int, Double, Double)] = []
  private var tentative: [(Int, Double, Double)] = []
  private var seen = Set<Int>()
  private var talk: [Int: Double] = [:]
  private var lastSpk = Date.distantPast

  func update(finalized f: [DiarizerSegment], tentative t: [DiarizerSegment]) {
    q.sync {
      finalized += f.map { ($0.speakerIndex, Double($0.startTime), Double($0.endTime)) }
      if finalized.count > 4000 { finalized.removeFirst(finalized.count - 4000) }
      tentative = t.map { ($0.speakerIndex, Double($0.startTime), Double($0.endTime)) }
      let before = seen.count
      for s in f { seen.insert(s.speakerIndex); talk[s.speakerIndex, default: 0] += Double(s.endTime - s.startTime) }
      if seen.count != before { emitObj(["type": "speakers", "n": seen.count, "src": src]) }
      // who is speaking now, and talk time so far, ~4 a second
      if Date().timeIntervalSince(lastSpk) >= 0.25 {
        lastSpk = Date()
        let a = tentative.max(by: { $0.2 < $1.2 })?.0
        var totals: [String: Double] = [:]
        for (k, v) in talk { totals[String(k + offset)] = (v * 10).rounded() / 10 }
        emitObj(["type": "spk", "src": src, "active": a.map { $0 + offset } ?? -1, "talk": totals])
      }
    }
  }

  /// The speaker with the most talk inside [a, b] and how much, or (-1, 0).
  func speakerWithTalk(from a: Double, to b: Double) -> (Int, Double) {
    q.sync {
      var talk: [Int: Double] = [:]
      for (s, x, y) in finalized + tentative {
        let o = min(b, y) - max(a, x)
        if o > 0 { talk[s, default: 0] += o }
      }
      guard let best = talk.max(by: { $0.value < $1.value }) else { return (-1, 0) }
      return (best.key + offset, best.value)
    }
  }

  /// The speaker with the most talk inside [a, b], or -1.
  func speaker(from a: Double, to b: Double) -> Int {
    q.sync {
      var talk: [Int: Double] = [:]
      for (s, x, y) in finalized + tentative {
        let o = min(b, y) - max(a, x)
        if o > 0 { talk[s, default: 0] += o }
      }
      if let best = talk.max(by: { $0.value < $1.value }) { return best.key + offset }
      // nothing overlaps (very short word): take the nearest segment within 0.6 s
      var nearest = (-1, 0.6)
      for (s, x, y) in finalized + tentative {
        let d = min(abs(a - y), abs(x - b))
        if d < nearest.1 { nearest = (s, d) }
      }
      return nearest.0 < 0 ? -1 : nearest.0 + offset
    }
  }
}

/// Captures everything the Mac plays (calls, videos) with a Core Audio process tap
/// (macOS 14.2+; needs "System Audio Recording" permission), as 16 kHz mono samples.
final class SystemAudio {
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private var aggID = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private var converter: AVAudioConverter?
  var onSamples: (([Float]) -> Void)?
  var deviceName = ""
  var isBuiltInSpeaker = false
  private let out16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

  func start() throws {
    let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    desc.uuid = UUID()
    desc.muteBehavior = .unmuted
    desc.isPrivate = true
    var err = AudioHardwareCreateProcessTap(desc, &tapID)
    guard err == noErr else { throw NSError(domain: "tap", code: Int(err)) }

    // the tap's stream format
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
    guard err == noErr, let fmt = AVAudioFormat(streamDescription: &asbd) else { throw NSError(domain: "tapformat", code: Int(err)) }
    converter = AVAudioConverter(from: fmt, to: out16k)

    // the system output device, to anchor the aggregate device's clock
    var outID = AudioObjectID(kAudioObjectUnknown)
    size = UInt32(MemoryLayout<AudioObjectID>.size)
    addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &outID)
    var uid: CFString = "" as CFString
    size = UInt32(MemoryLayout<CFString>.size)
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    withUnsafeMutablePointer(to: &uid) { p in _ = AudioObjectGetPropertyData(outID, &addr, 0, nil, &size, p) }
    let outUID = uid as String
    var nm: CFString = "" as CFString
    size = UInt32(MemoryLayout<CFString>.size)
    addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    withUnsafeMutablePointer(to: &nm) { p in _ = AudioObjectGetPropertyData(outID, &addr, 0, nil, &size, p) }
    deviceName = nm as String
    var transport: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(outID, &addr, 0, nil, &size, &transport)
    // built-in output (the Mac's own speakers, not Bluetooth or USB headphones)
    var source: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    let hasSource = AudioObjectGetPropertyData(outID, &addr, 0, nil, &size, &source) == noErr
    let headphones = hasSource && source == 0x6864706E  // 'hdpn'
    isBuiltInSpeaker = transport == kAudioDeviceTransportTypeBuiltIn && !headphones

    let agg: [String: Any] = [
      kAudioAggregateDeviceNameKey: "LiveScribe call audio",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceMainSubDeviceKey: outUID,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceIsStackedKey: false,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
      kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
    ]
    err = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID)
    guard err == noErr else { throw NSError(domain: "aggregate", code: Int(err)) }

    let q = DispatchQueue(label: "systemaudio")
    err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, q) { [weak self] _, inData, _, _, _ in
      guard let self, let conv = self.converter,
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: inData, deallocator: nil) else { return }
      let cap = AVAudioFrameCount(Double(buf.frameLength) * 16_000 / fmt.sampleRate) + 64
      guard let out = AVAudioPCMBuffer(pcmFormat: self.out16k, frameCapacity: cap) else { return }
      var fed = false
      _ = conv.convert(to: out, error: nil) { _, st in
        if fed { st.pointee = .noDataNow; return nil }
        fed = true; st.pointee = .haveData; return buf
      }
      guard let ch = out.floatChannelData?[0] else { return }
      self.onSamples?(Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength))))
    }
    guard err == noErr, let pid = procID else { throw NSError(domain: "ioproc", code: Int(err)) }
    err = AudioDeviceStart(aggID, pid)
    guard err == noErr else { throw NSError(domain: "start", code: Int(err)) }
  }

  func stop() {
    if let pid = procID { AudioDeviceStop(aggID, pid); AudioDeviceDestroyIOProcID(aggID, pid) }
    if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
    if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
  }
}

/// Voice memory: voiceprints (256-number speaker embeddings) saved by name, matched in later meetings.
/// A match needs a clear similarity AND a margin over the runner-up, so a guest is not given a known name.
final class VoiceBank {
  static let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/tools/livescribe/voices")
  static let sessionDir = dir.appendingPathComponent("session")
  let manager = DiarizerManager()
  var profiles: [(name: String, emb: [Float])] = []
  var ready = false
  // measured on real meetings: the same person 0.88-0.93 across days, different people up to 0.63
  let minScore: Float = 0.75
  let minMargin: Float = 0.08

  func load(clearSession: Bool = true) async {
    try? FileManager.default.createDirectory(at: VoiceBank.sessionDir, withIntermediateDirectories: true)
    // a fresh live session clears the previous session's voiceprints; the final pass keeps them
    if clearSession { for f in (try? FileManager.default.contentsOfDirectory(at: VoiceBank.sessionDir, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) } }
    for f in (try? FileManager.default.contentsOfDirectory(at: VoiceBank.dir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
      if let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
         let n = j["name"] as? String, let e = j["embedding"] as? [Double], e.count == 256 {
        profiles.append((n, e.map { Float($0) }))
      }
    }
    do {
      let models = try await DiarizerModels.downloadIfNeeded()
      manager.initialize(models: models)
      ready = true
      emitObj(["type": "status", "text": "voice memory ready (\(profiles.count) known voices)"])
    } catch {
      emitObj(["type": "status", "text": "voice memory unavailable: \(error.localizedDescription)"])
    }
  }

  static func cosine(_ a: [Float], _ b: [Float]) -> Float {
    var d: Float = 0, na: Float = 0, nb: Float = 0
    for i in 0..<min(a.count, b.count) { d += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
    return d / max(1e-6, sqrt(na) * sqrt(nb))
  }

  /// The saved name this voiceprint matches, if clearly better than the runner-up.
  func match(_ emb: [Float]) -> String? {
    let scored = profiles.map { ($0.name, VoiceBank.cosine(emb, $0.emb)) }.sorted { $0.1 > $1.1 }
    guard let best = scored.first else { return nil }
    let second = scored.count > 1 ? scored[1].1 : -1
    return best.1 >= minScore && best.1 - second >= minMargin ? best.0 : nil
  }

  /// Voiceprint a speaker's audio, save it for this session, and look for a known voice.
  func identify(global: Int, audio: [Float]) {
    guard ready, let emb = try? manager.extractSpeakerEmbedding(from: audio) else { return }
    let file = VoiceBank.sessionDir.appendingPathComponent("\(global).json")
    if let d = try? JSONSerialization.data(withJSONObject: ["embedding": emb.map { Double($0) }]) { try? d.write(to: file) }
    emitObj(["type": "voiceprint", "speaker": global, "file": file.path])
    let scored = profiles.map { ($0.name, VoiceBank.cosine(emb, $0.emb)) }.sorted { $0.1 > $1.1 }
    guard let best = scored.first else { return }
    let second = scored.count > 1 ? scored[1].1 : -1
    if best.1 >= minScore && best.1 - second >= minMargin {
      emitObj(["type": "voice", "speaker": global, "name": best.0, "score": Double(best.1)])
    }
  }
}
let voiceBank = VoiceBank()

/// One audio source (the room microphone, or the call) with its own speech
/// recognition and its own speaker separation. Speaker numbers are offset per source.
final class Channel {
  let src: String
  let recognizer: SFSpeechRecognizer
  let track: SpeakerTrack
  var otherTracks: [SpeakerTrack] = []   // speaker lookup also checks these (the call's voices)
  var recognize = true                    // false: speaker separation only
  var request: SFSpeechAudioBufferRecognitionRequest?
  var task: SFSpeechRecognitionTask?
  var lastPartial = ""
  var lastTranscription: SFTranscription?
  var closeTimer: DispatchWorkItem?
  let diarQ: DispatchQueue
  var diarizer: LSEENDDiarizer?
  var samplesSeen = 0
  var taskStartSec: Double = 0
  var recent: [Float] = []           // last ~60 s of this source's audio (diarizer clock)
  var recentStart = 0                // sample index of recent[0]
  var speakerAudio: [Int: [Float]] = [:]
  var printed: Set<Int> = []
  let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

  init?(src: String, offset: Int, locale: String) {
    guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return nil }
    self.src = src
    recognizer = r
    track = SpeakerTrack(offset: offset, src: src)
    diarQ = DispatchQueue(label: "diarizer-\(src)")
  }

  /// 16 kHz mono samples in.
  func feed(_ samples: [Float], words: [Float]? = nil) {
    if recognize, let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) {
      b.frameLength = AVAudioFrameCount(samples.count)
      let w = words ?? samples
      b.frameLength = AVAudioFrameCount(min(w.count, samples.count))
      w.withUnsafeBufferPointer { p in b.floatChannelData![0].update(from: p.baseAddress!, count: Int(b.frameLength)) }
      request?.append(b)
    }
    diarQ.async {
      self.samplesSeen += samples.count
      self.recent += samples
      if self.recent.count > 16_000 * 60 { let k = self.recent.count - 16_000 * 60; self.recent.removeFirst(k); self.recentStart += k }
      guard let d = self.diarizer else { return }
      do {
        try d.addAudio(samples, sourceSampleRate: 16_000)
        if let u = try d.process() {
          self.track.update(finalized: u.finalizedSegments, tentative: u.tentativeSegments)
          self.collectVoices(u.finalizedSegments)
        }
      } catch { /* keep transcribing without speakers */ }
    }
  }

  func nowSec() -> Double { diarQ.sync { Double(samplesSeen) / 16_000 } }

  /// Gather clean audio per speaker; after ~6 s, voiceprint it once (again at ~15 s for a steadier print).
  func collectVoices(_ segs: [DiarizerSegment]) {
    for g in segs where g.duration >= 0.8 {
      let a = Int(Double(g.startTime) * 16_000) - recentStart
      let b = Int(Double(g.endTime) * 16_000) - recentStart
      guard a >= 0, b <= recent.count, b > a else { continue }
      var buf = speakerAudio[g.speakerIndex] ?? []
      if buf.count >= 16_000 * 15 { continue }
      buf += recent[a..<b]
      speakerAudio[g.speakerIndex] = buf
      let global = g.speakerIndex + track.offset
      if (buf.count >= 16_000 * 6 && !printed.contains(global)) || (buf.count >= 16_000 * 15 && !printed.contains(global + 1000)) {
        printed.insert(buf.count >= 16_000 * 15 ? global + 1000 : global)
        printed.insert(global)
        let clip = buf
        DispatchQueue.global(qos: .utility).async { voiceBank.identify(global: global, audio: clip) }
      }
    }
  }

  /// Whoever was speaking then, in the room or on the call (both clocks start together).
  func bestSpeaker(from a: Double, to b: Double) -> Int {
    var best = (-1, 0.0)
    for t in [track] + otherTracks {
      let (s, talk) = t.speakerWithTalk(from: a, to: b)
      if s >= 0 && talk > best.1 { best = (s, talk) }
    }
    return best.0 >= 0 ? best.0 : track.speaker(from: a, to: b)
  }

  // Recognition tasks end after ~1 minute or on long silence; roll to a new one.
  func newTask() {
    task?.cancel()
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    req.addsPunctuation = true
    req.contextualStrings = ["Claude", "Hey Claude", "OK Claude"]
    request = req
    lastPartial = ""
    lastTranscription = nil
    taskStartSec = nowSec()
    task = recognizer.recognitionTask(with: req) { [weak self] result, error in
      guard let self else { return }
      if let result {
        let text = result.bestTranscription.formattedString
        if result.isFinal {
          if !text.isEmpty { self.emitLines(result.bestTranscription) }
          self.lastTranscription = nil
          self.lastPartial = ""
          DispatchQueue.main.async { self.newTask() }
          return
        }
        // The recogniser sometimes starts over after a pause without marking the earlier text final:
        // when the new text no longer continues the old, the old text is a finished line.
        if let prev = self.lastTranscription, !self.lastPartial.isEmpty {
          let head = String(self.lastPartial.prefix(12)).lowercased()
          if !text.lowercased().hasPrefix(head) { self.emitLines(prev) }
        }
        self.lastTranscription = result.bestTranscription
        if text != self.lastPartial { self.lastPartial = text; emitObj(["type": "partial", "src": self.src, "text": text]) }
        // after a 1.5 s pause, close this utterance so it lands as a finished line
        DispatchQueue.main.async {
          self.closeTimer?.cancel()
          let w = DispatchWorkItem { self.request?.endAudio() }
          self.closeTimer = w
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
        }
      } else if error != nil {
        if !self.lastPartial.isEmpty { emitObj(["type": "final", "src": self.src, "text": self.lastPartial, "speaker": -1, "t": Date().timeIntervalSince1970]) }
        self.lastPartial = ""
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.newTask() }
      }
    }
  }

  /// Split a finished utterance into runs of words by one speaker; one line per run.
  func emitLines(_ tr: SFTranscription) {
    let base = taskStartSec
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {  // let the diarizer's look-ahead settle
      var runs: [(Int, [String])] = []
      for seg in tr.segments {
        let a = base + seg.timestamp
        let spk = self.bestSpeaker(from: a, to: a + max(seg.duration, 0.05))
        if let last = runs.last, last.0 == spk || spk == -1 {
          runs[runs.count - 1].1.append(seg.substring)
        } else {
          runs.append((spk, [seg.substring]))
        }
      }
      if runs.isEmpty { runs = [(-1, [tr.formattedString])] }
      let cjk = self.recognizer.locale.identifier.hasPrefix("zh")
      for (spk, words) in runs {
        emitObj(["type": "final", "src": self.src, "text": cjk ? words.joined() : words.joined(separator: " "), "speaker": spk, "t": Date().timeIntervalSince1970])
      }
    }
  }
}

/// Automatic language: SenseVoice (on-device; Cantonese, Mandarin, English, Japanese, Korean,
/// with switching inside a sentence). Audio is cut into utterances at pauses, at ~14 s, and when
/// the speaker changes; each is transcribed with its language. The utterance in progress is
/// re-transcribed every ~1.2 s for live words.
struct Heard { let text: String; let language: String? }

/// Quiet voices. A meeting room hums (air conditioning, mostly under 100 Hz) and people sit at different
/// distances, so on this kind of recording speech sits near -40 dBFS, close to the room noise.
enum Quiet {
  /// Second-order high-pass at 100 Hz, for sound arriving in pieces: keeps its state between calls.
  struct HighPass {
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    static let c: (Float, Float, Float, Float, Float) = {
      let w = 2 * Double.pi * 100 / 16_000, al = sin(w) / (2 * 0.70710678), k = cos(w), a0 = 1 + al
      return (Float((1 + k) / 2 / a0), Float(-(1 + k) / a0), Float((1 + k) / 2 / a0), Float(-2 * k / a0), Float((1 - al) / a0))
    }()
    mutating func run(_ x: [Float]) -> [Float] {
      let (b0, b1, b2, a1, a2) = HighPass.c
      var out = x
      for i in x.indices {
        let y = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x[i]; y2 = y1; y1 = y; out[i] = y
      }
      return out
    }
  }
  /// The whole recording with the hum taken off and each moment's speech brought to about -20 dBFS.
  /// Bare room noise is never lifted to the level of speech.
  static func even(_ raw: [Float]) -> [Float] {
    var hp = HighPass()
    var x = hp.run(raw)
    let n = x.count / 320
    guard n > 50 else { return x }
    var r = [Float](repeating: 0, count: n)
    for i in 0..<n { var s: Float = 0; for k in (i * 320)..<((i + 1) * 320) { s += x[k] * x[k] }; r[i] = sqrt(s / 320 + 1e-12) }
    let floor = max(1e-5, r.sorted()[n / 10]) * 2.2
    let half = 30                                              // 0.6 s each side
    var g = [Float](repeating: 0, count: n)
    for i in 0..<n {
      let w = r[max(0, i - half)...min(n - 1, i + half)].sorted()
      g[i] = log(min(30, 0.1 / max(floor, w[Int(Double(w.count - 1) * 0.85)])))
    }
    var sum = [Float](repeating: 0, count: n + 1)
    for i in 0..<n { sum[i + 1] = sum[i] + g[i] }
    let m = (0..<n).map { i -> Float in let a = max(0, i - 12), b = min(n, i + 13); return exp((sum[b] - sum[a]) / Float(b - a)) }
    for i in x.indices {
      let p = max(0, min(Float(n - 1), (Float(i) - 160) / 320)), k = Int(p), f = p - Float(k)
      let y = x[i] * (m[k] * (1 - f) + m[min(n - 1, k + 1)] * f)
      x[i] = abs(y) <= 0.8 ? y : (y > 0 ? 1 : -1) * (0.8 + 0.2 * tanh((abs(y) - 0.8) / 0.2))
    }
    return x
  }
  static func save(_ x: [Float], _ path: String) -> Bool {
    let set: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    guard let f = try? AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: set, commonFormat: .pcmFormatFloat32, interleaved: false) else { return false }
    var i = 0
    while i < x.count {
      let n = min(960_000, x.count - i)
      guard let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)) else { return false }
      b.frameLength = AVAudioFrameCount(n)
      x.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
      do { try f.write(from: b) } catch { return false }
      i += n
    }
    return true
  }
}

/// Speech to words, with the two fixes real meetings needed: quiet speech is brought up to a normal
/// level, and languages nobody here speaks (Japanese, Korean) are heard again as Cantonese.
final class Ear: @unchecked Sendable {
  let auto: SenseVoiceManager
  let yue: SenseVoiceManager
  init(_ m: SenseVoiceModels) {
    // text-norm 14 = "withitn": punctuation, capitals and numbers (15, the default, has none)
    auto = SenseVoiceManager(models: m, language: SenseVoiceConfig.defaultLanguage, textNorm: 14)
    yue = SenseVoiceManager(models: m, language: 7, textNorm: 14)
  }
  static let allowed: Set<String> = ["yue", "zh", "en", "zh/en", "nospeech", ""]

  /// Bring speech to about -20 dBFS (never more than 20x, never clipped).
  static func leveled(_ x: [Float]) -> [Float] {
    guard x.count > 1_600 else { return x }
    var frames: [Float] = []
    var i = 0
    while i + 320 <= x.count { var s: Float = 0; for k in i..<(i + 320) { s += x[k] * x[k] }; frames.append(sqrt(s / 320)); i += 320 }
    frames.sort()
    let loud = frames[Int(Double(frames.count - 1) * 0.85)]   // the level of the speech, not of the pauses
    guard loud > 0.0005 else { return x }
    let gain = min(20, 0.1 / loud)
    if gain < 1.3 { return x }
    return x.map { v in let y = v * gain; return abs(y) <= 0.8 ? y : (y > 0 ? 1 : -1) * (0.8 + 0.2 * tanh((abs(y) - 0.8) / 0.2)) }
  }

  /// Run the model and wait for it. Only ever called from work queues, never from the microphone's thread.
  static func wait(_ m: SenseVoiceManager, _ x: [Float]) -> SenseVoiceTranscription? {
    final class Box: @unchecked Sendable { var r: SenseVoiceTranscription? }
    let box = Box(), done = DispatchSemaphore(value: 0)
    Task.detached { box.r = try? await m.transcribeDetailed(audio: x); done.signal() }
    done.wait()
    return box.r
  }

  func hear(_ clip: [Float], level: Bool = true, restrict: Bool = true) -> Heard? {
    let x = level ? Ear.leveled(clip) : clip
    guard let r = Ear.wait(auto, x) else { return nil }
    if restrict && !Ear.allowed.contains(r.language ?? "") {
      guard let y = Ear.wait(yue, x) else { return nil }
      return Heard(text: y.text, language: "yue")
    }
    return Heard(text: r.text, language: r.language)
  }
}

final class AutoTranscriber {
  var model: Ear?
  let q = DispatchQueue(label: "sensevoice")
  var buf: [Float] = []
  var bufStart = 0            // sample index (room clock) where the utterance began
  var seen = 0                // samples fed so far
  var speechMs = 0.0
  var silenceMs = 0.0
  var noise: Float = 0.002
  var hum = Quiet.HighPass()
  var lastPartialAt = 0
  var preroll: [Float] = []   // the last 0.5 s before speech starts, so first syllables are kept
  var busy = false
  var speakerAt: (Double, Double) -> Int = { _, _ in -1 }
  var dominant = -1
  var lastLang = ""
  var pending: [([Float], Int)] = []   // utterances heard before the model was ready
  let startEpoch = Date().timeIntervalSince1970   // so each line carries the time it was said

  func load() async {
    emit("status", "preparing automatic language")
    do {
      let m = Ear(try await SenseVoiceModels.downloadAndLoad(precision: .fp16))
      emit("status", "automatic language ready")
      let held = q.sync { () -> [([Float], Int)] in self.model = m; let p = pending; pending = []; return p }
      for (clip, start) in held { finish(clip, start: start) }
    } catch {
      emit("error", "Automatic language unavailable (\(error.localizedDescription)). Choose English or 粵語 instead.")
    }
  }

  static func traditional(_ t: String, _ lang: String?) -> String {
    guard lang == "zh" || lang == "yue" else { return t }
    let hant = t.applyingTransform(StringTransform(rawValue: "Hans-Hant"), reverse: false) ?? t
    // 系 vs 係: the converter keeps 系; Cantonese 係 ("is") and 關係 are far more common.
    // Keep 系 only in words where it is right (系統, 系列, 系數, 系譜, 體系, 派系, 星系, 河系, 科系, 學系, 文系, 院系).
    let chars = Array(hant)
    var out = ""
    for (i, c) in chars.enumerated() {
      if c == "系" {
        let next = i + 1 < chars.count ? chars[i + 1] : " "
        let prev = i > 0 ? chars[i - 1] : " "
        if "統列數譜".contains(next) || "體派星河科學文院".contains(prev) { out.append(c) } else { out.append("係") }
      } else {
        out.append(c)
      }
    }
    return out
  }

  /// 16 kHz mono samples of the mix (room + call).
  func feed(_ x: [Float]) {
    let n = x.count
    seen += n
    var s: Float = 0
    for v in hum.run(x) { s += v * v }
    let rms = sqrt(s / Float(max(1, n)))
    let ms = Double(n) / 16.0
    // judged without the room's hum, so quiet or distant speakers are caught
    let speaking = rms > max(0.002, noise * 2.5)
    if !speaking { noise = noise * 0.98 + rms * 0.02 }
    if buf.isEmpty && !speaking {                            // wait for speech, keeping a short pre-roll
      preroll += x
      if preroll.count > 8_000 { preroll.removeFirst(preroll.count - 8_000) }
      return
    }
    if buf.isEmpty {
      buf = preroll
      bufStart = seen - n - preroll.count
      preroll = []
      speechMs = 0; silenceMs = 0; dominant = -1
    }
    buf += x
    if speaking { speechMs += ms; silenceMs = 0 } else { silenceMs += ms }
    let sec = Double(buf.count) / 16_000
    // speaker change: the last 0.8 s belongs to someone else than the utterance so far
    var changed = false
    if sec > 1.6 {
      let end = Double(seen) / 16_000
      let recent = speakerAt(end - 0.8, end)
      let sofar = speakerAt(Double(bufStart) / 16_000, end - 0.8)
      if sofar >= 0 { dominant = sofar }
      changed = recent >= 0 && dominant >= 0 && recent != dominant
    }
    // a pause of 0.9 s ends an utterance (0.6 s chopped halting speech into fragments)
    if (silenceMs >= 900 && speechMs >= 200) || sec >= 14 || changed {
      let cut = changed ? max(0, buf.count - 12_800) : buf.count   // keep the new speaker's 0.8 s for the next utterance
      finish(Array(buf[0..<cut]), start: bufStart)
      let rest = Array(buf[cut...])
      buf = rest
      bufStart = seen - rest.count
      speechMs = rest.isEmpty ? 0 : 800
      silenceMs = 0
      if rest.isEmpty { dominant = -1 }
    } else if silenceMs >= 2000 && speechMs < 200 {
      buf = []                                               // noise, no speech
    } else if seen - lastPartialAt >= 19_200 && speechMs >= 300 && !busy {
      lastPartialAt = seen
      let clip = buf
      busy = true
      q.async {
        defer { self.busy = false }
        guard let m = self.model, let r = m.hear(clip) else { return }
        let t = AutoTranscriber.traditional(r.text, r.language).trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { emitObj(["type": "partial", "src": "auto", "text": t]) }
      }
    }
  }

  func finish(_ clip: [Float], start: Int) {
    guard clip.count >= 6_400 else { return }               // under 0.4 s: not speech
    // decide on the queue, so a clip can't slip in after the held ones were released
    let held = q.sync { () -> Bool in if self.model == nil { self.pending.append((clip, start)); return true }; return false }
    if held { return }
    let a = Double(start) / 16_000
    let b = a + Double(clip.count) / 16_000
    q.async {
      guard let m = self.model, let r = m.hear(clip) else { return }
      let lang = r.language ?? ""
      if lang == "nospeech" { return }
      let t = AutoTranscriber.traditional(r.text, r.language).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !t.isEmpty else { return }
      // drop noise: kana outside Japanese, or a scrap of one or two characters from a short clip
      if lang != "ja" && t.range(of: "[\\u3040-\\u30FF]", options: .regularExpression) != nil { return }
      let letters = t.filter { $0.isLetter }.count
      if letters <= 2 && clip.count < 16_000 * 2 { return }
      // a lone English word from a short sound ("The.", "Well.") is usually noise
      if lang == "en" && t.split(separator: " ").count <= 1 && clip.count < 16_000 * 3 / 2 { return }
      if lang != self.lastLang && !lang.isEmpty { self.lastLang = lang; emitObj(["type": "lang", "lang": lang]) }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {   // let speaker separation settle
        emitObj(["type": "final", "src": "auto", "text": t, "lang": lang, "speaker": self.speakerAt(a, b), "t": self.startEpoch + a])
      }
    }
  }
}

final class Scribe {
  let engine = AVAudioEngine()
  let room: Channel
  var call: Channel?
  var auto: AutoTranscriber?
  var systemAudio: SystemAudio?
  var roomWriter: TrackWriter?
  var callWriter: TrackWriter?
  var standbyRequest: SFSpeechAudioBufferRecognitionRequest?
  var lastPlayback = Date.distantPast   // when the Mac last played sound (standby ignores wakes near it)
  var playbackTap: SystemAudio?
  var standbyTask: SFSpeechRecognitionTask?
  let standbyRecognizer: SFSpeechRecognizer?
  var converter: AVAudioConverter?
  // The microphone callback must never wait: it copies the audio and hands it to this queue.
  // (It used to wait for the speech model at the end of every sentence, and lost audio meanwhile.)
  let workQ = DispatchQueue(label: "room-work", qos: .userInitiated)
  let micLock = NSLock()
  var lastMic = Date()                  // when the microphone last delivered audio
  var micStart: Double = 0              // host time of the first sample
  var micWritten = 0                    // samples kept so far (16 kHz), silence for gaps included
  var micLost = 0.0                     // seconds of silence put in for audio that never arrived
  var watchdog: DispatchSourceTimer?
  var restarting = false
  let mono16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  // levels for the waveform, shared by both sources
  let levelLock = NSLock()
  var peak: Float = 0
  var lastLevel = Date.distantPast
  // echo guard: on built-in speakers the room mic also hears the call; mute the room while the call talks
  var echoGuard = false
  var lastCallLoud = Date.distantPast
  let ringLock = NSLock()
  var ring: [Float] = []   // call audio waiting to be mixed into the one speech recogniser
  func takeCall(_ n: Int) -> [Float] {
    ringLock.lock(); defer { ringLock.unlock() }
    let k = min(n, ring.count)
    var out = Array(ring.prefix(k))
    ring.removeFirst(k)
    if k < n { out += [Float](repeating: 0, count: n - k) }
    return out
  }

  init?(locale: String) {
    guard let r = Channel(src: "room", offset: 0, locale: locale == "auto" ? "en-US" : locale) else { return nil }
    if locale == "auto" { r.recognize = false }
    room = r
    standbyRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  }

  func level(_ rms: Float) {
    levelLock.lock(); defer { levelLock.unlock() }
    peak = max(peak, rms)
    if Date().timeIntervalSince(lastLevel) >= 0.08 {
      lastLevel = Date()
      let db = 20 * log10(max(peak, 1e-6))
      emitObj(["type": "level", "v": Double(max(0, min(1, (db + 55) / 45)))])
      peak = 0
    }
  }

  static func rms(_ x: [Float]) -> Float {
    guard !x.isEmpty else { return 0 }
    var s: Float = 0
    for v in x { s += v * v }
    return sqrt(s / Float(x.count))
  }

  func startCall(locale: String) {
    let sys = SystemAudio()
    guard let ch = Channel(src: "call", offset: 10, locale: locale == "auto" ? "en-US" : locale) else {
      emit("status", "call audio unavailable: no recogniser for \(locale)")
      return
    }
    do {
      try sys.start()
    } catch {
      emit("status", "call audio unavailable (allow System Audio Recording for LiveScribe in System Settings > Privacy & Security): \(error.localizedDescription)")
      return
    }
    ch.recognize = false          // one recogniser per app: words come from the room channel's mix
    room.otherTracks = [ch.track]
    call = ch
    systemAudio = sys
    echoGuard = sys.isBuiltInSpeaker
    sys.onSamples = { [weak self] x in
      guard let self, let call = self.call else { return }
      let r = Scribe.rms(x)
      if r > 0.01 { self.lastCallLoud = Date() }
      self.level(r)
      self.callWriter?.write(x)
      call.feed(x)
      self.ringLock.lock()
      self.ring.append(contentsOf: x)
      if self.ring.count > 32_000 { self.ring.removeFirst(self.ring.count - 32_000) }
      self.ringLock.unlock()
    }
    emit("status", "call audio on (\(sys.deviceName))\(echoGuard ? "; room mic pauses while the call is talking, to avoid echo" : "")")
  }

  /// Put the microphone tap on the engine, with whatever device is current.
  func installMic() throws {
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw NSError(domain: "livescribe", code: 1, userInfo: [NSLocalizedDescriptionKey: "no microphone"])
    }
    let conv = AVAudioConverter(from: format, to: mono16k)
    converter = conv
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, when in
      guard let self else { return }
      if standby { self.standbyRequest?.append(buf); return }
      guard let conv else { return }
      let cap = AVAudioFrameCount(Double(buf.frameLength) * 16_000 / format.sampleRate) + 64
      guard let out = AVAudioPCMBuffer(pcmFormat: self.mono16k, frameCapacity: cap) else { return }
      var fed = false
      _ = conv.convert(to: out, error: nil) { _, st in
        if fed { st.pointee = .noDataNow; return nil }
        fed = true; st.pointee = .haveData; return buf
      }
      let n = Int(out.frameLength)
      guard n > 0, let ch = out.floatChannelData?[0] else { return }
      let x = Array(UnsafeBufferPointer(start: ch, count: n))
      let host = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : ProcessInfo.processInfo.systemUptime
      self.micLock.lock(); self.lastMic = Date(); self.micLock.unlock()
      self.workQ.async { self.roomAudio(x, host: host) }
    }
  }

  /// Room audio, in order, off the microphone's own thread. Missing audio is replaced by silence
  /// of the same length, so every time in the transcript stays right.
  func roomAudio(_ samples: [Float], host: Double) {
    if micStart == 0 { micStart = host }
    let gap = (host - micStart) - Double(micWritten) / 16_000
    if gap > 0.5 && gap < 6 * 3600 {
      var left = Int(gap * 16_000)
      micWritten += left
      micLost += gap
      emitObj(["type": "gap", "sec": (gap * 10).rounded() / 10, "lost": (micLost * 10).rounded() / 10])
      while left > 0 { let k = min(left, 16_000); room16k([Float](repeating: 0, count: k)); left -= k }
    }
    micWritten += samples.count
    room16k(samples)
  }

  func room16k(_ samples: [Float]) {
    var x = samples
    let n = x.count
    roomWriter?.write(x)                 // the recording keeps the room as heard, before any echo guard
    if echoGuard && Date().timeIntervalSince(lastCallLoud) < 0.35 { x = [Float](repeating: 0, count: n) }
    level(Scribe.rms(x))
    var mix = x
    if call != nil {
      let c = takeCall(n)
      for i in 0..<n { mix[i] = max(-1, min(1, x[i] + c[i])) }
    }
    room.feed(x, words: mix)             // room voices for speakers; room + call for words
    auto?.feed(mix)
  }

  /// A device was plugged in or removed, or the Mac slept: start the microphone again.
  func restartMic(_ why: String) {
    guard !restarting else { return }
    restarting = true
    defer { restarting = false }
    engine.stop()
    do {
      try installMic()
      engine.prepare()
      try engine.start()
      micLock.lock(); lastMic = Date(); micLock.unlock()
      emitObj(["type": "mic", "ok": true, "text": "microphone restarted (\(why))"])
    } catch {
      emitObj(["type": "mic", "ok": false, "text": "The microphone stopped (\(error.localizedDescription)). Trying again."])
    }
  }

  func start() throws {
    try installMic()
    engine.prepare()
    try engine.start()
    if standby {
      let tap = SystemAudio()
      tap.onSamples = { [weak self] x in if Scribe.rms(x) > 0.004 { self?.lastPlayback = Date() } }
      if (try? tap.start()) != nil { playbackTap = tap }
      newStandbyTask()
    } else if room.recognize { room.newTask() }
    NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
      self?.restartMic("the audio device changed")
    }
    let w = DispatchSource.makeTimerSource(queue: .main)
    w.schedule(deadline: .now() + 5, repeating: 3)
    w.setEventHandler { [weak self] in
      guard let self, !standby else { return }
      self.micLock.lock(); let quiet = Date().timeIntervalSince(self.lastMic); self.micLock.unlock()
      // a forgotten recording ends by itself; everything said is kept
      if autostopMin > 0 && Date().timeIntervalSince(lastWords) > autostopMin * 60 {
        emitObj(["type": "autostop", "min": Int(autostopMin)])
        shutDown()
      }
      if quiet > 5 { self.restartMic("no sound arrived for \(Int(quiet)) s") }
    }
    w.resume()
    watchdog = w
    emit("status", standby ? "standby: waiting for \"Claude\"" : auto != nil ? "listening (automatic language)" : "listening (\(room.recognizer.locale.identifier), onDevice=\(room.recognizer.supportsOnDeviceRecognition))")
  }

  // Standby: one English recogniser that only listens for "Claude".
  func newStandbyTask() {
    guard let rec = standbyRecognizer else { return }
    standbyTask?.cancel()
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    req.contextualStrings = ["Hey Claude"]
    standbyRequest = req
    standbyTask = rec.recognitionTask(with: req) { [weak self] result, error in
      guard let self else { return }
      if let result {
        let text = result.bestTranscription.formattedString
        // only the deliberate phrase "Hey Claude", and only if it did not come out of the Mac's speakers
        if text.range(of: "\\bhey[,!.]?\\s+(claude|claud|clawed)\\b", options: [.regularExpression, .caseInsensitive]) != nil {
          if Date().timeIntervalSince(self.lastPlayback) < 2.0 {
            DispatchQueue.main.async { self.newStandbyTask() }   // the Mac was playing sound: ignore, and forget what was heard
            return
          }
          emit("wake", text); exit(0)
        }
        if result.isFinal { DispatchQueue.main.async { self.newStandbyTask() } }
      } else if error != nil {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.newStandbyTask() }
      }
    }
  }
}

/// Keeps the recording (16 kHz mono, 16-bit WAV), written on its own queue.
final class TrackWriter {
  var file: AVAudioFile?
  let q = DispatchQueue(label: "writer")
  let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  init(path: String) {
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    file = try? AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    if file == nil { emit("status", "could not keep the recording at \(path)") }
  }
  func write(_ x: [Float]) {
    guard file != nil, !x.isEmpty else { return }
    q.async {
      guard let b = AVAudioPCMBuffer(pcmFormat: self.fmt, frameCapacity: AVAudioFrameCount(x.count)) else { return }
      b.frameLength = AVAudioFrameCount(x.count)
      x.withUnsafeBufferPointer { p in b.floatChannelData![0].update(from: p.baseAddress!, count: x.count) }
      try? self.file?.write(from: b)
    }
  }
  /// Finish every queued write, then close the file so its header is complete.
  func close() {
    q.sync {
      self.file?.close()
      self.file = nil
    }
  }
}

func readTrack(_ path: String) -> [Float]? {
  guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
  let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
  try? f.read(into: buf)
  if f.processingFormat.sampleRate == 16_000 && f.processingFormat.channelCount == 1, let ch = buf.floatChannelData?[0] {
    return Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
  }
  guard let conv = AVAudioConverter(from: f.processingFormat, to: out),
        let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: AVAudioFrameCount(Double(f.length) * 16_000 / f.processingFormat.sampleRate) + 1024) else { return nil }
  var done = false
  _ = conv.convert(to: o, error: nil) { _, st in if done { st.pointee = .noDataNow; return nil }; done = true; st.pointee = .haveData; return buf }
  return Array(UnsafeBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength)))
}

/// One stretch of words as Apple's newer speech engine heard it (macOS 26 and later, on this Mac).
struct Word { let a: Double, b: Double, text: String, conf: Double }

/// Hear a whole recording in one language. Empty when the engine or the language is not installed;
/// nothing is ever downloaded from here.
func appleHear(_ path: String, _ locale: String) async -> [Word] {
  guard #available(macOS 26.0, *) else { return [] }
  let have = await SpeechTranscriber.installedLocales.map { $0.identifier }
  guard have.contains(locale) else { emit("status", "final pass: \(locale) is not installed in macOS"); return [] }
  let tr = SpeechTranscriber(locale: Locale(identifier: locale), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
  let an = SpeechAnalyzer(modules: [tr])
  let collect = Task { () -> [Word] in
    var out: [Word] = []
    for try await res in tr.results {
      for run in res.text.runs {
        let t = String(res.text[run.range].characters)
        guard let tm = run.audioTimeRange else {        // a space or a mark: goes with the word before it
          if let l = out.last { out[out.count - 1] = Word(a: l.a, b: l.b, text: l.text + t, conf: l.conf) }
          continue
        }
        out.append(Word(a: tm.start.seconds, b: tm.end.seconds, text: t, conf: run.transcriptionConfidence ?? 0))
      }
    }
    return out
  }
  do {
    let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    if let end = try await an.analyzeSequence(from: f) { try await an.finalizeAndFinish(through: end) } else { await an.cancelAndFinishNow() }
    return try await collect.value
  } catch {
    collect.cancel()
    emit("status", "final pass: \(locale) failed: \(error.localizedDescription)")
    return []
  }
}

/// Words are sorted by time: those whose middle falls inside [a, b).
func wordsIn(_ w: [Word], _ a: Double, _ b: Double) -> [Word] {
  var lo = 0, hi = w.count
  while lo < hi { let m = (lo + hi) / 2; if (w[m].a + w[m].b) / 2 < a { lo = m + 1 } else { hi = m } }
  var out: [Word] = []
  while lo < w.count && (w[lo].a + w[lo].b) / 2 < b { out.append(w[lo]); lo += 1 }
  return out
}
/// How much a hearing is worth: every character counts by how sure the engine was of it.
func worth(_ w: [Word]) -> Double { w.reduce(0) { $0 + ($1.conf - 0.35) * Double($1.text.count) } }
func joined(_ w: [Word]) -> (String, Double) {
  let n = w.reduce(0.0) { $0 + Double($1.text.count) }
  return (w.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines), n == 0 ? 0 : w.reduce(0.0) { $0 + $1.conf * Double($1.text.count) } / n)
}

/// The failsafe: after the meeting, rebuild the transcript from the recording, carefully.
/// Offline speaker separation over the whole meeting, then each complete turn re-transcribed.
final class Once<T: Sendable>: @unchecked Sendable {
  let l = NSLock()
  var c: CheckedContinuation<T?, Never>?
  init(_ c: CheckedContinuation<T?, Never>) { self.c = c }
  func done(_ v: T?) { l.lock(); let k = c; c = nil; l.unlock(); k?.resume(returning: v) }
}
/// Wait for a result, but not for ever: nil after `sec` seconds (the work itself may go on unseen).
func within<T: Sendable>(_ sec: Double, _ work: @escaping @Sendable () async throws -> T) async -> T? {
  return await withCheckedContinuation { k in
    let once = Once(k)
    Task.detached { once.done(try? await work()) }
    DispatchQueue.global().asyncAfter(deadline: .now() + sec) { once.done(nil) }
  }
}

func runFinalPass(base: String) async {
  emitObj(["type": "progress", "stage": "loading", "p": 0.0])
  // macOS prepares each model once after an update, which can take minutes. The words come mainly from
  // Apple's engine, so a model that is not ready in time is left out rather than waited for.
  let models: Ear? = await within(240) { Ear(try await SenseVoiceModels.downloadAndLoad(precision: .fp16)) }
  if models == nil { emit("status", "final pass: the language checker was not ready; Apple's engine only") }
  if await within(60, { await voiceBank.load(clearSession: false); return true }) == nil { emit("status", "final pass: voice memory was not ready") }
  let tracks = [("room", "\(base)-room.wav", "S"), ("call", "\(base)-call.wav", "R")]
  var total = 0
  for (_, p, _) in tracks { if let a = try? FileManager.default.attributesOfItem(atPath: p), let n = a[.size] as? Int { total += n } }
  var done = 0
  for (src, path, prefix) in tracks {
    guard FileManager.default.fileExists(atPath: path), let audio = readTrack(path), audio.count > 16_000 else { continue }
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    // 1. who spoke when, over the whole track
    var segs: [TimedSpeakerSegment] = []
    let minutes = Double(audio.count) / 960_000
    segs = await within(300 + minutes * 20, { () -> [TimedSpeakerSegment] in
      var cfg = OfflineDiarizerConfig()
      cfg.postProcessing.exclusiveSegments = true
      let dz = OfflineDiarizerManager(config: cfg)
      try await dz.prepareModels()
      return try await dz.process(audio: audio).segments
    }) ?? []
    if segs.isEmpty { emit("status", "final pass: speakers could not be told apart for \(src)") }
    if segs.isEmpty {   // no speakers found: one speaker for the whole track
      let end = Float(audio.count) / 16_000
      segs = stride(from: Float(0), to: end, by: 24.9).map { TimedSpeakerSegment(speakerId: "1", embedding: [], startTimeSeconds: $0, endTimeSeconds: min(end, $0 + 24.9), qualityScore: 1) }
    }
    segs.sort { $0.startTimeSeconds < $1.startTimeSeconds }
    // stable labels in order of first appearance; a name where the voice matches a saved one
    var label: [String: String] = [:]
    var embs: [String: [[Float]]] = [:]
    for g in segs {
      if label[g.speakerId] == nil { label[g.speakerId] = "\(prefix)\(label.count + 1)" }
      if !g.embedding.isEmpty { embs[g.speakerId, default: []].append(g.embedding) }
    }
    for (id, list) in embs {
      let dim = list[0].count
      var avg = [Float](repeating: 0, count: dim)
      for e in list { for i in 0..<min(dim, e.count) { avg[i] += e[i] / Float(list.count) } }
      let pdir = VoiceBank.dir.appendingPathComponent("meetings")
      try? FileManager.default.createDirectory(at: pdir, withIntermediateDirectories: true)
      let secs = segs.filter { $0.speakerId == id }.reduce(0.0) { $0 + Double($1.endTimeSeconds - $1.startTimeSeconds) }
      if dim == 256, let d = try? JSONSerialization.data(withJSONObject: ["embedding": avg.map { Double($0) }, "seconds": secs]) {
        let f = pdir.appendingPathComponent("\((base as NSString).lastPathComponent)--\(label[id]!).json")
        try? d.write(to: f)
        emitObj(["type": "print", "src": src, "speaker": label[id]!, "file": f.path, "seconds": secs.rounded()])
      }
      if let name = voiceBank.match(avg) { emitObj(["type": "name", "src": src, "speaker": label[id]!, "name": name]) }
    }
    // 2. complete turns: merge one speaker's segments across short gaps; split very long ones
    var turns: [(String, Float, Float)] = []
    for g in segs {
      if let last = turns.last, last.0 == g.speakerId, g.startTimeSeconds - last.2 < 1.2, g.endTimeSeconds - last.1 < 25 {
        turns[turns.count - 1].2 = g.endTimeSeconds
      } else {
        turns.append((g.speakerId, g.startTimeSeconds, g.endTimeSeconds))
      }
    }
    // a silent track (nobody on a call) needs no words
    let heardAnything = stride(from: 0, to: audio.count - 16_000, by: 16_000 * 5).contains { Scribe.rms(Array(audio[$0..<($0 + 16_000)])) > 0.0005 }
    if !heardAnything { done += size; continue }
    // 3. two whole-recording passes by Apple's engine: Cantonese and Mandarin
    // Cantonese is heard twice: as recorded, and with quiet voices brought up. Each turn keeps the better one.
    let evenPath = "\(base)-\(src)-even.wav"
    let evened = Quiet.save(Quiet.even(audio), evenPath)
    if !evened { emit("status", "final pass: quiet voices could not be brought up") }
    async let hkP = appleHear(path, "zh_HK")
    async let twP = appleHear(path, "zh_TW")
    let (hk, tw) = (await hkP, await twP)
    let hkEven = evened ? await appleHear(evenPath, "zh_HK") : []
    try? FileManager.default.removeItem(atPath: evenPath)
    // Speaker separation leaves holes where it heard no clear voice, and people were often talking there.
    // Close the short ones between two turns; make each long one a turn of its own, speaker unknown.
    let whole = Double(audio.count) / 16_000
    var filled: [(String, Float, Float)] = []
    var at = 0.0
    for t in turns + [("", Float(whole), Float(whole))] {
      let from = Double(t.1)
      if from - at >= 4 {
        let n = max(1, Int(((from - at) / 24).rounded(.up))), step = (from - at) / Double(n)
        for i in 0..<n { filled.append(("?", Float(at + Double(i) * step), Float(at + Double(i + 1) * step))) }
      }
      if !t.0.isEmpty { filled.append(t); at = max(at, Double(t.2)) }
    }
    turns = filled
    var edge: [(Double, Double)] = turns.map { (Double($0.1), Double($0.2)) }
    if !edge.isEmpty { edge[0].0 = 0; edge[edge.count - 1].1 = whole + 1 }
    for i in edge.indices.dropFirst() {
      let mid = (edge[i].0 + edge[i - 1].1) / 2
      edge[i - 1].1 = max(edge[i - 1].0, mid); edge[i].0 = max(edge[i - 1].1, mid)
    }
    label["?"] = "?"
    var wordsUsed = 0, liftedTurns = 0
    // 4. each turn: the first engine names the language (and keeps English); Apple's supplies the Chinese
    for (k, t) in turns.enumerated() {
      let a = max(0, Int((t.1 - 0.25) * 16_000))
      let b = min(audio.count, Int((t.2 + 0.25) * 16_000))
      let plain = wordsIn(hk, edge[k].0, edge[k].1), lifted = wordsIn(hkEven, edge[k].0, edge[k].1)
      let better = worth(lifted) > worth(plain)
      let hw = better ? lifted : plain, other = joined(better ? plain : lifted).0
      if b - a < 6_400 && hw.isEmpty { continue }
      do {
        let r = (b - a < 6_400 ? nil : models?.hear(Array(audio[a..<b]))) ?? Heard(text: "", language: "yue")
        var lang = r.language ?? ""
        var text = AutoTranscriber.traditional(r.text, r.language).trimmingCharacters(in: .whitespacesAndNewlines)
        let first = text
        wordsUsed += plain.count
        if better { liftedTurns += 1 }
        let h = joined(hw), w = joined(wordsIn(tw, edge[k].0, edge[k].1))
        let english = lang == "en" && text.split(separator: " ").count >= 3
        if !english {
          // Mandarin only when both agree it is: the first engine often calls short Cantonese "zh"
          let pick = lang == "zh" && w.1 > h.1 ? (w, "zh") : (h, "yue")
          if pick.0.0.count >= 2 && pick.0.1 >= 0.35 { text = AutoTranscriber.traditional(pick.0.0, "yue"); lang = pick.1 }
        }
        if (lang != "nospeech" || !h.0.isEmpty) && !text.isEmpty {
          var o: [String: Any] = ["type": "line", "src": src, "speaker": label[t.0] ?? prefix, "start": Double(t.1), "end": Double(t.2), "text": text, "lang": lang]
          // what the other engines made of the same turn: the cross-check compares them (crosscheck.py)
          if !first.isEmpty && first != text { o["first"] = first }
          if h.0 != text && !h.0.isEmpty { o["hk"] = h.0 }
          if !other.isEmpty && other != h.0 && other != text { o["hk2"] = other }
          if w.0 != text && !w.0.isEmpty { o["tw"] = AutoTranscriber.traditional(w.0, "yue") }
          emitObj(o)
        }
      }
      let p = (Double(done) + Double(size) * Double(k + 1) / Double(max(1, turns.count))) / Double(max(1, total))
      emitObj(["type": "progress", "stage": "transcribing", "p": min(1, p)])
    }
    emitObj(["type": "words", "src": src, "heard": hk.count, "placed": wordsUsed, "lifted": liftedTurns])
    done += size
  }
  emitObj(["type": "done"])
}

/// Play one moment of a recording (for the ▶ buttons).
func runPlay(path: String, start: Double, dur: Double) {
  // a .wav plays alone; a recording's base plays its room and call tracks together
  let files = path.hasSuffix(".wav") ? [path] : ["\(path)-room.wav", "\(path)-call.wav"].filter { FileManager.default.fileExists(atPath: $0) }
  let players = files.compactMap { try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: $0)) }
  guard !players.isEmpty else { exit(1) }
  let at = players[0].deviceCurrentTime + 0.05
  for p in players { p.currentTime = max(0, start); p.prepareToPlay(); p.play(atTime: at) }
  Thread.sleep(forTimeInterval: dur + 0.1)
  for p in players { p.stop() }
  exit(0)
}

// test mode: no microphone. Plays a file through the room path, with stretches that never arrive.
if args.contains("--simulate"), let path = argValue("--simulate"), let out = argValue("--audio") {
  guard let all = readTrack(path), let s = Scribe(locale: "auto") else { exit(1) }
  s.roomWriter = TrackWriter(path: "\(out)-room.wav")
  let lost: [(Double, Double)] = [(20, 23), (60, 75)]        // seconds that never reach us
  var i = 0, fed = 0
  while i < all.count {
    let n = min(1_024, all.count - i), t = Double(i) / 16_000
    if !lost.contains(where: { t >= $0.0 && t < $0.1 }) {
      let x = Array(all[i..<(i + n)])
      s.workQ.async { s.roomAudio(x, host: 1_000 + t) }
      fed += n
    }
    i += n
  }
  s.workQ.sync {}
  s.roomWriter?.close()
  emitObj(["type": "simulated", "in": Double(all.count) / 16_000, "arrived": Double(fed) / 16_000, "lost": s.micLost, "kept": Double(s.micWritten) / 16_000])
  exit(0)
}
if args.contains("--bench"), let path = argValue("--bench") {
  let from = Double(argValue("--from") ?? "0") ?? 0, len = Double(argValue("--len") ?? "600") ?? 600
  Task {
    guard let all = readTrack(path), let m = try? await SenseVoiceModels.downloadAndLoad(precision: .fp16) else { exit(1) }
    let ear = Ear(m)
    let audio = Array(all[min(all.count, Int(from * 16_000))..<min(all.count, Int((from + len) * 16_000))])
    var i = 0
    while i < audio.count {                       // cut at the quietest moment between 6 and 12 s
      var end = min(audio.count, i + 12 * 16_000)
      if end < audio.count {
        var best: Float = .greatestFiniteMagnitude
        var j = i + 6 * 16_000
        while j + 3_200 < i + 12 * 16_000 { let e = Scribe.rms(Array(audio[j..<(j + 3_200)])); if e < best { best = e; end = j + 1_600 }; j += 1_600 }
      }
      let clip = Array(audio[i..<end])
      for (tag, l, r) in [("old", false, false), ("level", true, false), ("lang", false, true), ("new", true, true)] {
        let t0 = Date()
        let h = ear.hear(clip, level: l, restrict: r)
        emitObj(["type": "bench", "v": tag, "at": from + Double(i) / 16_000, "text": AutoTranscriber.traditional(h?.text ?? "", h?.language), "lang": h?.language ?? "", "ms": Int(Date().timeIntervalSince(t0) * 1000)])
      }
      i = end
    }
    exit(0)
  }
  RunLoop.main.run()
}
// test mode: bring up the quiet voices of a recording and save the result
if args.contains("--even"), let from = argValue("--even"), let to = argValue("--to") {
  guard let x = readTrack(from) else { exit(1) }
  exit(Quiet.save(Quiet.even(x), to) ? 0 : 1)
}
if args.contains("--final"), let base = argValue("--final") {
  Task { await runFinalPass(base: base); exit(0) }
  RunLoop.main.run()
}
if args.contains("--play"), let path = argValue("--play") {
  let i = args.firstIndex(of: "--play")!
  let start = i + 2 < args.count ? Double(args[i + 2]) ?? 0 : 0
  let dur = i + 3 < args.count ? Double(args[i + 3]) ?? 8 : 8
  runPlay(path: path, start: start, dur: min(60, dur))
}

var scribe: Scribe?
SFSpeechRecognizer.requestAuthorization { status in
  guard status == .authorized else { emit("error", "Speech recognition is not allowed. Turn it on in System Settings > Privacy & Security > Speech Recognition."); exit(2) }
  AVCaptureDevice.requestAccess(for: .audio) { ok in
    guard ok else { emit("error", "Microphone is not allowed. Turn it on in System Settings > Privacy & Security > Microphone."); exit(3) }
    Task { @MainActor in
      guard let s = Scribe(locale: localeID) else { emit("error", "No speech recogniser for \(localeID)"); exit(4) }
      // start listening at once; models load alongside (speech heard meanwhile is held, not lost)
      if !standby && localeID == "auto" {
        let a = AutoTranscriber()
        a.speakerAt = { [weak s] x, y in s?.room.bestSpeaker(from: x, to: y) ?? -1 }
        s.auto = a
      }
      if !standby && withCall { s.startCall(locale: localeID) }
      if !standby, let b = audioBase {
        try? FileManager.default.createDirectory(atPath: (b as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        s.roomWriter = TrackWriter(path: "\(b)-room.wav")
        if withCall { s.callWriter = TrackWriter(path: "\(b)-call.wav") }
        emit("status", "keeping the recording")
      }
      do { try s.start(); scribe = s } catch { emit("error", "Audio start failed: \(error)"); exit(5) }
      if !standby {
        Task { @MainActor in
          for ch in [s.room, s.call].compactMap({ $0 }) {
            do {
              let d = LSEENDDiarizer()
              try await d.initialize(variant: .dihard3)
              ch.diarizer = d
            } catch {
              emit("status", "speaker separation unavailable for \(ch.src): \(error.localizedDescription)")
            }
          }
        }
        Task { await voiceBank.load() }
        if let a = s.auto { Task { await a.load() } }
      }
    }
  }
}
// Stopping: close the recordings properly (complete WAV headers), say so, then exit.
func shutDown() {
  scribe?.systemAudio?.stop()
  scribe?.engine.stop()
  scribe?.workQ.sync {}                  // let the last audio reach the file
  scribe?.roomWriter?.close()
  scribe?.callWriter?.close()
  emitObj(["type": "done"])
  exit(0)
}
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  src.setEventHandler { shutDown() }
  src.resume()
  signalSources.append(src)
}
RunLoop.main.run()

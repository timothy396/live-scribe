// Fetches Apple's own speech models for Hong Kong Cantonese, Taiwan Mandarin and English, and says what is ready.
import Foundation
import Speech
setvbuf(stdout, nil, _IONBF, 0)
let lookOnly = CommandLine.arguments.contains("look")   // "look": say what is there, fetch nothing
var missing = 0
if #available(macOS 26.0, *) {
  for id in ["zh_HK", "zh_TW", "en_US"] {
    if await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == id }) { print("  ready    Apple speech \(id)"); continue }
    if lookOnly { missing += 1; print("  MISSING  Apple speech \(id)"); continue }
    let t = SpeechTranscriber(locale: Locale(identifier: id), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    do {
      print("  downloading: Apple speech \(id)")
      if let r = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await r.downloadAndInstall() }
    } catch { print("  problem: \(id): \(error.localizedDescription)") }
    if await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == id }) { print("  ready    Apple speech \(id)") }
    else { missing += 1; print("  MISSING  Apple speech \(id)") }
  }
} else { missing += 3; print("  MISSING  Apple's newer speech models need macOS 26 or later. Transcripts will be less accurate on this Mac.") }
for id in ["zh-HK", "en-US"] {
  if SFSpeechRecognizer(locale: Locale(identifier: id))?.supportsOnDeviceRecognition == true { print("  ready    live captions on this Mac, \(id)") }
  else { missing += 1; print("  MISSING  live captions on this Mac, \(id). Until it is there, Apple's servers do the live captions, so audio leaves the Mac. Turn on System Settings > Keyboard > Dictation and add this language, then run setup again.") }
}
exit(missing == 0 ? 0 : 1)

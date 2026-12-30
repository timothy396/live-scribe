// LiveScribe launcher: a small, never-changing app that holds the microphone, speech
// and system-audio permissions, and runs the recorder engine (core/livescribe) as its
// child, so the engine can be rebuilt without macOS asking for permission again.
import Foundation
import Darwin

let core = (Bundle.main.bundlePath as NSString).deletingLastPathComponent + "/core/livescribe"
var pid: pid_t = 0
let argv = [core] + CommandLine.arguments.dropFirst()
var cargs = argv.map { strdup($0) } + [nil]
for sig in [SIGTERM, SIGINT, SIGHUP] {
  signal(sig, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  src.setEventHandler { kill(pid, sig) }
  src.resume()
  _ = Unmanaged.passRetained(src)
}
let rc = posix_spawn(&pid, core, nil, nil, &cargs, environ)
if rc != 0 { FileHandle.standardError.write("cannot start \(core): \(rc)\n".data(using: .utf8)!); exit(1) }
DispatchQueue.global().async {
  var status: Int32 = 0
  waitpid(pid, &status, 0)
  // a normal exit passes its code on; a child killed by a signal counts as a failure
  let sig = status & 0x7f
  exit(sig == 0 ? (status >> 8) & 0xff : 128 + sig)
}
dispatchMain()

// undefault-apple-music — stop the macOS play key from launching Music.app.
//
// Problem: with no media app registered as Now Playing, macOS falls back to
// launching Music.app. There is no setting for that fallback.
//
// macOS delivers media keys as NSSystemDefined (type 14) events, a separate
// stream from the CGEvent keycodes most remappers tap -- which is why OpenLogi
// cannot see this key at all (see upstream AprilNEA/OpenLogi#710). A normal
// (non-listen-only) tap on that stream CAN swallow and replace them.
//
// Behaviour:
//   something is registered as Now Playing -> pass the key through untouched
//   nothing is registered                  -> swallow it, and either open a
//                                             chosen app or do nothing at all
//
// Apple Music is never blocked; it just stops being the fallback. Pass an
// .app path (argv[1] or $PLAYPAUSE_APP) to choose what opens instead, or
// "none" to make the key simply inert when no media is playing.
//
// The Now Playing state is tracked by a long-running `media-control stream`,
// so the tap callback only reads a cached value. Doing the lookup inside the
// callback would block the event stream and macOS would disable the tap.
//
// Build:  swiftc -O undefault-apple-music.swift -o ~/.local/bin/undefault-apple-music
// Needs:  Accessibility permission for the binary, and `brew install media-control`.

import Cocoa

/// Where to find media-control. Apple Silicon and Intel Homebrew differ, and a
/// launchd agent gets a minimal PATH, so look in both rather than rely on it.
let mediaControl: String = {
    if let env = ProcessInfo.processInfo.environment["MEDIA_CONTROL"] { return env }
    for p in ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"]
    where FileManager.default.isExecutableFile(atPath: p) { return p }
    return "/opt/homebrew/bin/media-control"
}()

let configPath = ("~/.config/undefault-apple-music/app" as NSString).expandingTildeInPath

func readConfig() -> String? {
    guard let s = try? String(contentsOfFile: configPath, encoding: .utf8) else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

func writeConfig(_ value: String) throws {
    let dir = (configPath as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try (value + "\n").write(toFile: configPath, atomically: true, encoding: .utf8)
}

/// Native app chooser, so configuring this needs no path-typing or plist edits.
func pickApp() -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "POSIX path of (choose application as alias)"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try? p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }   // user cancelled
    let path = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    // POSIX path of a bundle has a trailing slash; open -a dislikes it.
    return path.isEmpty ? nil : (path.hasSuffix("/") ? String(path.dropLast()) : path)
}

/// What to do when the play key is pressed and nothing is playing.
/// Precedence: argv[1], then $PLAYPAUSE_APP, then the saved config, then "none".
/// Default is "none": swallow the key so Music.app cannot launch, and open
/// nothing. Opening an app is opt-in.
let targetApp: String = {
    let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
    if let first = args.first { return first }
    if let env = ProcessInfo.processInfo.environment["PLAYPAUSE_APP"] { return env }
    if let cfg = readConfig() { return cfg }
    return "none"
}()

let doNothing = targetApp.isEmpty || targetApp.lowercased() == "none"

let version = "0.1.1"
let NX_KEYTYPE_PLAY: Int32 = 16

// ---------------------------------------------------------------- state

final class NowPlaying {
    private let lock = NSLock()
    private var pid: Int32 = -1

    /// True when a still-running process is registered as Now Playing.
    var hasLiveClient: Bool {
        lock.lock(); defer { lock.unlock() }
        guard pid > 0 else { return false }
        // kill(pid, 0) == 0 means the process still exists.
        return kill(pid, 0) == 0
    }

    func update(pid newPid: Int32) {
        lock.lock(); pid = newPid; lock.unlock()
    }
}

let nowPlaying = NowPlaying()

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date()))  \(s)")
    fflush(stdout)
}

// ------------------------------------------------- media-control stream

/// Follows `media-control stream` and keeps NowPlaying up to date.
/// --no-diff gives a full payload each time (no diff state to reassemble),
/// --no-artwork avoids several hundred KB of base64 per update.
/// Held so a signal handler can terminate it. Without this, a launchd stop
/// leaves the media-control adapter orphaned until it next tries to write and
/// dies of SIGPIPE, which can take a long time on idle media.
var streamTask: Process?

func startNowPlayingStream() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: mediaControl)
    task.arguments = ["stream", "--no-diff", "--no-artwork", "--debounce=300"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice

    var buffer = Data()
    pipe.fileHandleForReading.readabilityHandler = { handle in
        buffer.append(handle.availableData)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard
                let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                let payload = obj["payload"] as? [String: Any]
            else { continue }
            // An empty payload means nothing is registered as Now Playing.
            let pid = (payload["processIdentifier"] as? NSNumber)?.int32Value ?? -1
            nowPlaying.update(pid: pid)
        }
    }

    task.terminationHandler = { _ in
        // If the stream dies, retry rather than silently degrade to
        // "nothing is playing" forever.
        log("media-control stream exited; restarting in 5s")
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { startNowPlayingStream() }
    }

    streamTask = task
    do { try task.run() } catch {
        log("could not start media-control (\(error)); is it installed?")
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { startNowPlayingStream() }
    }
}

// ------------------------------------------------------------ the tap

/// Set while we are swallowing a play keypress, so the matching key-up is
/// swallowed too and no app sees half an event.
var swallowingPlayUp = false

/// Signal sources must be retained or they are cancelled immediately.
var signalSources: [DispatchSourceSignal] = []

/// App name for a bundle path or name: "/Applications/Kaset.app" -> "Kaset".
func targetAppName() -> String {
    let base = (targetApp as NSString).lastPathComponent
    return base.hasSuffix(".app") ? String(base.dropLast(4)) : base
}

/// True when the target app is already running. `open -a` on a running app only
/// brings it to the front and never starts playback, which is what made the key
/// seem dead once the app had dropped out of Now Playing.
func targetAppRunning() -> Bool {
    let name = targetAppName()
    return NSWorkspace.shared.runningApplications.contains {
        $0.localizedName == name || $0.bundleURL?.path == targetApp
    }
}

/// Ask a running target app to toggle playback through its AppleScript
/// `playpause` command (Kaset, Music and Spotify all have one). False when the
/// app has no such command or refused (e.g. missing Automation permission).
func togglePlaybackViaScript() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "tell application \"\(targetAppName())\" to playpause"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

func openTargetApp() {
    if targetAppRunning() {
        if togglePlaybackViaScript() {
            log("target already running, not registered as Now Playing -> toggled via AppleScript")
            return
        }
        log("target already running, AppleScript playpause failed -> just opening it")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", targetApp]
    try? p.run()
}

let callback: CGEventTapCallBack = { proxy, type, event, refcon in
    // A tap that gets disabled (timeout / user input) stays dead until
    // re-enabled, which would silently break the key.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = refcon?.assumingMemoryBound(to: CFMachPort?.self).pointee {
            CGEvent.tapEnable(tap: tap, enable: true)
            log("tap was disabled by the system; re-enabled")
        }
        return Unmanaged.passUnretained(event)
    }

    guard type.rawValue == 14,
          let ns = NSEvent(cgEvent: event),
          ns.subtype.rawValue == 8
    else { return Unmanaged.passUnretained(event) }

    let data1 = ns.data1
    let keyCode = Int32((data1 & 0xFFFF_0000) >> 16)
    let isDown = ((data1 & 0xFF00) >> 8) == 0x0A

    guard keyCode == NX_KEYTYPE_PLAY else { return Unmanaged.passUnretained(event) }

    if isDown {
        if nowPlaying.hasLiveClient {
            return Unmanaged.passUnretained(event)   // normal play/pause
        }
        swallowingPlayUp = true
        if doNothing {
            log("play pressed with nothing playing -> ignored")
        } else {
            log("play pressed with nothing playing -> opening \(targetApp)")
            DispatchQueue.global().async { openTargetApp() }
        }
        return nil                                    // swallow; no Music.app
    } else if swallowingPlayUp {
        swallowingPlayUp = false
        return nil
    }
    return Unmanaged.passUnretained(event)
}

// ------------------------------------------------------------ subcommands

let flags = Set(CommandLine.arguments.dropFirst().filter { $0.hasPrefix("-") })

if flags.contains("--version") || flags.contains("-V") {
    print("undefault-apple-music \(version)")
    exit(0)
}

if flags.contains("--help") || flags.contains("-h") {
    print("""
    undefault-apple-music — stop the macOS play key from launching Music.app.

    With nothing registered as Now Playing, macOS falls back to opening
    Music.app. This swallows the key in exactly that case and, optionally,
    opens an app of your choice instead. Normal play/pause is untouched.

    Usage:
      undefault-apple-music                 run (uses the saved setting)
      undefault-apple-music <app.app>       run, opening this app instead
      undefault-apple-music --pick          choose an app, save it, exit
      undefault-apple-music --none          do nothing when nothing is playing
      undefault-apple-music --show          print the current setting
      undefault-apple-music --version
      undefault-apple-music --help

    Config: \(configPath)   (default: none)
    Needs:  media-control (brew) and Accessibility permission.
    """)
    exit(0)
}

if flags.contains("--pick") {
    guard let picked = pickApp() else { print("cancelled; nothing changed"); exit(1) }
    do { try writeConfig(picked); print("will open: \(picked)") }
    catch { print("could not save: \(error)"); exit(1) }
    print("restart undefault-apple-music for this to take effect")
    exit(0)
}

if flags.contains("--none") {
    do { try writeConfig("none"); print("the play key will now do nothing when nothing is playing") }
    catch { print("could not save: \(error)"); exit(1) }
    exit(0)
}

if flags.contains("--show") {
    print(doNothing ? "none (the key is inert when nothing is playing)" : targetApp)
    exit(0)
}

// ----------------------------------------------------------------- main

/// Creating an event tap silently fails without Accessibility permission, and a
/// bare binary gets no prompt unless it asks for one.
///
/// AXIsProcessTrusted() caches its answer for the lifetime of the process, so
/// polling it after the user grants permission never returns true -- the
/// process must be restarted. So: prompt once, then exit and let launchd start
/// a fresh one, which will see the new grant. A marker file keeps us from
/// re-prompting on every restart while permission is still missing.
func ensureAccessibility() {
    let marker = (configPath as NSString).deletingLastPathComponent + "/.prompted"

    if AXIsProcessTrusted() {
        // Clear the marker so a future revoke prompts again instead of
        // silently retrying forever.
        try? FileManager.default.removeItem(atPath: marker)
        return
    }

    if !FileManager.default.fileExists(atPath: marker) {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        try? FileManager.default.createDirectory(
            atPath: (marker as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker, contents: nil)
        log("no Accessibility permission — a system prompt should be showing")
    } else {
        log("no Accessibility permission yet; will retry")
    }
    // Exit cleanly; launchd's KeepAlive restarts us and the new process sees
    // the grant. Looping here would hang forever on a cached "false".
    exit(0)
}

ensureAccessibility()

// launchd stops us with SIGTERM; take the stream down with us.
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        streamTask?.terminate()
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

startNowPlayingStream()

var tapStorage = UnsafeMutablePointer<CFMachPort?>.allocate(capacity: 1)
tapStorage.initialize(to: nil)

guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,                 // NOT listenOnly: we need to swallow
    eventsOfInterest: CGEventMask(1 << 14),
    callback: callback,
    userInfo: UnsafeMutableRawPointer(tapStorage)
) else {
    log("FAILED to create event tap — grant Accessibility permission to this binary")
    exit(1)
}
tapStorage.pointee = tap

let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
log("undefault-apple-music running")
CFRunLoopRun()

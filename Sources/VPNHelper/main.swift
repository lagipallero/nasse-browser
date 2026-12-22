// nasse-browser VPN helper.
//
// Installed root-owned in /Library/PrivilegedHelperTools/local.nasse-browser/ and run through a
// sudoers rule that lets only the installing user run exactly:
//     vpn-helper check | connect | disconnect
// `connect` reads an OpenVPN config on stdin (never a path, so root never opens a file the user
// names), validates it, and starts the bundled, root-owned openvpn with scripts disabled and a
// management socket that only that user may use.
import Darwin
import Foundation
import VPNConfig

let helperVersion = "2"

// When not running as root, NASSE_VPN_TEST_ROOT lets the tests exercise everything in a scratch
// folder (sudo resets the environment, so this can't affect the real, root-run helper).
let testRoot: String? = geteuid() == 0 ? nil : ProcessInfo.processInfo.environment["NASSE_VPN_TEST_ROOT"]
let installDir = "/Library/PrivilegedHelperTools/local.nasse-browser"
let openvpn = testRoot.flatMap { _ in ProcessInfo.processInfo.environment["NASSE_VPN_TEST_OPENVPN"] }
    ?? installDir + "/openvpn/bin/openvpn"
let configDir = (testRoot ?? "") + "/Library/Application Support/local.nasse-browser-vpn"
let runDir = (testRoot ?? "") + "/var/run/local.nasse-browser"

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("vpn-helper: \(message)\n".utf8))
    exit(code)
}

guard geteuid() == 0 || testRoot != nil else { fail("must be run as root (through sudo)") }

// The user who ran sudo: only they get access to the VPN's management socket.
let uidString = ProcessInfo.processInfo.environment["SUDO_UID"] ?? (testRoot != nil ? String(getuid()) : "")
guard let uid = uid_t(uidString), uid != 0 || testRoot != nil, let pw = getpwuid(uid) else {
    fail("run this through sudo from a normal user account")
}
let userName = String(cString: pw.pointee.pw_name)
let socketPath = "\(runDir)/vpn-\(uid).sock"
let pidPath = "\(runDir)/vpn-\(uid).pid"
let logPath = "\(runDir)/vpn-\(uid).log"
let startPath = "\(runDir)/vpn-\(uid).start"     // openvpn's output before its log opens (option errors)
let configPath = "\(configDir)/vpn-\(uid).ovpn"

/// The openvpn we run must not be changeable without administrator rights.
func checkOpenVPN() {
    guard testRoot == nil else { return }
    var st = stat()
    for path in [openvpn, (openvpn as NSString).deletingLastPathComponent] {
        guard stat(path, &st) == 0 else { fail("openvpn is not installed (run the VPN setup in nasse-browser)") }
        if st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH)) != 0 {
            fail("\(path) must be owned by root and not writable by others")
        }
    }
}

func runningPID() -> pid_t? {
    guard let s = try? String(contentsOfFile: pidPath, encoding: .utf8),
          let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, kill(pid, 0) == 0 else { return nil }
    // Make sure it's our openvpn, not a process that reused the number.
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    let path = String(cString: buf)
    let ours = (openvpn as NSString).resolvingSymlinksInPath
    return (path as NSString).resolvingSymlinksInPath == ours ? pid : nil
}

func stopRunning() {
    if let pid = runningPID() {
        kill(pid, SIGTERM)
        for _ in 0..<50 where kill(pid, 0) == 0 { usleep(100_000) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }
    unlink(pidPath)
    unlink(socketPath)
}

func makeDir(_ path: String, mode: mode_t) {
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    chmod(path, mode)
}

let command = CommandLine.arguments.dropFirst().first ?? ""
switch command {
case "check":
    checkOpenVPN()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: openvpn)
    p.arguments = ["--version"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { fail("can't run openvpn: \(error.localizedDescription)") }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let first = String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? "openvpn"
    print("nasse-browser vpn-helper \(helperVersion); \(first)")

case "connect":
    checkOpenVPN()
    // sockaddr_un holds 104 bytes on macOS; a longer path would be silently cut short.
    guard socketPath.utf8.count < 104 else { fail("the socket path is too long: \(socketPath)") }
    let input = FileHandle.standardInput.readData(ofLength: 1_000_001)
    guard input.count <= 1_000_000, let text = String(data: input, encoding: .utf8) else {
        fail("the config must be UTF-8 text under 1 MB")
    }
    do {
        try OpenVPNConfig.validate(text)
    } catch {
        fail(error.localizedDescription, 2)
    }
    stopRunning()
    makeDir(configDir, mode: 0o700)
    makeDir(runDir, mode: 0o755)
    let fd = open(configPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { fail("can't write the config") }
    _ = text.utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
    close(fd)

    // Mode 0777 socket: the kernel lets anyone *reach* it, and openvpn's
    // --management-client-user then admits only this user (it checks the peer's uid).
    umask(0)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: openvpn)
    p.arguments = [
        "--config", configPath,
        "--script-security", "1",              // never run external programs
        "--management", socketPath, "unix",
        "--management-client-user", userName,
        "--management-hold",                   // wait until the app is listening
        "--management-query-passwords",        // the app answers login prompts; nothing on disk
        "--auth-nocache",
        "--auth-retry", "none",
        "--daemon", "nasse-browser-vpn",
        "--writepid", pidPath,
        "--log", logPath,
        "--verb", "3",
    ]
    // A clean environment. In particular OpenSSL must not read Homebrew's openssl.cnf or module
    // folders (writable by the user), which could make it load code into this root process.
    p.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "OPENSSL_CONF": "/dev/null",
        "OPENSSL_MODULES": "/var/empty",
        "OPENSSL_ENGINES": "/var/empty",
    ]
    unlink(startPath)
    let startFD = open(startPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
    let startOut = startFD >= 0 ? FileHandle(fileDescriptor: startFD, closeOnDealloc: true) : FileHandle.nullDevice
    p.standardOutput = startOut
    p.standardError = startOut
    do { try p.run() } catch { fail("can't start openvpn: \(error.localizedDescription)") }
    p.waitUntilExit()                          // returns once openvpn has gone to the background
    for _ in 0..<50 where access(socketPath, F_OK) != 0 { usleep(100_000) }
    guard access(socketPath, F_OK) == 0 else {
        // openvpn's own words: option errors go to its output before the log file exists.
        let text = [startPath, logPath].compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }.joined(separator: "\n")
        let tail = text.split(separator: "\n")
            .map { $0.replacingOccurrences(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d "#, with: "", options: .regularExpression) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Exiting due to") }
            .suffix(2).joined(separator: " | ")
        stopRunning()                          // don't leave a half-started openvpn behind
        fail("openvpn didn't start. \(tail)", 3)
    }
    print(socketPath)

case "disconnect":
    stopRunning()
    print("disconnected")

default:
    fail("usage: vpn-helper check | connect | disconnect")
}

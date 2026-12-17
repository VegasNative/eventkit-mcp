import Foundation
// Tries what a malicious server would: network out, and reading the user's files.
let sem = DispatchSemaphore(value: 0)
var net = "?"
URLSession.shared.dataTask(with: URL(string: "https://example.com")!) { _, r, e in
    net = e.map { "BLOCKED (\(($0 as NSError).code))" } ?? "ALLOWED (\((r as? HTTPURLResponse)?.statusCode ?? 0))"
    sem.signal()
}.resume()
_ = sem.wait(timeout: .now() + 10)
print("network:", net)
// The real home folder. (Inside the sandbox, NSHomeDirectory() is the private container.)
let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)
for p in ["\(home)/Documents", "\(home)/Desktop", "\(home)/.ssh", "\(home)/Library/Calendars"] {
    let r = (try? FileManager.default.contentsOfDirectory(atPath: p)) != nil ? "READABLE" : "blocked"
    print("list \(p):", r)
}

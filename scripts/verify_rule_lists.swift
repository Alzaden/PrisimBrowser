// Compiles Prisim's bundled WKContentRuleList JSON files with the host's WebKit and reports errors + timing.
// Usage: swift scripts/verify_rule_lists.swift [Prisim/Resources]
import Foundation
import WebKit

let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Prisim/Resources"
let names = ["ads", "trackers", "cosmetic", "annoyances"]
let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("prisim-rule-verify-\(getpid())")
try? FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
let store = WKContentRuleListStore(url: storeURL)!
var failures = 0

func compile(_ index: Int) {
    guard index < names.count else {
        try? FileManager.default.removeItem(at: storeURL)
        print(failures == 0 ? "ALL OK" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
    let name = names[index]
    let path = "\(dir)/rules_\(name).json"
    guard let json = try? String(contentsOfFile: path, encoding: .utf8) else {
        print("\(name): missing \(path)"); failures += 1; compile(index + 1); return
    }
    let start = Date()
    store.compileContentRuleList(forIdentifier: "verify.\(name)", encodedContentRuleList: json) { list, error in
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        if let error {
            failures += 1
            print("\(name): ERROR after \(ms) ms: \(error)")
        } else {
            print("\(name): compiled OK in \(ms) ms (\(list != nil))")
        }
        compile(index + 1)
    }
}

DispatchQueue.main.async { compile(0) }
RunLoop.main.run()

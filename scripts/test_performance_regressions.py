#!/usr/bin/env python3
"""Exercise extracted production Swift with isolated fixtures (no project/device changes).

Runs portable concurrency/persistence tests on macOS. --simulator UDID additionally
checks the UIKit/ImageIO background store on that simulator. --baseline-root PATH
measures the previous chat encoder and photo dimensions from a source backup.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def between(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]


def run_swift(directory, name, source, simulator=None):
    swift = directory / (name + '.swift')
    binary = directory / name
    # Report failed checks before exiting, including under optimized Swift builds.
    source = source.replace('precondition(', 'require(')
    source = 'import Darwin\nfunc require(_ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: Int = #line) { if !condition() { fputs("FAIL: \\(file):\\(line)\\n", stderr); exit(1) } }\n' + source
    swift.write_text(source)
    command = ['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library', '-O', str(swift), '-o', str(binary)]
    if simulator:
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
        command += ['-sdk', sdk, '-target', 'arm64-apple-ios15.0-simulator']
    subprocess.run(command, check=True, capture_output=True, text=True)
    fixture = directory / (name + '-fixture')
    fixture.mkdir()
    invocation = [str(binary), str(fixture)]
    if simulator:
        invocation = ['xcrun', 'simctl', 'spawn', simulator] + invocation
    result = subprocess.run(invocation, check=True, capture_output=True, text=True, timeout=90)
    print(result.stdout.strip(), flush=True)
    return result.stdout.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--simulator')
    parser.add_argument('--baseline-root', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--photo-fixture', type=Path)
    args = parser.parse_args()
    reports = {}
    with tempfile.TemporaryDirectory(prefix='prisim-perf-tests-') as temporary:
        work = Path(temporary)
        download = (ROOT / 'Prisim/Services/DownloadManager.swift').read_text()
        gate = between(download, 'final class DownloadProgressGate:', '// MARK: - DownloadManager')
        reports['progress'] = run_swift(work, 'progress', 'import Foundation\n' + gate + r'''
@main struct Run {
    static func main() {
        let gate = DownloadProgressGate(), id = UUID()
        precondition(!gate.shouldPublish(id, fraction: 0.5, now: 10))
        gate.begin(id)
        var accepted = 0
        for i in 0..<10_000 {
            if gate.shouldPublish(id, fraction: Double(i) / 10_000, now: 10) { accepted += 1 }
        }
        precondition(accepted <= 101 && accepted >= 90)
        precondition(gate.shouldPublish(id, fraction: 1, now: 10))
        precondition(!gate.shouldPublish(id, fraction: 1, now: 11))
        gate.remove(id)
        precondition(!gate.shouldPublish(id, fraction: 0.4, now: 11))
        gate.begin(id)
        precondition(gate.shouldPublish(id, fraction: 0.4, now: 11))
        precondition(!gate.shouldPublish(id, fraction: 0.401, now: 11.1))
        precondition(gate.shouldPublish(id, fraction: 0.401, now: 11.3))
        precondition(!gate.shouldPublish(id, fraction: .nan, now: 12))
        let concurrentID = UUID()
        gate.begin(concurrentID)
        let countLock = NSLock()
        var concurrentAccepted = 0
        DispatchQueue.concurrentPerform(iterations: 10_000) { _ in
            if gate.shouldPublish(concurrentID, fraction: 0.5, now: 20) {
                countLock.lock(); concurrentAccepted += 1; countLock.unlock()
            }
        }
        precondition(concurrentAccepted == 1)
        gate.remove(concurrentID)
        precondition(!gate.shouldPublish(concurrentID, fraction: 1, now: 21))
        print("PASS progress: 10000 burst callbacks -> \(accepted) actor deliveries; concurrent dedup, completion, retry, removal, elapsed time")
    }
}
''')
        for label, root in [('after', ROOT)] + ([('before', args.baseline_root)] if args.baseline_root else []):
            source = (root / 'Prisim/Services/AgentTakeoverController.swift').read_text()
            models = between(source, 'struct MayoChatMessage:', '/// Decoded single-step action')
            models = models.replace('''let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory''', '''let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)''')
            chat_test = 'import Foundation\nextension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }\n' + models + r'''
extension MayoChatStore { static func drainForTest() { ioQueue.sync {} } }
@main struct Run {
    @MainActor static func main() async {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = (0..<30).map { i in MayoChatMessage(role: i % 2 == 0 ? .user : .assistant, text: String(repeating: "abc🌟 ", count: 350)) }
        let sessions = (0..<200).map { i in MayoChatSession(title: "Chat \(i)", createdAt: date, updatedAt: date, pageTitle: "Fixture", messages: messages) }
        var timings: [Double] = []
        for _ in 0..<5 {
            let start = ProcessInfo.processInfo.systemUptime
            MayoChatStore.save(sessions)
            timings.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            MayoChatStore.drainForTest()
        }
        let loaded = MayoChatStore.load()
        precondition(loaded.count == 200 && loaded[199].messages == messages && loaded[0].createdAt == date)
        let replacement = Array(sessions.prefix(1))
        MayoChatStore.save(sessions)
        MayoChatStore.save(replacement)
        let asynchronous = await withCheckedContinuation { continuation in
            MayoChatStore.loadAsync { continuation.resume(returning: $0) }
        }
        precondition(asynchronous.count == 1 && asynchronous[0].title == "Chat 0")
        MayoChatStore.save(sessions)
        MayoChatStore.removeAll()
        MayoChatStore.drainForTest()
        precondition(!FileManager.default.fileExists(atPath: MayoChatStore.fileURL.path))
        precondition(MayoChatStore.load().isEmpty)
        let median = timings.sorted()[timings.count / 2]
        print(String(format: "PASS chat: 200x30 messages, caller median %.3f ms; roundtrip, save order, async read, delete order", median))
    }
}
'''
            reports['chat_' + label] = run_swift(work, 'chat-' + label, chat_test)
        library = (ROOT / 'Prisim/Services/ReadingListManager.swift').read_text()
        bookmark_model = between((ROOT / 'Prisim/Services/BrowserDataManagers.swift').read_text(), 'struct BookmarkItem:', '@MainActor')
        parser_source = between(library, 'enum NetscapeBookmarks {', '/// The exported bookmarks file')
        bulk = library[library.index('extension BookmarksManager {'):]
        reports['bookmarks'] = run_swift(work, 'bookmarks', 'import Foundation\n' + bookmark_model + parser_source + r'''
@MainActor final class BookmarksManager {
    var changes = 0
    var bookmarks: [BookmarkItem] = [] { didSet { changes += 1 } }
}
''' + bulk + r'''
@main struct Run {
    @MainActor static func main() {
        let html = "<A HREF='https://a.test?a=1&amp;b=2' ADD_DATE=\"1700000000\">A &lt;b&gt;</A><A HREF='javascript:alert(1)'>Bad</A>"
        let parsed = NetscapeBookmarks.parse(html)
        precondition(parsed.count == 1 && parsed[0].title == "A <b>" && parsed[0].url == "https://a.test?a=1&b=2")
        precondition(parsed[0].added == Date(timeIntervalSince1970: 1_700_000_000))
        let manager = BookmarksManager()
        let entries = (0..<1000).map { i in (title: "Tab \(i)", url: "https://\(i).test/", added: nil as Date?) }
        precondition(manager.importBookmarks(entries, prepend: true) == 1000)
        precondition(manager.changes == 1 && manager.bookmarks.first?.title == "Tab 999" && manager.bookmarks.last?.title == "Tab 0")
        precondition(manager.importBookmarks(entries, prepend: true) == 0 && manager.changes == 1)
        let duplicate = [(title: "Duplicate", url: " HTTPS://0.TEST/// ", added: nil as Date?)]
        precondition(manager.importBookmarks(duplicate) == 0)
        precondition(manager.importBookmarks([(title: "End", url: "https://end.test", added: nil)]) == 1)
        precondition(manager.bookmarks.last?.title == "End" && manager.changes == 2)
        let roundtrip = NetscapeBookmarks.parse(NetscapeBookmarks.export(manager.bookmarks))
        precondition(roundtrip.count == manager.bookmarks.count)
        print("PASS bookmarks: 1000 additions -> 1 publication/save; order, duplicates, append mode, parser validation, export roundtrip")
    }
}
''')
        dark = (ROOT / 'Prisim/Services/WebsiteDarkMode.swift').read_text()
        loader = between(dark, '    nonisolated static let library:', '\n    /// Whether the build has the library')
        dark = dark.replace(loader, '''    nonisolated(unsafe) static var libraryReadsForTest = 0
    nonisolated static let library: String? = {
        libraryReadsForTest += 1
        return "var DarkReader = {};"
    }()
''')
        reports['dark_reader'] = run_swift(work, 'dark-reader', 'import Combine\n' + dark + r'''
@MainActor final class BrowserTab {
    let id = UUID()
    let webView = WKWebView()
    func refreshPageBackgroundColor() {}
}
@main struct Run {
    @MainActor static func main() {
        let defaults = UserDefaults.standard
        defer {
            defaults.removeObject(forKey: WebsiteDarkMode.globalKey)
            defaults.removeObject(forKey: "ag_websiteDarkModeSites")
        }
        defaults.set(false, forKey: WebsiteDarkMode.globalKey)
        defaults.removeObject(forKey: "ag_websiteDarkModeSites")
        let dark = WebsiteDarkMode.shared
        precondition(dark.userScript() == nil && WebsiteDarkMode.libraryReadsForTest == 0)
        dark.setMode(.off, forHost: "a.test")
        precondition(dark.userScript() == nil && WebsiteDarkMode.libraryReadsForTest == 0)
        dark.setMode(.on, forHost: "a.test")
        let script = dark.userScript()
        precondition(script != nil && WebsiteDarkMode.libraryReadsForTest == 1)
        precondition(dark.userScript() === script)
        dark.setMode(.default, forHost: "a.test")
        precondition(dark.userScript() == nil)
        defaults.set(true, forKey: WebsiteDarkMode.globalKey)
        precondition(dark.userScript() != nil && WebsiteDarkMode.libraryReadsForTest == 1)
        print("PASS dark-reader: zero library reads when off; per-site opt-in, global opt-in, script reuse, disable")
    }
}
''')
        reading = between(library, 'struct ReadingListItem:', '// MARK: - Netscape bookmark files')
        # This fixture tests queue order, not the host keybag. macOS may deny
        # reading UnlessOpen-protected files even after a successful write.
        # Production iOS file protection is unchanged.
        reading = reading.replace(', .completeFileProtectionUnlessOpen', '')
        reports['reading_list'] = run_swift(work, 'reading-list', 'import Foundation\nimport Combine\nimport WebKit\n' + reading + r'''
enum TabSessionStore {
    static var directory: URL? { URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true) }
}
@MainActor final class BrowserTab {
    var isPrivate = false
    var isDisappearing = false
    var showsFavoritesPage = false
    var liveWebView: WKWebView?
}
enum OfflinePageSaver { static let maxSavedPageBytes = 48 * 1024 * 1024 }
final class DiagnosticsManager {
    static let shared = DiagnosticsManager()
    func record(_ message: String, category: String) {}
}
extension ReadingListManager {
    func seedForTest(_ entries: [ReadingListItem]) { isLoaded = true; items = entries; save() }
    static func drainForTest() async {
        await withCheckedContinuation { continuation in ioQueue.async { continuation.resume() } }
    }
    static func indexForTest() -> [ReadingListItem] { loadIndex() }
}
@main struct Run {
    @MainActor static func main() async {
        let manager = ReadingListManager.shared
        let entries = (0..<1200).map { i in ReadingListItem(title: "Item \(i) " + String(repeating: "x", count: 1000), urlString: "https://\(i).test") }
        manager.seedForTest(entries)
        await ReadingListManager.drainForTest()
        precondition(ReadingListManager.indexForTest().map(\.id) == entries.map(\.id))
        manager.setRead(true, for: entries[0])
        manager.setRead(false, for: entries[0])
        await ReadingListManager.drainForTest()
        precondition(!ReadingListManager.indexForTest()[0].isRead)
        manager.remove(entries[0])
        await ReadingListManager.drainForTest()
        precondition(ReadingListManager.indexForTest().count == 1199)
        manager.seedForTest(entries)
        manager.removeAll()
        await ReadingListManager.drainForTest()
        precondition(manager.items.isEmpty && ReadingListManager.indexForTest().isEmpty)
        print("PASS reading-list: 1200-item roundtrip, immutable snapshots, read/unread write order, deletion, Clear All after queued save")
    }
}
''')
        if args.simulator:
            for label, root in [('after', ROOT)] + ([('before', args.baseline_root)] if args.baseline_root else []):
                source = (root / 'Prisim/Services/MayoTheme.swift').read_text()
                store = between(source, 'enum MayoDrawerBackgroundImageStore {', '/// Gentle animated snowflakes')
                store = store.replace('''let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory''', '''let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)''')
                extra = '\nextension MayoDrawerBackgroundImageStore { @MainActor static var generationForTest: Int { generation } }\n' if label == 'after' else ''
                photo_test = 'import Foundation\nimport UIKit\nimport ImageIO\n' + store + extra + r'''
@main struct Run {
    @MainActor static func main() async throws {
        let jpeg: Data = autoreleasepool {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return UIGraphicsImageRenderer(size: CGSize(width: 6000, height: 4000), format: format).image { ctx in
                UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 6000, height: 4000))
            }.jpegData(compressionQuality: 0.9)!
        }
        let start = ProcessInfo.processInfo.systemUptime
        precondition(await MayoDrawerBackgroundImageStore.save(imageData: jpeg))
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        let image = await MayoDrawerBackgroundImageStore.cachedImage(version: 1)!
        let w = image.cgImage!.width, h = image.cgImage!.height
        print("PHOTO dimensions \(w)x\(h); decoded \(image.cgImage!.bytesPerRow * h) bytes; screen scale \(UIScreen.main.scale); elapsed \(elapsed) ms")
'''
                if label == 'after':
                    photo_test += r'''
        precondition(max(w, h) <= 1600 && image.scale == 1)
        let smallFormat = UIGraphicsImageRendererFormat(); smallFormat.scale = 1
        let small = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200), format: smallFormat).image { ctx in
            UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }.jpegData(compressionQuality: 0.9)!
        let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        let oriented = NSMutableData()
        let dest = CGImageDestinationCreateWithData(oriented, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImageFromSource(dest, source, 0, [kCGImagePropertyOrientation: 6] as CFDictionary)
        precondition(CGImageDestinationFinalize(dest))
        precondition(await MayoDrawerBackgroundImageStore.save(imageData: oriented as Data))
        let rotated = await MayoDrawerBackgroundImageStore.cachedImage(version: 2)!
        precondition(rotated.size.height > rotated.size.width && max(rotated.size.width, rotated.size.height) <= 1600)
        precondition(await MayoDrawerBackgroundImageStore.save(imageData: small))
        let thumb = await MayoDrawerBackgroundImageStore.cachedImage(version: 3)!
        precondition(thumb.cgImage!.width == 300 && thumb.cgImage!.height == 200)
        precondition(!(await MayoDrawerBackgroundImageStore.save(imageData: Data([0, 1, 2]))))
        let unchanged = await MayoDrawerBackgroundImageStore.cachedImage(version: 4)!
        precondition(unchanged.size == thumb.size)
        MayoDrawerBackgroundImageStore.remove()
        precondition(await MayoDrawerBackgroundImageStore.cachedImage(version: 5) == nil)
        let generation = MayoDrawerBackgroundImageStore.generationForTest
        let pending = Task { @MainActor in await MayoDrawerBackgroundImageStore.save(imageData: jpeg) }
        while MayoDrawerBackgroundImageStore.generationForTest == generation { await Task.yield() }
        MayoDrawerBackgroundImageStore.remove()
        let lateSave = await pending.value
        precondition(!lateSave)
        let afterRace = await MayoDrawerBackgroundImageStore.cachedImage(version: 6)
        precondition(afterRace == nil)
        // A previous build may have saved a 4800px or full-size JPEG: loading also applies the cap.
        try jpeg.write(to: MayoDrawerBackgroundImageStore.fileURL)
        let legacy = await MayoDrawerBackgroundImageStore.cachedImage(version: 7)!
        precondition(max(legacy.cgImage!.width, legacy.cgImage!.height) <= 1600)
        print("PASS photo: pixel cap, EXIF orientation, small image, invalid input preserves photo, queued deletion, save/remove race, oversized legacy load")
'''
                photo_test += '\n    }\n}\n'
                # Swift precondition's autoclosure cannot itself await.
                import re
                index = 0
                def await_assert(match):
                    nonlocal index
                    index += 1
                    return f'let awaited{index} = {match.group(1)}\n        precondition(awaited{index})'
                photo_test = re.sub(r'precondition\((await MayoDrawerBackgroundImageStore\.save\(imageData: [^)]+\))\)', await_assert, photo_test)
                photo_test = photo_test.replace('precondition(!(await MayoDrawerBackgroundImageStore.save(imageData: Data([0, 1, 2]))))', 'let invalid = await MayoDrawerBackgroundImageStore.save(imageData: Data([0, 1, 2]))\n        precondition(!invalid)')
                photo_test = photo_test.replace('precondition(await MayoDrawerBackgroundImageStore.cachedImage(version: 5) == nil)', 'let removed = await MayoDrawerBackgroundImageStore.cachedImage(version: 5)\n        precondition(removed == nil)')
                reports['photo_' + label] = run_swift(work, 'photo-' + label, photo_test, args.simulator)
                if label == 'after' and args.photo_fixture:
                    import shutil
                    args.photo_fixture.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(work / 'photo-after-fixture/Sparkle/drawer_bg.jpg', args.photo_fixture)
    if args.output:
        args.output.write_text(json.dumps(reports, indent=2) + '\n')


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        print(error.stdout or '')
        print(error.stderr or '')
        raise

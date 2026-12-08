// Tests CSSCompatRewriter and WebTextSanitizer (the `WebCompatPure` block of WebCompatibility.swift).
// Usage: scripts/test_ios15_polyfills.sh (compiles that block together with this file).
import Foundation

var passes = 0, failures = 0
func check(_ name: String, _ actual: String, _ expected: String) {
    if actual == expected { passes += 1 } else { failures += 1; print("FAIL \(name):\n  got      \(actual)\n  expected \(expected)") }
}
func check(_ name: String, _ actual: Int, _ expected: Int) { check(name, String(actual), String(expected)) }

let base = URL(string: "https://cdn.example.com/assets/css/site.css")!
func rw(_ css: String, _ options: CSSCompatRewriter.Options = .all) -> String {
    CSSCompatRewriter.rewrite(css, baseURL: base, options: options).css
}

// overflow: clip
check("overflow clip", rw(".a{overflow:clip}"), ".a{overflow:hidden}")
check("overflow-x clip !important", rw(".a{overflow-x: clip !important;color:red}"), ".a{overflow-x: hidden !important;color:red}")
check("overflow two values", rw(".a{overflow:clip auto}"), ".a{overflow:hidden auto}")
check("text-overflow untouched", rw(".a{text-overflow:clip;overflow:clip}"), ".a{text-overflow:clip;overflow:hidden}")
check("overflow-clip-margin untouched", rw(".a{overflow-clip-margin:4px;overflow:clip}"), ".a{overflow-clip-margin:4px;overflow:hidden}")
check("@supports condition untouched", rw("@supports (overflow:clip){.a{overflow:clip}}"), "@supports (overflow:clip){.a{overflow:hidden}}")

// Viewport units
check("dvh", rw(".a{height:100dvh}"), ".a{height:100vh}")
check("svw lvh min max", rw(".a{width:50svw;height:calc(100lvh - 2px);min-height:10dvmin;max-height:5svmax}"),
      ".a{width:50vw;height:calc(100vh - 2px);min-height:10vmin;max-height:5vmax}")
check("decimal + negative", rw(".a{top:-.5dvh;margin:1.5dvh}"), ".a{top:-.5vh;margin:1.5vh}")
check("tailwind selector intact", rw(".h-\\[100dvh\\]{height:100dvh}"), ".h-\\[100dvh\\]{height:100vh}")
check("custom property name intact", rw(".a{height:var(--h-100dvh)}"), ".a{height:var(--h-100dvh)}")
check("custom property value", rw(":root{--full:100dvh}"), ":root{--full:100vh}")
check("units off", rw(".a{height:100dvh}", [.overflowClip, .colorMix, .lightDark]), ".a{height:100dvh}")
check("media query untouched", rw("@media (min-height:50dvh){.a{height:1dvh}}"), "@media (min-height:50dvh){.a{height:1vh}}")

// color-mix()
check("color-mix 50/50", rw(".a{color:color-mix(in srgb, #ff0000, #0000ff)}"), ".a{color:rgb(128, 0, 128)}")
check("color-mix percent", rw(".a{color:color-mix(in srgb, white 25%, black)}"), ".a{color:rgb(64, 64, 64)}")
check("color-mix transparent", rw(".a{background:color-mix(in srgb, #000 40%, transparent)}"), ".a{background:rgba(0, 0, 0, 0.4)}")
check("color-mix rgb()", rw(".a{color:color-mix(in oklab, rgb(255 0 0 / 50%) 50%, rgba(0,0,255,1))}"), ".a{color:rgba(85, 0, 170, 0.75)}")
check("color-mix var fallback", rw(".a{color:color-mix(in srgb, var(--accent) 20%, white)}"), ".a{color:var(--accent)}")
check("color-mix nested", rw(".a{color:color-mix(in srgb, color-mix(in srgb, #fff, #000), #000)}"), ".a{color:rgb(64, 64, 64)}")
check("color-mix sum < 100", rw(".a{color:color-mix(in srgb, #fff 20%, #000 20%)}"), ".a{color:rgba(128, 128, 128, 0.4)}")

// light-dark()
check("light-dark", rw(".a{color:light-dark(#111, #eee)}"), ".a{color:#111}")
check("light-dark nested", rw(".a{border:1px solid light-dark(rgb(0, 0, 0), white)}"), ".a{border:1px solid rgb(0, 0, 0)}")
check("light-dark in color-mix", rw(".a{color:color-mix(in srgb, light-dark(#fff, #000), #000)}"), ".a{color:rgb(128, 128, 128)}")

// Comments, strings, url()
check("comment untouched", rw("/* overflow:clip; 100dvh */.a{height:100dvh}"), "/* overflow:clip; 100dvh */.a{height:100vh}")
check("string untouched", rw(".a{content:\"100dvh\";height:100dvh}"), ".a{content:\"100dvh\";height:100vh}")
check("relative url absolutised", rw(".a{background:url(../img/x.png);height:1dvh}"),
      ".a{background:url(\"https://cdn.example.com/assets/img/x.png\");height:1vh}")
check("quoted url + data url", rw(".a{background:url('/x.png'),url(data:image/png;base64,AA==);height:1dvh}"),
      ".a{background:url(\"https://cdn.example.com/x.png\"),url(\"data:image/png;base64,AA==\");height:1vh}")
check("@import string", rw("@import \"fonts.css\";.a{overflow:clip}"), "@import \"https://cdn.example.com/assets/css/fonts.css\";.a{overflow:hidden}")
check("non-ASCII kept", rw(".é{content:'→';overflow:clip}"), ".é{content:'→';overflow:hidden}")

// Unchanged input
let plain = ".a{color:red;height:100vh}"
let result = CSSCompatRewriter.rewrite(plain, baseURL: base, options: .all)
check("unchanged text", result.css, plain)
check("unchanged count", result.changes, 0)
check("change count", CSSCompatRewriter.rewrite(".a{overflow:clip;height:1dvh}.b{color:light-dark(red,blue)}", baseURL: base, options: .all).changes, 3)
check("clip-path not counted", CSSCompatRewriter.rewrite(".a{clip-path:none}", baseURL: base, options: .all).changes, 0)

// Big sheet stays fast
let big = String(repeating: ".x{color:red;height:100dvh;background:url(a.png)}\n", count: 20_000)
let start = Date()
let bigResult = CSSCompatRewriter.rewrite(big, baseURL: base, options: .all)
let elapsed = Date().timeIntervalSince(start)
check("big sheet count", bigResult.changes, 20_000)
if elapsed > 5 { failures += 1; print("FAIL big sheet took \(elapsed) s") } else { passes += 1 }
print(String(format: "  (%.1f KB sheet rewritten in %.2f s)", Double(big.utf8.count) / 1024, elapsed))

// WebTextSanitizer
func clean(_ s: String, _ host: String? = nil) -> String { WebTextSanitizer.sanitize(s, pageHost: host) }
check("url", clean("Failed at https://www.example.com/a?b=c line 3"), "Failed at [origin] line 3")
check("www", clean("see www.example.org/x"), "see [origin]")
check("host", clean("Can't reach api.example.io:8443 now"), "Can't reach [origin] now")
check("ip", clean("10.0.0.12:80 refused"), "[origin] refused")
check("curly-quoted host", clean("You might be connecting to a server that is pretending to be “bank.example”."),
      "You might be connecting to a server that is pretending to be [origin].")
check("page host", clean("Error on mysite.internal page", "mysite.internal"), "Error on [origin] page")
check("page host + port", clean("Rejected for localhost:8799 now", "localhost"), "Rejected for [origin] now")
check("www page host", clean("shop.test says no", "www.shop.test"), "[origin] says no")
check("JS member access kept", clean("undefined is not an object (evaluating 'window.foo.bar')"),
      "undefined is not an object (evaluating 'window.foo.bar')")
check("truncated", clean(String(repeating: "a", count: 400)).count, 301)

print((failures > 0 ? "FAILED" : "OK") + ": \(passes) passed, \(failures) failed")
exit(failures > 0 ? 1 : 0)

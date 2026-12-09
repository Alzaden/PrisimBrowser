#!/usr/bin/env python3
"""Builds Prisim's Ad & Tracker Blocker resources from open-source filter lists.

Outputs (in Prisim/Resources/):
  rules_ads.json         WKContentRuleList: network ad blocking (host + URL-path rules, resource types,
                         $domain if-/unless-domain, @@ exceptions as ignore-previous-rules).
  rules_trackers.json    WKContentRuleList: trackers & analytics (host rules are load-type third-party).
  rules_cosmetic.json    WKContentRuleList: generic + if-domain css-display-none element hiding.
  rules_annoyances.json  WKContentRuleList: mobile app-install banners, pop-up / promo overlays (optional toggle).
  rules_scriptlets.json  Per-domain scriptlet table (json-prune, set-constant, abort-on-property-read/-write,
                         remove-attr, remove-class) for ContentBlockerManager's scriptlet engine.
  rules_manifest.json    Content hashes + rule counts; the app derives its versioned WKContentRuleListStore
                         identifiers from these hashes so a list is compiled once per content change.
  tracker_hosts.bin      Hosts blocked outright (drives the per-tab "trackers blocked" count): sorted 64-bit FNV-1a
                         hashes of the lower-cased host names, memory-mapped by the app and binary-searched
                         (see write_tracker_hosts_bin for the format).

Usage:
  python3 scripts/build_filter_lists.py            # download (cached for 12 h in build/filter_cache) and build
  python3 scripts/build_filter_lists.py --offline  # rebuild from the cached downloads only

The bundled lists are deliberately lean (ADS_MAX / TRACKERS_MAX / COSMETIC_MAX / ANNOYANCES_MAX below): ~28k ad +
~22k tracker network rules, ~3k cosmetic and ~3k annoyance rules, scriptlets only for high-traffic sites. Rules are
ranked, not tail-trimmed: curated sources (Peter Lowe, uBO Privacy) first, then generic URL-path rules and rules for
HIGH_IMPACT_SITES, then hosts by how many independent lists block them. The long tail ships as 1-tap "Recommended
Stronger Lists" (AdGuard Mobile / Tracking, uBO Filters, OISD Small) that the app downloads only when switched on.

Sources (all GPLv3 or attribution-only; see THIRD_PARTY_NOTICES.md). Disconnect's list is deliberately not used:
it is CC BY-NC-SA (non-commercial), which is incompatible with Prisim's GPLv3 licence.

WebKit constraints honoured here: <= 150,000 rules per list (we cap at MAX_RULES), url-filter regexes use only
the supported subset (no `|`, `{}`, `\\d`, lookarounds, non-ASCII), `if-domain` and `unless-domain` are never
combined, and no global (unconditioned `.*`) ignore-previous-rules exception is emitted.
"""

import argparse
import hashlib
import json
import os
import re
import sys
import time
import urllib.request
from collections import OrderedDict, defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.join(ROOT, "build", "filter_cache")
OUT = os.path.join(ROOT, "Prisim", "Resources")
MAX_RULES = 140_000          # WebKit hard limit is 150,000; keep headroom.
# Lean bundled defaults: every rule costs compile time on first launch, disk in Library/WebKit/ContentRuleLists and
# matching time on every request; the long tail is available as 1-tap "Recommended Stronger Lists" in Settings.
ADS_MAX = 28_000             # peterlowe + EasyList core ad servers / ad paths
TRACKERS_MAX = 22_000        # EasyPrivacy + uBO Privacy core trackers
# URL-path rules compile 3-4x slower than host rules (and EasyPrivacy has ~10k of them), so the trackers list keeps the
# generic and high-traffic-site ones up to this many and fills the rest of its budget with cheap host rules.
TRACKERS_PATH_MAX = 5_000
COSMETIC_MAX = 3_000         # rules_cosmetic.json rules
COSMETIC_GENERIC_MAX = 2_000 # generic selectors (the part injected into every frame)
ANNOYANCES_MAX = 3_000       # rules_annoyances.json rules (cosmetic + network)
ANNOYANCES_NETWORK_MAX = 1_200
# Total `if-domain` entries across site-specific cosmetic rules: WebKit's compile time and compiled size grow with
# these (16k+ long-tail domains made rules_cosmetic alone a ~1 s / 6.5 MB compile), not with the selector count.
COSMETIC_DOMAIN_BUDGET = 3_500
SELECTORS_PER_RULE = 40      # one bad selector only disables its own group
CACHE_SECONDS = 12 * 3600

SOURCES = OrderedDict([
    ("easylist",           "https://easylist.to/easylist/easylist.txt"),
    ("easyprivacy",        "https://easylist.to/easylist/easyprivacy.txt"),
    ("peterlowe",          "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=nohtml&showintro=0&mimetype=plaintext"),
    ("adguard_mobile",     "https://filters.adtidy.org/extension/safari/filters/11.txt"),
    ("adguard_tracking",   "https://filters.adtidy.org/extension/safari/filters/3.txt"),
    ("adguard_appbanners", "https://filters.adtidy.org/extension/safari/filters/20.txt"),
    ("adguard_popups",     "https://filters.adtidy.org/extension/safari/filters/19.txt"),
    ("ubo_filters",        "https://ublockorigin.github.io/uAssets/filters/filters.txt"),
    ("ubo_privacy",        "https://ublockorigin.github.io/uAssets/filters/privacy.txt"),
])

# Which sources feed which list (in priority order: if a list runs over MAX_RULES, later sources are trimmed).
ADS_SOURCES = ["peterlowe", "easylist"]
TRACKER_SOURCES = ["easyprivacy", "ubo_privacy"]
COSMETIC_SOURCES = ["easylist", "adguard_mobile", "ubo_filters"]
ANNOYANCE_SOURCES = ["adguard_appbanners", "adguard_popups"]
SCRIPTLET_SOURCES = ["easylist", "ubo_filters", "easyprivacy", "ubo_privacy"]
# Sources that are always kept whole (small, hand-curated, very high signal).
PRIORITY_SOURCES = {"peterlowe", "ubo_privacy"}
# AdGuard Mobile / Tracking, uBO Filters (and OISD) are not bundled as network lists: they are the 1-tap
# "Recommended Stronger Lists" in Settings > Privacy > Custom Blocklists. They are still downloaded here, only as
# votes: a host that several independent lists block ranks first when a bundled list is trimmed to its cap.
CONSENSUS_SOURCES = ["easylist", "easyprivacy", "peterlowe", "adguard_mobile", "adguard_tracking", "ubo_filters",
                     "ubo_privacy"]

# High-traffic sites: their site-specific cosmetic / scriptlet / $domain rules are kept, the long tail is dropped.
# Entries also match their subdomains and, for `name.com`, the other ENTITY_TLDS (google.de, amazon.co.uk, ...).
HIGH_IMPACT_SITES = """
google.com youtube.com youtube-nocookie.com youtubekids.com facebook.com instagram.com twitter.com x.com
reddit.com wikipedia.org amazon.com ebay.com yahoo.com bing.com msn.com live.com outlook.com linkedin.com
tiktok.com twitch.tv pinterest.com tumblr.com quora.com stackoverflow.com stackexchange.com github.com
imdb.com fandom.com wikia.com netflix.com spotify.com soundcloud.com vimeo.com dailymotion.com
cnn.com bbc.co.uk bbc.com nytimes.com theguardian.com washingtonpost.com wsj.com forbes.com bloomberg.com
reuters.com apnews.com foxnews.com nbcnews.com cbsnews.com abcnews.go.com usatoday.com huffpost.com
businessinsider.com insider.com cnbc.com theverge.com techcrunch.com wired.com arstechnica.com engadget.com
cnet.com zdnet.com theatlantic.com newyorker.com time.com npr.org politico.com axios.com vox.com buzzfeed.com
dailymail.co.uk mirror.co.uk independent.co.uk telegraph.co.uk thesun.co.uk express.co.uk metro.co.uk
standard.co.uk sky.com news.com.au abc.net.au smh.com.au theage.com.au cbc.ca globalnews.ca nypost.com
latimes.com chicagotribune.com sfgate.com newsweek.com thedailybeast.com slate.com salon.com rollingstone.com
variety.com hollywoodreporter.com deadline.com tmz.com people.com ign.com gamespot.com polygon.com kotaku.com
pcgamer.com eurogamer.net gamesradar.com techradar.com tomsguide.com tomshardware.com androidauthority.com
androidcentral.com macrumors.com 9to5mac.com 9to5google.com appleinsider.com imore.com xda-developers.com
howtogeek.com makeuseof.com lifehacker.com gizmodo.com mashable.com digitaltrends.com pcmag.com
weather.com accuweather.com wunderground.com espn.com cbssports.com bleacherreport.com si.com goal.com
marca.com as.com skysports.com nfl.com nba.com mlb.com walmart.com target.com bestbuy.com etsy.com
aliexpress.com alibaba.com temu.com shein.com wayfair.com homedepot.com lowes.com costco.com ikea.com
booking.com tripadvisor.com expedia.com airbnb.com yelp.com zillow.com craigslist.org indeed.com glassdoor.com
medium.com duckduckgo.com yandex.ru yandex.com mail.ru
vk.com ok.ru rambler.ru baidu.com qq.com weibo.com bilibili.com zhihu.com naver.com daum.net yahoo.co.jp
nicovideo.jp spiegel.de bild.de welt.de focus.de zeit.de faz.net sueddeutsche.de n-tv.de t-online.de chip.de
computerbild.de heise.de golem.de stern.de lemonde.fr lefigaro.fr leparisien.fr 20minutes.fr ouest-france.fr
jeuxvideo.com allocine.fr marmiton.org corriere.it repubblica.it gazzetta.it ilfattoquotidiano.it elpais.com
elmundo.es abc.es lavanguardia.com 20minutos.es nos.nl nu.nl telegraaf.nl ad.nl wp.pl onet.pl interia.pl
o2.pl gazeta.pl globo.com uol.com.br folha.uol.com.br estadao.com.br clarin.com infobae.com milenio.com
eltiempo.com timesofindia.indiatimes.com indiatimes.com hindustantimes.com ndtv.com indianexpress.com
thehindu.com news18.com zeenews.india.com cricbuzz.com espncricinfo.com hurriyet.com.tr sabah.com.tr
milliyet.com.tr aljazeera.com arabnews.com gulfnews.com khaleejtimes.com nikkei.com scmp.com straitstimes.com
allrecipes.com foodnetwork.com webmd.com healthline.com mayoclinic.org merriam-webster.com dictionary.com
thesaurus.com urbandictionary.com genius.com azlyrics.com archive.org dropbox.com docs.google.com
mediafire.com mega.nz 4shared.com scribd.com slideshare.net issuu.com speedtest.net whatismyipaddress.com
""".split()

# Prisim's own additions (kept tiny; upstream lists do the heavy lifting).
EXTRA_SCRIPTLETS = [
    # Mobile YouTube serves ads inside its player JSON; uBO applies the same prune on m.youtube.com.
    ("m.youtube.com,music.youtube.com,youtubekids.com,youtube-nocookie.com",
     ["json-prune", "playerResponse.adPlacements playerResponse.playerAds playerResponse.adSlots adPlacements playerAds adSlots"]),
]
EXTRA_ANNOYANCE_SELECTORS = [
    # Generic "open in app" smart banners.
    ".smartbanner", "#smartbanner", ".smart-banner", "#smart-banner", ".smartbanner-show",
    ".app-banner", "#app-banner", ".open-in-app-banner", ".js-smartbanner",
]

# Google Search ads (`*google.*`, expanded over ENTITY_TLDS): the text-ad blocks, their `data-text-ad` cards and the
# Sponsored shopping / result cards. Plain selectors in one rule; each :has() selector gets a rule of its own, so a
# WebKit without :has() (iOS < 15.4) skips just that rule instead of the whole group.
GOOGLE_AD_SELECTORS = [
    "#tads", "#tadsb", "#bottomads", "#tvcap", "[data-text-ad]", ".commercial-unit-mobile-top",
    ".commercial-unit-mobile-bottom", ".commercial-unit-desktop-top", ".commercial-unit-desktop-rhs", ".pla-unit",
    ".pla-unit-container", "div[data-pla]", "div[role=\"region\"][aria-label=\"Ads\"]",
]
GOOGLE_AD_HAS_SELECTORS = [
    "#rso div.MjjYud:has([data-text-ad])",
    "#rso div.MjjYud:has(.pla-unit)",
    "#center_col div:has(> #tads)",
    "#center_col div:has(> #tadsb)",
    "div[jscontroller]:has(> [data-text-ad])",
    "g-scrolling-carousel:has(.pla-unit)",
    "div[data-hveid]:has(> div > [data-text-ad])",
    "div[role=\"region\"]:has(> [aria-label=\"Sponsored\"])",
]


def google_domains():
    return ["google." + tld for tld in ENTITY_TLDS]


def google_ad_rules():
    trigger = {"url-filter": ".*", "if-domain": webkit_domains(google_domains())}
    rules = [{"trigger": dict(trigger), "action": {"type": "css-display-none", "selector": ", ".join(GOOGLE_AD_SELECTORS)}}]
    for sel in GOOGLE_AD_HAS_SELECTORS:
        rules.append({"trigger": dict(trigger), "action": {"type": "css-display-none", "selector": sel}})
    return rules


def merge_css_rules(rules):
    """Merges css-display-none rules with identical triggers into one selector list (fewer rules, one stylesheet per
    trigger), never across an ignore-previous-rules rule (that would change what the ignore switches off). Groups
    stay <= SELECTORS_PER_RULE selectors, and :has() selectors are never merged into another group."""
    out, open_groups = [], {}
    for r in rules:
        if r["action"]["type"] != "css-display-none":
            if r["action"]["type"] == "ignore-previous-rules":
                open_groups = {}
            out.append(r)
            continue
        sel = r["action"]["selector"]
        if ":has(" in sel:
            out.append(r)
            continue
        key = json.dumps(r["trigger"], sort_keys=True)
        idx = open_groups.get(key)
        if idx is not None:
            current = out[idx]["action"]["selector"]
            if current.count(", ") + sel.count(", ") + 2 <= SELECTORS_PER_RULE:
                out[idx] = {"trigger": out[idx]["trigger"],
                            "action": {"type": "css-display-none", "selector": current + ", " + sel}}
                continue
        open_groups[key] = len(out)
        out.append(r)
    return out


# Common TLDs used to expand uBO/AdGuard entity domains (`example.*`), which WebKit can't express.
ENTITY_TLDS = ["com", "net", "org", "co.uk", "de", "fr", "it", "es", "nl", "pl", "ca", "com.au", "com.br",
               "co.jp", "ru", "in", "se", "ch", "at", "be", "pt", "mx", "com.tr", "co", "io", "to", "tv", "cc"]

RESOURCE_TYPES = {
    "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"], "css": ["style-sheet"],
    "font": ["font"], "media": ["media"], "object": ["media"], "xmlhttprequest": ["raw"], "xhr": ["raw"],
    "subdocument": ["document"], "frame": ["document"], "document": ["document"], "doc": ["document"],
    "ping": ["raw"], "beacon": ["raw"], "websocket": ["websocket"], "other": ["raw"], "popup": ["popup"],
    "svg": ["svg-document"],
}
# `websocket` is its own WebKit resource type (older WebKit folded it into `raw`; ContentBlockerManager rewrites it to
# `raw` and recompiles if a device's WebKit rejects the name).
ALL_TYPES = ["image", "style-sheet", "script", "font", "raw", "websocket", "svg-document", "media", "popup", "document"]
IGNORED_OPTIONS = {"important", "badfilter", "all", "1p", "3p", "first-party", "third-party", "strict1p",
                   "strict3p", "strict-first-party", "strict-third-party", "match-case", "~match-case",
                   "~third-party", "~first-party", "~1p", "~3p", "_", "empty", "mp4", "inline-script", "inline-font"}
# Options that change a request instead of blocking it (or need a runtime WebKit can't provide): skip the rule.
UNSUPPORTED_OPTIONS = {"csp", "removeparam", "queryprune", "redirect-rule", "rewrite", "replace", "header",
                       "permissions", "cookie", "stealth", "jsonprune", "xmlprune", "hls", "network", "app",
                       "urltransform", "uritransform", "method", "to", "denyallow", "ipaddress", "genericblock",
                       "removeheader", "referrerpolicy", "extension", "content", "jsinject", "urlblock", "egg",
                       "specifichide", "shide", "webrtc", "object-subrequest", "cname", "path", "url"}
COSMETIC_EXCEPTION_OPTIONS = {"elemhide", "ehide", "generichide", "ghide"}
# Note: `$all` is NOT here. `@@||host/path$all` allows that URL for every resource type; it is not a site-wide
# allowlist. Only a host-only `@@||example.com^$document` disables blocking on a whole site.
DOCUMENT_EXCEPTION_OPTIONS = {"document", "doc"}

# Procedural / uBO-only cosmetic syntax that WebKit's css-display-none can't apply.
UNSUPPORTED_SELECTOR = re.compile(
    r":(-abp-|has-text|contains|matches-|upward|xpath|remove|style|min-text-length|watch-attr|others|if\b|"
    r"if-not|nth-ancestor|properties|matches-path|matches-css|matches-attr|matches-prop|matches-media|"
    r"shadow|spath|remove-attr|remove-class)", re.I)

SCRIPTLET_ALIASES = {}
for canonical, names in {
    "json-prune": ["json-prune"],
    "set-constant": ["set-constant", "set"],
    "abort-on-property-read": ["abort-on-property-read", "aopr"],
    "abort-on-property-write": ["abort-on-property-write", "aopw"],
    "remove-attr": ["remove-attr", "ra"],
    "remove-class": ["remove-class", "rc"],
}.items():
    for n in names:
        for v in (n, n + ".js", "ubo-" + n, "ubo-" + n + ".js"):
            SCRIPTLET_ALIASES[v] = canonical
SET_CONSTANT_VALUES = {"undefined", "false", "true", "null", "''", '""', "emptyStr", "noopFunc", "trueFunc",
                       "falseFunc", "emptyArr", "emptyObj", "[]", "{}", "yes", "no", "noopPromiseResolve",
                       "noopCallbackFunc", "throwFunc", "-1", "0", "1", "on", "off", ""}


# ---------------------------------------------------------------------------------------------- download

def fetch(name, url, offline):
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, name + ".txt")
    fresh = os.path.exists(path) and time.time() - os.path.getmtime(path) < CACHE_SECONDS
    if not offline and not fresh:
        req = urllib.request.Request(url, headers={"User-Agent": "Prisim-filter-builder/1.0"})
        with urllib.request.urlopen(req, timeout=120) as resp:
            data = resp.read()
        if len(data) < 1000:
            sys.exit(f"{name}: download looks truncated ({len(data)} bytes)")
        with open(path, "wb") as f:
            f.write(data)
    if not os.path.exists(path):
        sys.exit(f"{name}: not cached; run without --offline")
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read().splitlines()


# ---------------------------------------------------------------------------------------------- helpers

def is_ascii(s):
    try:
        s.encode("ascii")
        return True
    except UnicodeEncodeError:
        return False


def norm_domain(d):
    d = d.strip().lower().lstrip(".")
    if not d or "/" in d or ":" in d or " " in d:
        return None
    if not is_ascii(d):
        try:
            d = d.encode("idna").decode("ascii")
        except Exception:
            return None
    if not re.fullmatch(r"[a-z0-9*_.-]+", d) or ".." in d:
        return None
    return d


def expand_domain(d):
    """`example.*` -> example.com, example.de, ...; anything else unchanged."""
    if d.endswith(".*"):
        base = d[:-2]
        if "*" in base:
            return []
        return [base + "." + t for t in ENTITY_TLDS]
    if "*" in d:
        return []
    return [d]


def parse_domain_list(spec, sep):
    """Returns (included, excluded) normalized/expanded domains, or None if unparseable."""
    inc, exc = [], []
    for raw in spec.split(sep):
        raw = raw.strip()
        if not raw:
            continue
        neg = raw.startswith("~")
        d = norm_domain(raw[1:] if neg else raw)
        if d is None:
            if raw.startswith("/"):
                return None  # regex domains
            continue
        (exc if neg else inc).extend(expand_domain(d))
    return inc, exc


def webkit_domains(domains):
    return sorted({"*" + d for d in domains})


def _high_impact_set():
    out = set()
    for site in HIGH_IMPACT_SITES:
        out.add(site)
        if site.endswith(".com") and site.count(".") == 1:
            out.update(site[:-4] + "." + t for t in ENTITY_TLDS)
    return out


HIGH_IMPACT = _high_impact_set()


def is_high_impact(domain):
    labels = domain.lstrip("*").split(".")
    return any(".".join(labels[i:]) in HIGH_IMPACT for i in range(len(labels) - 1))


HOST_TOKEN = re.compile(r"^(?:\|\||0\.0\.0\.0\s+|127\.0\.0\.1\s+)?([a-z0-9][a-z0-9_.-]*\.[a-z]{2,})\^?(?:\$|$)", re.I)


def host_consensus(lists):
    """host -> number of independent lists that block it (or a parent domain of it)."""
    per_source = []
    for lines in lists:
        hosts = set()
        for line in lines:
            m = HOST_TOKEN.match(line.strip())
            if m:
                hosts.add(m.group(1).lower())
        per_source.append(hosts)
    votes = defaultdict(int)
    for hosts in per_source:
        for h in hosts:
            votes[h] += 1

    def score(host):
        labels = host.split(".")
        return max((votes.get(".".join(labels[i:]), 0) for i in range(len(labels) - 1)), default=0)
    return score


HOST_PREFIX = r"^[^:]+://+([^:/]+\.)?"
SPECIAL = set(".+?()[]{}\\$^|")


def pattern_to_regex(pattern):
    """Converts an ABP network pattern into a WebKit url-filter regex, or None if it can't be expressed."""
    if not pattern or not is_ascii(pattern):
        return None
    if pattern.startswith("/") and pattern.endswith("/") and len(pattern) > 2:
        return None  # regex rules: WebKit's subset can't express most of them
    if any(c in pattern for c in "{}[]\\"):
        return None
    out = []
    i = 0
    if pattern.startswith("||"):
        out.append(HOST_PREFIX)
        i = 2
    elif pattern.startswith("|"):
        out.append("^")
        i = 1
    end_anchor = pattern.endswith("|") and not pattern.endswith("||")
    body = pattern[i:-1] if end_anchor else pattern[i:]
    if "|" in body:
        return None
    n = len(body)
    for idx, c in enumerate(body):
        if c == "*":
            out.append(".*")
        elif c == "^":
            if idx == n - 1:
                out.append("([/:?&=].*)?$")  # separator or end of the URL
            else:
                out.append("[/:?&=]")
        elif c in SPECIAL:
            out.append("\\" + c)
        else:
            out.append(c.lower() if c.isalpha() else c)
    if end_anchor and not out[-1].endswith("$"):
        out.append("$")
    regex = "".join(out)
    # Strip redundant leading/trailing wildcards (WebKit matches anywhere).
    while regex.startswith(".*"):
        regex = regex[2:]
    while regex.endswith(".*") and not regex.endswith("\\.*"):
        regex = regex[:-2]
    if regex in ("", "^") or len(regex.replace(".*", "")) < 3:
        return None
    return regex


SEP_END = "([/:?&=].*)?$"  # `^` at the end of a filter: a separator or the end of the URL


def wildcard_positions(regex):
    """Splits off a trailing separator anchor and returns (core, suffix, [offsets of unescaped `.*` in core])."""
    suffix = ""
    core = regex
    if core.endswith(SEP_END):
        core, suffix = core[:-len(SEP_END)], SEP_END
    if core.endswith(".*$") and not core.endswith("\\.*$"):
        core, suffix = core[:-3], ""  # `x.*$` matches exactly what `x` does (url-filter isn't anchored at the end)
    positions, i = [], 0
    while i < len(core):
        if core[i] == "\\":
            i += 2
            continue
        if core.startswith(".*", i):
            positions.append(i)
            i += 2
            continue
        i += 1
    return core, suffix, positions


def strip_mid_wildcards(regex, exception):
    """WebKit compiles every url-filter into one DFA per list: each unanchored mid-pattern `.*` multiplies the
    states it has to keep, so a few hundred of them bloat the compiled bytecode (and compile time) far beyond their
    worth. Block rules with a mid-pattern `.*` are dropped (the budget goes to other rules). Exceptions are cut at
    the first `.*`, a broader allow that can only unblock more, never break a page, provided enough literal text
    (>= 6 characters besides the host prefix) is left to keep it specific."""
    core, suffix, positions = wildcard_positions(regex)
    if not positions:
        return core + suffix
    if not exception:
        return None
    cut = core[:positions[0]]
    literal = cut[len(HOST_PREFIX):] if cut.startswith(HOST_PREFIX) else cut
    if len(literal.replace("\\", "").lstrip("^")) < 6:
        return None
    return cut


OPTIONS_RE = re.compile(r"~?[\w-]+(=[^,]*)?(,~?[\w-]+(=[^,]*)?)*")
HOST_ONLY = re.compile(r"^\|\|([a-z0-9][a-z0-9_.-]*\.[a-z0-9-]+)\^?\|?$", re.I)


def host_regex(host):
    return HOST_PREFIX + re.escape(host).replace("\\-", "-") + "[/:]"


# ---------------------------------------------------------------------------------------------- network

class NetworkRule:
    __slots__ = ("regex", "host", "types", "load", "if_domain", "unless_domain", "case", "exception", "source")

    def key(self):
        return (self.regex, tuple(self.types or ()), self.load, tuple(self.if_domain or ()),
                tuple(self.unless_domain or ()), self.case, self.exception)

    def to_json(self):
        trigger = OrderedDict([("url-filter", self.regex)])
        if self.case:
            trigger["url-filter-is-case-sensitive"] = True
        if self.types:
            trigger["resource-type"] = list(self.types)
        if self.load:
            trigger["load-type"] = [self.load]
        if self.if_domain:
            trigger["if-domain"] = webkit_domains(self.if_domain)
        elif self.unless_domain:
            trigger["unless-domain"] = webkit_domains(self.unless_domain)
        action = {"type": "ignore-previous-rules" if self.exception else "block"}
        return OrderedDict([("trigger", trigger), ("action", action)])


def parse_network(line, source, stats):
    """Parses an ABP/uBO/AdGuard network filter. Returns NetworkRule, ('cosmetic-exception', kind, domains),
    ('document-exception', domains) or None."""
    exception = line.startswith("@@")
    body = line[2:] if exception else line
    options = []
    dollar = body.rfind("$")
    if dollar > 0 and OPTIONS_RE.fullmatch(body[dollar + 1:]):
        options = [o.strip() for o in body[dollar + 1:].split(",") if o.strip()]
        body = body[:dollar]
    rule = NetworkRule()
    rule.exception = exception
    rule.source = source
    rule.case = False
    rule.load = None
    rule.types = None
    rule.if_domain = None
    rule.unless_domain = None
    types, neg_types = set(), set()
    domains = None
    cosmetic_kind = None
    document_exception = False
    for opt in options:
        name, _, value = opt.partition("=")
        name = name.lower()
        neg = name.startswith("~")
        bare = name[1:] if neg else name
        if bare in UNSUPPORTED_OPTIONS:
            stats["skipped-option"] += 1
            return None
        if name in ("third-party", "3p", "~first-party", "~1p", "strict3p", "strict-third-party"):
            rule.load = "third-party"
        elif name in ("first-party", "1p", "~third-party", "~3p", "strict1p", "strict-first-party"):
            rule.load = "first-party"
        elif name == "match-case":
            rule.case = True
        elif bare in ("domain", "from"):
            domains = parse_domain_list(value, "|")
            if domains is None:
                return None
        elif bare in ("redirect",):
            pass  # block it; WebKit can't substitute a surrogate resource
        elif exception and bare in COSMETIC_EXCEPTION_OPTIONS:
            cosmetic_kind = "generic" if bare in ("generichide", "ghide") else "all"
        elif exception and bare in DOCUMENT_EXCEPTION_OPTIONS:
            document_exception = True
            types.update(RESOURCE_TYPES[bare])  # used if this turns out to be a URL/path rule, not site-wide
        elif bare in RESOURCE_TYPES:
            (neg_types if neg else types).update(RESOURCE_TYPES[bare])
        elif bare in IGNORED_OPTIONS or name in IGNORED_OPTIONS:
            pass
        else:
            stats["skipped-unknown-option"] += 1
            return None

    # Site-wide exceptions (`@@||example.com^$document` / `$elemhide`): turned into if-domain ignores — but ONLY
    # when the body is a bare host. A URL/path rule such as `@@||x.com/path$document,domain=google.com` must never
    # become a site-wide allowlist for its `domain=` (that used to switch off all blocking on google.com).
    if cosmetic_kind or document_exception:
        m = HOST_ONLY.match(body)
        host = norm_domain(m.group(1)) if m else None
        if host and "*" not in host:
            if document_exception:
                return ("document-exception", [host])
            return ("cosmetic-exception", cosmetic_kind, [host])
        if cosmetic_kind:
            return None  # page-specific element-hiding exceptions can't be expressed in WebKit
        # Path-scoped $document exception: keep it as an ordinary ignore rule for document loads of that URL.
        if body.strip("*|^") == "":
            return None  # `@@*$document,domain=x` with no URL part would be a whole-site allowlist in disguise

    if types and neg_types:
        types -= neg_types
    elif neg_types:
        types = set(ALL_TYPES) - neg_types
    if types:
        rule.types = sorted(types)
    if domains:
        inc, exc = domains
        if inc and exc:
            # WebKit can't combine if-/unless-domain; drop the excluded subdomains only when they are covered.
            if all(any(e == i or e.endswith("." + i) for i in inc) for e in exc):
                stats["skipped-mixed-domains"] += 1
                return None
        if inc:
            rule.if_domain = sorted(set(inc))
        elif exc:
            rule.unless_domain = sorted(set(exc))

    m = HOST_ONLY.match(body)
    if m:
        host = norm_domain(m.group(1))
        if not host or "*" in host:
            return None
        rule.host = host
        rule.regex = host_regex(host)
        return rule
    rule.host = None
    rule.regex = pattern_to_regex(body)
    if rule.regex is None:
        stats["skipped-pattern"] += 1
        return None
    stripped = strip_mid_wildcards(rule.regex, exception)
    if stripped is None:
        stats["skipped-mid-wildcard"] += 1
        return None
    if stripped != rule.regex:
        stats["trimmed-mid-wildcard-exception"] += 1
        rule.regex = stripped
    return rule


def is_cosmetic(line):
    return any(sep in line for sep in ("##", "#@#", "#?#", "#$#", "#%#", "#@%#", "#@?#", "#@$#", "$$", "$@$"))


def collect_network(source_lines, badfilters):
    """Returns (blocks_by_source, exceptions, cosmetic_exceptions, document_exceptions)."""
    stats = defaultdict(int)
    blocks = OrderedDict()
    exceptions = []
    cosmetic_exc = {"generic": set(), "all": set()}
    document_exc = set()
    for source, lines in source_lines:
        out = []
        for line in lines:
            line = line.strip()
            if not line or line.startswith(("!", "[", "#")) or is_cosmetic(line):
                continue
            if source == "peterlowe":
                host = norm_domain(line)
                if host and "." in host:
                    r = parse_network("||" + host + "^", source, stats)
                    if r:
                        out.append(r)
                continue
            if line in badfilters:
                stats["badfilter"] += 1
                continue
            r = parse_network(line, source, stats)
            if r is None:
                continue
            if isinstance(r, tuple):
                if r[0] == "document-exception":
                    document_exc.update(r[1])
                else:
                    cosmetic_exc[r[1]].update(r[2])
                continue
            (exceptions if r.exception else out).append(r)
        blocks[source] = out
    return blocks, exceptions, cosmetic_exc, document_exc, stats



def collect_badfilters(all_lines):
    bad = set()
    for lines in all_lines:
        for line in lines:
            if "badfilter" in line and "$" in line:
                head, _, opts = line.rpartition("$")
                rest = [o for o in opts.split(",") if o.strip() != "badfilter"]
                bad.add(head + ("$" + ",".join(rest) if rest else ""))
    return bad


def dedupe_hosts(rules):
    """Drops host rules made redundant by a parent-domain rule with the same conditions; dedupes everything."""
    plain = {}
    for r in rules:
        if r.host and not (r.types or r.if_domain or r.unless_domain or r.case):
            plain.setdefault(r.load, set()).add(r.host)
    seen = set()
    out = []
    for r in rules:
        if r.host:
            labels = r.host.split(".")
            parents = {".".join(labels[i:]) for i in range(1, len(labels) - 1)}
            covered = parents & plain.get(r.load, set()) or parents & plain.get(None, set())
            if r.load and r.host in plain.get(None, set()) and not (r.types or r.if_domain or r.unless_domain):
                covered = True
            if covered:
                continue
        k = r.key()
        if k in seen:
            continue
        seen.add(k)
        out.append(r)
    return out


def anchored_host(regex):
    """The host of a `||host/path` rule (its regex starts with HOST_PREFIX), else None."""
    if not regex.startswith(HOST_PREFIX):
        return None
    m = re.match(r"((?:[a-z0-9_-]|\\\.)+)", regex[len(HOST_PREFIX):])
    return m.group(1).replace("\\.", ".") if m else None


def rule_priority(r, consensus):
    """Lower sorts first. Curated sources, then generic URL-path rules and rules scoped to high-traffic sites, then
    hosts by how many independent lists agree on them; site-specific rules for long-tail sites come last."""
    if r.source in PRIORITY_SOURCES:
        return (0, 0)
    scoped = r.if_domain or r.unless_domain
    if r.if_domain and not any(is_high_impact(d) for d in r.if_domain):
        return (4, 0)
    if not r.host:
        host = anchored_host(r.regex)
        if host is None or is_high_impact(host):
            return (1, 0)
        votes = consensus(host) if consensus else 0
        return (2 if votes >= 2 else 4, -votes)
    votes = consensus(r.host) if consensus else 0
    if scoped:
        return (2, -votes)
    return (2 if votes >= 2 else 3, -votes)


def build_network_list(name, blocks_by_source, exceptions, document_exc, third_party_hosts=False,
                       cap=MAX_RULES, consensus=None, path_cap=None):
    rules = []
    for source, rs in blocks_by_source.items():
        for r in rs:
            if third_party_hosts and r.host and r.load is None and not r.if_domain:
                r.load = "third-party"
            rules.append(r)
    rules = dedupe_hosts(rules)
    exc = dedupe_hosts(exceptions)
    budget = min(cap, MAX_RULES) - len(exc) - (1 if document_exc else 0)
    if len(rules) > budget:
        print(f"  {name}: keeping the {budget} highest-signal of {len(rules)} rules (cap {cap})")
        order = sorted(range(len(rules)), key=lambda i: (rule_priority(rules[i], consensus), i))
        keep, paths = set(), 0
        for i in order:
            if len(keep) >= budget:
                break
            if not rules[i].host and rules[i].source not in PRIORITY_SOURCES:
                if path_cap is not None and paths >= path_cap:
                    continue
                paths += 1
            keep.add(i)
        rules = [r for i, r in enumerate(rules) if i in keep]
    out = [r.to_json() for r in rules] + [r.to_json() for r in exc]
    if document_exc:
        out.append({"trigger": {"url-filter": ".*", "if-domain": webkit_domains(document_exc)},
                    "action": {"type": "ignore-previous-rules"}})
    return out, rules


# ---------------------------------------------------------------------------------------------- cosmetic

def selector_ok(sel):
    if not sel or not is_ascii(sel) or len(sel) > 1000:
        return False
    if UNSUPPORTED_SELECTOR.search(sel):
        return False
    if sel.startswith(("+js(", "^", "{")) or "{" in sel or "}" in sel:
        return False
    if sel.count("(") != sel.count(")") or sel.count("[") != sel.count("]"):
        return False
    return True


def collect_cosmetic(source_lines):
    generic = OrderedDict()                 # selector -> None
    generic_exceptions = defaultdict(set)   # selector -> domains where a generic selector must not apply
    specific = defaultdict(set)             # selector -> domains
    exceptions = defaultdict(set)           # selector -> domains (#@#), resolved after collecting everything
    for source, lines in source_lines:
        for line in lines:
            line = line.strip()
            if not line or line.startswith("!"):
                continue
            m = re.match(r"^([^#]*)#(@?)#(.+)$", line)
            if not m:
                continue
            domains_spec, exc, sel = m.group(1), bool(m.group(2)), m.group(3).strip()
            if sel.startswith("+js(") or not selector_ok(sel):
                continue
            if not domains_spec:
                if not exc:
                    generic[sel] = None
                continue
            parsed = parse_domain_list(domains_spec, ",")
            if parsed is None:
                continue
            inc, excl = parsed
            if exc:
                exceptions[sel].update(inc)
            elif inc:
                specific[sel].update(inc)
            elif excl:
                generic[sel] = None
                generic_exceptions[sel].update(excl)
    for sel, doms in exceptions.items():
        if sel in generic:
            generic_exceptions[sel].update(doms)
        if sel in specific:
            specific[sel] -= doms
    return generic, generic_exceptions, specific, {}


def chunks(items, n):
    for i in range(0, len(items), n):
        yield items[i:i + n]


AD_WORDS = re.compile(r"(^|[^a-z])(ad|ads|adv|advert|advertisement|advertising|adsense|adslot|adunit|adbox|"
                      r"adbanner|sponsor|sponsored|banner|promo|dfp|gpt|doubleclick|taboola|outbrain|"
                      r"google_ads|googlead|mgid|revcontent|zergnet)([^a-z]|$)", re.I)


def generic_priority(sel, votes):
    """Lower sorts first: selectors several lists share, then plain ad-named class/id selectors, shortest first."""
    simple = re.fullmatch(r"[#.][\w-]+|\[[\w-]+[\^$*|~]?=\"?[^\]]+\"?\]|[a-z]+[#.][\w-]+", sel) is not None
    return (-votes.get(sel, 1), 0 if AD_WORDS.search(sel) else 1, 0 if simple else 1, len(sel))


def build_cosmetic_list(name, generic, generic_exc, specific, specific_exc, cosmetic_exc, document_exc,
                        max_rules=MAX_RULES, generic_max=None, generic_votes=None, reserve=0,
                        domain_budget=COSMETIC_DOMAIN_BUDGET, extra_rules=()):
    if generic_max is not None and len(generic) > generic_max:
        order = sorted(generic, key=lambda sel: generic_priority(sel, generic_votes or {}))
        keep = set(order[:generic_max])
        print(f"  {name}: keeping {generic_max} of {len(generic)} generic selectors")
        generic = OrderedDict((sel, None) for sel in generic if sel in keep)
    rules = []
    plain = [s for s in generic if s not in generic_exc]
    for group in chunks(plain, SELECTORS_PER_RULE):
        rules.append({"trigger": {"url-filter": ".*"},
                      "action": {"type": "css-display-none", "selector": ", ".join(group)}})
    # Generic selectors with per-site exceptions: grouped by their exception sets.
    by_unless = defaultdict(list)
    for s in generic:
        if s in generic_exc and generic_exc[s]:
            by_unless[tuple(sorted(generic_exc[s]))].append(s)
    for doms, sels in by_unless.items():
        for group in chunks(sels, SELECTORS_PER_RULE):
            rules.append({"trigger": {"url-filter": ".*", "unless-domain": webkit_domains(doms)},
                          "action": {"type": "css-display-none", "selector": ", ".join(group)}})
    # $generichide: drop everything above on those sites (site-specific rules come after, so they still apply).
    if cosmetic_exc.get("generic"):
        rules.append({"trigger": {"url-filter": ".*", "if-domain": webkit_domains(cosmetic_exc["generic"])},
                      "action": {"type": "ignore-previous-rules"}})
    # Site-specific: a selector shared by many sites keeps only its high-traffic domains (tier 0); selectors for
    # long-tail sites only (tier 1) fill what's left of the domain budget, fewest domains first.
    by_domains = defaultdict(list)
    for s, doms in specific.items():
        doms = set(doms) - specific_exc.get(s, set())
        high = {d for d in doms if is_high_impact(d)}
        if high:
            by_domains[(0, tuple(sorted(high)))].append(s)
        elif doms:
            by_domains[(1, tuple(sorted(doms)))].append(s)
    specific_rules = []
    for (tier, doms), sels in by_domains.items():
        for group in chunks(sels, SELECTORS_PER_RULE):
            specific_rules.append(((tier, len(doms), doms),
                                   {"trigger": {"url-filter": ".*", "if-domain": webkit_domains(doms)},
                                    "action": {"type": "css-display-none", "selector": ", ".join(group)}}))
    whole = set(cosmetic_exc.get("all", set())) | set(document_exc)
    budget = max_rules - len(rules) - (1 if whole else 0) - reserve - len(extra_rules)
    specific_rules.sort(key=lambda x: x[0])
    kept, domain_entries = [], 0
    for key, rule in specific_rules:
        if len(kept) >= budget:
            break
        if key[0] > 0 and domain_entries + len(key[2]) > domain_budget:
            continue
        kept.append((key, rule))
        domain_entries += len(key[2])
    print(f"  {name}: keeping {len(kept)} of {len(specific_rules)} site-specific rules "
          f"({domain_entries} domain entries; high-traffic sites first)")
    kept.sort(key=lambda x: x[0][2])
    rules.extend(r for _, r in kept)
    # Prisim's own site rules: after every upstream rule, but before the site-wide ignore below (CSS rules always
    # precede the ignore-previous-rules that may switch them off).
    rules.extend(extra_rules)
    rules = merge_css_rules(rules)
    if whole:
        rules.append({"trigger": {"url-filter": ".*", "if-domain": webkit_domains(whole)},
                      "action": {"type": "ignore-previous-rules"}})
    if len(rules) > MAX_RULES:
        sys.exit(f"{name}: {len(rules)} rules exceeds {MAX_RULES}")
    return rules


# ---------------------------------------------------------------------------------------------- scriptlets

def split_ubo_args(s):
    args, cur, i = [], [], 0
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s) and s[i + 1] == ",":
            cur.append(",")
            i += 2
            continue
        if c == ",":
            args.append("".join(cur).strip())
            cur = []
        else:
            cur.append(c)
        i += 1
    args.append("".join(cur).strip())
    out = []
    for a in args:
        if a in ("''", '""'):
            out.append("emptyStr")
            continue
        if len(a) >= 2 and a[0] == a[-1] and a[0] in "'\"`":
            a = a[1:-1]
        out.append(a)
    return out


def split_adg_args(s):
    return [m.group(2).replace("\\" + m.group(1), m.group(1))
            for m in re.finditer(r"""(['"])((?:\\.|(?!\1).)*)\1""", s)]


def normalize_scriptlet(args):
    if not args:
        return None
    name = SCRIPTLET_ALIASES.get(args[0].strip().lower())
    if not name:
        return None
    rest = list(args[1:])
    if name == "set-constant" and len(rest) >= 2 and rest[1] in ("", "''", '""'):
        rest[1] = "emptyStr"  # an explicit empty-string value, not a missing one
    while rest and rest[-1] == "":
        rest.pop()
    if not rest or not all(is_ascii(a) for a in rest):
        return None
    if name == "set-constant":
        if len(rest) < 2:
            rest.append("undefined")
        value = rest[1]
        if value not in SET_CONSTANT_VALUES and not re.fullmatch(r"-?\d+(\.\d+)?", value):
            return None
        rest = rest[:2]
    elif name == "json-prune":
        rest = rest[:2]
    elif name in ("abort-on-property-read", "abort-on-property-write"):
        rest = rest[:1]
    elif name in ("remove-attr", "remove-class"):
        rest = rest[:3]
    return [name] + rest


def collect_scriptlets(source_lines, extra=(), high_impact_only=False):
    rules = defaultdict(list)       # domain -> [[name, args...]]
    disabled = defaultdict(list)    # domain -> [scriptlet or None (= all)]
    for source, lines in source_lines:
        for line in lines:
            line = line.strip()
            m = re.match(r"^([^#]*)#(@?)#\+js\((.*)\)$", line)
            if m:
                spec, exc, raw = m.groups()
                args = split_ubo_args(raw) if raw.strip() else []
            else:
                m = re.match(r"^([^#]*)#(@?)%#//scriptlet\((.*)\)$", line)
                if not m:
                    continue
                spec, exc, raw = m.groups()
                args = split_adg_args(raw)
            if not spec:
                continue  # generic scriptlets are left out on purpose (zero cost on unmatched sites)
            parsed = parse_domain_list(spec, ",")
            if parsed is None:
                continue
            inc = parsed[0]
            if exc:
                s = normalize_scriptlet(args) if args else None
                for d in inc:
                    disabled[d].append(s)
                continue
            s = normalize_scriptlet(args)
            if not s:
                continue
            for d in inc:
                if s not in rules[d]:
                    rules[d].append(s)
    extra_domains = set()
    for spec, args in extra:
        extra_domains.update(spec.split(","))
        s = normalize_scriptlet(args)
        for d in spec.split(","):
            if s and s not in rules[d]:
                rules[d].append(s)
    for d, items in disabled.items():
        if None in items:
            rules.pop(d, None)
        elif d in rules:
            rules[d] = [s for s in rules[d] if s not in items]
    if high_impact_only:
        before = len(rules)
        rules = {d: v for d, v in rules.items() if is_high_impact(d) or d in extra_domains}
        print(f"  scriptlets: keeping {len(rules)} high-traffic sites of {before}")
    return OrderedDict(sorted((d, v) for d, v in rules.items() if v))


# ---------------------------------------------------------------------------------------------- main

FNV64_OFFSET = 0xCBF29CE484222325
FNV64_PRIME = 0x100000001B3
TRACKER_HOSTS_MAGIC = b"PRTH"
TRACKER_HOSTS_VERSION = 1


def fnv1a64(text):
    """64-bit FNV-1a over the UTF-8 bytes of `text` (must match TrackerHostList.fnv1a64 in Swift)."""
    h = FNV64_OFFSET
    for b in text.encode("utf-8"):
        h ^= b
        h = (h * FNV64_PRIME) & 0xFFFFFFFFFFFFFFFF
    return h


def write_tracker_hosts_bin(hosts, out_dir=None):
    """Writes tracker_hosts.bin: a 16-byte header (b"PRTH", u32 version, u32 count, u32 reserved; little-endian)
    followed by `count` sorted, de-duplicated little-endian u64 FNV-1a hashes of the lower-cased hosts. The app
    memory-maps the file (Data(contentsOf:options: .mappedIfSafe)) and binary-searches it, so there is no
    launch-time parsing and no per-host heap allocation. Returns (count, bytes)."""
    import struct
    hashes = sorted({fnv1a64(h.strip().lower()) for h in hosts if h.strip() and not h.startswith("#")})
    blob = TRACKER_HOSTS_MAGIC + struct.pack("<III", TRACKER_HOSTS_VERSION, len(hashes), 0)
    blob += struct.pack("<%dQ" % len(hashes), *hashes)
    path = os.path.join(out_dir or OUT, "tracker_hosts.bin")
    with open(path, "wb") as f:
        f.write(blob)
    return len(hashes), len(blob)


def write_json(name, obj):
    path = os.path.join(OUT, name)
    data = json.dumps(obj, separators=(",", ":"), ensure_ascii=True)
    with open(path, "w", encoding="ascii") as f:
        f.write(data)
    return hashlib.sha256(data.encode()).hexdigest()[:16], len(data)


def validate(rules, name):
    for r in rules:
        t = r["trigger"]
        f = t["url-filter"]
        assert is_ascii(f) and "|" not in f and "{" not in f, (name, f)
        assert not ("if-domain" in t and "unless-domain" in t), (name, r)
        if r["action"]["type"] == "ignore-previous-rules" and f == ".*":
            assert "if-domain" in t, (name, "global ignore-previous-rules", r)
        assert not wildcard_positions(f)[2] or f == ".*", (name, "mid-pattern .*", f)
        assert set(t.get("resource-type", [])) <= set(ALL_TYPES), (name, r)
    assert len(rules) <= 150_000, (name, len(rules))
    # No element-hiding rule may come after the list's final site-wide ignore (it would escape that allowlist).
    last_css = max((i for i, r in enumerate(rules) if r["action"]["type"] == "css-display-none"), default=-1)
    last_ign = max((i for i, r in enumerate(rules) if r["action"]["type"] == "ignore-previous-rules"
                    and r["trigger"]["url-filter"] == ".*" and "if-domain" in r["trigger"]), default=-1)
    if last_css >= 0 and name in ("cosmetic",):
        assert last_css < last_ign or last_ign < 0, (name, "css after the final site-wide ignore")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--offline", action="store_true", help="use cached downloads only")
    args = ap.parse_args()

    lists = OrderedDict((n, fetch(n, u, args.offline)) for n, u in SOURCES.items())
    for n, l in lists.items():
        print(f"  {n:20s} {len(l):7d} lines")
    badfilters = collect_badfilters(lists.values())

    def src(names):
        return [(n, lists[n]) for n in names]

    # Each list only carries the @@ exceptions (and site-wide $document/$elemhide exceptions) from its own sources,
    # so one list's allowlist can't weaken another list or eat into its rule budget.
    ads_blocks, ads_exc, ads_cos_exc, ads_doc_exc, ads_stats = collect_network(src(ADS_SOURCES), badfilters)
    trk_blocks, trk_exc, _, trk_doc_exc, trk_stats = collect_network(src(TRACKER_SOURCES), badfilters)
    ann_blocks, ann_exc, ann_cos_exc, ann_doc_exc, _ = collect_network(src(ANNOYANCE_SOURCES), badfilters)
    print(f"  exceptions: ads={len(ads_exc)} trackers={len(trk_exc)} annoyances={len(ann_exc)}; "
          f"site-wide $document: ads={len(ads_doc_exc)} trackers={len(trk_doc_exc)} annoyances={len(ann_doc_exc)}")

    consensus = host_consensus([lists[n] for n in CONSENSUS_SOURCES])
    ads_json, ads_rules = build_network_list("ads", ads_blocks, ads_exc, ads_doc_exc, cap=ADS_MAX,
                                             consensus=consensus)
    # A tracker host that's already blocked in the ads list doesn't need a second rule.
    ads_hosts = {r.host for r in ads_rules if r.host and not (r.types or r.if_domain or r.unless_domain or r.load)}
    for s in trk_blocks:
        trk_blocks[s] = [r for r in trk_blocks[s] if not (r.host and r.host in ads_hosts and not r.if_domain)]
    trk_json, trk_rules = build_network_list("trackers", trk_blocks, trk_exc, trk_doc_exc,
                                             third_party_hosts=True, cap=TRACKERS_MAX, consensus=consensus,
                                             path_cap=TRACKERS_PATH_MAX)

    # Element hiding: site-wide $elemhide/$document exceptions from every cosmetic source apply (they only ever
    # switch hiding off). Generic selectors that several lists share rank first.
    _, _, cos_cos_exc, cos_doc_exc, _ = collect_network(src(COSMETIC_SOURCES), badfilters)
    generic_votes = defaultdict(int)
    for n in COSMETIC_SOURCES:
        for sel in collect_cosmetic(src([n]))[0]:
            generic_votes[sel] += 1
    g, ge, sp, spe = collect_cosmetic(src(COSMETIC_SOURCES))
    # Google Search keeps its ads even if a list has a site-wide google.* element-hiding exception.
    cos_doc_exc = {d for d in cos_doc_exc if not d.startswith("google.")}
    cos_cos_exc["all"] = {d for d in cos_cos_exc["all"] if not d.startswith("google.")}
    cos_json = build_cosmetic_list("cosmetic", g, ge, sp, spe, cos_cos_exc, cos_doc_exc, max_rules=COSMETIC_MAX,
                                   generic_max=COSMETIC_GENERIC_MAX, generic_votes=generic_votes,
                                   extra_rules=google_ad_rules())

    # Network rules after the cosmetic ones, so the cosmetic $generichide ignores can't touch them.
    ann_net, _ = build_network_list("annoyances", ann_blocks, ann_exc, ann_doc_exc, cap=ANNOYANCES_NETWORK_MAX)
    ag, age, asp, aspe = collect_cosmetic(src(ANNOYANCE_SOURCES))
    for s in EXTRA_ANNOYANCE_SELECTORS:
        ag[s] = None
    ann_cos = build_cosmetic_list("annoyances", ag, age, asp, aspe, ann_cos_exc, ann_doc_exc,
                                  max_rules=ANNOYANCES_MAX, reserve=len(ann_net))
    ann_json = ann_cos + ann_net

    scriptlets = collect_scriptlets(src(SCRIPTLET_SOURCES), EXTRA_SCRIPTLETS, high_impact_only=True)
    ann_scriptlets = collect_scriptlets(src(ANNOYANCE_SOURCES), high_impact_only=True)

    manifest = OrderedDict([("generated", time.strftime("%Y-%m-%d")), ("lists", OrderedDict())])
    for name, rules in (("ads", ads_json), ("trackers", trk_json), ("cosmetic", cos_json), ("annoyances", ann_json)):
        validate(rules, name)
        sha, size = write_json(f"rules_{name}.json", rules)
        manifest["lists"][name] = OrderedDict([("sha", sha), ("rules", len(rules)), ("bytes", size)])
        print(f"  rules_{name}.json: {len(rules):6d} rules, {size / 1e6:.1f} MB")
    sha, size = write_json("rules_scriptlets.json", {"sites": scriptlets, "annoyances": ann_scriptlets})
    manifest["scriptlets"] = OrderedDict([("sha", sha), ("sites", len(scriptlets) + len(ann_scriptlets)),
                                          ("bytes", size)])
    print(f"  rules_scriptlets.json: {len(scriptlets)} + {len(ann_scriptlets)} sites, {size / 1e3:.0f} KB")
    write_json("rules_manifest.json", manifest)

    # Hosts blocked outright, for the "trackers blocked" count.
    hosts = sorted({r.host for r in ads_rules + trk_rules if r.host and not (r.if_domain or r.unless_domain)})
    count, size = write_tracker_hosts_bin(hosts)
    print(f"  tracker_hosts.bin: {count} hosts, {size / 1e3:.0f} KB")
    for label, st in (("ads", ads_stats), ("trackers", trk_stats)):
        print(f"  skipped ({label}): " + ", ".join(f"{k}={v}" for k, v in sorted(st.items())))


if __name__ == "__main__":
    main()

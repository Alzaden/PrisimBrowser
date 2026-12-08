// Tests Pre164WebKitPolyfills (WebCompatibility.swift) on its own, i.e. the iOS 16.0–16.3 case, with the natives
// removed. Usage: scripts/test_ios15_polyfills.sh (runs this under node and macOS JavaScriptCore `jsc`).
// Expects `PRE164_SOURCE` and `LEGACY_SOURCE` (strings) to be defined before this file runs.
var G = globalThis;
var log = typeof console !== 'undefined' ? function (m) { console.log(m); } : print;
var failures = 0, passes = 0;
function same(a, b) { return JSON.stringify(a) === JSON.stringify(b); }
function check(name, actual, expected) {
  if (same(actual, expected)) { passes++; } else { failures++; log('FAIL ' + name + ': got ' + JSON.stringify(actual) + ', expected ' + JSON.stringify(expected)); }
}
function throwsType(name, fn, type) {
  try { fn(); failures++; log('FAIL ' + name + ': did not throw'); }
  catch (e) { if (!type || e instanceof type || e.name === type.name) passes++; else { failures++; log('FAIL ' + name + ': threw ' + e.name); } }
}

var natives = {};
function strip(obj, key, label) { if (obj && key in obj) { natives[label] = obj[key]; delete obj[key]; } }
['toReversed', 'toSorted', 'toSpliced', 'with'].forEach(function (k) { strip(Array.prototype, k, 'Array.' + k); });
strip(Promise, 'withResolvers', 'Promise.withResolvers');
if (typeof URL === 'function') strip(URL, 'canParse', 'URL.canParse');
if (typeof AbortSignal === 'function') strip(AbortSignal, 'timeout', 'AbortSignal.timeout');
strip(G, 'requestIdleCallback', 'requestIdleCallback');
strip(G, 'cancelIdleCallback', 'cancelIdleCallback');
check('stripped', typeof [].toSorted + typeof Promise.withResolvers + typeof G.requestIdleCallback, 'undefinedundefinedundefined');

// Load twice: the second run must not redefine anything.
(0, eval)(PRE164_SOURCE);
var firstToSorted = Array.prototype.toSorted;
(0, eval)(PRE164_SOURCE);
check('idempotent', Array.prototype.toSorted === firstToSorted, true);

// Doesn't overwrite an existing implementation.
var marker = function () { return 'native'; };
Promise.withResolvers = marker;
(0, eval)(PRE164_SOURCE);
check('no overwrite', Promise.withResolvers === marker, true);
delete Promise.withResolvers;
(0, eval)(PRE164_SOURCE);

// iOS 15 order (Legacy first, then Pre164): no conflicts, every method defined once and non-enumerable.
(0, eval)(LEGACY_SOURCE);
(0, eval)(PRE164_SOURCE);
check('array methods non-enumerable', Object.keys(Array.prototype).length, 0);
var forIn = []; for (var key in [1]) forIn.push(key);
check('for-in clean', forIn, ['0']);
check('global non-enumerable', Object.keys(G).indexOf('requestIdleCallback'), -1);
check('names', [[].toSorted.name, [].with.name, Promise.withResolvers.name, G.requestIdleCallback.name], ['toSorted', 'with', 'withResolvers', 'requestIdleCallback']);
check('lengths', [[].toSorted.length, [].with.length, [].toSpliced.length], [1, 2, 2]);
check('unscopables', Array.prototype[Symbol.unscopables].toSpliced, true);

// Array change-by-copy
var arr = [3, 1, 2];
check('toSorted', [arr.toSorted(), arr], [[1, 2, 3], [3, 1, 2]]);
check('toSorted cmp', arr.toSorted(function (a, b) { return b - a; }), [3, 2, 1]);
throwsType('toSorted bad cmp', function () { arr.toSorted(1); }, TypeError);
check('toReversed', [arr.toReversed(), arr], [[2, 1, 3], [3, 1, 2]]);
check('toReversed array-like', Array.prototype.toReversed.call({ length: 2, 0: 'a', 1: 'b' }), ['b', 'a']);
check('toSpliced', [arr.toSpliced(0, 1, 'x', 'y'), arr], [['x', 'y', 1, 2], [3, 1, 2]]);
check('with', [arr.with(1, 9), arr.with(-1, 8), arr], [[3, 9, 2], [3, 1, 8], [3, 1, 2]]);
throwsType('with range', function () { arr.with(3, 0); }, RangeError);
throwsType('with null this', function () { Array.prototype.with.call(null, 0, 0); }, TypeError);
if (natives['Array.toSorted']) check('toSorted vs native', [5, 1, 4].toSorted(), natives['Array.toSorted'].call([5, 1, 4]));
if (natives['Array.with']) check('with vs native', [1, 2].with(-2, 0), natives['Array.with'].call([1, 2], -2, 0));

// URL.canParse
if (typeof URL === 'function') {
  check('canParse', [URL.canParse('https://example.com/'), URL.canParse('nope'), URL.canParse('/a', 'https://example.com')], [true, false, true]);
}

var pending = 2;
function finish() {
  if (--pending > 0) return;
  log((failures ? 'FAILED' : 'OK') + ': ' + passes + ' passed, ' + failures + ' failed');
  if (failures && typeof process !== 'undefined') process.exitCode = 1;
  if (failures && typeof quit === 'function') quit(1);
}

// Promise.withResolvers (incl. subclass `this`)
var r = Promise.withResolvers();
check('withResolvers shape', [r.promise instanceof Promise, typeof r.resolve, typeof r.reject], [true, 'function', 'function']);
function MyPromise(executor) { return new Promise(executor); }
var sub = Promise.withResolvers.call(MyPromise);
check('withResolvers this', sub.promise instanceof Promise, true);
var rejected = Promise.withResolvers();
rejected.reject(new Error('no'));
rejected.promise.catch(function (e) { check('withResolvers reject', e.message, 'no'); });
r.resolve(42);
r.promise.then(function (v) {
  check('withResolvers resolve', v, 42);
  finish();
});

// requestIdleCallback / cancelIdleCallback
if (typeof setTimeout === 'function') {
  throwsType('rIC needs a function', function () { G.requestIdleCallback(null); }, TypeError);
  var cancelled = false;
  // jsc has setTimeout but no clearTimeout (browsers always have both).
  if (typeof clearTimeout === 'function') {
    var cancelID = G.requestIdleCallback(function () { cancelled = true; });
    G.cancelIdleCallback(cancelID);
  }
  G.requestIdleCallback(function (deadline) {
    var remaining = deadline.timeRemaining();
    check('rIC deadline', [typeof deadline.didTimeout, remaining > 0 && remaining <= 50], ['boolean', true]);
    setTimeout(function () {
      check('cancelIdleCallback', cancelled, false);
      finish();
    }, 20);
  }, { timeout: 1000 });
} else {
  finish();
}

// AbortSignal.timeout (node only: no AbortSignal in jsc)
if (typeof AbortSignal === 'function') {
  pending++;
  var timed = AbortSignal.timeout(10);
  setTimeout(function () {
    check('AbortSignal.timeout', [timed.aborted, timed.reason && timed.reason.name], [true, 'TimeoutError']);
    finish();
  }, 50);
}

// adoptedStyleSheets: needs a DOM; covered by the simulator check (-AGSimulateLegacyWebKit, see PROJECT_MEMORY.md).
check('no DOM: adopted guard', typeof document === 'undefined' || 'adoptedStyleSheets' in Document.prototype, true);

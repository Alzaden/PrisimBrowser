// Tests the iOS 16.4–17.4 polyfill tiers on their own (WebCompatibility.swift), with the natives removed:
//   TIER = '16.4' → Pre17SetMethodsPolyfill + Pre174WebKitPolyfills (iOS 16.4–16.7)
//   TIER = '17.0' → Pre174WebKitPolyfills only (iOS 17.0–17.3: native Set methods must stay untouched)
// Usage: scripts/test_ios15_polyfills.sh (runs this under node and macOS JavaScriptCore `jsc`).
// Expects `TIER`, `PRE17_SOURCE` and `PRE174_SOURCE` (strings) to be defined before this file runs.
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

var SET_METHODS = ['union', 'intersection', 'difference', 'symmetricDifference', 'isSubsetOf', 'isSupersetOf', 'isDisjointFrom'];
var natives = {};
function strip(obj, key, label) { if (obj && key in obj) { natives[label] = obj[key]; delete obj[key]; } }
strip(Promise, 'withResolvers', 'Promise.withResolvers');
if (typeof AbortSignal === 'function') strip(AbortSignal, 'any', 'AbortSignal.any');
var nativeSetUnion = Set.prototype.union;
if (TIER === '16.4') SET_METHODS.forEach(function (k) { strip(Set.prototype, k, 'Set.' + k); });

// Load twice: the second run must not redefine anything.
if (TIER === '16.4') (0, eval)(PRE17_SOURCE);
(0, eval)(PRE174_SOURCE);
var firstWR = Promise.withResolvers, firstUnion = Set.prototype.union;
if (TIER === '16.4') (0, eval)(PRE17_SOURCE);
(0, eval)(PRE174_SOURCE);
check('idempotent', [Promise.withResolvers === firstWR, Set.prototype.union === firstUnion], [true, true]);
if (TIER === '17.0') check('native Set methods untouched', Set.prototype.union === nativeSetUnion, true);

// Doesn't overwrite an existing implementation.
var marker = function () { return 'native'; };
Promise.withResolvers = marker;
(0, eval)(PRE174_SOURCE);
check('no overwrite', Promise.withResolvers === marker, true);
Promise.withResolvers = firstWR;

check('non-enumerable', [Object.keys(Set.prototype).length, Object.keys(Promise).indexOf('withResolvers')], [0, -1]);
check('names', [Promise.withResolvers.name].concat(typeof Set.prototype.union === 'function' ? [Set.prototype.union.name] : []),
  ['withResolvers'].concat(typeof Set.prototype.union === 'function' ? ['union'] : []));

// Set methods (polyfilled on 16.4, native on 17.0 where the engine has them)
if (typeof Set.prototype.union === 'function') {
  var S = function (a) { return new Set(a); };
  var A = function (s) { return Array.from(s).sort(); };
  var a = S([1, 2, 3]), b = S([3, 4]);
  check('union', A(a.union(b)), [1, 2, 3, 4]);
  check('intersection', [A(a.intersection(b)), A(b.intersection(a)), A(S([1, 2, 3, 4, 5]).intersection(S([5])))], [[3], [3], [5]]);
  check('difference', [A(a.difference(b)), A(S([1, 2, 3, 4, 5]).difference(S([1])))], [[1, 2], [2, 3, 4, 5]]);
  check('symmetricDifference', A(a.symmetricDifference(b)), [1, 2, 4]);
  check('isSubsetOf', [S([1, 2]).isSubsetOf(a), a.isSubsetOf(S([1, 2]))], [true, false]);
  check('isSupersetOf', [a.isSupersetOf(S([1, 2])), a.isSupersetOf(b)], [true, false]);
  check('isDisjointFrom', [a.isDisjointFrom(S([7])), a.isDisjointFrom(b), S([1, 2, 3, 4]).isDisjointFrom(S([9]))], [true, false, true]);
  check('originals untouched', [A(a), A(b)], [[1, 2, 3], [3, 4]]);
  var setLike = { size: 2, has: function (v) { return v === 1 || v === 5; }, keys: function () { return [1, 5][Symbol.iterator](); } };
  check('set-like', [A(a.union(setLike)), A(a.intersection(setLike)), a.isSupersetOf(setLike)], [[1, 2, 3, 5], [1], false]);
  check('map as set-like', A(a.difference(new Map([[1, 'x']]))), [2, 3]);
  check('-0 canonical', Object.is(Array.from(S().union(S([-0])))[0], 0), true);
  var closed = false;
  var early = { size: 2, has: function () { return false; }, keys: function () {
    var i = 0; return { next: function () { return { done: false, value: 99 + i++ }; }, 'return': function () { closed = true; return {}; } };
  } };
  check('superset stops early + closes', [a.isSupersetOf(early), closed], [false, true]);
  throwsType('array not set-like', function () { a.union([1]); }, TypeError);
  throwsType('negative size', function () { a.union({ size: -1, has: function () {}, keys: function () {} }); }, RangeError);
  throwsType('non-Set this', function () { Set.prototype.isSubsetOf.call(new Map(), a); }, TypeError);
  if (natives['Set.isDisjointFrom']) check('vs native', a.isDisjointFrom(b), natives['Set.isDisjointFrom'].call(a, b));
} else {
  log('(Set methods not native in this engine: 17.0 tier checks skipped)');
}

var pending = 1;
function finish() {
  if (--pending > 0) return;
  log((failures ? 'FAILED' : 'OK') + ': ' + passes + ' passed, ' + failures + ' failed');
  if (failures && typeof process !== 'undefined') process.exitCode = 1;
  if (failures && typeof quit === 'function') quit(1);
}

// AbortSignal.any (node only: no AbortSignal in jsc)
if (typeof AbortSignal === 'function' && typeof AbortController === 'function') {
  var p1 = new AbortController(), p2 = new AbortController();
  var any = AbortSignal.any([p1.signal, p2.signal]);
  check('any pending', any.aborted, false);
  p2.abort('second');
  p1.abort('first');
  check('any first reason wins', [any.aborted, any.reason], [true, 'second']);
  var pre = new AbortController(); pre.abort('early');
  check('any already aborted', AbortSignal.any([new AbortController().signal, pre.signal]).reason, 'early');
  check('any empty', AbortSignal.any([]).aborted, false);
  throwsType('any non-iterable', function () { AbortSignal.any(5); }, TypeError);
  throwsType('any non-signal', function () { AbortSignal.any([{}]); }, TypeError);
  if (natives['AbortSignal.any']) check('any vs native', natives['AbortSignal.any']([pre.signal]).reason, AbortSignal.any([pre.signal]).reason);
} else {
  log('(AbortSignal not available in this engine: skipped)');
}

// Promise.withResolvers
var r = Promise.withResolvers();
check('withResolvers shape', [r.promise instanceof Promise, typeof r.resolve, typeof r.reject], [true, 'function', 'function']);
r.resolve(7);
r.promise.then(function (v) { check('withResolvers resolve', v, 7); finish(); });

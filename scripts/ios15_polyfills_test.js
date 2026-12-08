// Tests LegacyWebKitPolyfills (ContentBlockerManager.swift) with the native built-ins removed.
// Usage: scripts/test_ios15_polyfills.sh   (runs this under node and macOS JavaScriptCore `jsc`).
// Expects `POLYFILL_SOURCE` (string) to be defined before this file runs.
var G = globalThis;
var log = typeof console !== 'undefined' ? function (m) { console.log(m); } : print;
var failures = 0, passes = 0;
function same(a, b) { return JSON.stringify(a) === JSON.stringify(b) && (a !== a) === (b !== b); }
function check(name, actual, expected) {
  if (same(actual, expected)) { passes++; } else { failures++; log('FAIL ' + name + ': got ' + JSON.stringify(actual) + ', expected ' + JSON.stringify(expected)); }
}
function throwsType(name, fn, type) {
  try { fn(); failures++; log('FAIL ' + name + ': did not throw'); }
  catch (e) { if (!type || e instanceof type || e.name === type.name) passes++; else { failures++; log('FAIL ' + name + ': threw ' + e.name); } }
}

// Keep natives to compare against, then delete them.
var TAP = Object.getPrototypeOf(Int8Array.prototype);
var natives = {};
function strip(obj, key, label) { if (obj && key in obj) { natives[label] = obj[key]; delete obj[key]; } }
['at', 'findLast', 'findLastIndex', 'toReversed', 'toSorted', 'toSpliced', 'with'].forEach(function (k) { strip(Array.prototype, k, 'Array.' + k); });
['at', 'findLast', 'findLastIndex', 'toReversed', 'toSorted', 'with'].forEach(function (k) { strip(TAP, k, 'TA.' + k); });
strip(String.prototype, 'at', 'String.at');
strip(Object, 'hasOwn', 'Object.hasOwn');
strip(G, 'structuredClone', 'structuredClone');
['union', 'intersection', 'difference', 'symmetricDifference', 'isSubsetOf', 'isSupersetOf', 'isDisjointFrom'].forEach(function (k) { strip(Set.prototype, k, 'Set.' + k); });
if (typeof URL === 'function') strip(URL, 'canParse', 'URL.canParse');
if (typeof AbortSignal === 'function') { strip(AbortSignal, 'timeout', 'AbortSignal.timeout'); strip(AbortSignal, 'any', 'AbortSignal.any'); }
var cryptoProto = typeof Crypto === 'function' ? Crypto.prototype : (G.crypto || null);
if (cryptoProto) strip(cryptoProto, 'randomUUID', 'randomUUID');
if (G.crypto && 'randomUUID' in G.crypto) strip(G.crypto, 'randomUUID', 'randomUUID.own');

check('stripped', typeof [].at + typeof Object.hasOwn + typeof new Set().union, 'undefinedundefinedundefined');

// Load the polyfill.
(0, eval)(POLYFILL_SOURCE);

// Guard: does not overwrite an existing implementation.
var marker = function () { return 'native'; };
Array.prototype.findLast = marker;
(0, eval)(POLYFILL_SOURCE);
check('no overwrite', Array.prototype.findLast === marker, true);
delete Array.prototype.findLast;
(0, eval)(POLYFILL_SOURCE);

// Non-enumerable, named.
check('non-enumerable', Object.keys(Array.prototype).length, 0);
var forIn = []; for (var key in [1]) forIn.push(key);
check('for-in clean', forIn, ['0']);
check('name', [].with.name, 'with');
check('length', [].at.length + '/' + [].with.length + '/' + Object.hasOwn.length, '1/2/2');

// Array
var arr = [1, 2, 3, 4, 5];
check('at', [arr.at(0), arr.at(-1), arr.at(5), arr.at(-6), arr.at(1.7), arr.at('2'), arr.at(NaN)], [1, 5, undefined, undefined, 2, 3, 1]);
check('at array-like', Array.prototype.at.call({ length: 2, 0: 'a', 1: 'b' }, -1), 'b');
check('findLast', arr.findLast(function (x) { return x % 2 === 0; }), 4);
check('findLast none', arr.findLast(function () { return false; }), undefined);
check('findLastIndex', arr.findLastIndex(function (x) { return x < 3; }), 1);
check('findLastIndex none', arr.findLastIndex(function () { return false; }), -1);
var ctx = { n: 3 };
check('findLast thisArg', arr.findLast(function (x) { return x === this.n; }, ctx), 3);
throwsType('findLast non-fn', function () { arr.findLast(1); }, TypeError);
check('toReversed', [arr.toReversed(), arr], [[5, 4, 3, 2, 1], [1, 2, 3, 4, 5]]);
check('toSorted', [[3, 1, 2].toSorted(), [3, 1, 10].toSorted(function (a, b) { return b - a; })], [[1, 2, 3], [10, 3, 1]]);
throwsType('toSorted bad cmp', function () { [1].toSorted('x'); }, TypeError);
check('toSorted sparse', [, 2, 1].toSorted().length, 3);
check('toSpliced', [arr.toSpliced(1, 2, 'a', 'b', 'c'), arr.toSpliced(2), arr.toSpliced(), arr.toSpliced(-1, 1), arr], [[1, 'a', 'b', 'c', 4, 5], [1, 2], [1, 2, 3, 4, 5], [1, 2, 3, 4], [1, 2, 3, 4, 5]]);
check('with', [arr.with(0, 9), arr.with(-1, 9), arr], [[9, 2, 3, 4, 5], [1, 2, 3, 4, 9], [1, 2, 3, 4, 5]]);
throwsType('with range', function () { arr.with(5, 0); }, RangeError);
throwsType('with range neg', function () { arr.with(-6, 0); }, RangeError);
throwsType('at null this', function () { Array.prototype.at.call(null, 0); }, TypeError);
check('unscopables', Array.prototype[Symbol.unscopables].toSorted, true);
if (natives['Array.toSpliced']) check('toSpliced vs native', arr.toSpliced(1, 1, 'x'), natives['Array.toSpliced'].call(arr, 1, 1, 'x'));

// String
check('String.at', ['abc'.at(0), 'abc'.at(-1), 'abc'.at(3), ''.at(0)], ['a', 'c', undefined, undefined]);
throwsType('String.at null', function () { String.prototype.at.call(undefined, 0); }, TypeError);

// TypedArray
var ta = new Int16Array([5, -2, 9, 1]);
check('TA.at', [ta.at(-1), ta.at(9)], [1, undefined]);
check('TA.findLast', [ta.findLast(function (x) { return x > 0; }), ta.findLastIndex(function (x) { return x < 0; })], [1, 1]);
var rev = ta.toReversed();
check('TA.toReversed', [rev instanceof Int16Array, Array.from(rev), Array.from(ta)], [true, [1, 9, -2, 5], [5, -2, 9, 1]]);
var sorted = new Float64Array([3, 1, 2]).toSorted();
check('TA.toSorted', [sorted instanceof Float64Array, Array.from(sorted)], [true, [1, 2, 3]]);
check('TA.with', [Array.from(ta.with(-1, 7)), Array.from(ta)], [[5, -2, 9, 7], [5, -2, 9, 1]]);
throwsType('TA.with range', function () { ta.with(4, 0); }, RangeError);
check('TA.with Uint8 clamps', Array.from(new Uint8Array([1]).with(0, 257)), [1]);
check('BigInt64', new BigInt64Array([1n, 2n]).at(-1) === 2n, true);

// Object.hasOwn
check('hasOwn', [Object.hasOwn({ a: 1 }, 'a'), Object.hasOwn({ a: 1 }, 'toString'), Object.hasOwn(Object.create({ a: 1 }), 'a'), Object.hasOwn('abc', 'length')], [true, false, false, true]);
throwsType('hasOwn null', function () { Object.hasOwn(null, 'a'); }, TypeError);

// structuredClone
var src = { n: 1, s: 'x', b: true, nil: null, u: undefined, d: new Date(5), r: /a+/gi, arr: [1, { z: 2 }], m: new Map([[{ k: 1 }, 'v']]), st: new Set([1, 2]), big: 10n, nested: { deep: [new Uint8Array([1, 2])] } };
src.self = src;
var c = structuredClone(src);
check('sc distinct', c !== src && c.arr !== src.arr && c.arr[1] !== src.arr[1], true);
check('sc values', [c.n, c.s, c.b, c.nil, 'u' in c, c.u, c.arr[1].z, c.big === 10n], [1, 'x', true, null, true, undefined, 2, true]);
check('sc date', [c.d instanceof Date, c.d.getTime(), c.d !== src.d], [true, 5, true]);
check('sc regexp', [c.r.source, c.r.flags, c.r !== src.r], ['a+', 'gi', true]);
check('sc map/set', [c.m instanceof Map, Array.from(c.m.keys())[0].k, c.m.get(Array.from(c.m.keys())[0]), Array.from(c.st)], [true, 1, 'v', [1, 2]]);
check('sc cycle', c.self === c, true);
check('sc typed', [c.nested.deep[0] instanceof Uint8Array, Array.from(c.nested.deep[0]), c.nested.deep[0].buffer !== src.nested.deep[0].buffer], [true, [1, 2], true]);
var shared = { v: 1 }, pair = structuredClone([shared, shared]);
check('sc shared refs', pair[0] === pair[1] && pair[0] !== shared, true);
var buf = new ArrayBuffer(8), views = structuredClone({ a: new Uint8Array(buf, 2, 3), b: new DataView(buf) });
check('sc shared buffer', [views.a.buffer === views.b.buffer, views.a.byteOffset, views.a.length], [true, 2, 3]);
var err = structuredClone(new RangeError('bad'));
check('sc error', [err instanceof RangeError, err.message], [true, 'bad']);
var sparse = structuredClone([1, , 3]);
check('sc sparse', [sparse.length, 1 in sparse], [3, false]);
check('sc primitives', [structuredClone(3), structuredClone('s'), structuredClone(null), structuredClone(undefined)], [3, 's', null, undefined]);
check('sc wrappers', [typeof structuredClone(Object(1)), structuredClone(Object('a')).valueOf()], ['object', 'a']);
function Klass() { this.p = 1; } Klass.prototype.method = function () {};
var inst = structuredClone(new Klass());
check('sc class instance -> plain', [Object.getPrototypeOf(inst) === Object.prototype, inst.p], [true, 1]);
throwsType('sc function', function () { structuredClone({ f: function () {} }); });
throwsType('sc symbol', function () { structuredClone(Symbol('x')); });
throwsType('sc weakmap', function () { structuredClone(new WeakMap()); });
throwsType('sc no args', function () { structuredClone(); }, TypeError);
if (natives.structuredClone) {
  var sample = { a: [1, 'two', { three: 3 }], d: new Date(0) };
  check('sc vs native', JSON.stringify(structuredClone(sample)), JSON.stringify(natives.structuredClone(sample)));
}

// Set methods
function S(a) { return new Set(a); }
function A(s) { return Array.from(s).sort(); }
var a = S([1, 2, 3]), b = S([3, 4]);
check('union', A(a.union(b)), [1, 2, 3, 4]);
check('intersection', [A(a.intersection(b)), A(b.intersection(a)), A(a.intersection(S()))], [[3], [3], []]);
check('difference', [A(a.difference(b)), A(b.difference(a)), A(S([1, 2, 3, 4, 5]).difference(S([1])))], [[1, 2], [4], [2, 3, 4, 5]]);
check('symmetricDifference', A(a.symmetricDifference(b)), [1, 2, 4]);
check('isSubsetOf', [S([1, 2]).isSubsetOf(a), a.isSubsetOf(S([1, 2])), S().isSubsetOf(a)], [true, false, true]);
check('isSupersetOf', [a.isSupersetOf(S([1, 2])), a.isSupersetOf(b), a.isSupersetOf(S())], [true, false, true]);
check('isDisjointFrom', [a.isDisjointFrom(S([7, 8])), a.isDisjointFrom(b), S([1, 2, 3, 4, 5, 6]).isDisjointFrom(S([9]))], [true, false, true]);
check('originals untouched', [A(a), A(b)], [[1, 2, 3], [3, 4]]);
check('map as set-like', A(a.intersection(new Map([[2, 'x'], [9, 'y']]))), [2]);
var setLike = { size: 2, has: function (v) { return v === 1 || v === 5; }, keys: function () { return [1, 5][Symbol.iterator](); } };
check('set-like object', [A(a.union(setLike)), A(a.intersection(setLike)), a.isSupersetOf(setLike)], [[1, 2, 3, 5], [1], false]);
throwsType('array is not set-like', function () { a.union([1, 2]); }, TypeError);
throwsType('NaN size', function () { a.union({ size: undefined, has: function () {}, keys: function () {} }); }, TypeError);
throwsType('non-Set this', function () { Set.prototype.union.call({}, a); }, TypeError);
check('result is plain Set', a.union(b) instanceof Set && a.union(b) !== a, true);
if (natives['Set.symmetricDifference']) check('symDiff vs native', A(a.symmetricDifference(b)), A(natives['Set.symmetricDifference'].call(a, b)));

// URL.canParse
if (typeof URL === 'function') {
  check('canParse', [URL.canParse('https://example.com/a'), URL.canParse('not a url'), URL.canParse('/path', 'https://example.com'), URL.canParse('/path'), URL.canParse('x', undefined)], [true, false, true, false, false]);
}

// crypto.randomUUID
if (G.crypto && typeof G.crypto.getRandomValues === 'function') {
  var uuid = G.crypto.randomUUID();
  check('randomUUID format', /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uuid), true);
  check('randomUUID unique', uuid !== G.crypto.randomUUID(), true);
}

// AbortSignal
function finish() {
  log((failures ? 'FAILED' : 'OK') + ': ' + passes + ' passed, ' + failures + ' failed');
  if (failures && typeof process !== 'undefined') process.exitCode = 1;
}
if (typeof AbortSignal === 'function' && typeof AbortController === 'function') {
  var parent = new AbortController();
  var anySignal = AbortSignal.any([parent.signal, new AbortController().signal]);
  check('any not aborted', anySignal.aborted, false);
  parent.abort('why');
  check('any follows', [anySignal.aborted, anySignal.reason], [true, 'why']);
  var pre = new AbortController(); pre.abort('early');
  check('any already aborted', [AbortSignal.any([pre.signal]).aborted, AbortSignal.any([pre.signal]).reason], [true, 'early']);
  throwsType('timeout invalid', function () { AbortSignal.timeout(-1); }, TypeError);
  var timed = AbortSignal.timeout(20);
  check('timeout pending', timed.aborted, false);
  setTimeout(function () {
    check('timeout fired', [timed.aborted, timed.reason && timed.reason.name], [true, 'TimeoutError']);
    finish();
  }, 80);
} else {
  log('(AbortSignal not available in this engine: skipped)');
  finish();
}

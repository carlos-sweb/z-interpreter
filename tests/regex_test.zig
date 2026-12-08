//! RegExp: literals, the constructor, test/exec (with lastIndex), and the
//! String methods that take regex patterns. z-regex is the engine;
//! this wires it. Node-verified (strict).
const std = @import("std");
const helpers = @import("helpers.zig");

test "literal produces a RegExp with source/flags/booleans" {
    try helpers.expectStdout(
        \\const re = /abc/gi;
        \\console.log(re.source, re.flags, re.global, re.ignoreCase, re.multiline);
    , "abc gi true true false\n");
}

test "test: case-insensitive, anchors, scanning" {
    try helpers.expectStdout("console.log(/ab+c/i.test('xxABBBCyy'), /^\\d+$/.test('12a'));", "true false\n");
}

test "exec: capture groups, index, input, length" {
    try helpers.expectStdout(
        \\const m = /(\d)(\d)/.exec('x12y');
        \\console.log(m[0], m[1], m[2], m.index, m.input, m.length);
    , "12 1 2 1 x12y 3\n");
}

test "global exec advances lastIndex and returns null at the end" {
    try helpers.expectStdout(
        \\const g = /\d/g;
        \\console.log(g.exec('a1b2')[0], g.lastIndex, g.exec('a1b2')[0], g.lastIndex, g.exec('a1b2'));
    , "1 2 2 4 null\n");
}

test "String.match (global and non-global) and search" {
    try helpers.expectStdout("console.log('a1b2c3'.match(/\\d/g).join(','), 'hello'.match(/l+/)[0]);", "1,2,3 ll\n");
    try helpers.expectNumber("'hello world'.search(/world/);", 6);
}

test "String.replace: global, $-substitution, and function replacers" {
    try helpers.expectStdout("console.log('a-b-c'.replace(/-/g, '+'));", "a+b+c\n");
    try helpers.expectStdout("console.log('John Smith'.replace(/(\\w+)\\s(\\w+)/, '$2 $1'));", "Smith John\n");
    try helpers.expectStdout("console.log('abc'.replace(/(\\w)/g, (m, c) => c.toUpperCase()));", "ABC\n");
}

test "String.split with a regex, and matchAll" {
    try helpers.expectStdout("console.log('a,b;c d'.split(/[,; ]/).join('|'));", "a|b|c|d\n");
    try helpers.expectStdout(
        \\console.log([...'x1y2z3'.matchAll(/(\w)(\d)/g)].map(m => m[1] + m[2]).join(','));
    , "x1,y2,z3\n");
}

test "named capture groups" {
    try helpers.expectStdout(
        \\const m = /(?<year>\d{4})-(?<month>\d{2})/.exec('2026-07');
        \\console.log(m.groups.year, m.groups.month);
    , "2026 07\n");
}

test "RegExp constructor, flags, and toString" {
    try helpers.expectStdout("console.log(new RegExp('\\\\d+', 'g').test('abc123'));", "true\n");
    try helpers.expectStdout("console.log(/x/gim.flags, /x/gim.source, /bar/i.toString(), String(/foo/g));", "gim x /bar/i /foo/g\n");
}

test "an invalid pattern is a catchable SyntaxError" {
    try helpers.expectUncaught("new RegExp('[');", .syntax_error, "Invalid regular expression: /[/");
}

test "lastIndex is writable" {
    try helpers.expectStdout(
        \\const re = /\d/g; re.lastIndex = 2;
        \\console.log(re.exec('a1b2c3')[0], re.lastIndex);
    , "2 4\n");
}

test "u flag: property escapes, astral code points, Unicode case folding" {
    try helpers.expectStdout(
        \\console.log(/\p{L}+/u.exec('123héllo')[0], /\u{1F600}/u.test('😀'), /\u212A/iu.test('k'));
    , "héllo true true\n");
}

test "u flag: strict syntax rejects what Annex B allows" {
    try helpers.expectStdout("console.log(/\\q/.test('q'));", "true\n");
    try helpers.expectUncaught("new RegExp('\\\\q', 'u');", .syntax_error, "Invalid regular expression: /\\q/");
}

test "v flag: set difference, intersection, \\q{} and properties of strings" {
    try helpers.expectStdout(
        \\console.log(/[\p{L}--[a-z]]+/v.exec('abcÉÑxyz')[0], /[[a-z]&&[aeiou]]+/v.exec('xxaeiyy')[0]);
        \\console.log(/[\q{abc|d}]/v.exec('zzabc')[0], /^\p{RGI_Emoji}$/v.test('👍🏽'), /x/v.unicodeSets);
    , "ÉÑ aei\nabc true true\n");
}

test "repeated flags and u together with v are SyntaxErrors" {
    try helpers.expectUncaught("new RegExp('a', 'gg');", .syntax_error, "Invalid flags supplied to RegExp constructor 'gg'");
    try helpers.expectUncaught("new RegExp('a', 'uv');", .syntax_error, "Invalid flags supplied to RegExp constructor 'uv'");
}

test "index, lastIndex and search are UTF-16 code units" {
    try helpers.expectStdout(
        \\const s = 'héllo wörld 😀 x😀y';
        \\const g = /o/g; g.exec(s);
        \\console.log(/w/.exec(s).index, /x/.exec(s).index, s.search(/y/), g.lastIndex);
        \\const y = /l/y; y.lastIndex = 2;
        \\console.log(y.test(s), y.lastIndex);
    , "6 15 18 5\ntrue 3\n");
}

test "lastIndex > 0 searches the whole string: ^, \\b and lookbehind see what precedes it" {
    try helpers.expectStdout(
        \\const a = /^b/g; a.lastIndex = 1;
        \\const b = /\bb/g; b.lastIndex = 1;
        \\const c = /(?<=a)b/g; c.lastIndex = 1;
        \\console.log(a.exec('ab'), b.exec('ab'), c.exec('ab')[0], c.lastIndex);
    , "null null b 2\n");
}

test "lastIndex is read even when neither global nor sticky, and left alone" {
    try helpers.expectStdout(
        \\let gets = 0; const counter = { valueOf() { gets++; return 0; } };
        \\const r = /./; r.lastIndex = counter;
        \\console.log(r.exec('abc')[0], r.lastIndex === counter, gets);
    , "a true 1\n");
}

test "without u, a match can cut a surrogate pair; with u it can't" {
    try helpers.expectStdout(
        \\const m = /\uDE00/.exec('😀');
        \\console.log(m.index, m[0].length, m[0].charCodeAt(0), /\uDE00/u.exec('😀'));
        \\console.log('😀a'.split(/(?:)/).length, '😀😀'.split(/(?:)/u).length);
    , "1 1 56832 null\n3 2\n");
}

test "matchAll, global match, split and a replacer's offset use UTF-16 positions" {
    try helpers.expectStdout(
        \\console.log([...'é😀é😀'.matchAll(/é/g)].map(m => m.index).join(), 'a😀b😀c'.match(/[a-c]/g).join());
        \\const o = []; 'ñ😀ñ'.replace(/ñ/g, (m, off) => { o.push(off); return m; });
        \\console.log(o.join(), 'a😀b😀c'.split(/😀/).join(), 'é1é2é'.split(/(\d)/).join());
    , "0,3 a,b,c\n0,3 a,b,c é,1,é,2,é\n");
}

test "a replacer that cuts a surrogate pair rejoins it into one character" {
    try helpers.expectStdout(
        \\const r = '😀'.replace(/\uDE00/, m => m);
        \\console.log(r === '😀', r.length, '😀'.replace(/\uDE00/g, () => '\uDE01').codePointAt(0));
    , "true 2 128513\n");
}

test "flag and source getters are accessors on RegExp.prototype, not own properties" {
    try helpers.expectStdout(
        \\const d = Object.getOwnPropertyDescriptor(RegExp.prototype, 'global');
        \\console.log(typeof d.get, d.set, d.enumerable, d.configurable, d.get.name, d.get.length);
        \\console.log(/x/g.hasOwnProperty('global'), 'global' in /x/, /x/g.global, RegExp.prototype.global);
        \\console.log(RegExp.prototype.source, RegExp.prototype.flags === '', /a/dgimsuy.flags, /a/v.unicodeSets);
    , "function undefined false true get global 0\nfalse true true undefined\n(?:) true dgimsuy true\n");
}

test "a flag getter on a non-RegExp receiver is a TypeError" {
    try helpers.expectUncaught(
        "Object.getOwnPropertyDescriptor(RegExp.prototype, 'global').get.call({});",
        .type_error,
        "RegExp.prototype.global getter called on non-RegExp object",
    );
    try helpers.expectUncaught(
        "Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call(1);",
        .type_error,
        "RegExp.prototype.source getter called on non-object",
    );
}

test "flags is generic and reads the flags in spec order" {
    try helpers.expectStdout(
        \\const log = []; const o = {};
        \\['hasIndices', 'global', 'ignoreCase', 'multiline', 'dotAll', 'unicode', 'unicodeSets', 'sticky']
        \\  .forEach(k => Object.defineProperty(o, k, { get() { log.push(k[0]); return k !== 'dotAll'; } }));
        \\console.log(Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(o), log.join(''));
    , "dgimuvy hgimduus\n");
}

test "source escapes / and line terminators; an empty pattern is (?:)" {
    try helpers.expectStdout(
        \\console.log(new RegExp('').source, new RegExp('/').source, new RegExp('[/]').source, new RegExp('a\nb').source);
        \\console.log(new RegExp('/', 'g').toString(), new RegExp('').toString());
    , "(?:) \\/ [/] a\\nb\n/\\//g /(?:)/\n");
}

test "lastIndex is an own data property that defineProperty can make read-only" {
    try helpers.expectStdout(
        \\const d = Object.getOwnPropertyDescriptor(/x/, 'lastIndex');
        \\console.log(d.value, d.writable, d.enumerable, d.configurable);
        \\const r = /c/y; Object.defineProperty(r, 'lastIndex', { value: 1, writable: false });
        \\console.log(Object.getOwnPropertyDescriptor(r, 'lastIndex').writable, r.lastIndex);
        \\try { r.exec('abc'); } catch (e) { console.log(e.name); }
    , "0 true false false\nfalse 1\nTypeError\n");
    try helpers.expectUncaught("Object.defineProperty(/c/, 'lastIndex', { enumerable: true });", .type_error, "Cannot redefine property: lastIndex");
}

test "RegExp.prototype[Symbol.match/matchAll/replace/search/split] and RegExp[Symbol.species]" {
    try helpers.expectStdout(
        \\const P = RegExp.prototype;
        \\console.log(['match', 'matchAll', 'replace', 'search', 'split'].map(k => P[Symbol[k]].name + '/' + P[Symbol[k]].length).join(' '));
        \\console.log(/b+/[Symbol.match]('abbc')[0], /b/g[Symbol.replace]('abcb', 'X'), /c/[Symbol.search]('abc'), /,/[Symbol.split]('a,b').join('|'));
        \\const s = Object.getOwnPropertyDescriptor(RegExp, Symbol.species);
        \\console.log(RegExp[Symbol.species] === RegExp, s.get.name, s.set, s.enumerable, s.configurable);
    , "[Symbol.match]/1 [Symbol.matchAll]/1 [Symbol.replace]/2 [Symbol.search]/1 [Symbol.split]/2\nbb aXcX 2 a|b\ntrue get [Symbol.species] undefined false true\n");
}

test "a static getter's this is the class" {
    try helpers.expectStdout("class A { static get x() { return this; } } console.log(A.x === A);", "true\n");
}

test "GetSubstitution: $$, $&, $`, $', $n, $nn, $<name>" {
    try helpers.expectStdout(
        \\console.log('abcde'.replace(/(b)(c)(?<n>d)/, "[$$|$&|$`|$'|$1|$3|$4|$01|$10|$<n>|$<x>|$0|$]"));
        \\console.log('abcdefghijkl'.replace(/(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)/, '$11-$10-$1$0-$12'));
        \\console.log('abc'.replace(/(b)/, '[$<n>]'), 'abc'.replace('b', "[$&$`$'$$]"));
    , "a[$|bcd|a|e|b|d|$4|b|b0|d||$0|$]e\nk-j-a$0-a2l\na[$<n>]c a[bac$]c\n");
}

test "a RegExp can have own properties, and an own exec is what the protocol calls" {
    try helpers.expectStdout(
        \\const r = /a/g; let calls = 0;
        \\r.exec = function (s) { calls++; return null; };
        \\console.log(r.test('a'), 'aaa'.replace(r, 'b'), calls, r.hasOwnProperty('exec'));
        \\const f = /a/; Object.defineProperty(f, 'flags', { value: 'g', configurable: true });
        \\console.log(f.flags, Object.getOwnPropertyDescriptor(f, 'flags').writable, delete f.flags, f.flags);
    , "false aaa 2 true\ng false true \n");
}

test "Symbol.replace/match are generic over any object with exec" {
    try helpers.expectStdout(
        \\const o = { flags: '', exec() { return { 0: 'zz', length: 1, index: 3 }; } };
        \\console.log(RegExp.prototype[Symbol.replace].call(o, 'abcdefg', 'X'));
        \\console.log('abc'.match({ [Symbol.match](s) { return 'custom:' + s; } }));
    , "abcXfg\ncustom:abc\n");
}

test "split: limit, captures, empty separators, species" {
    try helpers.expectStdout(
        \\console.log('a,b,c'.split(',', 2).join('|'), 'a1b2c'.split(/(\d)/, 3).join('|'), 'ab😀'.split('').length);
        \\console.log(''.split(/x/).length, ''.split(/(?:)/).length, 'a,b'.split(',', 0).length, 'ab'.split(undefined)[0]);
        \\const log = []; const r = /,/;
        \\r.constructor = { [Symbol.species]: function (src, f) { log.push(f); return new RegExp(src, f); } };
        \\console.log('a,b'.split(r).join('|'), log.join());
    , "a|b a|1|b 4\n1 0 0 ab\na|b y\n");
}

test "replaceAll and matchAll require a global RegExp" {
    try helpers.expectStdout(
        \\console.log('a.b.c'.replaceAll('.', '$&$&'), 'ab'.replaceAll('', '_'), 'aXa'.replaceAll(/a/g, '$&$&'));
        \\const li = /a/g; li.lastIndex = 1;
        \\console.log([...'a1a2'.matchAll('a')].map(m => m.index).join(), [...'aaa'.matchAll(li)].length);
    , "a..b..c _a_b_ aaXaa\n0,2 2\n");
    try helpers.expectUncaught("'a'.replaceAll(/a/, 'b');", .type_error, "String.prototype.replaceAll called with a non-global RegExp argument");
    try helpers.expectUncaught("'a'.matchAll(/a/);", .type_error, "String.prototype.matchAll called with a non-global RegExp argument");
}

test "search restores lastIndex; global match leaves it at 0" {
    try helpers.expectStdout(
        \\const r = /b/g; r.lastIndex = 2; const x = 'abc'.search(r);
        \\const g = /a/g; g.lastIndex = 5; const m = 'aXa'.match(g);
        \\console.log(x, r.lastIndex, m.join(), g.lastIndex);
    , "1 2 a,a 0\n");
}

test "d flag: indices are [start, end] pairs in UTF-16 units, with groups" {
    try helpers.expectStdout(
        \\const m = /a(b)?(?<x>c)/d.exec('zzac');
        \\console.log(JSON.stringify(m.indices), JSON.stringify(m.indices.groups), m.indices.groups.x === m.indices[2]);
        \\console.log(JSON.stringify(/😀(é)/d.exec('x😀é').indices), /a/d.exec('a').indices.groups, 'indices' in /a/.exec('a'));
        \\console.log(JSON.stringify(/(?<a>x)|(?<a>y)/d.exec('y').indices.groups.a));
    , "[[2,4],null,[3,4]] {\"x\":[3,4]} true\n[[1,4],[3,4]] undefined false\n[0,1]\n");
}

test "RegExp.escape" {
    try helpers.expectStdout(
        \\console.log(RegExp.escape('abc'), RegExp.escape('a.b*c/d'), RegExp.escape('_x é'), RegExp.escape('x,y-z'));
        \\console.log(RegExp.escape(' \t\n'), RegExp.escape('\ud800'), RegExp.escape('[]{}()|^$\\'));
        \\const s = 'a.b*c (x) [y] {z} $1 \\ / ,-=<>#&!%:;@~\'`"';
        \\console.log(new RegExp('^' + RegExp.escape(s) + '$').test(s), new RegExp('^' + RegExp.escape(s) + '$', 'u').test(s), new RegExp('^' + RegExp.escape(s) + '$', 'v').test(s));
    , "\\x61bc \\x61\\.b\\*c\\/d _x\\x20é \\x78\\x2cy\\x2dz\n\\x20\\t\\n \\ud800 \\[\\]\\{\\}\\(\\)\\|\\^\\$\\\\\ntrue true true\n");
    try helpers.expectUncaught("RegExp.escape(1);", .type_error, "RegExp.escape requires a string");
}

test "matchAll returns a lazy %RegExpStringIterator%" {
    try helpers.expectStdout(
        \\const it = 'xaxa'.matchAll(/a/g); const p = Object.getPrototypeOf(it);
        \\console.log(Object.prototype.toString.call(it), p.next.name, p.next.length, it[Symbol.iterator]() === it);
        \\console.log(it.next().value.index, it.next().value.index, it.next().done, it.next().done);
        \\const orig = RegExp.prototype.exec; let calls = 0;
        \\const it2 = 'aaa'.matchAll(/a/g); const a = it2.next().value.index;
        \\RegExp.prototype.exec = function (s) { calls++; return orig.call(this, s); };
        \\const b = it2.next().value.index; RegExp.prototype.exec = orig;
        \\console.log(a, b, it2.next().value.index, calls, [...'😀'.matchAll(/(?:)/gu)].map(m => m.index).join());
    , "[object RegExp String Iterator] next 0 true\n1 3 true true\n0 1 2 1 0,2\n");
    try helpers.expectUncaught("Object.getPrototypeOf('a'.matchAll(/a/g)).next.call({});", .type_error, "%RegExpStringIterator%.next called on an incompatible receiver");
}

test "RegExp.prototype.compile (Annex B)" {
    try helpers.expectStdout(
        \\const r = /a/g; r.lastIndex = 3; const x = r.compile('b+', 'i');
        \\console.log(x === r, r.source, r.flags, r.lastIndex, r.test('BB'));
        \\r.compile(/c/m); console.log(r.source, r.flags);
        \\try { r.compile('('); } catch (e) { console.log(e.name, r.source); }
        \\const q = /(a)(b)/g; console.log('abab'.replace(q, (m, a, b) => { q.compile('z'); return b + a; }));
    , "true b+ i 0 true\nc m\nSyntaxError c\nbaba\n");
    try helpers.expectUncaught("/a/.compile(/c/, 'g');", .type_error, "Cannot supply flags when constructing one RegExp from another");
}

test "ES2025 RegExp modifiers ((?ims-ims:...))" {
    try helpers.expectStdout(
        \\console.log(/(?i:a)b/.test('Ab'), /(?i:a)b/.test('aB'), /(?-i:a)b/i.test('aB'), /(?-i:a)b/i.test('Ab'));
        \\console.log(/(?m:^b$)/.test('a\nb\nc'), /(?-m:^b$)/m.test('a\nb\nc'), /(?s:.)/.test('\n'), /(?-s:.)/s.test('\n'));
        \\console.log(/(?i:\b)/u.test('\u017f'), /(?-i:\b)/iu.test('\u017f'), /(?i:\p{Lu})/u.test('a'), /(?-i:\p{Lu})/iu.test('a'));
        \\console.log(/(a)(?i:\1)/.test('aA'), /(a)(?-i:\1)/i.test('aA'), /(?i:a(?-i:b)c)/.test('AbC'));
    , "true false true false\ntrue false true false\ntrue false true false\ntrue false true\n");
}

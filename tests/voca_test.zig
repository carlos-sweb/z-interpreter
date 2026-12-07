//! Tests for the optional native `Voca` global (`-Dvoca=true`, default `false`).
const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const zinterpreter = @import("zinterpreter");

fn evalOut(src: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    errdefer out.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
    defer interp.deinit();
    const val = try interp.run(src);
    val.deinit();
    return out.toOwnedSlice();
}

test "Voca global is absent when -Dvoca=false and installed when -Dvoca=true" {
    const output = try evalOut("console.log(typeof Voca);");
    defer testing.allocator.free(output);
    if (build_options.enable_voca) {
        try testing.expectEqualStrings("object\n", output);
    } else {
        try testing.expectEqualStrings("undefined\n", output);
    }
}

test "Voca Case, Escape, Strip, and version" {
    if (!build_options.enable_voca) return;
    const output = try evalOut(
        \\console.log(Voca.version);
        \\console.log(Object.prototype.toString.call(Voca));
        \\console.log(Voca.camelCase('bird flight'), Voca.kebabCase('BirdFlight'), Voca.snakeCase('bird flight'));
        \\console.log(Voca.capitalize('aPPLE', true), Voca.decapitalize('Sun'), Voca.swapCase('AbC'));
        \\console.log(Voca.titleCase('learning to fly'), Voca.lowerCase('ABC'), Voca.upperCase('abc'));
        \\console.log(Voca.escapeHtml('<p>a & b</p>'));
        \\console.log(Voca.unescapeHtml('&lt;p&gt;a &amp; b&lt;/p&gt;'));
        \\console.log(Voca.escapeRegExp('(a+b)'));
        \\console.log(Voca.stripTags('<b>hello</b> <i>world</i>'));
        \\console.log(Voca.stripBom('\uFEFFok'));
    );
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(
        \\0.2.0
        \\[object Voca]
        \\birdFlight bird-flight bird_flight
        \\Apple sun aBc
        \\Learning To Fly abc ABC
        \\&lt;p&gt;a &amp; b&lt;/p&gt;
        \\<p>a & b</p>
        \\\(a\+b\)
        \\hello world
        \\ok
        \\
    , output);
}

test "Voca Chop, Index, Count (including countWhere JS callback), Query, Split" {
    if (!build_options.enable_voca) return;
    const output = try evalOut(
        \\console.log(Voca.first('helicopter', 4), Voca.last('helicopter', 4), Voca.charAt('hola', 1));
        \\console.log(Voca.codePointAt('A', 0), Voca.slice('miami', 1, 4), Voca.truncate('Once upon a time', 7));
        \\console.log(Voca.prune('Once upon a time', 10));
        \\console.log(Voca.indexOf('rain', 'a'), Voca.lastIndexOf('banana', 'a'), Voca.search('abc123', /\d+/));
        \\console.log(Voca.count('rain'), Voca.countSubstrings('bad boys, bad boys', 'boys'), Voca.countWords('a b c'));
        \\console.log(Voca.countWhere('hola!', (c) => Voca.isAlpha(c)));
        \\console.log(Voca.isAlpha('abc'), Voca.isDigit('123'), Voca.isBlank('  '), Voca.isEmpty(''), Voca.isNumeric('3.14'));
        \\console.log(Voca.isString('hi'), Voca.isString(42), Voca.matches('abc123', /\d+/));
        \\console.log(Voca.startsWith('hello', 'he'), Voca.endsWith('hello', 'lo'), Voca.includes('hello', 'ell'));
        \\console.log(JSON.stringify(Voca.chars('abc')), JSON.stringify(Voca.words('camelCaseWord')));
        \\console.log(JSON.stringify(Voca.split('a,b,c', ',')), JSON.stringify(Voca.codePoints('AB')));
    );
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(
        \\heli pter o
        \\65 iam Once...
        \\Once...
        \\1 5 3
        \\4 2 3
        \\4
        \\true true true true true
        \\true false true
        \\true true true
        \\["a","b","c"] ["camel","Case","Word"]
        \\["a","b","c"] [65,66]
        \\
    , output);
}

test "Voca Manipulate, Format (sprintf/vprintf), and Chain" {
    if (!build_options.enable_voca) return;
    const output = try evalOut(
        \\console.log(Voca.slugify('Café del Mar!'), Voca.latinise('crème brûlée'));
        \\console.log(Voca.reverse('hola'), Voca.repeat('ha', 3), Voca.insert('ct', 'a', 1));
        \\console.log(Voca.splice('new year', 0, 4, 'happy '), Voca.pad('dog', 5, '-'));
        \\console.log(Voca.replace('swan', 'wa', 'u'), Voca.replaceAll('good morning', 'o', '0'));
        \\console.log(Voca.trim('---hi---', '-'), Voca.trimLeft('__hi', '_'), Voca.trimRight('hi__', '_'));
        \\console.log(Voca.tr('hello', 'el', 'ip'), Voca.tr('hello world', { hello: 'hi', world: 'zig' }));
        \\console.log(Voca.wordWrap('one two three', { width: 7, newLine: '|' }));
        \\console.log(Voca.sprintf('%s has %d apples (%.1f kg)', 'Alex', 3, 0.5));
        \\console.log(Voca.vprintf('%2$d-%1$s', ['items', 7]));
        \\const chained = Voca.chain('  Café del Mar!  ')
        \\  .trim()
        \\  .slugify()
        \\  .thru((s) => s + '-2026')
        \\  .upperCase()
        \\  .value();
        \\console.log(chained, Object.prototype.toString.call(Voca.chain('x')));
    );
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(
        \\cafe-del-mar creme brulee
        \\aloh hahaha cat
        \\happy year -dog-
        \\sun g00d m0rning
        \\hi hi hi
        \\hippo hi zig
        \\one two|three
        \\Alex has 3 apples (0.5 kg)
        \\7-items
        \\CAFE DEL MAR 2026 [object VocaChain]
        \\
    , output);
}

test "Voca error handling (catchable JS errors, no crash)" {
    if (!build_options.enable_voca) return;
    const output = try evalOut(
        \\try { Voca.repeat('a', -1); } catch (e) { console.log(e.name); }
        \\try { Voca.sprintf('%s %d', 'only-one'); } catch (e) { console.log(e.name); }
        \\try { Voca.countWhere('abc', 123); } catch (e) { console.log(e.name); }
        \\try { Voca.countWhere('abc', (c) => { if (c === 'b') throw new Error('boom'); return true; }); } catch (e) { console.log(e.message); }
    );
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(
        \\RangeError
        \\RangeError
        \\TypeError
        \\boom
        \\
    , output);
}

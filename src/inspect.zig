const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const znumber = @import("znumber");
const ztemporal = @import("ztemporal");
const zstring = @import("zstring");
const JSValue = zvalue.JSValue;
const TypedKind = zvalue.TypedKind;

/// ANSI escape codes matching Bun's expressive terminal palette.
pub const ansi = struct {
    pub const reset = "\x1b[0m";
    pub const bold = "\x1b[1m";
    pub const dim = "\x1b[90m";
    pub const red = "\x1b[31m";
    pub const green = "\x1b[32m";
    pub const yellow = "\x1b[33m";
    pub const cyan = "\x1b[36m";
    pub const magenta = "\x1b[35m";
};

/// Configuration for `inspectWithOptions` and `writeConsoleLogWithOptions`.
/// Defaults are plain-text (`colors = false`) so tests and non-TTY pipes
/// never observe ANSI escape sequences unless opted in.
pub const InspectOptions = struct {
    colors: bool = false,
    max_depth: usize = 4,
    break_length: usize = 60,
    max_array_length: usize = 100,
    quote_top_strings: bool = false,
    indent_level: usize = 0,
};

const VisitedList = std.ArrayList(usize);

fn isVisited(visited: *const VisitedList, addr: usize) bool {
    for (visited.items) |v| {
        if (v == addr) return true;
    }
    return false;
}

fn appendColor(allocator: Allocator, buf: *std.ArrayList(u8), opts: InspectOptions, code: []const u8) !void {
    if (opts.colors) try buf.appendSlice(allocator, code);
}

fn appendStyled(allocator: Allocator, buf: *std.ArrayList(u8), opts: InspectOptions, code: []const u8, text: []const u8) !void {
    if (opts.colors) {
        try buf.appendSlice(allocator, code);
        try buf.appendSlice(allocator, text);
        try buf.appendSlice(allocator, ansi.reset);
    } else {
        try buf.appendSlice(allocator, text);
    }
}

fn appendIndent(allocator: Allocator, buf: *std.ArrayList(u8), level: usize) !void {
    for (0..level) |_| {
        try buf.appendSlice(allocator, "  ");
    }
}

/// Visible width of a byte slice excluding ANSI CSI escape sequences (`\x1b[...m`).
fn visibleWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and s[i] != 'm') : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        w += 1;
        i += 1;
    }
    return w;
}

fn isValidIdentKey(key: []const u8) bool {
    if (key.len == 0) return false;
    const c0 = key[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z') or c0 == '_' or c0 == '$')) {
        return false;
    }
    for (key[1..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$')) {
            return false;
        }
    }
    return true;
}

/// Appends a quoted, escaped JS string literal (`"..."`), colored green when enabled.
fn appendQuotedString(allocator: Allocator, buf: *std.ArrayList(u8), opts: InspectOptions, raw: []const u8) !void {
    const sanitized = try zstring.utf16.sanitizeWtf8ToUtf8(allocator, raw);
    defer allocator.free(sanitized);

    try appendColor(allocator, buf, opts, ansi.green);
    try buf.append(allocator, '"');
    for (sanitized) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            0x08 => try buf.appendSlice(allocator, "\\b"),
            0x0c => try buf.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    var esc: [6]u8 = undefined;
                    const s = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch unreachable;
                    try buf.appendSlice(allocator, s);
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
    try appendColor(allocator, buf, opts, ansi.reset);
}

/// Appends a Temporal `toString` result, freeing the allocation and
/// falling back to a placeholder on error (out-of-range values etc.) --
/// console.log must never crash on a value it's merely displaying.
fn appendIso(allocator: Allocator, buf: *std.ArrayList(u8), result: anyerror![]u8) !void {
    const s = result catch {
        try buf.appendSlice(allocator, "<invalid>");
        return;
    };
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}

fn typedKindName(kind: TypedKind) []const u8 {
    return switch (kind) {
        .i8 => "Int8Array",
        .u8 => "Uint8Array",
        .u8_clamped => "Uint8ClampedArray",
        .i16 => "Int16Array",
        .u16 => "Uint16Array",
        .i32 => "Int32Array",
        .u32 => "Uint32Array",
        .f32 => "Float32Array",
        .f64 => "Float64Array",
        .i64 => "BigInt64Array",
        .u64 => "BigUint64Array",
    };
}

fn appendTypedElem(allocator: Allocator, buf: *std.ArrayList(u8), opts: InspectOptions, bytes: []const u8, offset: usize, kind: TypedKind) !void {
    try appendColor(allocator, buf, opts, ansi.yellow);
    var num_buf: [64]u8 = undefined;
    switch (kind) {
        .i8 => {
            const v: i8 = @bitCast(bytes[offset]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .u8, .u8_clamped => {
            const v: u8 = bytes[offset];
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .i16 => {
            const v = std.mem.bytesToValue(i16, bytes[offset..][0..2]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .u16 => {
            const v = std.mem.bytesToValue(u16, bytes[offset..][0..2]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .i32 => {
            const v = std.mem.bytesToValue(i32, bytes[offset..][0..4]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .u32 => {
            const v = std.mem.bytesToValue(u32, bytes[offset..][0..4]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable);
        },
        .f32 => {
            const v: f64 = @floatCast(std.mem.bytesToValue(f32, bytes[offset..][0..4]));
            const s = try znumber.FormattingMethods.toString(v, allocator, null);
            defer allocator.free(s);
            try buf.appendSlice(allocator, s);
        },
        .f64 => {
            const v = std.mem.bytesToValue(f64, bytes[offset..][0..8]);
            const s = try znumber.FormattingMethods.toString(v, allocator, null);
            defer allocator.free(s);
            try buf.appendSlice(allocator, s);
        },
        .i64 => {
            const v = std.mem.bytesToValue(i64, bytes[offset..][0..8]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}n", .{v}) catch unreachable);
        },
        .u64 => {
            const v = std.mem.bytesToValue(u64, bytes[offset..][0..8]);
            try buf.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}n", .{v}) catch unreachable);
        },
    }
    try appendColor(allocator, buf, opts, ansi.reset);
}

fn inspectInner(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    v: JSValue,
    opts: InspectOptions,
    depth: usize,
    visited: *VisitedList,
) anyerror!void {
    switch (v.unpack()) {
        .undefined => try appendStyled(allocator, buf, opts, ansi.dim, "undefined"),
        .null => try appendStyled(allocator, buf, opts, ansi.bold, "null"),
        .boolean => |b| try appendStyled(allocator, buf, opts, ansi.yellow, if (b) "true" else "false"),
        .number => |n| {
            // Special-case -0 for developer visibility (matches Bun/Node).
            if (n == 0 and std.math.signbit(n)) {
                try appendStyled(allocator, buf, opts, ansi.yellow, "-0");
            } else {
                const s = try znumber.FormattingMethods.toString(n, allocator, null);
                defer allocator.free(s);
                try appendStyled(allocator, buf, opts, ansi.yellow, s);
            }
        },
        .string => |box| {
            if (depth == 0 and !opts.quote_top_strings) {
                const sanitized = try zstring.utf16.sanitizeWtf8ToUtf8(allocator, box.value.data);
                defer allocator.free(sanitized);
                try buf.appendSlice(allocator, sanitized);
            } else {
                try appendQuotedString(allocator, buf, opts, box.value.data);
            }
        },
        .array => |box| {
            const slice = box.value.toSlice();
            if (slice.len == 0) {
                try buf.appendSlice(allocator, "[]");
                return;
            }
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Circular]");
                return;
            }
            if (depth >= opts.max_depth) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Array]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();

            const shown = @min(slice.len, opts.max_array_length);
            const remaining = slice.len - shown;

            // Render each item to decide single-line vs multi-line layout.
            var items = try allocator.alloc([]u8, shown);
            var built: usize = 0;
            defer {
                for (items[0..built]) |it| allocator.free(it);
                allocator.free(items);
            }

            var has_newline = false;
            var inline_width: usize = 2; // "[" + "]"
            for (slice[0..shown], 0..) |item, i| {
                var item_buf: std.ArrayList(u8) = .empty;
                errdefer item_buf.deinit(allocator);
                try inspectInner(allocator, &item_buf, item, opts, depth + 1, visited);
                const owned = try item_buf.toOwnedSlice(allocator);
                items[i] = owned;
                built = i + 1;
                if (std.mem.indexOfScalar(u8, owned, '\n') != null) has_newline = true;
                if (i != 0) inline_width += 2; // ", "
                inline_width += visibleWidth(owned);
            }
            if (remaining > 0) inline_width += 20;

            const multiline = has_newline or inline_width > opts.break_length;
            if (!multiline) {
                try buf.append(allocator, '[');
                for (items, 0..) |it, i| {
                    if (i != 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, it);
                }
                if (remaining > 0) {
                    try buf.appendSlice(allocator, ", ");
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                }
                try buf.append(allocator, ']');
            } else {
                try buf.appendSlice(allocator, "[\n");
                for (items, 0..) |it, i| {
                    try appendIndent(allocator, buf, depth + 1);
                    try buf.appendSlice(allocator, it);
                    if (i + 1 < items.len or remaining > 0) {
                        try buf.appendSlice(allocator, ",\n");
                    } else {
                        try buf.append(allocator, '\n');
                    }
                }
                if (remaining > 0) {
                    try appendIndent(allocator, buf, depth + 1);
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                    try buf.append(allocator, '\n');
                }
                try appendIndent(allocator, buf, depth);
                try buf.append(allocator, ']');
            }
        },
        .object => |box| {
            const keys = try box.value.keys(allocator);
            defer allocator.free(keys);
            if (keys.len == 0) {
                try buf.appendSlice(allocator, "{}");
                return;
            }
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Circular]");
                return;
            }
            if (depth >= opts.max_depth) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Object]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();

            var entries = try allocator.alloc([]u8, keys.len);
            var built: usize = 0;
            defer {
                for (entries[0..built]) |e| allocator.free(e);
                allocator.free(entries);
            }

            var has_newline = false;
            var inline_width: usize = 4; // "{ " + " }"
            for (keys, 0..) |key, i| {
                var ebuf: std.ArrayList(u8) = .empty;
                errdefer ebuf.deinit(allocator);
                if (isValidIdentKey(key)) {
                    try ebuf.appendSlice(allocator, key);
                } else {
                    try appendQuotedString(allocator, &ebuf, opts, key);
                }
                try ebuf.appendSlice(allocator, ": ");
                try inspectInner(allocator, &ebuf, box.value.get(key).?, opts, depth + 1, visited);
                const owned = try ebuf.toOwnedSlice(allocator);
                entries[i] = owned;
                built = i + 1;
                if (std.mem.indexOfScalar(u8, owned, '\n') != null) has_newline = true;
                if (i != 0) inline_width += 2;
                inline_width += visibleWidth(owned);
            }

            const multiline = has_newline or inline_width > opts.break_length;
            if (!multiline) {
                try buf.appendSlice(allocator, "{ ");
                for (entries, 0..) |e, i| {
                    if (i != 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, e);
                }
                try buf.appendSlice(allocator, " }");
            } else {
                try buf.appendSlice(allocator, "{\n");
                for (entries, 0..) |e, i| {
                    try appendIndent(allocator, buf, depth + 1);
                    try buf.appendSlice(allocator, e);
                    if (i + 1 < entries.len) {
                        try buf.appendSlice(allocator, ",\n");
                    } else {
                        try buf.append(allocator, '\n');
                    }
                }
                try appendIndent(allocator, buf, depth);
                try buf.append(allocator, '}');
            }
        },
        .function => |box| {
            try appendColor(allocator, buf, opts, ansi.cyan);
            try buf.appendSlice(allocator, "[Function");
            if (box.value.name.len > 0) {
                try buf.appendSlice(allocator, ": ");
                try buf.appendSlice(allocator, box.value.name);
            }
            try buf.append(allocator, ']');
            try appendColor(allocator, buf, opts, ansi.reset);
        },
        .date => |box| {
            const iso = box.value.toISOString(allocator) catch {
                try appendStyled(allocator, buf, opts, ansi.magenta, "Invalid Date");
                return;
            };
            defer allocator.free(iso);
            try appendStyled(allocator, buf, opts, ansi.magenta, iso);
        },
        .symbol => |box| {
            const s = try box.value.toString(allocator);
            defer allocator.free(s);
            try appendStyled(allocator, buf, opts, ansi.green, s);
        },
        .regex => |box| {
            try appendColor(allocator, buf, opts, ansi.red);
            try buf.append(allocator, '/');
            try buf.appendSlice(allocator, box.value.getPattern());
            try buf.append(allocator, '/');
            try appendColor(allocator, buf, opts, ansi.reset);
        },
        .promise => |box| {
            switch (box.value.state) {
                .pending => {
                    try buf.appendSlice(allocator, "Promise { ");
                    try appendStyled(allocator, buf, opts, ansi.dim, "<pending>");
                    try buf.appendSlice(allocator, " }");
                },
                .fulfilled => {
                    try buf.appendSlice(allocator, "Promise { ");
                    try inspectInner(allocator, buf, box.value.result.?, opts, depth + 1, visited);
                    try buf.appendSlice(allocator, " }");
                },
                .rejected => {
                    try buf.appendSlice(allocator, "Promise { ");
                    try appendStyled(allocator, buf, opts, ansi.red, "<rejected>");
                    try buf.append(allocator, ' ');
                    try inspectInner(allocator, buf, box.value.result.?, opts, depth + 1, visited);
                    try buf.appendSlice(allocator, " }");
                },
            }
        },
        .map => |box| {
            const n = box.value.size();
            var hdr_buf: [32]u8 = undefined;
            const hdr = std.fmt.bufPrint(&hdr_buf, "Map({d})", .{n}) catch unreachable;
            if (n == 0) {
                try buf.appendSlice(allocator, hdr);
                try buf.appendSlice(allocator, " {}");
                return;
            }
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Circular]");
                return;
            }
            if (depth >= opts.max_depth) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Map]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();

            const ks = box.value.keys();
            const vs = box.value.values();
            const shown = @min(n, opts.max_array_length);
            const remaining = n - shown;

            var entries = try allocator.alloc([]u8, shown);
            var built: usize = 0;
            defer {
                for (entries[0..built]) |e| allocator.free(e);
                allocator.free(entries);
            }

            var has_newline = false;
            var inline_width: usize = hdr.len + 5;
            for (0..shown) |i| {
                var ebuf: std.ArrayList(u8) = .empty;
                errdefer ebuf.deinit(allocator);
                try inspectInner(allocator, &ebuf, ks[i], opts, depth + 1, visited);
                try ebuf.appendSlice(allocator, " => ");
                try inspectInner(allocator, &ebuf, vs[i], opts, depth + 1, visited);
                const owned = try ebuf.toOwnedSlice(allocator);
                entries[i] = owned;
                built = i + 1;
                if (std.mem.indexOfScalar(u8, owned, '\n') != null) has_newline = true;
                if (i != 0) inline_width += 2;
                inline_width += visibleWidth(owned);
            }
            if (remaining > 0) inline_width += 20;

            try buf.appendSlice(allocator, hdr);
            const multiline = has_newline or inline_width > opts.break_length;
            if (!multiline) {
                try buf.appendSlice(allocator, " { ");
                for (entries, 0..) |e, i| {
                    if (i != 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, e);
                }
                if (remaining > 0) {
                    try buf.appendSlice(allocator, ", ");
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                }
                try buf.appendSlice(allocator, " }");
            } else {
                try buf.appendSlice(allocator, " {\n");
                for (entries, 0..) |e, i| {
                    try appendIndent(allocator, buf, depth + 1);
                    try buf.appendSlice(allocator, e);
                    if (i + 1 < entries.len or remaining > 0) {
                        try buf.appendSlice(allocator, ",\n");
                    } else {
                        try buf.append(allocator, '\n');
                    }
                }
                if (remaining > 0) {
                    try appendIndent(allocator, buf, depth + 1);
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                    try buf.append(allocator, '\n');
                }
                try appendIndent(allocator, buf, depth);
                try buf.append(allocator, '}');
            }
        },
        .set => |box| {
            const n = box.value.size();
            var hdr_buf: [32]u8 = undefined;
            const hdr = std.fmt.bufPrint(&hdr_buf, "Set({d})", .{n}) catch unreachable;
            if (n == 0) {
                try buf.appendSlice(allocator, hdr);
                try buf.appendSlice(allocator, " {}");
                return;
            }
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Circular]");
                return;
            }
            if (depth >= opts.max_depth) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Set]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();

            const vs = box.value.values();
            const shown = @min(n, opts.max_array_length);
            const remaining = n - shown;

            var items = try allocator.alloc([]u8, shown);
            var built: usize = 0;
            defer {
                for (items[0..built]) |it| allocator.free(it);
                allocator.free(items);
            }

            var has_newline = false;
            var inline_width: usize = hdr.len + 5;
            for (vs[0..shown], 0..) |item, i| {
                var ibuf: std.ArrayList(u8) = .empty;
                errdefer ibuf.deinit(allocator);
                try inspectInner(allocator, &ibuf, item, opts, depth + 1, visited);
                const owned = try ibuf.toOwnedSlice(allocator);
                items[i] = owned;
                built = i + 1;
                if (std.mem.indexOfScalar(u8, owned, '\n') != null) has_newline = true;
                if (i != 0) inline_width += 2;
                inline_width += visibleWidth(owned);
            }
            if (remaining > 0) inline_width += 20;

            try buf.appendSlice(allocator, hdr);
            const multiline = has_newline or inline_width > opts.break_length;
            if (!multiline) {
                try buf.appendSlice(allocator, " { ");
                for (items, 0..) |it, i| {
                    if (i != 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, it);
                }
                if (remaining > 0) {
                    try buf.appendSlice(allocator, ", ");
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                }
                try buf.appendSlice(allocator, " }");
            } else {
                try buf.appendSlice(allocator, " {\n");
                for (items, 0..) |it, i| {
                    try appendIndent(allocator, buf, depth + 1);
                    try buf.appendSlice(allocator, it);
                    if (i + 1 < items.len or remaining > 0) {
                        try buf.appendSlice(allocator, ",\n");
                    } else {
                        try buf.append(allocator, '\n');
                    }
                }
                if (remaining > 0) {
                    try appendIndent(allocator, buf, depth + 1);
                    var rem_buf: [48]u8 = undefined;
                    const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ remaining, if (remaining == 1) "" else "s" }) catch unreachable;
                    try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
                    try buf.append(allocator, '\n');
                }
                try appendIndent(allocator, buf, depth);
                try buf.append(allocator, '}');
            }
        },
        .array_buffer => |box| {
            const ab = &box.value;
            const kind_name = if (ab.is_shared) "SharedArrayBuffer" else "ArrayBuffer";
            var hdr_buf: [48]u8 = undefined;
            if (ab.isDetached()) {
                try buf.appendSlice(allocator, kind_name);
                try buf.appendSlice(allocator, "(0) { ");
                try appendStyled(allocator, buf, opts, ansi.dim, "(detached)");
                try buf.appendSlice(allocator, " }");
                return;
            }
            const blen = ab.byteLength();
            const hdr = std.fmt.bufPrint(&hdr_buf, "{s}({d}) {{ ", .{ kind_name, blen }) catch unreachable;
            try buf.appendSlice(allocator, hdr);
            const preview = @min(blen, 16);
            try appendColor(allocator, buf, opts, ansi.yellow);
            for (ab.bytes[0..preview], 0..) |b, i| {
                if (i != 0) try buf.append(allocator, ' ');
                var hex: [2]u8 = undefined;
                _ = std.fmt.bufPrint(&hex, "{x:0>2}", .{b}) catch unreachable;
                try buf.appendSlice(allocator, &hex);
            }
            try appendColor(allocator, buf, opts, ansi.reset);
            if (blen > preview) {
                var more_buf: [32]u8 = undefined;
                const more = std.fmt.bufPrint(&more_buf, " ... {d} more byte{s}", .{ blen - preview, if (blen - preview == 1) "" else "s" }) catch unreachable;
                try appendStyled(allocator, buf, opts, ansi.dim, more);
            }
            if (blen > 0) try buf.append(allocator, ' ');
            try buf.append(allocator, '}');
        },
        .data_view => |box| {
            const dv = box.value.view;
            if (dv.isOutOfBounds()) {
                try buf.appendSlice(allocator, "DataView { ");
                try appendStyled(allocator, buf, opts, ansi.dim, "(detached)");
                try buf.appendSlice(allocator, " }");
                return;
            }
            const blen = if (dv.is_length_tracking)
                dv.buffer.byteLength() - dv.byte_offset
            else
                dv.byte_length;
            var num_buf: [32]u8 = undefined;
            try buf.appendSlice(allocator, "DataView { byteLength: ");
            try appendStyled(allocator, buf, opts, ansi.yellow, std.fmt.bufPrint(&num_buf, "{d}", .{blen}) catch unreachable);
            try buf.appendSlice(allocator, ", byteOffset: ");
            try appendStyled(allocator, buf, opts, ansi.yellow, std.fmt.bufPrint(&num_buf, "{d}", .{dv.byte_offset}) catch unreachable);
            try buf.appendSlice(allocator, " }");
        },
        .typed_array => |box| {
            const ta = &box.value;
            const name = typedKindName(ta.kind);
            if (ta.isOutOfBounds()) {
                try buf.appendSlice(allocator, name);
                try buf.appendSlice(allocator, "(0) [ ");
                try appendStyled(allocator, buf, opts, ansi.dim, "(detached)");
                try buf.appendSlice(allocator, " ]");
                return;
            }
            const len = ta.length();
            var hdr_buf: [48]u8 = undefined;
            const hdr = std.fmt.bufPrint(&hdr_buf, "{s}({d}) [", .{ name, len }) catch unreachable;
            try buf.appendSlice(allocator, hdr);
            if (len == 0) {
                try buf.append(allocator, ']');
                return;
            }
            try buf.append(allocator, ' ');
            const shown = @min(len, opts.max_array_length);
            const bytes = ta.owner.asArrayBuffer().value.bytes;
            const esize = ta.kind.elemSize();
            for (0..shown) |i| {
                if (i != 0) try buf.appendSlice(allocator, ", ");
                try appendTypedElem(allocator, buf, opts, bytes, ta.byte_offset + i * esize, ta.kind);
            }
            if (len > shown) {
                try buf.appendSlice(allocator, ", ");
                var rem_buf: [48]u8 = undefined;
                const rem_s = std.fmt.bufPrint(&rem_buf, "... {d} more item{s}", .{ len - shown, if (len - shown == 1) "" else "s" }) catch unreachable;
                try appendStyled(allocator, buf, opts, ansi.dim, rem_s);
            }
            try buf.appendSlice(allocator, " ]");
        },
        .proxy => |box| {
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Circular]");
                return;
            }
            if (depth >= opts.max_depth) {
                try appendStyled(allocator, buf, opts, ansi.cyan, "[Proxy]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();
            try buf.appendSlice(allocator, "Proxy [ ");
            try inspectInner(allocator, buf, box.value.target, opts, depth + 1, visited);
            try buf.appendSlice(allocator, ", ");
            try inspectInner(allocator, buf, box.value.handler, opts, depth + 1, visited);
            try buf.appendSlice(allocator, " ]");
        },
        .temporal => |box| {
            try appendColor(allocator, buf, opts, ansi.magenta);
            try buf.appendSlice(allocator, box.value.kindName());
            try buf.append(allocator, ' ');
            switch (box.value) {
                .plain_date => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .plain_time => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .plain_date_time => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .plain_year_month => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .plain_month_day => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .instant => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .duration => |tv| try appendIso(allocator, buf, tv.toString(allocator, .{})),
                .zoned_date_time => try buf.appendSlice(allocator, "<unsupported>"),
            }
            try appendColor(allocator, buf, opts, ansi.reset);
        },
        .bigint => |box| {
            const s = try box.value.toString(allocator, 10);
            defer allocator.free(s);
            try appendColor(allocator, buf, opts, ansi.yellow);
            try buf.appendSlice(allocator, s);
            try buf.append(allocator, 'n');
            try appendColor(allocator, buf, opts, ansi.reset);
        },
        .@"error" => |box| {
            const s = try box.value.toString(allocator);
            defer allocator.free(s);
            try appendStyled(allocator, buf, opts, ansi.red, s);
        },
    }
}

/// Renders a single `JSValue` with configurable colors, depth, and line-breaking.
pub fn inspectWithOptions(allocator: Allocator, buf: *std.ArrayList(u8), v: JSValue, opts: InspectOptions) !void {
    var visited: VisitedList = .empty;
    defer visited.deinit(allocator);
    try inspectInner(allocator, buf, v, opts, 0, &visited);
}

/// Renders a single `JSValue` in plain text (no ANSI colors) -- backwards-compatible entry point.
pub fn inspect(allocator: Allocator, buf: *std.ArrayList(u8), v: JSValue) !void {
    return inspectWithOptions(allocator, buf, v, .{});
}

/// Best-effort numeric conversion for `%d` / `%i` / `%f` format specifiers
/// without invoking JS userland `valueOf`.
fn coerceNumberForFormat(v: JSValue) f64 {
    return switch (v.unpack()) {
        .number => |n| n,
        .boolean => |b| if (b) 1.0 else 0.0,
        .null => 0.0,
        .undefined => std.math.nan(f64),
        .string => |box| znumber.ParsingMethods.parseFloat(box.value.data),
        else => std.math.nan(f64),
    };
}

/// Best-effort compact JSON rendering for `%j` (cycle-safe, never crashes).
fn appendJsonFormat(allocator: Allocator, buf: *std.ArrayList(u8), v: JSValue, visited: *VisitedList) anyerror!void {
    switch (v.unpack()) {
        .undefined, .function, .symbol => try buf.appendSlice(allocator, "undefined"),
        .null => try buf.appendSlice(allocator, "null"),
        .boolean => |b| try buf.appendSlice(allocator, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try buf.appendSlice(allocator, "null");
            } else {
                const s = try znumber.FormattingMethods.toString(n, allocator, null);
                defer allocator.free(s);
                try buf.appendSlice(allocator, s);
            }
        },
        .string => |box| try appendQuotedString(allocator, buf, .{ .colors = false }, box.value.data),
        .array => |box| {
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try buf.appendSlice(allocator, "[Circular]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();
            try buf.append(allocator, '[');
            for (box.value.toSlice(), 0..) |item, i| {
                if (i != 0) try buf.append(allocator, ',');
                switch (item.unpack()) {
                    .undefined, .function, .symbol => try buf.appendSlice(allocator, "null"),
                    else => try appendJsonFormat(allocator, buf, item, visited),
                }
            }
            try buf.append(allocator, ']');
        },
        .object => |box| {
            const addr = @intFromPtr(box);
            if (isVisited(visited, addr)) {
                try buf.appendSlice(allocator, "[Circular]");
                return;
            }
            try visited.append(allocator, addr);
            defer _ = visited.pop();
            const keys = try box.value.keys(allocator);
            defer allocator.free(keys);
            try buf.append(allocator, '{');
            var first = true;
            for (keys) |key| {
                const val = box.value.get(key).?;
                switch (val.unpack()) {
                    .undefined, .function, .symbol => continue,
                    else => {},
                }
                if (!first) try buf.append(allocator, ',');
                first = false;
                try appendQuotedString(allocator, buf, .{ .colors = false }, key);
                try buf.append(allocator, ':');
                try appendJsonFormat(allocator, buf, val, visited);
            }
            try buf.append(allocator, '}');
        },
        else => try buf.appendSlice(allocator, "{}"),
    }
}

/// Formats `args` with printf-style specifiers (`%s`, `%d`, `%i`, `%f`, `%o`, `%O`, `%j`, `%%`)
/// when `args.len >= 2` and `args[0]` is a string, then appends any remaining args space-separated.
pub fn formatConsoleArgs(allocator: Allocator, buf: *std.ArrayList(u8), args: []const JSValue, opts: InspectOptions) !void {
    if (args.len == 0) return;

    var arg_idx: usize = 0;
    if (args.len >= 2 and args[0].isString()) {
        const fmt_raw = args[0].asString().value.data;
        if (std.mem.indexOfScalar(u8, fmt_raw, '%') != null) {
            const sanitized = try zstring.utf16.sanitizeWtf8ToUtf8(allocator, fmt_raw);
            defer allocator.free(sanitized);

            arg_idx = 1;
            var i: usize = 0;
            while (i < sanitized.len) {
                if (sanitized[i] == '%' and i + 1 < sanitized.len) {
                    const spec = sanitized[i + 1];
                    if (spec == '%') {
                        try buf.append(allocator, '%');
                        i += 2;
                        continue;
                    }
                    if (arg_idx < args.len) {
                        const a = args[arg_idx];
                        switch (spec) {
                            's' => {
                                var plain_opts = opts;
                                plain_opts.colors = false;
                                plain_opts.quote_top_strings = false;
                                try inspectWithOptions(allocator, buf, a, plain_opts);
                                arg_idx += 1;
                                i += 2;
                                continue;
                            },
                            'd', 'f' => {
                                const n = coerceNumberForFormat(a);
                                const s = try znumber.FormattingMethods.toString(n, allocator, null);
                                defer allocator.free(s);
                                try appendStyled(allocator, buf, opts, ansi.yellow, s);
                                arg_idx += 1;
                                i += 2;
                                continue;
                            },
                            'i' => {
                                const n = coerceNumberForFormat(a);
                                const t = if (std.math.isNan(n) or std.math.isInf(n)) n else @trunc(n);
                                const s = try znumber.FormattingMethods.toString(t, allocator, null);
                                defer allocator.free(s);
                                try appendStyled(allocator, buf, opts, ansi.yellow, s);
                                arg_idx += 1;
                                i += 2;
                                continue;
                            },
                            'o', 'O' => {
                                var obj_opts = opts;
                                obj_opts.quote_top_strings = true;
                                try inspectWithOptions(allocator, buf, a, obj_opts);
                                arg_idx += 1;
                                i += 2;
                                continue;
                            },
                            'j' => {
                                var visited: VisitedList = .empty;
                                defer visited.deinit(allocator);
                                try appendJsonFormat(allocator, buf, a, &visited);
                                arg_idx += 1;
                                i += 2;
                                continue;
                            },
                            else => {},
                        }
                    }
                }
                try buf.append(allocator, sanitized[i]);
                i += 1;
            }
        }
    }

    var first = (arg_idx == 0);
    while (arg_idx < args.len) : (arg_idx += 1) {
        if (!first) try buf.append(allocator, ' ');
        first = false;
        try inspectWithOptions(allocator, buf, args[arg_idx], opts);
    }
}

/// Writes `text` (possibly multi-line) with `indent_level * 2` leading spaces
/// on every line, plus a trailing newline.
pub fn writeIndentedText(allocator: Allocator, writer: *std.Io.Writer, text: []const u8, indent_level: usize) !void {
    if (indent_level == 0) {
        try writer.writeAll(text);
        try writer.writeByte('\n');
        return;
    }
    var indented: std.ArrayList(u8) = .empty;
    defer indented.deinit(allocator);
    var it = std.mem.splitScalar(u8, text, '\n');
    var first_line = true;
    while (it.next()) |line| {
        if (!first_line) try indented.append(allocator, '\n');
        first_line = false;
        try appendIndent(allocator, &indented, indent_level);
        try indented.appendSlice(allocator, line);
    }
    try indented.append(allocator, '\n');
    try writer.writeAll(indented.items);
}

/// Writes `args` formatted with `opts` (including optional group indentation and ANSI colors)
/// plus a trailing newline.
pub fn writeConsoleLogWithOptions(allocator: Allocator, writer: *std.Io.Writer, args: []const JSValue, opts: InspectOptions) !void {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    try formatConsoleArgs(allocator, &raw, args, opts);
    try writeIndentedText(allocator, writer, raw.items, opts.indent_level);
}

/// Writes every arg's plain-text `inspect()` rendering, space-separated, plus a
/// trailing newline -- backwards-compatible entry point (colors disabled).
pub fn writeConsoleLog(allocator: Allocator, writer: *std.Io.Writer, args: []const JSValue) !void {
    return writeConsoleLogWithOptions(allocator, writer, args, .{});
}

/// Counts visible Unicode codepoints excluding ANSI CSI sequences (`\x1b[...m`).
fn visibleCols(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and s[i] != 'm') : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        cols += 1;
        i += @min(n, s.len - i);
    }
    return cols;
}

fn formatCell(allocator: Allocator, v: JSValue, opts: InspectOptions) ![]u8 {
    var cell_opts = opts;
    cell_opts.quote_top_strings = true;
    cell_opts.break_length = std.math.maxInt(usize);
    cell_opts.max_depth = 2;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try inspectWithOptions(allocator, &buf, v, cell_opts);
    // Replace any embedded newlines with spaces so table rows stay single-line.
    for (buf.items) |*c| {
        if (c.* == '\n' or c.* == '\r') c.* = ' ';
    }
    return buf.toOwnedSlice(allocator);
}

fn appendTableBorder(
    allocator: Allocator,
    buf: *std.ArrayList(u8),
    widths: []const usize,
    left: []const u8,
    mid: []const u8,
    right: []const u8,
) !void {
    try buf.appendSlice(allocator, left);
    for (widths, 0..) |w, ci| {
        if (ci != 0) try buf.appendSlice(allocator, mid);
        for (0..w + 2) |_| try buf.appendSlice(allocator, "─");
    }
    try buf.appendSlice(allocator, right);
}

/// Renders `data` as a Unicode box-drawing table (`console.table(data, properties?)`).
/// Falls back to `writeConsoleLogWithOptions` for primitives or empty containers.
pub fn writeConsoleTable(
    allocator: Allocator,
    writer: *std.Io.Writer,
    data: JSValue,
    columns_arg: ?JSValue,
    opts: InspectOptions,
) !void {
    // Collect row labels and row values.
    var row_labels: std.ArrayList([]u8) = .empty;
    defer {
        for (row_labels.items) |s| allocator.free(s);
        row_labels.deinit(allocator);
    }
    var row_vals: std.ArrayList(JSValue) = .empty;
    defer row_vals.deinit(allocator);

    var is_map = false;
    var map_keys: []JSValue = &.{};

    switch (data.unpack()) {
        .array => |box| {
            const sl = box.value.toSlice();
            if (sl.len == 0) return writeConsoleLogWithOptions(allocator, writer, &.{data}, opts);
            for (sl, 0..) |item, idx| {
                var ibuf: [32]u8 = undefined;
                const lbl = std.fmt.bufPrint(&ibuf, "{d}", .{idx}) catch unreachable;
                try row_labels.append(allocator, try allocator.dupe(u8, lbl));
                try row_vals.append(allocator, item);
            }
        },
        .object => |box| {
            const ks = try box.value.keys(allocator);
            defer allocator.free(ks);
            if (ks.len == 0) return writeConsoleLogWithOptions(allocator, writer, &.{data}, opts);
            for (ks) |k| {
                try row_labels.append(allocator, try allocator.dupe(u8, k));
                try row_vals.append(allocator, box.value.get(k).?);
            }
        },
        .set => |box| {
            const vs = box.value.values();
            if (vs.len == 0) return writeConsoleLogWithOptions(allocator, writer, &.{data}, opts);
            for (vs, 0..) |item, idx| {
                var ibuf: [32]u8 = undefined;
                const lbl = std.fmt.bufPrint(&ibuf, "{d}", .{idx}) catch unreachable;
                try row_labels.append(allocator, try allocator.dupe(u8, lbl));
                try row_vals.append(allocator, item);
            }
        },
        .map => |box| {
            const ks = box.value.keys();
            const vs = box.value.values();
            if (ks.len == 0) return writeConsoleLogWithOptions(allocator, writer, &.{data}, opts);
            is_map = true;
            map_keys = ks;
            for (vs, 0..) |item, idx| {
                var ibuf: [32]u8 = undefined;
                const lbl = std.fmt.bufPrint(&ibuf, "{d}", .{idx}) catch unreachable;
                try row_labels.append(allocator, try allocator.dupe(u8, lbl));
                try row_vals.append(allocator, item);
            }
        },
        else => return writeConsoleLogWithOptions(allocator, writer, &.{data}, opts),
    }

    // Optional explicit column filter (second argument to console.table).
    var filter_cols: std.ArrayList([]const u8) = .empty;
    defer filter_cols.deinit(allocator);
    var has_filter = false;
    if (columns_arg) |ca| {
        if (ca.isArray()) {
            has_filter = true;
            for (ca.asArray().value.toSlice()) |item| {
                if (item.isString()) {
                    try filter_cols.append(allocator, item.asString().value.data);
                }
            }
        }
    }

    // Build column names (always starting with "(index)").
    var col_names: std.ArrayList([]u8) = .empty;
    defer {
        for (col_names.items) |c| allocator.free(c);
        col_names.deinit(allocator);
    }
    try col_names.append(allocator, try allocator.dupe(u8, "(index)"));

    var need_values_col = false;
    if (is_map) {
        try col_names.append(allocator, try allocator.dupe(u8, "Key"));
        try col_names.append(allocator, try allocator.dupe(u8, "Values"));
    } else if (has_filter) {
        for (filter_cols.items) |fc| {
            try col_names.append(allocator, try allocator.dupe(u8, fc));
        }
    } else {
        for (row_vals.items) |rv| {
            switch (rv.unpack()) {
                .object => |obox| {
                    const ks = try obox.value.keys(allocator);
                    defer allocator.free(ks);
                    for (ks) |k| {
                        var exists = false;
                        for (col_names.items[1..]) |cn| {
                            if (std.mem.eql(u8, cn, k)) {
                                exists = true;
                                break;
                            }
                        }
                        if (!exists) try col_names.append(allocator, try allocator.dupe(u8, k));
                    }
                },
                .array => |abox| {
                    for (0..abox.value.toSlice().len) |idx| {
                        var ibuf: [32]u8 = undefined;
                        const k = std.fmt.bufPrint(&ibuf, "{d}", .{idx}) catch unreachable;
                        var exists = false;
                        for (col_names.items[1..]) |cn| {
                            if (std.mem.eql(u8, cn, k)) {
                                exists = true;
                                break;
                            }
                        }
                        if (!exists) try col_names.append(allocator, try allocator.dupe(u8, k));
                    }
                },
                else => need_values_col = true,
            }
        }
        if (need_values_col) {
            try col_names.append(allocator, try allocator.dupe(u8, "Values"));
        }
    }

    const ncols = col_names.items.len;
    const nrows = row_vals.items.len;

    // Populate rendered cell strings [row * ncols + col].
    const cells = try allocator.alloc([]u8, nrows * ncols);
    var built_cells: usize = 0;
    defer {
        for (cells[0..built_cells]) |c| allocator.free(c);
        allocator.free(cells);
    }

    const widths = try allocator.alloc(usize, ncols);
    defer allocator.free(widths);
    for (col_names.items, 0..) |cn, ci| {
        widths[ci] = visibleCols(cn);
    }

    for (0..nrows) |ri| {
        for (0..ncols) |ci| {
            const cell: []u8 = blk: {
                if (ci == 0) {
                    // Index column
                    if (data.isArray() or data.isSet() or data.isMap()) {
                        var b: std.ArrayList(u8) = .empty;
                        errdefer b.deinit(allocator);
                        try appendStyled(allocator, &b, opts, ansi.yellow, row_labels.items[ri]);
                        break :blk try b.toOwnedSlice(allocator);
                    } else {
                        break :blk try allocator.dupe(u8, row_labels.items[ri]);
                    }
                }
                if (is_map) {
                    if (ci == 1) break :blk try formatCell(allocator, map_keys[ri], opts);
                    break :blk try formatCell(allocator, row_vals.items[ri], opts);
                }
                const rv = row_vals.items[ri];
                const col = col_names.items[ci];
                if (need_values_col and ci == ncols - 1 and !rv.isObject() and !rv.isArray()) {
                    break :blk try formatCell(allocator, rv, opts);
                }
                switch (rv.unpack()) {
                    .object => |obox| {
                        if (obox.value.get(col)) |val| {
                            break :blk try formatCell(allocator, val, opts);
                        }
                        break :blk try allocator.dupe(u8, "");
                    },
                    .array => |abox| {
                        if (std.fmt.parseInt(usize, col, 10)) |idx| {
                            const sl = abox.value.toSlice();
                            if (idx < sl.len) {
                                break :blk try formatCell(allocator, sl[idx], opts);
                            }
                        } else |_| {}
                        break :blk try allocator.dupe(u8, "");
                    },
                    else => break :blk try allocator.dupe(u8, ""),
                }
            };
            cells[ri * ncols + ci] = cell;
            built_cells = ri * ncols + ci + 1;
            const w = visibleCols(cell);
            if (w > widths[ci]) widths[ci] = w;
        }
    }

    // Assemble table into a single buffer and write with group indentation.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try appendTableBorder(allocator, &out, widths, "┌", "┬", "┐");
    try out.append(allocator, '\n');

    // Header row
    try out.appendSlice(allocator, "│");
    for (col_names.items, 0..) |cn, ci| {
        try out.append(allocator, ' ');
        try appendStyled(allocator, &out, opts, ansi.bold, cn);
        const pad = widths[ci] - visibleCols(cn);
        for (0..pad) |_| try out.append(allocator, ' ');
        try out.appendSlice(allocator, " │");
    }
    try out.append(allocator, '\n');

    try appendTableBorder(allocator, &out, widths, "├", "┼", "┤");
    try out.append(allocator, '\n');

    // Data rows
    for (0..nrows) |ri| {
        try out.appendSlice(allocator, "│");
        for (0..ncols) |ci| {
            const cell = cells[ri * ncols + ci];
            try out.append(allocator, ' ');
            try out.appendSlice(allocator, cell);
            const pad = widths[ci] - visibleCols(cell);
            for (0..pad) |_| try out.append(allocator, ' ');
            try out.appendSlice(allocator, " │");
        }
        try out.append(allocator, '\n');
    }

    try appendTableBorder(allocator, &out, widths, "└", "┴", "┘");
    try writeIndentedText(allocator, writer, out.items, opts.indent_level);
}

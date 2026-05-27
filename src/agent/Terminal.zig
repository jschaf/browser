// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const Config = lp.Config;
const Schema = lp.script.Schema;
const Spinner = @import("Spinner.zig");
const c = @cImport({
    @cInclude("isocline.h");
});

const Terminal = @This();

const style_keyword = "ps-keyword";
const style_string = "ps-string";
const style_var = "ps-var";
const style_url = "ps-url";
const style_callable = "ps-callable";
const style_num = "ps-num";
const style_err = "ps-err";

/// Builtins exposed by the REPL host (zigscript.Vm doesn't see them as
/// host functions until the ReplHost intercepts them). Kept here so the
/// completer/hinter/highlighter can recognise them as known callables
/// alongside the browser-tool enum.
const repl_builtins = [_][]const u8{ "fmt", "quit", "help", "verbosity" };

pub const ansi = struct {
    pub const reset = "\x1b[0m";
    pub const bold = "\x1b[1m";
    pub const dim = "\x1b[2m";
    pub const cyan = "\x1b[36m";
    pub const green = "\x1b[32m";
    pub const yellow = "\x1b[33m";
    pub const red = "\x1b[31m";
    pub const clear_eol = "\x1b[K";
};

const Verbosity = Config.AgentVerbosity;

fn atLeast(level: Verbosity, min: Verbosity) bool {
    return @intFromEnum(level) >= @intFromEnum(min);
}

allocator: std.mem.Allocator,
verbosity: Verbosity,
/// Non-null in REPL mode. Doubles as scratch arena for the pretty-printer
/// (reset per `printToolOutcome`, so memory is bounded by the largest
/// single tool output). REPL forces tool calls/results visible regardless
/// of verbosity — the dial only gates non-interactive runs.
repl_arena: ?std.heap.ArenaAllocator,
stderr_is_tty: bool,
spinner: Spinner,

/// Flat name list of every known top-level callable (browser tools +
/// REPL builtins), each `@`-prefixed because agent-provided callables
/// share the Zig-builtin namespace. Used by the completer for identifier
/// completion and by the highlighter to colour `<name>(` calls.
const all_callable_names: [browser_tools.names.len + repl_builtins.len][]const u8 = blk: {
    var arr: [browser_tools.names.len + repl_builtins.len][]const u8 = undefined;
    var idx: usize = 0;
    for (browser_tools.names) |n| {
        arr[idx] = "@" ++ n;
        idx += 1;
    }
    for (repl_builtins) |n| {
        arr[idx] = "@" ++ n;
        idx += 1;
    }
    break :blk arr;
};

/// Wires the isocline completer and hinter to `self` so the C callbacks can
/// reach the global schemas. Must run after the Terminal is in its final memory
/// location.
pub fn attachCompleter(self: *Terminal) void {
    c.ic_set_default_completer(&completionCallback, self);
    c.ic_set_default_hinter(&hintsCallback, self);
}

pub fn init(allocator: std.mem.Allocator, history_path: ?[:0]const u8, verbosity: Verbosity, is_repl: bool) Terminal {
    // Isocline probes the terminal on init (writes ESC[6n cursor-report on
    // stdout), so skip the whole setup in script-only mode — `ic_readline` is
    // never reached there anyway.
    if (is_repl) {
        _ = c.ic_enable_multiline(true);
        _ = c.ic_enable_hint(true);
        _ = c.ic_enable_inline_help(true);
        // Show ghost completions instantly; isocline's default is 400 ms.
        _ = c.ic_set_hint_delay(0);
        _ = c.ic_enable_brace_insertion(true);
        // `ps-*` namespace avoids colliding with isocline's built-in `ic-*` styles.
        c.ic_style_def(style_keyword, "ansi-teal bold");
        c.ic_style_def(style_string, "ansi-green");
        c.ic_style_def(style_var, "ansi-yellow bold");
        c.ic_style_def(style_url, "ansi-blue underline");
        c.ic_style_def(style_callable, "ansi-blue");
        c.ic_style_def(style_num, "ansi-magenta");
        c.ic_style_def(style_err, "ansi-red");
        c.ic_set_default_highlighter(&highlighterCallback, null);
        _ = c.ic_enable_highlight(true);
        if (history_path) |path| {
            c.ic_set_history(path.ptr, -1); // -1 → 200-entry default cap
        }
    }
    const stderr_is_tty = std.posix.isatty(std.posix.STDERR_FILENO);
    return .{
        .allocator = allocator,
        .verbosity = verbosity,
        .repl_arena = if (is_repl) std.heap.ArenaAllocator.init(allocator) else null,
        .stderr_is_tty = stderr_is_tty,
        .spinner = .init(is_repl, stderr_is_tty),
    };
}

fn isRepl(self: *const Terminal) bool {
    return self.repl_arena != null;
}

pub fn deinit(self: *Terminal) void {
    self.spinner.deinit();
    if (self.repl_arena) |*a| a.deinit();
}

const bullet_line_fmt = "{s}●{s} {s}[tool: {s}]{s} {s}\n";

/// Mark the start of a manual REPL tool call. Pairs with `endTool`.
pub fn beginTool(self: *Terminal, name: []const u8, args: []const u8) void {
    self.spinner.setTool(name, args);
}

/// Mark the end of a manual REPL tool call. Clears the running spinner; the
/// caller's `printToolOutcome` lays down the colored status dot.
pub fn endTool(self: *Terminal) void {
    self.spinner.cancel();
}

/// Called after the tool returns. At `medium`+, commits a `● [tool: …]` line
/// above the spinner (green/red bullet for ok/fail) so the run leaves a trace.
/// In non-TTY contexts ANSI is still emitted — pipes that strip color see
/// plain text via the bullet character.
pub fn agentToolDone(self: *Terminal, name: []const u8, args: []const u8, ok: bool) void {
    if (!atLeast(self.verbosity, .medium)) return;
    const spinner_on = self.spinner.isEnabled();

    if (spinner_on) {
        const a = if (self.repl_arena) |*ra| ra else return;
        defer _ = a.reset(.retain_capacity);
        const bytes = formatBulletLine(a.allocator(), name, args, ok) catch return;
        _ = self.spinner.emitAbove(bytes);
        return;
    }
    if (self.stderr_is_tty) {
        const bullet_color = if (ok) ansi.green else ansi.red;
        std.debug.print(bullet_line_fmt, .{ bullet_color, ansi.reset, ansi.dim, name, ansi.reset, args });
    } else {
        std.debug.print(
            "{s}{s}[tool: {s}]{s} {s}\n",
            .{ ansi.dim, ansi.cyan, name, ansi.reset, args },
        );
    }
}

fn formatBulletLine(arena: std.mem.Allocator, name: []const u8, args: []const u8, ok: bool) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const bullet_color = if (ok) ansi.green else ansi.red;
    try w.print(bullet_line_fmt, .{ bullet_color, ansi.reset, ansi.dim, name, ansi.reset, args });
    return aw.written();
}

const completion_buf_len = 512;

/// File-scope so the hint buffer outlives the callback's stack frame.
/// Isocline's `sbuf_replace` copies the returned string into its own
/// stringbuf, so it's safe to overwrite this on the next invocation.
/// Single-threaded — isocline's edit loop runs on the main thread.
var hint_buf: [completion_buf_len:0]u8 = undefined;

fn isKnownCallable(name: []const u8) bool {
    for (all_callable_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn callableHasPrefix(name: []const u8) bool {
    for (all_callable_names) |n| {
        if (std.ascii.startsWithIgnoreCase(n, name)) return true;
    }
    return false;
}

// --- Highlighter ----------------------------------------------------------

fn highlighterCallback(henv: ?*c.ic_highlight_env_t, input: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
    const text_z: [*:0]const u8 = @ptrCast(input);
    const text = std.mem.sliceTo(text_z, 0);
    if (text.len == 0) return;

    if (text[0] == '#') {
        c.ic_highlight(henv, 0, @intCast(text.len), style_var.ptr);
        return;
    }

    var tokenizer = std.zig.Tokenizer.init(text_z[0..text.len :0]);
    var pending_ident: ?std.zig.Token = null;

    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;

        const start: c_long = @intCast(tok.loc.start);
        const len: c_long = @intCast(tok.loc.end - tok.loc.start);

        // Identifier-then-`(` is the only contextual case; defer the
        // identifier so we can colour it as a callable when the next
        // token confirms.
        if (pending_ident) |id| {
            const id_text = text[id.loc.start..id.loc.end];
            const id_len: c_long = @intCast(id.loc.end - id.loc.start);
            if (tok.tag == .l_paren and isKnownCallable(id_text)) {
                c.ic_highlight(henv, @intCast(id.loc.start), id_len, style_callable.ptr);
            }
            pending_ident = null;
        }

        const tag_name = @tagName(tok.tag);
        if (tok.tag == .invalid or tok.tag == .invalid_periodasterisks) {
            c.ic_highlight(henv, start, len, style_err.ptr);
        } else if (tok.tag == .string_literal or tok.tag == .multiline_string_literal_line or tok.tag == .char_literal) {
            c.ic_highlight(henv, start, len, style_string.ptr);
            highlightDollarVarsInRange(henv, text, tok.loc.start, tok.loc.end);
        } else if (tok.tag == .number_literal) {
            c.ic_highlight(henv, start, len, style_num.ptr);
        } else if (tok.tag == .builtin) {
            c.ic_highlight(henv, start, len, style_callable.ptr);
        } else if (std.mem.startsWith(u8, tag_name, "keyword_")) {
            c.ic_highlight(henv, start, len, style_keyword.ptr);
        } else if (tok.tag == .identifier) {
            pending_ident = tok;
        }
    }
}

fn highlightDollarVarsInRange(henv: ?*c.ic_highlight_env_t, text: []const u8, start: usize, end: usize) void {
    var i = start;
    while (i < end) {
        if (text[i] != '$') {
            i += 1;
            continue;
        }
        const tok_start = i;
        i += 1;
        while (i < end and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        if (i > tok_start + 1) {
            c.ic_highlight(henv, @intCast(tok_start), @intCast(i - tok_start), style_var.ptr);
        }
    }
}

// --- Cursor-context detection for completer + hinter ----------------------

const CursorContext = union(enum) {
    /// Cursor at top-level expression position, possibly mid-identifier.
    /// `partial` is the identifier prefix the user has typed (empty if
    /// nothing in progress).
    identifier: []const u8,
    /// Cursor inside a string literal that contains `$LP_…` (or `$`)
    /// before the cursor. `partial` is the chars after the last `$`.
    env_var: []const u8,
    /// Cursor right after `<toolname>(` with no args yet, OR after a `,`
    /// inside the call's arg list. Useful for parameter hints.
    call_args: struct { name: []const u8, body: []const u8 },
    /// Anything else — no completion or hint.
    none,
};

fn classifyCursor(text_in: []const u8) CursorContext {
    if (text_in.len == 0) return .none;

    // isocline's hint callback gets the full buffer, not a prefix; trailing
    // `)` / `]` / `}` are almost always autoclose pairs of opens the cursor
    // sits inside, so drop them to recover the user's typing position.
    var text = text_in;
    while (text.len > 0) {
        const last = text[text.len - 1];
        if (last == ')' or last == ']' or last == '}') {
            text = text[0 .. text.len - 1];
        } else break;
    }
    if (text.len == 0) return .none;

    if (std.mem.lastIndexOfScalar(u8, text, '$')) |dollar| {
        const partial = text[dollar + 1 ..];
        var ident_only = true;
        for (partial) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_') {
                ident_only = false;
                break;
            }
        }
        if (ident_only and dollar > 0 and hasUnclosedString(text[0..dollar])) {
            return .{ .env_var = partial };
        }
    }

    var ident_start: usize = text.len;
    while (ident_start > 0) {
        const ch = text[ident_start - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            ident_start -= 1;
        } else break;
    }
    // Pull in a leading `@` so partials like `@got` match `@goto` and the
    // completer treats them as a single token.
    if (ident_start > 0 and text[ident_start - 1] == '@') ident_start -= 1;
    const partial = text[ident_start..];
    if (partial.len > 0 and partial[0] != '@' and !std.ascii.isAlphabetic(partial[0]) and partial[0] != '_') {
        return .none;
    }

    if (callContextBefore(text, ident_start)) |ctx| {
        return .{ .call_args = .{ .name = ctx.name, .body = ctx.body } };
    }

    return .{ .identifier = partial };
}

/// True iff `text` ends inside an open `"…` or `'…` string literal.
/// Multi-line `\\` raw strings aren't tracked — not relevant for cursor
/// context.
fn hasUnclosedString(text: []const u8) bool {
    var i: usize = 0;
    var open: ?u8 = null;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (open) |q| {
            if (ch == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (ch == q) open = null;
        } else if (ch == '"' or ch == '\'') {
            open = ch;
        }
    }
    return open != null;
}

const CallContext = struct {
    name: []const u8,
    /// Substring of `text` from just after `(` up to the cursor.
    body: []const u8,
};

/// If the cursor sits inside the innermost unmatched `(` whose preceding
/// identifier is a known callable, return that context. Single level
/// only — nested calls aren't handled.
fn callContextBefore(text: []const u8, scan_from: usize) ?CallContext {
    var depth: i32 = 0;
    var i = scan_from;
    var open_paren: ?usize = null;
    var in_string: ?u8 = null;
    while (i > 0) {
        i -= 1;
        const ch = text[i];
        if (in_string) |q| {
            if (ch == q) in_string = null;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            in_string = ch;
            continue;
        }
        if (ch == ')') depth += 1;
        if (ch == '(') {
            if (depth == 0) {
                open_paren = i;
                break;
            }
            depth -= 1;
        }
    }
    const lp_idx = open_paren orelse return null;

    var name_end = lp_idx;
    while (name_end > 0 and std.ascii.isWhitespace(text[name_end - 1])) name_end -= 1;
    var name_start = name_end;
    while (name_start > 0) {
        const ch = text[name_start - 1];
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            name_start -= 1;
        } else break;
    }
    if (name_start == name_end) return null;
    // Builtin namespace: callables are spelled `@name`. Pull the `@` in so
    // the extracted name matches `all_callable_names`.
    if (name_start > 0 and text[name_start - 1] == '@') name_start -= 1;
    const name = text[name_start..name_end];
    if (!isKnownCallable(name)) return null;

    return .{ .name = name, .body = text[lp_idx + 1 ..] };
}

// --- Completer ------------------------------------------------------------

fn addPrefixedCompletion(
    cenv: ?*c.ic_completion_env_t,
    buf: *[completion_buf_len:0]u8,
    input: []const u8,
    prefix: []const u8,
    name: []const u8,
    suffix: []const u8,
    partial: []const u8,
) void {
    if (!std.ascii.startsWithIgnoreCase(name, partial)) return;
    const text = std.fmt.bufPrintZ(buf, "{s}{s}{s}", .{ prefix, name, suffix }) catch return;
    _ = c.ic_add_completion_prim(cenv, text.ptr, null, null, @intCast(input.len), 0);
}

fn addEnvVarCompletions(
    cenv: ?*c.ic_completion_env_t,
    buf: *[completion_buf_len:0]u8,
    input: []const u8,
    partial: []const u8,
) void {
    var name_buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&name_buf);
    const names = browser_tools.lpEnvNames(fba.allocator()) catch return;
    if (names.len == 0) return;
    const head = input[0 .. input.len - partial.len];
    for (names) |name| addPrefixedCompletion(cenv, buf, input, head, name, "", partial);
}

fn completionCallback(cenv: ?*c.ic_completion_env_t, prefix: [*c]const u8) callconv(.c) void {
    const input = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(prefix)), 0);
    if (input.len == 0) return;

    var buf: [completion_buf_len:0]u8 = undefined;
    const ctx = classifyCursor(input);
    switch (ctx) {
        .none => return,
        .env_var => |partial| addEnvVarCompletions(cenv, &buf, input, partial),
        .identifier => |partial| {
            // Empty partial would dump every callable name; require a
            // typed character to filter against.
            if (partial.len == 0) return;
            const head = input[0 .. input.len - partial.len];
            for (all_callable_names) |name| {
                addPrefixedCompletion(cenv, &buf, input, head, name, "(.{ ", partial);
            }
        },
        .call_args => |cc| addStructFieldCompletions(cenv, &buf, input, cc),
    }
}

fn addStructFieldCompletions(
    cenv: ?*c.ic_completion_env_t,
    buf: *[completion_buf_len:0]u8,
    input: []const u8,
    cc: anytype,
) void {
    const schema = Schema.findByName(cc.name) orelse return;
    const inner_start = findOpenStructLiteral(cc.body) orelse return;
    const struct_body = cc.body[inner_start..];
    const pk = partialKey(lastSegment(struct_body)) orelse return;

    var filled_buf: [Schema.max_hint_slots][]const u8 = undefined;
    const filled = parseFilledFields(struct_body, &filled_buf);

    const head = input[0 .. input.len - pk.len];
    for (schema.hints) |slot| {
        if (sliceContainsString(filled, slot.name)) continue;
        addPrefixedCompletion(cenv, buf, input, head, slot.name, " = ", pk);
    }
}

// --- Hinter ---------------------------------------------------------------

fn hintsCallback(input_c: [*c]const u8, arg: ?*anyopaque) callconv(.c) [*c]const u8 {
    _ = arg;
    const input = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(input_c)), 0);
    if (input.len == 0) return null;

    const ctx = classifyCursor(input);
    switch (ctx) {
        .none, .env_var => return null,
        .identifier => |partial| {
            if (partial.len == 0) return null;
            for (all_callable_names) |name| {
                if (!std.ascii.startsWithIgnoreCase(name, partial)) continue;
                if (name.len == partial.len) return null;
                const text = std.fmt.bufPrintZ(&hint_buf, "{s}", .{name[partial.len..]}) catch return null;
                return text.ptr;
            }
            return null;
        },
        .call_args => |cc| {
            const schema = Schema.findByName(cc.name) orelse return null;
            return renderCallHint(schema, cc.body) catch null;
        },
    }
}

/// Render a hint for a call whose arg list the cursor is inside. Every
/// tool takes a single struct literal — inside one we show the next
/// unfilled field; before one is opened we show the whole skeleton
/// wrapped in `.{ … }` so the user (or LLM) sees the shape to type.
fn renderCallHint(schema: *const Schema, body: []const u8) error{Overflow}![*c]const u8 {
    if (findOpenStructLiteral(body)) |inner_start| {
        return renderStructHint(schema, body[inner_start..]);
    }
    // Only show the wrapped skeleton when nothing has been typed yet;
    // otherwise we'd hint over a malformed call.
    const trimmed = std.mem.trim(u8, body, &std.ascii.whitespace);
    if (trimmed.len != 0) return null;
    return writeWrappedSkeleton(schema.hints);
}

/// Inside `.{ …<cursor>`: render the next bit of hint text. Behaviour:
///   - empty body → show full skeleton (`<.a>, [.b], [.c]`)
///   - typing a `.key` partial → complete to the matching field + ` = …`
///   - mid-value (last non-ws char isn't `,`) → suppress
///   - just after `,` → show remaining unfilled fields
fn renderStructHint(schema: *const Schema, struct_body: []const u8) error{Overflow}![*c]const u8 {
    const trimmed = std.mem.trimRight(u8, struct_body, &std.ascii.whitespace);
    if (trimmed.len == 0) {
        return writeStructSlots(schema.hints, &.{}, false);
    }
    var filled_buf: [Schema.max_hint_slots][]const u8 = undefined;
    const filled = parseFilledFields(struct_body, &filled_buf);

    if (partialKey(lastSegment(struct_body))) |pk| {
        for (schema.hints) |slot| {
            if (sliceContainsString(filled, slot.name)) continue;
            if (!std.ascii.startsWithIgnoreCase(slot.name, pk)) continue;
            const text = std.fmt.bufPrintZ(&hint_buf, "{s} = …", .{slot.name[pk.len..]}) catch return error.Overflow;
            return text.ptr;
        }
        return null;
    }

    if (trimmed[trimmed.len - 1] != ',') return null;
    return writeStructSlots(schema.hints, filled, false);
}

/// Return the slice of `body` after the most recent depth-0 comma (or
/// the whole body if there isn't one). Strings, nested braces/brackets
/// are skipped — commas inside them don't split.
fn lastSegment(body: []const u8) []const u8 {
    var depth: u32 = 0;
    var in_string: ?u8 = null;
    var last_comma: ?usize = null;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (in_string) |q| {
            if (ch == '\\' and i + 1 < body.len) {
                i += 1;
                continue;
            }
            if (ch == q) in_string = null;
            continue;
        }
        switch (ch) {
            '"', '\'' => in_string = ch,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) {
                last_comma = i;
            },
            else => {},
        }
    }
    const start = if (last_comma) |lc| lc + 1 else 0;
    return body[start..];
}

/// If the segment looks like `[ws].IDENT[ws]` with no `=` yet, return
/// the identifier (without the leading `.`). Returns null when the user
/// has moved past the key — e.g. typed `=`, opened a value, or there's
/// no leading `.` at all.
fn partialKey(segment: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, segment, &std.ascii.whitespace);
    if (t.len == 0 or t[0] != '.') return null;
    var end: usize = 1;
    while (end < t.len) : (end += 1) {
        const ch = t[end];
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') break;
    }
    if (end < t.len) {
        const rest = std.mem.trimLeft(u8, t[end..], &std.ascii.whitespace);
        if (rest.len > 0) return null;
    }
    return t[1..end];
}

/// Render the slots not in `filled`, comma-joined. `wrap` surrounds the
/// list with ` .{ … }` for the call-skeleton hint; otherwise the list is
/// emitted with a single leading space (isocline glues the hint directly
/// onto the typed text).
fn writeStructSlots(
    slots: []const Schema.HintSlot,
    filled: []const []const u8,
    wrap: bool,
) error{Overflow}![*c]const u8 {
    var remaining: usize = 0;
    for (slots) |s| {
        if (!sliceContainsString(filled, s.name)) remaining += 1;
    }
    if (remaining == 0) return null;

    const cap = hint_buf.len - 1;
    var pos: usize = 0;
    const prefix = if (wrap) " .{ " else " ";
    if (pos + prefix.len > cap) return error.Overflow;
    @memcpy(hint_buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;
    var emitted: usize = 0;
    for (slots) |slot| {
        if (sliceContainsString(filled, slot.name)) continue;
        const sep = if (emitted == 0) "" else ", ";
        const open: u8 = if (slot.required) '<' else '[';
        const close: u8 = if (slot.required) '>' else ']';
        const piece_len = sep.len + 3 + slot.name.len;
        if (pos + piece_len > cap) return error.Overflow;
        @memcpy(hint_buf[pos..][0..sep.len], sep);
        pos += sep.len;
        hint_buf[pos] = open;
        pos += 1;
        hint_buf[pos] = '.';
        pos += 1;
        @memcpy(hint_buf[pos..][0..slot.name.len], slot.name);
        pos += slot.name.len;
        hint_buf[pos] = close;
        pos += 1;
        emitted += 1;
    }
    const suffix = if (wrap) " }" else "";
    if (pos + suffix.len > cap) return error.Overflow;
    @memcpy(hint_buf[pos..][0..suffix.len], suffix);
    pos += suffix.len;
    hint_buf[pos] = 0;
    return @ptrCast(&hint_buf);
}

fn writeWrappedSkeleton(slots: []const Schema.HintSlot) error{Overflow}![*c]const u8 {
    return writeStructSlots(slots, &.{}, true);
}

/// Find the byte offset just after the depth-0 `.{` that's still open at
/// `body`'s end. Returns null if no struct literal is open at this level.
fn findOpenStructLiteral(body: []const u8) ?usize {
    var depth: u32 = 0;
    var in_string: ?u8 = null;
    var open_at: ?usize = null;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (in_string) |q| {
            if (ch == '\\' and i + 1 < body.len) {
                i += 1;
                continue;
            }
            if (ch == q) in_string = null;
            continue;
        }
        switch (ch) {
            '"', '\'' => in_string = ch,
            '(', '[' => depth += 1,
            ')', ']' => if (depth > 0) {
                depth -= 1;
            },
            '{' => {
                // `.{` at depth 0 marks the call's struct-literal arg.
                var j: isize = @as(isize, @intCast(i)) - 1;
                while (j >= 0 and std.ascii.isWhitespace(body[@intCast(j)])) j -= 1;
                if (depth == 0 and open_at == null and j >= 0 and body[@intCast(j)] == '.') {
                    open_at = i + 1;
                }
                depth += 1;
            },
            '}' => {
                if (depth > 0) depth -= 1;
                if (depth == 0) open_at = null;
            },
            else => {},
        }
    }
    return open_at;
}

/// Extract field names that already have `.name = …` assignments at the
/// top level of the struct body. Buffer is provided by caller (small,
/// bounded by `Schema.max_hint_slots`).
fn parseFilledFields(body: []const u8, buf: [][]const u8) [][]const u8 {
    var n: usize = 0;
    var depth: u32 = 0;
    var in_string: ?u8 = null;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (in_string) |q| {
            if (ch == '\\' and i + 1 < body.len) {
                i += 1;
                continue;
            }
            if (ch == q) in_string = null;
            continue;
        }
        switch (ch) {
            '"', '\'' => in_string = ch,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            '.' => if (depth == 0) {
                const name_start = i + 1;
                var name_end = name_start;
                while (name_end < body.len) : (name_end += 1) {
                    const c2 = body[name_end];
                    if (!std.ascii.isAlphanumeric(c2) and c2 != '_') break;
                }
                if (name_end > name_start) {
                    var k = name_end;
                    while (k < body.len and std.ascii.isWhitespace(body[k])) k += 1;
                    if (k < body.len and body[k] == '=' and n < buf.len) {
                        buf[n] = body[name_start..name_end];
                        n += 1;
                    }
                }
                i = if (name_end > 0) name_end - 1 else i;
            },
            else => {},
        }
    }
    return buf[0..n];
}

fn sliceContainsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |n| if (std.mem.eql(u8, n, needle)) return true;
    return false;
}

pub fn readLine(prompt: [*:0]const u8) ?[]const u8 {
    // Isocline auto-appends the line to its (optionally-persisted) history.
    const line = c.ic_readline(prompt) orelse return null;
    return std.mem.sliceTo(line, 0);
}

pub fn freeLine(line: []const u8) void {
    c.ic_free(@ptrCast(@constCast(line.ptr)));
}

// Free-function `lp.log.sink` can't capture self; the agent sets this
// before installing the sink and clears it on teardown.
var active_for_log: ?*Terminal = null;

pub fn installLogSink(self: *Terminal) void {
    active_for_log = self;
    lp.log.sink = logSink;
}

pub fn uninstallLogSink(self: *Terminal) void {
    _ = self;
    lp.log.sink = null;
    active_for_log = null;
}

fn logSink(bytes: []const u8) void {
    if (active_for_log) |t| {
        // REPL already surfaces the clean `● ...` outcome line
        if (t.isRepl()) return;
        if (t.spinner.emitAbove(bytes)) return;
    }
    std.debug.lockStdErr();
    defer std.debug.unlockStdErr();
    _ = std.posix.write(std.posix.STDERR_FILENO, bytes) catch {};
}

pub fn interactiveTty() bool {
    return std.posix.isatty(std.posix.STDIN_FILENO) and std.posix.isatty(std.posix.STDERR_FILENO);
}

/// Current terminal width in columns, queried via TIOCGWINSZ on stderr.
/// Null when stderr isn't a tty, the ioctl fails, or the kernel reports 0
/// (some pseudo-ttys leave the field unset). Cheap enough to call per
/// render frame — picks up resizes without SIGWINCH plumbing.
pub fn columns() ?u16 {
    var ws: std.posix.winsize = undefined;
    // bitcast via c_uint: on archs where `_IOR` sets the direction bit
    // (MIPS/PPC/SPARC), `IOCGWINSZ` exceeds i32 range — a plain @intCast
    // panics there. The bitcast preserves the bit pattern.
    const req: c_int = @bitCast(@as(c_uint, std.posix.T.IOCGWINSZ));
    const rc = std.c.ioctl(std.posix.STDERR_FILENO, req, &ws);
    if (rc != 0 or ws.col == 0) return null;
    return ws.col;
}

/// Numbered TTY picker. `default` (if set) marks that row "(default)" and
/// makes Enter return that index. Errors with NoChoice after 3 invalid
/// attempts.
pub fn promptNumberedChoice(header: []const u8, items: []const []const u8, default: ?usize) !usize {
    var stdin_buf: [128]u8 = undefined;
    var stdin = std.fs.File.stdin().reader(&stdin_buf);

    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        std.debug.print("{s}\n", .{header});
        for (items, 0..) |item, idx| {
            const marker: []const u8 = if (default) |d| (if (d == idx) " (default)" else "") else "";
            std.debug.print("  {d:>3}) {s}{s}\n", .{ idx + 1, item, marker });
        }
        std.debug.print("> ", .{});

        const line = stdin.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.StreamTooLong, error.ReadFailed => return error.UserCancelled,
        };
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) {
            if (default) |d| return d;
            std.debug.print("Invalid input — type a number.\n", .{});
            continue;
        }
        const choice = std.fmt.parseInt(usize, trimmed, 10) catch {
            const hint: []const u8 = if (default != null) " (or press Enter for default)" else "";
            std.debug.print("Invalid input — type a number{s}.\n", .{hint});
            continue;
        };
        if (choice >= 1 and choice <= items.len) return choice - 1;
        std.debug.print("Out of range.\n", .{});
    }
    return error.NoChoice;
}

pub fn printAssistant(_: *Terminal, text: []const u8) void {
    const fd = std.posix.STDOUT_FILENO;
    _ = std.posix.write(fd, text) catch {};
    _ = std.posix.write(fd, "\n") catch {};
}

// Must exceed the downstream LLM-judge's snapshot window so it has full
// grounding evidence. Does not cap the agent's own LLM, which gets up to
// tool_output_max_bytes (1 MiB) via Agent.zig:capToolOutput. Bypassed in
// REPL where the human can scroll.
const max_result_display_len = 2000;

/// Tool-outcome line shared by REPL slash commands and LLM tool calls.
/// REPL: green ● on success, red ● on error. Non-REPL prefixes `[result:
/// name]`; success gates on `medium+`, errors bypass the gate so a
/// failing script still surfaces *why* at the default verbosity.
pub fn printToolOutcome(self: *Terminal, name: []const u8, text: []const u8, is_error: bool) void {
    if (self.repl_arena) |*a| {
        defer _ = a.reset(.retain_capacity);
        const bytes = formatReplOutcome(a.allocator(), text, is_error) catch return;
        if (self.spinner.emitAbove(bytes)) return;
        _ = std.posix.write(std.posix.STDERR_FILENO, bytes) catch {};
        return;
    }
    if (!is_error and !atLeast(self.verbosity, .medium)) return;
    const truncated = text[0..@min(text.len, max_result_display_len)];
    const ellipsis: []const u8 = if (text.len > max_result_display_len) "..." else "";
    const color: []const u8 = if (is_error) ansi.red else ansi.green;
    std.debug.print("{s}{s}[result: {s}]{s} {s}{s}\n", .{ ansi.dim, color, name, ansi.reset, truncated, ellipsis });
}

/// REPL outcome line: colored ● marker followed by the body, pretty-printed
/// if JSON. Builds the entire payload in the arena so callers can route it
/// past the spinner (`emitAbove`) without interleaving with frame writes.
fn formatReplOutcome(arena: std.mem.Allocator, text: []const u8, is_error: bool) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;

    // Most tool results are plain text (markdown, URLs, action confirmations).
    // Skip the JSON parse + Value tree allocation unless the payload could
    // plausibly be JSON — `text` may be up to 1 MiB.
    const trimmed = std.mem.trimLeft(u8, text, " \t\r\n");
    const looks_json = trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[');
    const parsed: ?std.json.Value = if (looks_json)
        std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch null
    else
        null;
    const sep: []const u8 = if (parsed != null) "\n" else " ";
    const color: []const u8 = if (is_error) ansi.red else ansi.green;
    try w.print("{s}●{s}{s}", .{ color, ansi.reset, sep });
    if (parsed) |v| {
        std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, w) catch {
            try w.writeAll(text);
        };
    } else {
        try w.writeAll(text);
    }
    try w.writeByte('\n');
    return aw.written();
}

pub fn printError(self: *Terminal, comptime fmt: []const u8, args: anytype) void {
    self.printSeverity(ansi.red, "Error", fmt, args);
}

pub fn printWarning(self: *Terminal, comptime fmt: []const u8, args: anytype) void {
    self.printSeverity(ansi.yellow, "Warning", fmt, args);
}

fn printSeverity(self: *Terminal, color: []const u8, label: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (self.repl_arena) |*a| {
        defer _ = a.reset(.retain_capacity);
        var aw: std.Io.Writer.Allocating = .init(a.allocator());
        aw.writer.print("{s}●{s} " ++ fmt ++ "\n", .{ color, ansi.reset } ++ args) catch return;
        const bytes = aw.written();
        if (self.spinner.emitAbove(bytes)) return;
        _ = std.posix.write(std.posix.STDERR_FILENO, bytes) catch {};
        return;
    }
    std.debug.print("{s}{s}{s}: " ++ fmt ++ "{s}\n", .{ ansi.bold, color, label } ++ args ++ .{ansi.reset});
}

pub fn printInfo(self: *Terminal, comptime fmt: []const u8, args: anytype) void {
    if (!self.isRepl() and !atLeast(self.verbosity, .medium)) return;
    std.debug.print(fmt ++ "\n", args);
}

pub fn printDimmed(self: *Terminal, comptime fmt: []const u8, args: anytype) void {
    if (!self.isRepl() and !atLeast(self.verbosity, .medium)) return;
    std.debug.print(ansi.dim ++ fmt ++ ansi.reset ++ "\n", args);
}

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

//! ZigScript: the Zig-syntax replay artifact for Lightpanda.
//!
//! A script is a sequence of Zig statements that drive the browser via a
//! fixed set of host functions (goto, extract, click, …). We wrap the
//! user's statements in a stub function before handing the buffer to
//! `std.zig.Ast.parse`, then walk the resulting AST against a small
//! interpreter. The Zig parser only does syntax; we never type-check.
//!
//! Surface includes: `const`/`var` declarations and field assignment;
//! struct/array literals; array indexing and slicing (with end-clamped
//! to length); `for (slice) |item|` with reference payload semantics
//! (loop var aliases the array element so body mutations persist);
//! `if`/`else`; `return`; member access; calls to host functions; and
//! `++` for runtime string/array concat (stringifies non-array
//! operands). Everything else parses but the evaluator errors loudly.

const std = @import("std");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;
const Schema = @import("Schema.zig");
const Ast = std.zig.Ast;

const wrap_prefix = "pub fn __lp_script() void {\n";
const wrap_suffix = "\n}\n";

/// Dynamic value flavor. Aliased to `std.json.Value` so struct/array
/// literals integrate with the existing extract pipeline (which already
/// speaks JSON) at zero conversion cost.
pub const Value = std.json.Value;

pub const ParseError = error{
    SyntaxError,
} || std.mem.Allocator.Error;

pub const RuntimeError = error{
    UnsupportedSyntax,
    UnknownIdentifier,
    UnknownFunction,
    BadArgCount,
    BadArgType,
    /// Member access on a non-object, or missing field.
    BadFieldAccess,
    /// Assignment target isn't a recognized lvalue (identifier or field
    /// access).
    InvalidAssignTarget,
    /// `for (x) |…|` where `x` doesn't evaluate to an array.
    NotIterable,
    /// `if (cond)` where cond doesn't evaluate to a bool.
    NotBoolean,
    /// Comparison operator received types it doesn't know how to compare.
    UncomparableTypes,
    InvalidStringLiteral,
    InvalidNumberLiteral,
    /// A real-browser host fn (RealHost) failed inside `lp.tools.call`,
    /// or its in-band `is_error` was true. Reason is propagated through
    /// `RealHost.last_error_text`.
    HostCallFailed,
} || std.mem.Allocator.Error;

pub const Script = struct {
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    ast: Ast,
    body: Ast.Node.Index,

    pub fn parse(allocator: std.mem.Allocator, user_source: []const u8) ParseError!Script {
        // Writer-error branch is unreachable with err_writer = null.
        const outcome = parseStatus(allocator, user_source, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        return switch (outcome) {
            .ok => |s| s,
            .incomplete, .syntax_error => error.SyntaxError,
        };
    }

    pub fn deinit(self: *Script) void {
        self.ast.deinit(self.allocator);
        self.allocator.free(self.source);
    }

    /// Map a byte offset in the wrapped `source` back to the user's
    /// original source. Returns 0 for anything inside the wrapper.
    pub fn userOffset(_: *const Script, wrapped_offset: usize) usize {
        if (wrapped_offset < wrap_prefix.len) return 0;
        return wrapped_offset - wrap_prefix.len;
    }

    /// 1-indexed (line, column) of a node's first token within the
    /// user's original source. `wrap_prefix` ends with a newline, so
    /// subtract one line to skip it.
    pub fn nodeLocation(self: *const Script, node: Ast.Node.Index) struct { line: usize, column: usize } {
        const loc = self.ast.tokenLocation(0, self.ast.firstToken(node));
        const line = if (loc.line >= 1) loc.line else 0;
        return .{ .line = line, .column = loc.column + 1 };
    }
};

/// Three-state parse outcome the REPL needs. `incomplete` means the
/// parser failed but every non-note error points past the end of the
/// user's typed input (i.e. into the wrapper's tail) — so the user is
/// mid-block and we should keep buffering. `syntax_error` means a real
/// error landed inside the typed text. Already-printed if `err_writer`
/// was non-null; the union itself carries no error payload.
pub const ParseOutcome = union(enum) {
    ok: Script,
    incomplete,
    syntax_error,
};

/// Parse `user_source` wrapped in the standard stub function and report
/// whether it's a complete program, mid-typing, or a real syntax error.
///
/// When `err_writer` is non-null, the first non-note error is rendered
/// to it before returning `.syntax_error` (line + column + Zig's own
/// error message). Callers that don't need pretty errors pass `null`.
///
/// Lifetime: `.ok` returns a Script owning its own buffer + AST (caller
/// deinits). `.incomplete` and `.syntax_error` clean up internally.
pub fn parseStatus(
    allocator: std.mem.Allocator,
    user_source: []const u8,
    err_writer: ?*std.Io.Writer,
) (ParseError || std.Io.Writer.Error)!ParseOutcome {
    const wrapped_len = wrap_prefix.len + user_source.len + wrap_suffix.len;
    const buf = try allocator.allocSentinel(u8, wrapped_len, 0);
    errdefer allocator.free(buf);
    @memcpy(buf[0..wrap_prefix.len], wrap_prefix);
    @memcpy(buf[wrap_prefix.len..][0..user_source.len], user_source);
    @memcpy(buf[wrap_prefix.len + user_source.len ..][0..wrap_suffix.len], wrap_suffix);

    var ast = try Ast.parse(allocator, buf, .zig);
    errdefer ast.deinit(allocator);

    if (ast.errors.len == 0) {
        const root_decls = ast.rootDecls();
        std.debug.assert(root_decls.len == 1);
        const fn_node = root_decls[0];
        std.debug.assert(ast.nodeTag(fn_node) == .fn_decl);
        const body = ast.nodeData(fn_node).node_and_node[1];
        return .{ .ok = .{
            .allocator = allocator,
            .source = buf,
            .ast = ast,
            .body = body,
        } };
    }

    // Incomplete iff every non-note error lands at or past the user's
    // typed cutoff (the wrapper's tail / EOF). `token_is_prev` blames the
    // previous token, so step forward one to find the real offender.
    const user_end = wrap_prefix.len + user_source.len;
    var has_user_error = false;
    var first_err: ?Ast.Error = null;
    for (ast.errors) |err| {
        if (err.is_note) continue;
        if (first_err == null) first_err = err;
        const offender = if (err.token_is_prev) err.token + 1 else err.token;
        if (ast.tokenStart(offender) < user_end) {
            has_user_error = true;
            break;
        }
    }

    if (!has_user_error) {
        ast.deinit(allocator);
        allocator.free(buf);
        return .incomplete;
    }

    if (err_writer) |w| {
        const err = first_err.?;
        const loc = ast.tokenLocation(0, err.token);
        const user_line = if (loc.line >= 1) loc.line else 0;
        try w.print("line {d}:{d}: ", .{ user_line, loc.column + 1 });
        try ast.renderError(err, w);
        try w.writeByte('\n');
    }

    ast.deinit(allocator);
    allocator.free(buf);
    return .syntax_error;
}

pub const Host = struct {
    context: *anyopaque,
    callFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, args: []const Value) RuntimeError!Value,
};

/// Adapter that lets a DSL script drive a real Lightpanda browser
/// session. Routes each host call through `lp.tools.call`, doing two
/// pieces of impedance matching:
///
///   1. Argument shape. Every tool call passes a single struct literal
///      (`@goto(.{ .url = "https://x" })`), which becomes the JSON object
///      `lp.tools.call` expects. `extract` is the one twist — its struct
///      is the user's output schema, so we stringify it and rewrap as
///      `{ schema: "<json>" }`.
///
///   2. Result shape. `extract` returns a JSON-stringified result —
///      decode back to a `Value` so scripts can navigate it. Other tools
///      return human-readable text, surfaced as a `.string` value. Tools
///      with no useful return (`goto`, `click`, …) yield `.null`.
pub const RealHost = struct {
    session: *lp.Session,
    registry: *lp.CDPNode.Registry,
    /// Populated when `lp.tools.call` returns `is_error = true` (eval /
    /// extract surfaced a JS-level error) or raised. Callers that hit
    /// `error.HostCallFailed` read this for context.
    last_error_text: ?[]const u8 = null,

    pub fn asHost(self: *RealHost) Host {
        return .{ .context = @ptrCast(self), .callFn = call };
    }

    fn call(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, args: []const Value) RuntimeError!Value {
        const self: *RealHost = @ptrCast(@alignCast(ctx));
        const tool = std.meta.stringToEnum(BrowserTool, name) orelse return error.UnknownFunction;
        const tool_args = try coerceArgs(arena, tool, args);

        const result = browser_tools.call(arena, self.session, self.registry, name, tool_args) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.last_error_text = @errorName(err);
                return error.HostCallFailed;
            },
        };
        if (result.is_error) {
            self.last_error_text = result.text;
            return error.HostCallFailed;
        }
        return try decodeResult(arena, tool, result.text);
    }
};

/// Convert DSL-shaped args to the single `?std.json.Value` arguments
/// blob `browser_tools.call` expects. Tools take a single struct literal,
/// which we pass through unchanged. `extract` is the exception — its
/// struct is the user's output schema, so we stringify it and rewrap as
/// `{ schema: "<json>" }`.
pub fn coerceArgs(arena: std.mem.Allocator, tool: BrowserTool, args: []const Value) RuntimeError!?Value {
    if (args.len == 0) return null;
    if (args.len != 1) return error.BadArgCount;
    if (args[0] != .object) return error.BadArgType;

    if (tool == .extract) {
        var aw: std.Io.Writer.Allocating = .init(arena);
        std.json.Stringify.value(args[0], .{}, &aw.writer) catch return error.BadArgType;
        var obj: std.json.ObjectMap = .init(arena);
        try obj.put("schema", .{ .string = aw.written() });
        return Value{ .object = obj };
    }

    return args[0];
}

/// Tool output is a `[]const u8`. For `extract`, that's a JSON blob —
/// parse it back so scripts can field-access the result. Tools with no
/// payload (`goto`, `click`, …) return `.null`. The rest surface as
/// strings.
pub fn decodeResult(arena: std.mem.Allocator, tool: BrowserTool, text: []const u8) RuntimeError!Value {
    if (tool == .extract) {
        return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return error.BadArgType;
    }
    if (!tool.producesData()) return Value{ .null = {} };
    return Value{ .string = try arena.dupe(u8, text) };
}

fn stringifyInto(arena: std.mem.Allocator, out: *std.ArrayList(u8), v: Value) RuntimeError!void {
    switch (v) {
        .null => try out.appendSlice(arena, "null"),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .float => |n| try out.print(arena, "{d}", .{n}),
        .number_string => |s| try out.appendSlice(arena, s),
        .string => |s| try out.appendSlice(arena, s),
        .array, .object => {
            // JSON-stringify nested structures so a script never has to
            // hand-format them.
            var aw: std.Io.Writer.Allocating = .init(arena);
            defer aw.deinit();
            std.json.Stringify.value(v, .{}, &aw.writer) catch return error.BadArgType;
            try out.appendSlice(arena, aw.written());
        },
    }
}

/// Interpreter state. Owns an arena that backs every value, env key,
/// and host-fn allocation produced during a single `run`.
pub const Vm = struct {
    arena: std.heap.ArenaAllocator,
    /// Bindings live as `*Value` so field assignment can mutate through
    /// the pointer. `const x = …` allocates a fresh slot; `for (s) |x|`
    /// binds `x` to `&s.array.items[i]` so body mutations persist into
    /// the source array.
    env: std.StringHashMapUnmanaged(*Value),
    host: Host,
    /// First-error trail. `fail()` populates these; the runner reads them
    /// after a runtime error to print `path:line:col: <msg>`. Only the
    /// earliest error wins so deeper frames don't overwrite the source
    /// site the user actually cares about.
    error_node: ?Ast.Node.Index = null,
    error_msg: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, host: Host) Vm {
        return .{
            .arena = .init(allocator),
            .env = .empty,
            .host = host,
        };
    }

    /// Record the first runtime error site and return `err` so callers
    /// can `return self.fail(...)` in one line. Format failures fall
    /// through silently — the error tag still propagates.
    fn fail(
        self: *Vm,
        node: Ast.Node.Index,
        comptime fmt: []const u8,
        args: anytype,
        err: RuntimeError,
    ) RuntimeError {
        if (self.error_node == null) {
            self.error_node = node;
            self.error_msg = std.fmt.allocPrint(self.arena.allocator(), fmt, args) catch null;
        }
        return err;
    }

    pub fn deinit(self: *Vm) void {
        self.arena.deinit();
    }

    pub fn run(self: *Vm, script: *const Script) RuntimeError!?Value {
        return try self.evalBlock(&script.ast, script.body);
    }

    /// Walk a block's statements until one returns a Value (i.e. a
    /// `return` was reached) or the block ends.
    fn evalBlock(self: *Vm, ast: *const Ast, node: Ast.Node.Index) RuntimeError!?Value {
        var buf: [2]Ast.Node.Index = undefined;
        const stmts = ast.blockStatements(&buf, node) orelse return error.UnsupportedSyntax;
        for (stmts) |s| {
            if (try self.evalStmt(ast, s)) |v| return v;
        }
        return null;
    }

    fn evalStmt(self: *Vm, ast: *const Ast, node: Ast.Node.Index) RuntimeError!?Value {
        const tag = ast.nodeTag(node);
        // Block as statement (e.g. naked `{ ... }`).
        switch (tag) {
            .block_two, .block_two_semicolon, .block, .block_semicolon => return self.evalBlock(ast, node),
            .@"return" => {
                const opt = ast.nodeData(node).opt_node;
                if (opt.unwrap()) |expr| return try self.evalExpr(ast, expr);
                return Value{ .null = {} };
            },
            .simple_var_decl => {
                const main_tok = ast.nodeMainToken(node);
                const name = ast.tokenSlice(main_tok + 1);
                const vd = ast.fullVarDecl(node) orelse return error.UnsupportedSyntax;
                const init_node = vd.ast.init_node.unwrap() orelse return error.UnsupportedSyntax;
                const val = try self.evalExpr(ast, init_node);
                try self.declare(name, val);
                return null;
            },
            .assign => return self.evalAssign(ast, node),
            .for_simple => {
                const f = ast.fullFor(node) orelse return error.UnsupportedSyntax;
                return self.evalFor(ast, f);
            },
            .@"if", .if_simple => {
                const i = ast.fullIf(node) orelse return error.UnsupportedSyntax;
                return self.evalIf(ast, i);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                // Bare expression statement (e.g. `@goto(.{ .url = "…" });`).
                _ = try self.evalExpr(ast, node);
                return null;
            },
            else => return error.UnsupportedSyntax,
        }
    }

    fn evalAssign(self: *Vm, ast: *const Ast, node: Ast.Node.Index) RuntimeError!?Value {
        const d = ast.nodeData(node).node_and_node;
        const lhs = d[0];
        const rhs_val = try self.evalExpr(ast, d[1]);

        switch (ast.nodeTag(lhs)) {
            .identifier => {
                const name = ast.tokenSlice(ast.nodeMainToken(lhs));
                const slot = self.env.get(name) orelse return error.UnknownIdentifier;
                slot.* = rhs_val;
                return null;
            },
            .field_access => {
                const fd = ast.nodeData(lhs).node_and_token;
                const parent = try self.lvaluePtr(ast, fd[0]);
                if (parent.* != .object) return error.BadFieldAccess;
                // Dupe the field name into the Vm arena — the Script that
                // owns ast.source may be deinit'd long before the object
                // (REPL: one Script per input, env outlives them all).
                const field = try self.arena.allocator().dupe(u8, ast.tokenSlice(fd[1]));
                try parent.object.put(field, rhs_val);
                return null;
            },
            else => return error.InvalidAssignTarget,
        }
    }

    fn evalFor(self: *Vm, ast: *const Ast, f: Ast.full.For) RuntimeError!?Value {
        // Single-input form only (`for (xs) |x|`). Multi-input + range
        // forms are out of scope until a real script needs them.
        if (f.ast.inputs.len != 1) return error.UnsupportedSyntax;

        // The loop body mutates through the payload (e.g. `story.x = y`).
        // To make those writes land in the source array, we point the
        // payload at `&items[i]` rather than at a copy.
        const slice_ptr = try self.lvaluePtr(ast, f.ast.inputs[0]);
        if (slice_ptr.* != .array) return error.NotIterable;

        // `|item|` and `|*item|` are treated the same — both bind by ref.
        // The `*` token (if present) sits at payload_token and the name
        // follows it.
        const pt = f.payload_token;
        const name_tok = if (ast.tokenTag(pt) == .asterisk) pt + 1 else pt;
        const item_name = ast.tokenSlice(name_tok);

        const arena = self.arena.allocator();
        const dup_name = try arena.dupe(u8, item_name);

        // Snapshot any prior binding so we can restore on loop exit (the
        // user might have a variable called the same thing in the outer
        // scope).
        const prior = self.env.get(item_name);

        var i: usize = 0;
        while (i < slice_ptr.array.items.len) : (i += 1) {
            try self.env.put(arena, dup_name, &slice_ptr.array.items[i]);
            if (try self.evalStmt(ast, f.ast.then_expr)) |v| {
                // early `return` inside the body
                if (prior) |p| try self.env.put(arena, dup_name, p) else _ = self.env.remove(item_name);
                return v;
            }
        }

        if (prior) |p| try self.env.put(arena, dup_name, p) else _ = self.env.remove(item_name);
        return null;
    }

    fn evalIf(self: *Vm, ast: *const Ast, i: Ast.full.If) RuntimeError!?Value {
        const cond = try self.evalExpr(ast, i.ast.cond_expr);
        if (cond != .bool) return error.NotBoolean;
        if (cond.bool) {
            return self.evalStmt(ast, i.ast.then_expr);
        } else if (i.ast.else_expr.unwrap()) |else_node| {
            return self.evalStmt(ast, else_node);
        }
        return null;
    }

    fn evalExpr(self: *Vm, ast: *const Ast, node: Ast.Node.Index) RuntimeError!Value {
        switch (ast.nodeTag(node)) {
            .identifier => {
                const text = ast.tokenSlice(ast.nodeMainToken(node));
                // `true`/`false`/`null` tokenize as identifiers — the
                // parser doesn't reserve them.
                if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
                if (std.mem.eql(u8, text, "null")) return .{ .null = {} };
                const slot = self.env.get(text) orelse return error.UnknownIdentifier;
                return slot.*;
            },
            .number_literal => {
                const text = ast.tokenSlice(ast.nodeMainToken(node));
                const n = std.fmt.parseInt(i64, text, 0) catch return error.InvalidNumberLiteral;
                return .{ .integer = n };
            },
            .string_literal => {
                const raw = ast.tokenSlice(ast.nodeMainToken(node));
                const arena = self.arena.allocator();
                const decoded = std.zig.string_literal.parseAlloc(arena, raw) catch return error.InvalidStringLiteral;
                return .{ .string = decoded };
            },
            .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const si = ast.fullStructInit(&buf, node) orelse return error.UnsupportedSyntax;
                return try self.evalStructInit(ast, si);
            },
            .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const ai = ast.fullArrayInit(&buf, node) orelse return error.UnsupportedSyntax;
                return try self.evalArrayInit(ast, ai);
            },
            .field_access => {
                const data = ast.nodeData(node).node_and_token;
                const lhs = try self.evalExpr(ast, data[0]);
                if (lhs != .object) return error.BadFieldAccess;
                const field_name = ast.tokenSlice(data[1]);
                return lhs.object.get(field_name) orelse error.BadFieldAccess;
            },
            .array_access => {
                const data = ast.nodeData(node).node_and_node;
                const arr = try self.evalExpr(ast, data[0]);
                if (arr != .array) return self.fail(data[0], "cannot index into non-array value", .{}, error.NotIterable);
                const idx = try self.evalExpr(ast, data[1]);
                if (idx != .integer) return self.fail(data[1], "array index must be an integer", .{}, error.BadArgType);
                if (idx.integer < 0) return self.fail(data[1], "negative array index {d}", .{idx.integer}, error.BadArgType);
                const i: usize = @intCast(idx.integer);
                if (i >= arr.array.items.len) return self.fail(data[1], "index {d} out of bounds (array has {d} item(s))", .{ i, arr.array.items.len }, error.BadArgType);
                return arr.array.items[i];
            },
            .slice, .slice_open => {
                const s = ast.fullSlice(node) orelse return error.UnsupportedSyntax;
                const arr = try self.evalExpr(ast, s.ast.sliced);
                if (arr != .array) return self.fail(s.ast.sliced, "cannot slice non-array value", .{}, error.NotIterable);
                const len = arr.array.items.len;
                const start_val = try self.evalExpr(ast, s.ast.start);
                if (start_val != .integer or start_val.integer < 0) return self.fail(s.ast.start, "slice start must be a non-negative integer", .{}, error.BadArgType);
                // Clamp bounds so `arr[0..5]` on a shorter array just yields
                // what's there. start > end (a real inversion) still errors.
                const start = @min(@as(usize, @intCast(start_val.integer)), len);
                const end: usize = if (s.ast.end.unwrap()) |end_node| blk: {
                    const end_val = try self.evalExpr(ast, end_node);
                    if (end_val != .integer or end_val.integer < 0) return self.fail(end_node, "slice end must be a non-negative integer", .{}, error.BadArgType);
                    break :blk @min(@as(usize, @intCast(end_val.integer)), len);
                } else len;
                if (start > end) return self.fail(node, "slice start {d} > end {d}", .{ start, end }, error.BadArgType);
                const arena = self.arena.allocator();
                var out: std.json.Array = .init(arena);
                try out.appendSlice(arr.array.items[start..end]);
                return .{ .array = out };
            },
            .equal_equal => return self.evalCompare(ast, node, .eq),
            .bang_equal => return self.evalCompare(ast, node, .ne),
            .array_cat => {
                const data = ast.nodeData(node).node_and_node;
                const lhs = try self.evalExpr(ast, data[0]);
                const rhs = try self.evalExpr(ast, data[1]);
                const arena = self.arena.allocator();
                // Array-array concat keeps the array shape; everything else
                // stringifies and concatenates as text. That subsumes `fmt`
                // for the common "prefix + value" templates.
                if (lhs == .array and rhs == .array) {
                    var out: std.json.Array = .init(arena);
                    try out.appendSlice(lhs.array.items);
                    try out.appendSlice(rhs.array.items);
                    return .{ .array = out };
                }
                if (lhs == .array or rhs == .array) {
                    return self.fail(node, "`++` cannot mix an array with a non-array operand", .{}, error.BadArgType);
                }
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(arena);
                try stringifyInto(arena, &out, lhs);
                try stringifyInto(arena, &out, rhs);
                return .{ .string = try out.toOwnedSlice(arena) };
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const params = ast.builtinCallParams(&buf, node) orelse return error.UnsupportedSyntax;
                const tok_slice = ast.tokenSlice(ast.nodeMainToken(node));
                // Tokens for builtins are spelled `@name`; strip the leading `@`.
                if (tok_slice.len < 2 or tok_slice[0] != '@') return error.UnsupportedSyntax;
                return try self.callHostFn(ast, tok_slice[1..], params);
            },
            else => return error.UnsupportedSyntax,
        }
    }

    /// Resolve a node as a `*Value`. Identifiers point into the env;
    /// `field_access` walks `.object.getPtr` through the chain. Any other
    /// expression evaluates to a value and gets stuffed into a fresh
    /// arena slot, so callers (e.g. `for`) can always treat the result
    /// uniformly even when the source is a literal or call return.
    fn lvaluePtr(self: *Vm, ast: *const Ast, node: Ast.Node.Index) RuntimeError!*Value {
        switch (ast.nodeTag(node)) {
            .identifier => {
                const text = ast.tokenSlice(ast.nodeMainToken(node));
                if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "null")) {
                    return self.tempSlot(try self.evalExpr(ast, node));
                }
                return self.env.get(text) orelse error.UnknownIdentifier;
            },
            .field_access => {
                const data = ast.nodeData(node).node_and_token;
                const parent = try self.lvaluePtr(ast, data[0]);
                if (parent.* != .object) return error.BadFieldAccess;
                const field = ast.tokenSlice(data[1]);
                return parent.object.getPtr(field) orelse error.BadFieldAccess;
            },
            else => return self.tempSlot(try self.evalExpr(ast, node)),
        }
    }

    fn tempSlot(self: *Vm, v: Value) RuntimeError!*Value {
        const slot = try self.arena.allocator().create(Value);
        slot.* = v;
        return slot;
    }

    fn declare(self: *Vm, name: []const u8, val: Value) RuntimeError!void {
        const arena = self.arena.allocator();
        const slot = try arena.create(Value);
        slot.* = val;
        try self.env.put(arena, try arena.dupe(u8, name), slot);
    }

    const CmpOp = enum { eq, ne };

    fn evalCompare(self: *Vm, ast: *const Ast, node: Ast.Node.Index, op: CmpOp) RuntimeError!Value {
        const d = ast.nodeData(node).node_and_node;
        const lhs = try self.evalExpr(ast, d[0]);
        const rhs = try self.evalExpr(ast, d[1]);
        const equal = try valueEqual(lhs, rhs);
        return .{ .bool = if (op == .eq) equal else !equal };
    }

    fn evalStructInit(self: *Vm, ast: *const Ast, si: Ast.full.StructInit) RuntimeError!Value {
        const arena = self.arena.allocator();
        var obj: std.json.ObjectMap = .init(arena);
        try obj.ensureTotalCapacity(si.ast.fields.len);
        for (si.ast.fields) |field_node| {
            // `.name = value` lays down three tokens before the value:
            // `.`, NAME, `=`. The value's first token has index N; the
            // name is at N-2.
            const value_first_tok = ast.firstToken(field_node);
            // Dupe the field name into the Vm arena — `ast.tokenSlice`
            // aliases into `Script.source`, which the REPL deinits per
            // input while the resulting object outlives many inputs.
            const name = try arena.dupe(u8, ast.tokenSlice(value_first_tok - 2));
            const val = try self.evalExpr(ast, field_node);
            try obj.put(name, val);
        }
        return .{ .object = obj };
    }

    fn evalArrayInit(self: *Vm, ast: *const Ast, ai: Ast.full.ArrayInit) RuntimeError!Value {
        const arena = self.arena.allocator();
        var arr: std.json.Array = .init(arena);
        try arr.ensureTotalCapacity(ai.ast.elements.len);
        for (ai.ast.elements) |elem| {
            const val = try self.evalExpr(ast, elem);
            arr.appendAssumeCapacity(val);
        }
        return .{ .array = arr };
    }

    fn callHostFn(self: *Vm, ast: *const Ast, name: []const u8, params: []const Ast.Node.Index) RuntimeError!Value {
        const arena = self.arena.allocator();
        const args = try arena.alloc(Value, params.len);
        for (params, 0..) |p, i| {
            args[i] = try self.evalExpr(ast, p);
        }
        return self.host.callFn(self.host.context, arena, name, args);
    }
};

/// Primitive deep equality. Defined only for cases scripts plausibly
/// hit — strings, numbers, bools, nulls. Object/array comparison is left
/// as `UncomparableTypes` until a real use case appears.
fn valueEqual(a: Value, b: Value) RuntimeError!bool {
    if (@as(std.meta.Tag(Value), a) != @as(std.meta.Tag(Value), b)) {
        // Cross-type compare — except null==null which is handled by the
        // tag check above. Treat as not-equal rather than erroring; this
        // matches JS `==` enough for boolean conditions.
        return false;
    }
    return switch (a) {
        .null => true,
        .bool => a.bool == b.bool,
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        .number_string => std.mem.eql(u8, a.number_string, b.number_string),
        .string => std.mem.eql(u8, a.string, b.string),
        .array, .object => error.UncomparableTypes,
    };
}

// --- Tests ---

const TestHost = struct {
    /// All goto URLs observed, in order. Tests assert against the sequence.
    gotos: std.ArrayList([]const u8) = .empty,
    /// Each `extract` call returns this in order, advancing `extract_idx`.
    extract_returns: []const Value = &.{},
    extract_idx: usize = 0,
    /// Last extract schema received (for shape assertions).
    last_extract_schema: ?Value = null,

    fn deinit(self: *TestHost, allocator: std.mem.Allocator) void {
        for (self.gotos.items) |g| allocator.free(g);
        self.gotos.deinit(allocator);
    }

    fn call(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, args: []const Value) RuntimeError!Value {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, "getUrl")) {
            if (args.len != 0) return error.BadArgCount;
            return .{ .string = try arena.dupe(u8, "https://example.com") };
        }
        if (std.mem.eql(u8, name, "goto")) {
            if (args.len != 1) return error.BadArgCount;
            if (args[0] != .object) return error.BadArgType;
            const url = args[0].object.get("url") orelse return error.BadArgType;
            if (url != .string) return error.BadArgType;
            try self.gotos.append(std.testing.allocator, try std.testing.allocator.dupe(u8, url.string));
            return .{ .null = {} };
        }
        if (std.mem.eql(u8, name, "extract")) {
            if (args.len != 1) return error.BadArgCount;
            if (args[0] != .object) return error.BadArgType;
            self.last_extract_schema = args[0];
            if (self.extract_idx < self.extract_returns.len) {
                const v = self.extract_returns[self.extract_idx];
                self.extract_idx += 1;
                return v;
            }
            return .{ .object = std.json.ObjectMap.init(arena) };
        }
        return error.UnknownFunction;
    }

    fn asHost(self: *TestHost) Host {
        return .{ .context = @ptrCast(self), .callFn = call };
    }
};

test "parseStatus: incomplete on open brace" {
    const outcome = try parseStatus(std.testing.allocator, "for (xs) |x| {", null);
    try std.testing.expect(outcome == .incomplete);
}

test "parseStatus: incomplete on open paren" {
    const outcome = try parseStatus(std.testing.allocator, "@goto(", null);
    try std.testing.expect(outcome == .incomplete);
}

test "parseStatus: incomplete on dangling binary op" {
    const outcome = try parseStatus(std.testing.allocator, "const x = 1 +", null);
    try std.testing.expect(outcome == .incomplete);
}

test "parseStatus: syntax_error on real malformed input" {
    const outcome = try parseStatus(std.testing.allocator, "const x = ;", null);
    try std.testing.expect(outcome == .syntax_error);
}

test "Vm: return literal" {
    var script = try Script.parse(std.testing.allocator, "return \"hello\";");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqualStrings("hello", r.string);
}

test "Vm: const + identifier lookup" {
    var script = try Script.parse(std.testing.allocator, "const x = 42; return x;");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 42), r.integer);
}

test "Vm: var + identifier assignment" {
    var script = try Script.parse(std.testing.allocator,
        \\var x = 1;
        \\x = 2;
        \\return x;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 2), r.integer);
}

test "Vm: assign to undeclared errors" {
    var script = try Script.parse(std.testing.allocator, "x = 1;");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expectError(error.UnknownIdentifier, vm.run(&script));
}

test "Vm: field assignment mutates underlying object" {
    var script = try Script.parse(std.testing.allocator,
        \\const obj = .{ .a = 1 };
        \\obj.a = 5;
        \\return obj.a;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 5), r.integer);
}

test "Vm: nested field assignment" {
    var script = try Script.parse(std.testing.allocator,
        \\const obj = .{ .outer = .{ .inner = 1 } };
        \\obj.outer.inner = 99;
        \\return obj.outer.inner;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 99), r.integer);
}

test "Vm: for-body field assignment persists in source array" {
    var script = try Script.parse(std.testing.allocator,
        \\const xs = .{ .{ .v = 1 }, .{ .v = 2 } };
        \\for (xs) |x| { x.v = 100; }
        \\return xs;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 100), r.array.items[0].object.get("v").?.integer);
    try std.testing.expectEqual(@as(i64, 100), r.array.items[1].object.get("v").?.integer);
}

test "Vm: pointer payload `|*x|` works same as `|x|`" {
    var script = try Script.parse(std.testing.allocator,
        \\const xs = .{ .{ .v = 1 } };
        \\for (xs) |*x| { x.v = 7; }
        \\return xs;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 7), r.array.items[0].object.get("v").?.integer);
}

test "Vm: ++ concatenates strings and arrays" {
    var script = try Script.parse(std.testing.allocator,
        \\const s = "foo" ++ "bar";
        \\const xs = .{ 1, 2 } ++ .{ 3, 4 };
        \\return .{ .s = s, .xs = xs };
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqualStrings("foobar", r.object.get("s").?.string);
    const xs = r.object.get("xs").?.array;
    try std.testing.expectEqual(@as(usize, 4), xs.items.len);
    try std.testing.expectEqual(@as(i64, 1), xs.items[0].integer);
    try std.testing.expectEqual(@as(i64, 4), xs.items[3].integer);
}

test "Vm: slice end past array length clamps to length" {
    var script = try Script.parse(std.testing.allocator,
        \\const xs = .{ 1, 2, 3 };
        \\const top5 = xs[0..5];
        \\return top5;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(usize, 3), r.array.items.len);
}

test "Vm: array indexing and slicing" {
    var script = try Script.parse(std.testing.allocator,
        \\const xs = .{ 10, 20, 30, 40, 50 };
        \\const mid = xs[2];
        \\const tail = xs[2..];
        \\const middle = xs[1..4];
        \\return .{ .mid = mid, .tail_len = tail[2], .middle_first = middle[0] };
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 30), r.object.get("mid").?.integer);
    try std.testing.expectEqual(@as(i64, 50), r.object.get("tail_len").?.integer);
    try std.testing.expectEqual(@as(i64, 20), r.object.get("middle_first").?.integer);
}

test "Vm: slice + for loop mutation propagates back" {
    var script = try Script.parse(std.testing.allocator,
        \\const items = .{
        \\    .{ .id = 1, .double = 0 },
        \\    .{ .id = 2, .double = 0 },
        \\    .{ .id = 3, .double = 0 },
        \\};
        \\var first_two = items[0..2];
        \\for (first_two) |item| { item.double = item.id; }
        \\return first_two;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(usize, 2), r.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), r.array.items[0].object.get("double").?.integer);
    try std.testing.expectEqual(@as(i64, 2), r.array.items[1].object.get("double").?.integer);
}

test "Vm: if/else picks the right branch" {
    var script = try Script.parse(std.testing.allocator,
        \\var x = 0;
        \\if (1 == 1) { x = 7; } else { x = 9; }
        \\return x;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 7), r.integer);
}

test "Vm: if without else falls through when cond is false" {
    var script = try Script.parse(std.testing.allocator,
        \\var x = 0;
        \\if (1 == 2) { x = 5; }
        \\return x;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 0), r.integer);
}

test "Vm: != comparison" {
    var script = try Script.parse(std.testing.allocator,
        \\var x = 0;
        \\if ("a" != "b") { x = 1; }
        \\return x;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(i64, 1), r.integer);
}

test "Vm: ++ stringifies non-string operands" {
    var script = try Script.parse(std.testing.allocator,
        \\const id = 42;
        \\return "/item?id=" ++ id ++ "&v=" ++ "x";
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqualStrings("/item?id=42&v=x", r.string);
}

test "Vm: HN-shaped script end-to-end" {
    // Mock extract returns: first call returns the items list, the next two
    // are per-story top comments. The script merges everything back into
    // `stories.items`.
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // Build the canned extract returns.
    var first_obj: std.json.ObjectMap = .init(aa);
    var first_items: std.json.Array = .init(aa);
    var item0: std.json.ObjectMap = .init(aa);
    try item0.put("title", .{ .string = "Story A" });
    try item0.put("id", .{ .string = "1" });
    var item1: std.json.ObjectMap = .init(aa);
    try item1.put("title", .{ .string = "Story B" });
    try item1.put("id", .{ .string = "2" });
    try first_items.append(.{ .object = item0 });
    try first_items.append(.{ .object = item1 });
    try first_obj.put("items", .{ .array = first_items });

    var c0: std.json.ObjectMap = .init(aa);
    try c0.put("top", .{ .string = "comment for A" });
    var c1: std.json.ObjectMap = .init(aa);
    try c1.put("top", .{ .string = "comment for B" });

    const returns = [_]Value{
        .{ .object = first_obj },
        .{ .object = c0 },
        .{ .object = c1 },
    };

    var script = try Script.parse(allocator,
        \\@goto(.{ .url = "https://news.ycombinator.com" });
        \\const stories = @extract(.{ .items = .{ .{ .selector = ".athing", .fields = .{ .title = ".t", .id = "@id" } } } });
        \\for (stories.items) |story| {
        \\    @goto(.{ .url = "https://news.ycombinator.com/item?id=" ++ story.id });
        \\    const comment = @extract(.{ .top = ".commtext" });
        \\    story.top_comment = comment.top;
        \\}
        \\return stories.items;
    );
    defer script.deinit();

    var host = TestHost{ .extract_returns = &returns };
    defer host.deinit(allocator);
    var vm = Vm.init(allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqual(@as(usize, 2), r.array.items.len);
    try std.testing.expectEqualStrings("Story A", r.array.items[0].object.get("title").?.string);
    try std.testing.expectEqualStrings("comment for A", r.array.items[0].object.get("top_comment").?.string);
    try std.testing.expectEqualStrings("Story B", r.array.items[1].object.get("title").?.string);
    try std.testing.expectEqualStrings("comment for B", r.array.items[1].object.get("top_comment").?.string);

    // Verify the gotos sequence: front page, then two item pages.
    try std.testing.expectEqual(@as(usize, 3), host.gotos.items.len);
    try std.testing.expectEqualStrings("https://news.ycombinator.com", host.gotos.items[0]);
    try std.testing.expectEqualStrings("https://news.ycombinator.com/item?id=1", host.gotos.items[1]);
    try std.testing.expectEqualStrings("https://news.ycombinator.com/item?id=2", host.gotos.items[2]);
}

test "Vm: for over non-array errors" {
    var script = try Script.parse(std.testing.allocator,
        \\const x = 1;
        \\for (x) |item| { _ = item; }
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expectError(error.NotIterable, vm.run(&script));
}

test "Vm: if on non-bool errors" {
    var script = try Script.parse(std.testing.allocator,
        \\if (1) { }
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expectError(error.NotBoolean, vm.run(&script));
}

test "Vm: unknown identifier" {
    var script = try Script.parse(std.testing.allocator, "return doesNotExist;");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expectError(error.UnknownIdentifier, vm.run(&script));
}

test "Vm: bad field access" {
    var script = try Script.parse(std.testing.allocator,
        \\const x = 1;
        \\return x.foo;
    );
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expectError(error.BadFieldAccess, vm.run(&script));
}

test "Vm: getUrl host fn" {
    var script = try Script.parse(std.testing.allocator, "const u = @getUrl(); return u;");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try std.testing.expectEqualStrings("https://example.com", r.string);
}

// --- RealHost integration tests (against the live test HTTP server) ---

const testing = @import("../testing.zig");

const RealHostHarness = struct {
    allocator: std.mem.Allocator,
    notification: *lp.Notification,
    browser: *lp.Browser,
    session: *lp.Session,
    registry: lp.CDPNode.Registry,

    fn load(allocator: std.mem.Allocator, url: [:0]const u8) !RealHostHarness {
        const notification = try lp.Notification.init(allocator);
        errdefer notification.deinit();

        const browser = try allocator.create(lp.Browser);
        errdefer allocator.destroy(browser);
        try browser.init(testing.test_app, .{}, null);
        errdefer browser.deinit();

        const session = try browser.newSession(notification);

        const frame = try session.createPage();
        try frame.navigate(url, .{});
        var runner = try session.runner(.{});
        try runner.wait(.{ .ms = 2000 });

        return .{
            .allocator = allocator,
            .notification = notification,
            .browser = browser,
            .session = session,
            .registry = lp.CDPNode.Registry.init(allocator),
        };
    }

    fn deinit(self: *RealHostHarness) void {
        self.registry.deinit();
        self.browser.deinit();
        self.allocator.destroy(self.browser);
        self.notification.deinit();
    }
};

test "RealHost: goto + getUrl round-trip" {
    defer testing.reset();

    var harness = try RealHostHarness.load(testing.allocator, "http://localhost:9582/src/browser/tests/mcp_actions.html");
    defer harness.deinit();

    var host = RealHost{ .session = harness.session, .registry = &harness.registry };

    var script = try Script.parse(testing.allocator, "return @getUrl();");
    defer script.deinit();

    var vm = Vm.init(testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try testing.expectString("http://localhost:9582/src/browser/tests/mcp_actions.html", r.string);
}

test "RealHost: extract returns parsed object" {
    defer testing.reset();

    var harness = try RealHostHarness.load(testing.allocator, "http://localhost:9582/src/browser/tests/mcp_actions.html");
    defer harness.deinit();

    var host = RealHost{ .session = harness.session, .registry = &harness.registry };

    // The test page has `<button id="btn">Click Me</button>`; pull its text.
    var script = try Script.parse(testing.allocator,
        \\const data = @extract(.{ .label = "#btn" });
        \\return data;
    );
    defer script.deinit();

    var vm = Vm.init(testing.allocator, host.asHost());
    defer vm.deinit();

    const r = (try vm.run(&script)).?;
    try testing.expectString("Click Me", r.object.get("label").?.string);
}

test "Vm: empty body returns null" {
    var script = try Script.parse(std.testing.allocator, "");
    defer script.deinit();
    var host = TestHost{};
    defer host.deinit(std.testing.allocator);
    var vm = Vm.init(std.testing.allocator, host.asHost());
    defer vm.deinit();

    try std.testing.expect((try vm.run(&script)) == null);
}

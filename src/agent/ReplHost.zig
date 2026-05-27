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

//! Host adapter the agent REPL hands to a persistent `zigscript.Vm`.
//! Wraps `zigscript.coerceArgs`/`decodeResult` for browser-tool dispatch
//! (same path `lp run` takes), plus a small set of REPL-only builtins
//! (`quit`/`help`/`verbosity`) that aren't exposed when a saved `.zig`
//! script runs through `lp run`. Each host call drives the green/red ●
//! terminal outcome line — same per-tool feedback the old
//! slash-command REPL printed.

const std = @import("std");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;
const Schema = lp.script.Schema;
const zigscript = lp.script.zigscript;

const Config = lp.Config;
const CDPNode = @import("../cdp/Node.zig");
const Terminal = @import("Terminal.zig");

const ReplHost = @This();

session: *lp.Session,
registry: *CDPNode.Registry,
terminal: *Terminal,
quit_requested: bool = false,
/// Populated when a host call fails so the caller can surface the reason
/// on `error.HostCallFailed`.
last_error_text: ?[]const u8 = null,

pub fn asHost(self: *ReplHost) zigscript.Host {
    return .{ .context = @ptrCast(self), .callFn = call };
}

fn call(
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const zigscript.Value,
) zigscript.RuntimeError!zigscript.Value {
    const self: *ReplHost = @ptrCast(@alignCast(ctx));

    // REPL-only builtins — intercepted before browser-tool dispatch so
    // the same names don't collide with anything real and don't appear
    // in `lp run` (which uses `zigscript.RealHost`).
    if (std.mem.eql(u8, name, "quit")) return self.handleQuit(args);
    if (std.mem.eql(u8, name, "help")) return self.handleHelp(args);
    if (std.mem.eql(u8, name, "verbosity")) return self.handleVerbosity(args);

    const tool = std.meta.stringToEnum(BrowserTool, name) orelse return error.UnknownFunction;
    const tool_args = try zigscript.coerceArgs(arena, tool, args);

    self.terminal.beginTool(name, "");
    const result = browser_tools.call(arena, self.session, self.registry, name, tool_args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            self.terminal.endTool();
            const text = @errorName(err);
            self.last_error_text = text;
            self.terminal.printToolOutcome(name, text, true);
            return error.HostCallFailed;
        },
    };
    self.terminal.endTool();

    if (result.is_error) {
        self.last_error_text = result.text;
        self.terminal.printToolOutcome(name, result.text, true);
        return error.HostCallFailed;
    }

    // Same output split as the old slash REPL: tools whose payload is the
    // answer print it directly; action tools get a one-line ● status.
    if (tool.producesData()) {
        self.terminal.printAssistant(result.text);
    } else {
        self.terminal.printToolOutcome(name, result.text, false);
    }

    return try zigscript.decodeResult(arena, tool, result.text);
}

fn handleQuit(self: *ReplHost, args: []const zigscript.Value) zigscript.RuntimeError!zigscript.Value {
    if (args.len != 0) return error.BadArgCount;
    self.quit_requested = true;
    return .{ .null = {} };
}

fn handleHelp(self: *ReplHost, args: []const zigscript.Value) zigscript.RuntimeError!zigscript.Value {
    if (args.len > 1) return error.BadArgCount;
    if (args.len == 0) {
        self.printAllHelp();
    } else {
        if (args[0] != .string) return error.BadArgType;
        self.printHelpFor(args[0].string);
    }
    return .{ .null = {} };
}

fn handleVerbosity(self: *ReplHost, args: []const zigscript.Value) zigscript.RuntimeError!zigscript.Value {
    if (args.len > 1) return error.BadArgCount;
    if (args.len == 0) {
        self.terminal.printInfo("verbosity: {s}", .{@tagName(self.terminal.verbosity)});
        return .{ .null = {} };
    }
    if (args[0] != .string) return error.BadArgType;
    const level = std.meta.stringToEnum(Config.AgentVerbosity, args[0].string) orelse {
        self.terminal.printError("usage: verbosity(\"low\"|\"medium\"|\"high\")", .{});
        return .{ .null = {} };
    };
    self.terminal.verbosity = level;
    self.terminal.printInfo("verbosity: {s}", .{@tagName(level)});
    return .{ .null = {} };
}

fn printAllHelp(self: *ReplHost) void {
    self.terminal.printInfo("Browser tools:", .{});
    for (Schema.all()) |s| {
        self.terminal.printInfo("  {s} — {s}", .{ s.tool_name, firstSentence(s.description) });
    }
    self.terminal.printInfo("Builtins: fmt(template, ...vals), quit(), help([\"name\"]), verbosity([\"low|medium|high\"])", .{});
}

fn printHelpFor(self: *ReplHost, name: []const u8) void {
    const s = Schema.findByName(name) orelse {
        self.terminal.printError("unknown tool: {s}", .{name});
        return;
    };
    self.terminal.printInfo("{s} — {s}", .{ s.tool_name, s.description });
    if (s.fields.len == 0) return;
    self.terminal.printInfo("Fields (* = required):", .{});
    for (s.fields) |f| {
        var required = false;
        for (s.required) |r| if (std.mem.eql(u8, r, f.name)) {
            required = true;
            break;
        };
        const marker: []const u8 = if (required) "*" else " ";
        self.terminal.printInfo("  {s} {s} ({s})", .{ marker, f.name, @tagName(f.field_type) });
    }
}

fn firstSentence(text: []const u8) []const u8 {
    // Plain "." is too aggressive — tool descriptions reference
    // "console.log", "JSON-LD, OpenGraph, etc.", and similar.
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '.')) |idx| : (i = idx + 1) {
        if (idx + 1 == text.len or std.ascii.isWhitespace(text[idx + 1])) return text[0..idx];
    }
    return text;
}

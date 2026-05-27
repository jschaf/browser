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
const zenai = @import("zenai");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;
const ProviderTool = zenai.provider.Tool;

const log = lp.log;
const Config = lp.Config;
const script = lp.script;
const Schema = lp.script.Schema;
const Credentials = zenai.provider.Credentials;

const App = @import("../App.zig");
const CDPNode = @import("../cdp/Node.zig");
const Terminal = @import("Terminal.zig");
const ReplHost = @import("ReplHost.zig");

const Agent = @This();

/// Errors raised by Agent.init / listModels where the function has already
/// printed a human-readable message to stderr. Callers should exit non-zero
/// without further logging.
pub const UserError = error{
    MissingApiKey,
    MissingProvider,
    ConflictingFlags,
    AmbiguousProvider,
    NotInteractive,
};

pub fn isUserError(err: anyerror) bool {
    inline for (@typeInfo(UserError).error_set.?) |e| {
        if (err == @field(anyerror, e.name)) return true;
    }
    return false;
}

const default_system_prompt = script.driver_guidance ++
    \\
    \\Agent-specific behavior:
    \\- Call a tool for every browser action. NEVER claim you performed an
    \\  action, visited a page, or saw content without the corresponding tool
    \\  call. If a task needs a capability Lightpanda lacks (images, PDFs,
    \\  audio), say so rather than improvising.
    \\- Be decisive: prefer few well-chosen tool calls over probing. If
    \\  extraction repeatedly fails or the site errors, commit to a best-
    \\  effort answer instead of thrashing. An honest "the site blocked
    \\  access" beats a fabricated answer. Prefer scoped reads
    \\  (`markdown(node)`, `tree(node)`) over full-page dumps; reach for
    \\  full `markdown` only when you don't yet know where on the page
    \\  to look.
    \\- If the user asks for account-scoped data (karma, profile, inbox, …)
    \\  and the page shows you're not signed in, log in proactively (dismiss
    \\  cookie banner first, follow the Credentials section above) before
    \\  reporting unavailable. Only fall back to "I couldn't access X" if no
    \\  credentials are set, the form is missing, or login was rejected —
    \\  and say which.
;

const synthesis_prompt =
    \\You have used your tool budget or cannot finish the exploration.
    \\Give your best final answer NOW based ONLY on what you actually observed
    \\via tool calls in this conversation. Do NOT fall back to prior knowledge —
    \\if your snapshots show only cookie banners, 403/access-denied pages,
    \\blocked search results, or empty bodies, say that explicitly
    \\(e.g. "the page was blocked by a cookie wall and I could not extract X").
    \\Do not invent details that are not visible in the tool outputs above.
    \\Do not call any more tools.
    \\Respond with ONLY the answer — one word, one number, one short phrase,
    \\or a brief honest explanation of why the page could not be read.
    \\No prefix, no markdown.
;

allocator: std.mem.Allocator,
ai_client: ?zenai.provider.Client,
notification: *lp.Notification,
browser: lp.Browser,
session: *lp.Session,
node_registry: CDPNode.Registry,
terminal: Terminal,
messages: std.ArrayList(zenai.provider.Message),
message_arena: std.heap.ArenaAllocator,
model: []u8,
system_prompt: []const u8,
one_shot_task: ?[]const u8,
one_shot_attachments: ?[]const []const u8,
cancel_requested: std.atomic.Value(bool) = .init(false),

pub fn init(allocator: std.mem.Allocator, app: *App, opts: Config.Agent) !*Agent {
    if (opts.no_llm and opts.provider != null) {
        log.warn(.app, "ignoring --provider", .{ .reason = "--no-llm takes precedence" });
    }
    if (opts.task == null and opts.attach.items.len > 0) {
        log.warn(.app, "ignoring --attach", .{ .reason = "no --task; attachments are only consumed in one-shot mode" });
    }

    const is_one_shot = opts.task != null;
    const will_repl = !is_one_shot;

    // Basic-mode REPL (no LLM) must be opted into via --no-llm. Without it,
    // the REPL accepts natural language and an absent API key would only
    // surface at the first non-slash-command line — too late to be useful.
    const requires_llm = is_one_shot or opts.pick_model or (will_repl and !opts.no_llm);

    const llm: ?Credentials = if (opts.no_llm or !requires_llm) null else try resolveCredentials(opts);

    if (llm == null and requires_llm) {
        if (opts.no_llm) {
            std.debug.print("--no-llm forbids LLM use; drop it to run this mode.\n", .{});
        } else if (opts.pick_model) {
            std.debug.print("--pick-model needs an LLM — set an API key.\n", .{});
        }
        return error.MissingProvider;
    }

    // Resolve model BEFORE the heavy init so --pick-model's prompt fires
    // before browser / ai_client setup.
    // Precedence: --model > --pick-model > defaultModel.
    const model: []u8 = if (opts.model) |m|
        try allocator.dupe(u8, m)
    else if (llm) |l|
        if (opts.pick_model) try pickModel(allocator, l, opts.base_url) else try allocator.dupe(u8, defaultModel(l.provider))
    else
        try allocator.dupe(u8, "");
    errdefer allocator.free(model);

    const notification: *lp.Notification = try .init(allocator);
    errdefer notification.deinit();

    const self = try allocator.create(Agent);
    errdefer allocator.destroy(self);

    const history_path: ?[:0]const u8 = if (will_repl) ".lp-history" else null;

    self.* = .{
        .allocator = allocator,
        .ai_client = null,
        .notification = notification,
        .browser = undefined,
        .session = undefined,
        .node_registry = CDPNode.Registry.init(allocator),
        .terminal = .init(allocator, history_path, Config.agentVerbosity(opts), will_repl),
        .messages = .empty,
        .message_arena = .init(allocator),
        .model = model,
        .system_prompt = opts.system_prompt orelse default_system_prompt,
        .one_shot_task = opts.task,
        .one_shot_attachments = if (opts.attach.items.len == 0) null else opts.attach.items,
    };
    errdefer self.node_registry.deinit();
    errdefer self.terminal.deinit();
    errdefer self.message_arena.deinit();
    self.terminal.installLogSink();
    errdefer self.terminal.uninstallLogSink();

    try self.browser.init(app, .{}, null);
    errdefer self.browser.deinit();

    self.session = try self.browser.newSession(notification);
    self.session.cancel_hook = .{ .context = @ptrCast(self), .check = checkCancel };

    self.ai_client = if (llm) |l| switch (l.provider) {
        inline else => |tag| blk: {
            const ProviderClient = zenai.provider.Client;
            const ClientPtr = @FieldType(ProviderClient, @tagName(tag));
            const Client = @typeInfo(ClientPtr).pointer.child;
            const client = try allocator.create(Client);
            const url: ?[]const u8 = opts.base_url orelse if (tag == .ollama) "http://localhost:11434/v1" else null;
            client.* = .init(allocator, l.key, if (url) |u|
                .{ .base_url = u, .retry_policy = .long_running }
            else
                .{ .retry_policy = .long_running });
            break :blk @unionInit(ProviderClient, @tagName(tag), client);
        },
    } else null;
    errdefer if (self.ai_client) |c| switch (c) {
        inline else => |client| {
            client.deinit();
            allocator.destroy(client);
        },
    };

    if (will_repl) self.terminal.attachCompleter();

    return self;
}

pub fn deinit(self: *Agent) void {
    self.terminal.uninstallLogSink();
    self.terminal.deinit();
    self.message_arena.deinit();
    self.messages.deinit(self.allocator);
    self.node_registry.deinit();
    self.browser.deinit();
    self.notification.deinit();
    if (self.ai_client) |ai_client| {
        switch (ai_client) {
            inline else => |c| {
                c.deinit();
                self.allocator.destroy(c);
            },
        }
    }
    self.allocator.free(self.model);
    self.allocator.destroy(self);
}

// Tool definitions are compile-time constant; project them once per process.
var global_tools_storage: [browser_tools.tool_defs.len]ProviderTool = undefined;
var global_tools_once = std.once(initGlobalTools);

fn initGlobalTools() void {
    for (Schema.all(), 0..) |s, i| {
        global_tools_storage[i] = .{ .name = s.tool_name, .description = s.description, .parameters = s.parameters };
    }
}

fn globalTools() []const ProviderTool {
    global_tools_once.call();
    return global_tools_storage[0..browser_tools.tool_defs.len];
}

/// Called from the sighandler thread. Flips `cancel_requested` for the
/// LLM streaming/HTTP probe and any code polling `Session.isCancelled`,
/// then asks V8 to bail out of whatever JS is currently running. Both
/// hooks are thread-safe (`Env.terminate` takes a mutex); no terminal
/// touches from this context.
pub fn requestCancel(self: *Agent) void {
    self.cancel_requested.store(true, .release);
    self.browser.env.terminate();
}

/// Lives in main's stack so it can be registered with the sighandler
/// before the agent thread exists. The agent attaches itself once it's
/// constructed and detaches before deinit, so the sighandler-thread
/// listener can fire safely whether or not an agent is currently up.
pub const SigBridge = struct {
    agent: std.atomic.Value(?*Agent) = .init(null),

    pub fn attach(self: *SigBridge, agent: *Agent) void {
        self.agent.store(agent, .release);
    }

    pub fn detach(self: *SigBridge) void {
        self.agent.store(null, .release);
    }

    pub fn onSignal(self: *SigBridge) void {
        const a = self.agent.load(.acquire) orelse return;
        a.requestCancel();
    }
};

fn checkCancel(ctx: *anyopaque) bool {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    return self.cancel_requested.load(.acquire);
}

/// Roll the agent back to `baseline` messages, clear the V8 termination
/// flag, drop the cancel signal, and surface `error.UserCancelled` to the
/// caller. Caller is responsible for any spinner cleanup that hasn't
/// already happened on its path.
fn drainCancellation(self: *Agent, baseline: usize) error{UserCancelled} {
    self.rollbackMessages(baseline);
    self.browser.env.cancelTerminate();
    self.cancel_requested.store(false, .release);
    return error.UserCancelled;
}

/// One agent turn: the prompt sent to the model, plus optional context
/// (file attachments to bundle into the first user message, and a display
/// label used in error output).
pub const TurnInput = struct {
    prompt: []const u8,
    attachments: ?[]const []const u8 = null,
    label: []const u8 = "Request",
};

/// Returns true on success.
pub fn run(self: *Agent) bool {
    if (self.one_shot_task) |task| return self.runTurn(.{
        .prompt = task,
        .attachments = self.one_shot_attachments,
    });
    self.runRepl();
    return true;
}

/// Final answer goes to stdout; errors go to stderr, so a caller can
/// pipe stdout to capture a clean answer.
fn runTurn(self: *Agent, input: TurnInput) bool {
    const text = self.processUserMessage(input) catch |err| switch (err) {
        error.UnsupportedAttachment, error.AttachmentReadFailed => return false,
        error.UserCancelled => {
            self.terminal.printInfo("Interrupted.", .{});
            self.pruneMessages();
            return false;
        },
        else => {
            self.terminal.printError("{s} failed: {s}", .{ input.label, @errorName(err) });
            return false;
        },
    };
    if (text) |t| self.terminal.printAssistant(t) else self.terminal.printInfo("(no response from model)", .{});
    self.pruneMessages();
    return true;
}

fn runRepl(self: *Agent) void {
    // Persistent Vm + ReplHost for the REPL session. Env bindings carry
    // forward across inputs (`const x = goto(...)` then `markdown(x)` on
    // the next line works).
    var repl_host: ReplHost = .{
        .session = self.session,
        .registry = &self.node_registry,
        .terminal = &self.terminal,
    };
    var vm = script.zigscript.Vm.init(self.allocator, repl_host.asHost());
    defer vm.deinit();

    self.terminal.printDimmed("Lightpanda Agent — type Zig statements; Ctrl-D or quit() to exit.", .{});
    self.terminal.printDimmed("Shift-Tab inserts a newline; partial inputs auto-continue. Tab completes; ghost text hints.", .{});
    if (self.ai_client) |ai_client| {
        self.terminal.printDimmed("Provider: {s}, Model: {s}", .{ @tagName(std.meta.activeTag(ai_client)), self.model });
        self.terminal.printDimmed("Prefix a line with `#` to send it to the LLM (e.g. `# log in`).", .{});
    } else {
        self.terminal.printDimmed("Basic REPL (--no-llm) — zigscript only. Drop --no-llm to enable `#` LLM prompts.", .{});
    }
    log.debug(.app, "tools loaded", .{ .count = globalTools().len });

    // Accumulating buffer across submissions while parseStatus says
    // `.incomplete` (open brace/paren/string). Cleared after a complete
    // input runs or a real syntax error fires.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);

    repl: while (true) {
        const prompt: [*:0]const u8 = if (buf.items.len == 0) "lp> " else "... ";
        const line = Terminal.readLine(prompt) orelse break;
        defer Terminal.freeLine(line);

        // Idle Ctrl-C between turns sets the cancel flag without clearing
        // V8's terminate state; drain both before the next eval.
        if (self.cancel_requested.swap(false, .acq_rel)) {
            self.browser.env.cancelTerminate();
        }

        // `#` prefix on a fresh buffer routes the rest as a natural-
        // language prompt. Inside a buffered block `#` would just be a
        // parse error, so this only triggers when buf is empty.
        if (buf.items.len == 0) {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (trimmed.len == 0) continue :repl;
            if (std.mem.startsWith(u8, trimmed, "#")) {
                if (self.ai_client == null) {
                    self.terminal.printError("`#` requires an LLM. Drop --no-llm and set an API key.", .{});
                    continue :repl;
                }
                const prose = std.mem.trim(u8, trimmed[1..], &std.ascii.whitespace);
                if (prose.len == 0) continue :repl;
                _ = self.runTurn(.{ .prompt = prose });
                continue :repl;
            }
        }

        buf.appendSlice(self.allocator, line) catch {
            self.terminal.printError("repl: out of memory buffering input", .{});
            buf.clearRetainingCapacity();
            continue :repl;
        };
        buf.append(self.allocator, '\n') catch {
            buf.clearRetainingCapacity();
            continue :repl;
        };

        var err_writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer err_writer.deinit();
        const outcome = script.zigscript.parseStatus(self.allocator, buf.items, &err_writer.writer) catch |err| {
            self.terminal.printError("parse failed: {s}", .{@errorName(err)});
            buf.clearRetainingCapacity();
            continue :repl;
        };

        switch (outcome) {
            .incomplete => continue :repl,
            .syntax_error => {
                const msg = std.mem.trimRight(u8, err_writer.written(), "\n");
                if (msg.len > 0) self.terminal.printError("{s}", .{msg});
                buf.clearRetainingCapacity();
                continue :repl;
            },
            .ok => |parsed| {
                var s = parsed;
                defer s.deinit();
                buf.clearRetainingCapacity();

                const result = vm.run(&s) catch |err| {
                    const reason = repl_host.last_error_text orelse @errorName(err);
                    self.terminal.printError("{s}: {s}", .{ @errorName(err), reason });
                    repl_host.last_error_text = null;
                    if (repl_host.quit_requested) break :repl;
                    continue :repl;
                };
                repl_host.last_error_text = null;

                // Pretty-print the `return` value when the script
                // produced one. Action-only inputs (e.g. `goto(...)`)
                // return null — host calls have already shown their
                // outcome through the terminal `●` lines.
                if (result) |v| {
                    var pretty: std.Io.Writer.Allocating = .init(self.allocator);
                    defer pretty.deinit();
                    std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, &pretty.writer) catch {};
                    self.terminal.printAssistant(pretty.written());
                }

                if (repl_host.quit_requested) break :repl;
            },
        }
    }

    self.terminal.printInfo("Goodbye!", .{});
}

fn ensureSystemPrompt(self: *Agent) !void {
    if (self.messages.items.len == 0) {
        try self.messages.append(self.allocator, .{
            .role = .system,
            .content = self.system_prompt,
        });
    }
}

const prune_high = 30;
const prune_keep = 20;

fn pruneMessages(self: *Agent) void {
    const msgs = self.messages.items;
    if (msgs.len <= prune_high) return;

    const tail_start = zenai.provider.safeTruncationStart(msgs, msgs.len - prune_keep) orelse return;

    // Dupe into the new arena before mutating self.messages — a partial
    // failure would otherwise leave items pointing into a freed arena.
    var new_arena: std.heap.ArenaAllocator = .init(self.allocator);
    const duped = zenai.provider.dupeMessages(new_arena.allocator(), msgs[tail_start..]) catch {
        new_arena.deinit();
        return;
    };

    // System prompt at index 0 lives outside the arena and is preserved.
    @memcpy(self.messages.items[1..][0..duped.len], duped);
    self.messages.shrinkRetainingCapacity(1 + duped.len);
    self.message_arena.deinit();
    self.message_arena = new_arena;
}

/// Shrink `self.messages` back to `baseline` and rebuild the arena. Used
/// after a failed turn (API error, synthesis fallback) so the next turn
/// doesn't replay the dropped messages and the arena doesn't accumulate
/// their bytes.
fn rollbackMessages(self: *Agent, baseline: usize) void {
    self.messages.shrinkRetainingCapacity(baseline);
    self.rebuildMessageArena();
}

/// Rebuild `message_arena` keeping only the messages currently in
/// `self.messages`. Used after a rollback so the arena doesn't accumulate
/// prompt/tool-output bytes from dropped turns.
fn rebuildMessageArena(self: *Agent) void {
    const msgs = self.messages.items;
    if (msgs.len <= 1) {
        // Only the system prompt (or nothing) remains — the system prompt
        // lives outside the arena, so we can reset freely.
        _ = self.message_arena.reset(.retain_capacity);
        return;
    }

    var new_arena: std.heap.ArenaAllocator = .init(self.allocator);
    // System prompt at index 0 lives outside the arena and is preserved.
    const duped = zenai.provider.dupeMessages(new_arena.allocator(), msgs[1..]) catch {
        new_arena.deinit();
        return;
    };
    @memcpy(self.messages.items[1..][0..duped.len], duped);
    self.message_arena.deinit();
    self.message_arena = new_arena;
}

/// Returned text lives in `message_arena`, so it's only valid until the
/// next prune. The caller is responsible for calling `pruneMessages()`
/// after consuming the returned text — pruning earlier would free the
/// arena the slice points into. `null` means the model emitted nothing
/// even after the synthesis turn.
fn processUserMessage(self: *Agent, input: TurnInput) !?[]const u8 {
    const ma = self.message_arena.allocator();

    try self.ensureSystemPrompt();

    // Attachments only ride on the very first user turn (just after the
    // system prompt) — wired into the message's rich `parts`.
    const turn_attachments: ?[]const []const u8 =
        if (self.messages.items.len == 1) input.attachments else null;

    // Save message count so we can roll back on API failure — otherwise the
    // failed user turn stays in history and replays on the next attempt.
    const msg_baseline = self.messages.items.len;

    if (turn_attachments) |paths| {
        const parts = try self.buildUserMessageParts(ma, input.prompt, paths);
        try self.messages.append(self.allocator, .{
            .role = .user,
            .parts = parts,
        });
    } else {
        try self.messages.append(self.allocator, .{
            .role = .user,
            .content = try ma.dupe(u8, input.prompt),
        });
    }

    const provider_client = self.ai_client orelse return error.NoAiClient;

    self.terminal.spinner.start();
    var result = provider_client.runTools(
        self.model,
        &self.messages,
        self.allocator,
        ma,
        .{ .context = @ptrCast(self), .callFn = handleToolCall },
        .{
            .tools = globalTools(),
            .max_turns = 100,
            .max_tool_calls = 200,
            .max_tokens = 4096,
            .tool_choice = .auto,
            // Cap per-turn reasoning so thinking models don't burn
            // minutes per turn. Ignored by non-thinking models.
            .thinking_level = .medium,
            .cancel = .{ .context = @ptrCast(self), .checkFn = checkCancel },
        },
    ) catch |err| {
        self.terminal.spinner.cancel();
        // Ctrl-C can land while runTools is unwinding an HTTP error —
        // surface UserCancelled, not ApiError, so the user sees the
        // outcome they asked for.
        if (self.cancel_requested.load(.acquire)) return self.drainCancellation(msg_baseline);
        log.err(.app, "AI API error", .{ .err = err });
        self.rollbackMessages(msg_baseline);
        return error.ApiError;
    };
    self.terminal.spinner.stop();
    defer result.deinit();

    if (result.cancelled) return self.drainCancellation(msg_baseline);

    // Dupe into `message_arena` — RunToolsResult arenas are deinited below.
    const final_text: ?[]const u8 = blk: {
        if (result.text) |text| break :blk try ma.dupe(u8, text);

        // Without a synthesis turn forbidding tools+pretraining, models
        // confabulate when the page was blocked or empty.
        log.info(.app, "synthesizing final answer", .{});
        const synth_baseline = self.messages.items.len;
        try self.messages.append(self.allocator, .{
            .role = .user,
            .content = try ma.dupe(u8, synthesis_prompt),
        });

        var synth = provider_client.runTools(
            self.model,
            &self.messages,
            self.allocator,
            ma,
            .{ .context = @ptrCast(self), .callFn = handleToolCall },
            .{
                .tools = &.{},
                .max_turns = 1,
                .max_tokens = 4096,
                .tool_choice = .none,
                // .low (≈512 tokens) so reasoning models still pick an answer
                // but can't burn the whole turn on thinking and emit nothing.
                .thinking_level = .low,
                .cancel = .{ .context = @ptrCast(self), .checkFn = checkCancel },
            },
        ) catch |err| {
            if (self.cancel_requested.load(.acquire)) return self.drainCancellation(msg_baseline);
            log.err(.app, "AI synthesis error", .{ .err = err });
            self.rollbackMessages(synth_baseline);
            break :blk null;
        };
        defer synth.deinit();

        if (synth.cancelled) return self.drainCancellation(msg_baseline);

        break :blk if (synth.text) |text| try ma.dupe(u8, text) else null;
    };

    // NB: pruning is deferred to the caller. `final_text` is allocated in
    // `message_arena`, and `pruneMessages` may rebuild that arena — running
    // it here would hand the caller a dangling slice.
    return final_text;
}

/// Build a `parts`-based user message when `--attach` was given.
/// Text-ish files are inlined into the text prefix (surrounded by clear
/// markers); binary files (image/audio/pdf) are base64-encoded and sent as
/// provider inline-data parts. Unknown extensions error out so the caller
/// fails loudly instead of silently dropping the attachment.
fn buildUserMessageParts(
    self: *Agent,
    ma: std.mem.Allocator,
    user_input: []const u8,
    paths: []const []const u8,
) ![]const zenai.provider.ContentPart {
    var text_prefix: std.ArrayList(u8) = .empty;
    var inline_parts: std.ArrayList(zenai.provider.ContentPart) = .empty;

    for (paths) |path| {
        const mime = zenai.provider.inferInlineMimeType(path) orelse {
            log.err(.app, "unsupported attachment", .{ .path = path });
            self.terminal.printError("unsupported attachment type: {s}", .{path});
            return error.UnsupportedAttachment;
        };

        if (std.mem.startsWith(u8, mime, "text/")) {
            const bytes = std.fs.cwd().readFileAlloc(ma, path, 512 * 1024) catch |err| {
                log.err(.app, "read attachment failed", .{ .path = path, .err = err });
                self.terminal.printError("could not read attachment: {s}", .{path});
                return error.AttachmentReadFailed;
            };
            try text_prefix.writer(ma).print(
                "[Attached file: {s}]\n{s}\n[End of attachment]\n\n",
                .{ path, bytes },
            );
        } else {
            const raw = std.fs.cwd().readFileAlloc(ma, path, 20 * 1024 * 1024) catch |err| {
                log.err(.app, "read attachment failed", .{ .path = path, .err = err });
                self.terminal.printError("could not read attachment: {s}", .{path});
                return error.AttachmentReadFailed;
            };
            const b64_len = std.base64.standard.Encoder.calcSize(raw.len);
            const b64 = try ma.alloc(u8, b64_len);
            _ = std.base64.standard.Encoder.encode(b64, raw);
            try inline_parts.append(ma, .{ .image = .{
                .data = b64,
                .mime_type = try ma.dupe(u8, mime),
            } });
        }
    }

    var parts: std.ArrayList(zenai.provider.ContentPart) = .empty;
    try text_prefix.appendSlice(ma, user_input);
    try parts.append(ma, .{ .text = try text_prefix.toOwnedSlice(ma) });
    for (inline_parts.items) |p| try parts.append(ma, p);
    return parts.toOwnedSlice(ma);
}

// Cap per-call tool output so heavy pages don't balloon the message arena
// (and the next request body) without bound.
const tool_output_max_bytes: usize = 1 * 1024 * 1024;

fn capToolOutput(allocator: std.mem.Allocator, output: []const u8) []const u8 {
    if (output.len <= tool_output_max_bytes) return output;
    // Walk back at most 3 bytes (max UTF-8 sequence is 4); on malformed input
    // fall back to the raw cap so we don't drop everything.
    var end: usize = tool_output_max_bytes;
    const floor = end -| 3;
    while (end > floor and (output[end] & 0b1100_0000) == 0b1000_0000) : (end -= 1) {}
    if ((output[end] & 0b1100_0000) == 0b1000_0000) end = tool_output_max_bytes;
    const prefix = output[0..end];
    var suffix_buf: [64]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "\n...[truncated, original {d} bytes]", .{output.len}) catch return prefix;
    return std.mem.concat(allocator, u8, &.{ prefix, suffix }) catch prefix;
}

fn handleToolCall(ctx: *anyopaque, allocator: std.mem.Allocator, tool_name: []const u8, arguments: ?std.json.Value) zenai.provider.Client.ToolHandler.Result {
    const self: *Agent = @ptrCast(@alignCast(ctx));
    // The spinner doesn't render args, and `agentToolDone` skips the body
    // line at low verbosity — don't pay for the stringify when nobody reads it.
    const needs_args = self.terminal.spinner.isEnabled() or self.terminal.verbosity != .low;
    // Stringify the pre-substitution args so $LP_* placeholders the model
    // emitted stay redacted in the UI.
    const args_str: []const u8 = if (needs_args) (if (arguments) |v|
        std.json.Stringify.valueAlloc(allocator, v, .{}) catch ""
    else
        "") else "";
    self.terminal.spinner.setTool(tool_name, args_str);
    defer self.terminal.spinner.setThinking();

    if (browser_tools.call(allocator, self.session, &self.node_registry, tool_name, arguments)) |result| {
        const capped = capToolOutput(allocator, result.text);
        self.terminal.agentToolDone(tool_name, args_str, !result.is_error);
        if (self.terminal.verbosity == .high) self.terminal.printToolOutcome(tool_name, capped, result.is_error);
        return .{ .content = capped, .is_error = result.is_error };
    } else |err| {
        const msg = std.fmt.allocPrint(allocator, "Error: {s}", .{@errorName(err)}) catch "Error: tool execution failed";
        self.terminal.agentToolDone(tool_name, args_str, false);
        if (self.terminal.verbosity == .high) self.terminal.printToolOutcome(tool_name, msg, true);
        return .{ .content = msg, .is_error = true };
    }
}

/// Determine which provider to use and read its env key. Returns null
/// only when no `--provider` was given AND no env key exists (the caller
/// decides whether that's fatal — basic REPL tolerates it).
fn resolveCredentials(opts: Config.Agent) !?Credentials {
    if (opts.provider) |p| {
        const key = zenai.provider.envApiKey(p) orelse {
            std.debug.print(
                "Missing API key for --provider {s}: set {s} — or pass --no-llm for the basic REPL.\n",
                .{ @tagName(p), zenai.provider.envVarName(p) },
            );
            return error.MissingApiKey;
        };
        return .{ .provider = p, .key = key };
    }

    var buf: [zenai.provider.default_candidates.len]Credentials = undefined;
    const found = zenai.provider.detectKeys(&buf, zenai.provider.default_candidates);

    return switch (found.len) {
        0 => blk: {
            std.debug.print(
                \\No API key detected. Set ANTHROPIC_API_KEY, OPENAI_API_KEY, or GOOGLE_API_KEY.
                \\If you want to use the REPL in basic mode (without LLM integration) you can pass the --no-llm option.
                \\
            , .{});
            break :blk null;
        },
        1 => blk: {
            std.debug.print("Detected {s} — using --provider {s}.\n", .{ zenai.provider.envVarName(found[0].provider), @tagName(found[0].provider) });
            break :blk found[0];
        },
        else => try pickProvider(found),
    };
}

/// One-shot for `--list-models`: resolve provider+key, fetch chat-capable
/// model IDs, print to stdout (one per line).
pub fn listModels(allocator: std.mem.Allocator, opts: Config.Agent) !void {
    if (opts.no_llm) {
        log.fatal(.app, "list-models needs LLM", .{
            .hint = "--no-llm and --list-models conflict; drop --no-llm",
        });
        return error.ConflictingFlags;
    }
    if (opts.task != null or opts.pick_model) {
        log.fatal(.app, "list-models is exclusive", .{
            .hint = "--list-models only takes --provider/--model/--base-url",
        });
        return error.ConflictingFlags;
    }
    const llm = (try resolveCredentials(opts)) orelse return error.MissingProvider;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const ids = try zenai.provider.listChatModelIds(allocator, arena.allocator(), llm.provider, llm.key, opts.base_url);

    var stdout_file = std.fs.File.stdout().writer(&.{});
    const w = &stdout_file.interface;
    for (ids) |id| try w.print("{s}\n", .{id});
    try w.flush();
}

fn defaultModel(p: Config.AiProvider) []const u8 {
    return switch (p) {
        .anthropic => "claude-sonnet-4-6",
        .openai => "gpt-5.5",
        .gemini => "gemini-3.5-flash",
        .ollama => "gemma4",
    };
}

fn pickProvider(found: []const Credentials) !Credentials {
    if (!Terminal.interactiveTty()) {
        log.fatal(.app, "multiple API keys detected", .{
            .hint = "Pass --provider explicitly when running non-interactively",
        });
        return error.AmbiguousProvider;
    }

    var labels: [@typeInfo(Config.AiProvider).@"enum".fields.len][]const u8 = undefined;
    for (found, 0..) |f, i| labels[i] = @tagName(f.provider);

    const idx = Terminal.promptNumberedChoice("Multiple API keys detected. Pick provider:", labels[0..found.len], null) catch {
        std.debug.print("Cancelled — pass --provider to skip the picker.\n", .{});
        return error.UserCancelled;
    };
    return found[idx];
}

/// Fetch the provider's chat-capable model list and prompt the user to pick
/// one. Empty input picks the baked-in default. Always returns an owned
/// heap buffer (including for the default case) so the caller has one
/// uniform free path.
fn pickModel(allocator: std.mem.Allocator, llm: Credentials, base_url: ?[:0]const u8) ![]u8 {
    if (!Terminal.interactiveTty()) {
        log.fatal(.app, "pick-model needs a TTY", .{
            .hint = "rerun in a terminal or pass --model explicitly",
        });
        return error.NotInteractive;
    }

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    // Runs before `SigBridge.attach` — Ctrl-C during the synchronous HTTP
    // fetch is dropped; the picker prompt catches the next press via stdin EINTR.
    std.debug.print("Fetching models for {s}…\n", .{@tagName(llm.provider)});
    const ids = zenai.provider.listChatModelIds(allocator, arena.allocator(), llm.provider, llm.key, base_url) catch |err| {
        log.fatal(.app, "list models failed", .{ .err = @errorName(err) });
        return err;
    };
    if (ids.len == 0) {
        log.fatal(.app, "no models returned", .{ .provider = @tagName(llm.provider) });
        return error.NoModels;
    }

    const default_model = defaultModel(llm.provider);
    var default_idx: ?usize = null;
    for (ids, 0..) |id, i| if (std.mem.eql(u8, id, default_model)) {
        default_idx = i;
        break;
    };

    var header_buf: [128]u8 = undefined;
    const enter_hint: []const u8 = if (default_idx == null) "" else " (Enter for default)";
    const header = std.fmt.bufPrint(&header_buf, "Pick model for {s}{s}:", .{ @tagName(llm.provider), enter_hint }) catch
        "Pick model:";

    const idx = Terminal.promptNumberedChoice(header, ids, default_idx) catch {
        std.debug.print("Cancelled — pass --model to skip the picker.\n", .{});
        return error.UserCancelled;
    };
    return try allocator.dupe(u8, ids[idx]);
}

test "capToolOutput: truncates at UTF-8 codepoint boundary" {
    const ta = std.testing.allocator;

    // 3-byte Hangul codepoint (U+D55C '한' = 0xED 0x95 0x9C) straddling the cap.
    // A naive byte-slice would leave the truncated body invalid UTF-8.
    const cap = tool_output_max_bytes;
    var buf = try ta.alloc(u8, cap + 8);
    defer ta.free(buf);
    @memset(buf[0 .. cap - 1], 'a');
    buf[cap - 1] = 0xED;
    buf[cap + 0] = 0x95;
    buf[cap + 1] = 0x9C;
    @memset(buf[cap + 2 ..], 'b');

    const out = capToolOutput(ta, buf);
    defer if (out.ptr != buf.ptr) ta.free(out);

    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "capToolOutput: passes through when under cap" {
    const ta = std.testing.allocator;
    const out = capToolOutput(ta, "short");
    try std.testing.expectEqualStrings("short", out);
}

test "capToolOutput: malformed UTF-8 around cap falls back to raw boundary" {
    const ta = std.testing.allocator;
    const cap = tool_output_max_bytes;
    const buf = try ta.alloc(u8, cap + 8);
    defer ta.free(buf);
    @memset(buf, 0x80);

    const out = capToolOutput(ta, buf);
    defer if (out.ptr != buf.ptr) ta.free(out);

    try std.testing.expect(out.len > cap);
}

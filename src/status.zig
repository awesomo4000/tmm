// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Detection approach and selected UI signals adapted from Herdr's Apache-2.0
// manifests. See THIRD_PARTY_NOTICES.md for source revision and scope.
const std = @import("std");
pub const State = enum { unknown, working, blocked, idle, done };
pub const Verdict = struct { state: State, rule: []const u8, interrupted: bool = false };
fn has(text: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(text, needle) != null;
}
fn starts(text: []const u8, needle: []const u8) bool {
    return std.mem.startsWith(u8, text, needle);
}
// Claude cycles these glyphs on its live activity line. Completed summaries
// use similar glyphs but have no ellipsis, so they must not imply working.
fn claudeActivity(line: []const u8) bool {
    inline for (.{ "*", "·", "✢", "✶", "✻", "✽" }) |glyph| {
        if (starts(line, glyph ++ " ")) {
            const body = std.mem.trim(u8, line[glyph.len + 1 ..], " ");
            const ellipsis = std.mem.indexOf(u8, body, "…") orelse return false;
            if (ellipsis == 0) return false;
            const tail = std.mem.trim(u8, body[ellipsis + "…".len ..], " ");
            if (tail.len == 0) return true;
            if (!starts(tail, "(")) return false;
            var i: usize = 1;
            while (i < tail.len and std.ascii.isDigit(tail[i])) : (i += 1) {}
            return i > 1 and i + 1 < tail.len and
                std.mem.indexOfScalar(u8, "smh", tail[i]) != null and
                (tail[i + 1] == ' ' or starts(tail[i + 1 ..], "·"));
        }
    }
    return false;
}
fn titleWorking(title: []const u8) bool {
    if (title.len == 0) return false;
    const size = std.unicode.utf8ByteSequenceLength(title[0]) catch return false;
    if (title.len <= size or title[size] != ' ') return false;
    const cp = std.unicode.utf8Decode(title[0..size]) catch return false;
    return (cp >= 0x2800 and cp <= 0x28ff) or (cp >= 0x25d0 and cp <= 0x25d3);
}
pub fn metadata(value: []const u8) State {
    const end = std.mem.indexOfScalar(u8, value, ':') orelse value.len;
    return std.meta.stringToEnum(State, value[0..end]) orelse .unknown;
}

/// Only the latest nonempty lines are evidence. Scrollback and quoted text
/// elsewhere in a transcript must not masquerade as a current control.
pub fn classify(agent: []const u8, screen: []const u8, title: []const u8) Verdict {
    const antigravity = std.mem.eql(u8, agent, "antigravity");
    if (!std.mem.eql(u8, agent, "codex") and !std.mem.eql(u8, agent, "claude") and !antigravity)
        return .{ .state = .unknown, .rule = "unsupported-agent" };
    var lines: [12][]const u8 = undefined;
    var count: usize = 0;
    var iterator = std.mem.splitBackwardsScalar(u8, screen, '\n');
    while (iterator.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        lines[count] = line;
        count += 1;
        if (count == lines.len) break;
    }
    if (antigravity) return classifyAntigravity(lines[0..count]);
    var prompt = false;
    var footer = false;
    var cancel = false;
    var confirm = false;
    var interrupted = false;
    for (lines[0..@min(count, 6)]) |line| {
        if (has(line, "q to quit") and has(line, "scroll")) return .{ .state = .unknown, .rule = "transcript-view" };
        if (starts(line, "■ Conversation interrupted")) interrupted = true;
        if (starts(line, "›") or starts(line, "❯")) {
            prompt = true;
            continue;
        }
        if (prompt) continue; // old transcript above the current prompt is not a blocker
        if (has(line, "context") or has(line, "? for shortcuts") or has(line, "shift+tab to cycle") or has(line, "bypass permissions on")) footer = true;
        // Approval hints are standalone controls, not arbitrary transcript matches.
        if (starts(line, "Press enter to confirm or esc to cancel") or starts(line, "Enter to submit answer") or starts(line, "Enter to submit all"))
            return .{ .state = .blocked, .rule = "approval-controls" };
        if (has(line, "esc to cancel")) cancel = true;
        if (has(line, "enter to confirm") or has(line, "enter to select")) confirm = true;
    }
    if (std.mem.eql(u8, agent, "claude") and cancel and confirm)
        return .{ .state = .blocked, .rule = "claude-approval-controls" };
    if (std.mem.eql(u8, agent, "codex") and has(title, "Action Required"))
        return .{ .state = .blocked, .rule = "codex-title-approval" };
    if (!interrupted) {
        for (lines[0..@min(count, 6)]) |line| {
            if ((starts(line, "• Working (") or starts(line, "◦ Working (")) and has(line, "esc to interrupt)"))
                return .{ .state = .working, .rule = "codex-working-control" };
        }
        if (std.mem.eql(u8, agent, "claude")) for (lines[0..count]) |line| {
            if (claudeActivity(line)) return .{ .state = .working, .rule = "claude-activity-line" };
            if ((starts(line, "⏵") or starts(line, "⏸") or starts(line, "✻") or starts(line, "✽") or starts(line, "✢") or starts(line, "*")) and has(line, "esc to interrupt"))
                return .{ .state = .working, .rule = "claude-working-control" };
        };
        if (titleWorking(title)) return .{ .state = .working, .rule = "title-spinner" };
    }
    if (prompt and (footer or interrupted)) return .{ .state = .idle, .rule = "live-input-prompt", .interrupted = interrupted };
    return .{ .state = .unknown, .rule = "no-current-signal" };
}

/// Antigravity ends its screen with one status line, at every width: `esc to
/// cancel` while a turn runs, whether generating, thinking or running a
/// command, and `? for shortcuts` while it waits for a prompt. A choice it
/// needs answered is a `↑/↓ Navigate` menu just above that line: an approval
/// (with `esc to cancel` still below it) or, at start, whether to trust the
/// folder. An interrupt, Escape or a refused approval, leaves `Interrupted ·`
/// just above the input box. `lines` are the latest nonempty lines, newest
/// first.
fn classifyAntigravity(lines: []const []const u8) Verdict {
    const near = lines[0..@min(lines.len, 5)];
    for (near) |line| if (starts(line, "↑/↓ Navigate"))
        return .{ .state = .blocked, .rule = "antigravity-menu" };
    if (near.len == 0) return .{ .state = .unknown, .rule = "no-current-signal" };
    if (starts(near[0], "esc to cancel")) return .{ .state = .working, .rule = "antigravity-cancel-hint" };
    if (starts(near[0], "? for shortcuts")) {
        var interrupted = false;
        for (near[1..]) |line| if (starts(line, "⎿") and has(line, "Interrupted ·")) {
            interrupted = true;
        };
        return .{ .state = .idle, .rule = "antigravity-shortcuts-hint", .interrupted = interrupted };
    }
    return .{ .state = .unknown, .rule = "no-current-signal" };
}

test "live controls outrank prompt and old transcript is not evidence" {
    const t = std.testing;
    try t.expectEqual(State.working, classify("codex", "• Working (2s • esc to interrupt)\n› Ask Codex\n50% context left", "").state);
    try t.expectEqual(State.blocked, classify("codex", "› Allow command?\nPress enter to confirm or esc to cancel", "").state);
    try t.expectEqual(State.idle, classify("codex", "› Ask Codex\n50% context left", "").state);
    try t.expectEqual(State.idle, classify("codex", "Press enter to confirm or esc to cancel\n› Ask Codex\n50% context left", "").state);
    try t.expectEqual(State.unknown, classify("codex", "some quiet output", "hostname").state);
    try t.expectEqual(State.unknown, classify("codex", "• Working (2s • esc to interrupt)\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13", "").state);
    try t.expectEqual(State.blocked, classify("claude", "Enter to select · Esc to cancel", "").state);
}
test "Claude activity without interrupt hint reads as working, and a summary as idle" {
    const t = std.testing;
    const idle = "────────────────\n❯ \n────────────────\nshift+tab to cycle\n";
    inline for (.{ "*", "·", "✢", "✶", "✻", "✽" }) |glyph| {
        try t.expectEqual(State.working, classify("claude", glyph ++ " Thinking…\n" ++ idle, "").state);
        try t.expectEqual(State.working, classify("claude", glyph ++ " Thinking… (2s · ↓ 12 tokens)\n" ++ idle, "").state);
    }
    try t.expectEqual(State.idle, classify("claude", "✻ Cogitated for 1s\n" ++ idle, "✳ Claude Code").state);
    try t.expectEqual(State.idle, classify("claude", "A response mentioning Thinking…\n" ++ idle, "").state);
    try t.expectEqual(State.working, classify("claude", idle, "⣿ Claude Code").state);
    try t.expectEqual(State.working, classify("claude", idle, "◓ Claude Code").state);
    try t.expectEqual(State.blocked, classify("claude", "Enter to select · Esc to cancel", "◓ Claude Code").state);
}
test "Antigravity status line, from screens it drew" {
    const t = std.testing;
    const rule = "────────────────────────────────────────";
    const box = rule ++ "\n>\n" ++ rule ++ "\n";
    const working = "> Write a 600 word essay about tides.\n⣟  Working...\n" ++ box ++
        "esc to cancel                              accept-edits · Gemini 4 Neon · high\n";
    try t.expectEqual(State.working, classify("antigravity", working, "host").state);
    try t.expectEqual(State.working, classify("antigravity", "○ Running (sleep 8) (ctrl+o to expand)\n⣽  Running command...\n" ++ box ++ "esc to cancel\n", "").state);
    const approval = "Requesting permission for:\n   touch made-by-probe.txt\nRun this command?\n> 1. Yes, run command\n" ++
        "  4. No, cancel\n  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command\n" ++
        "esc to cancel                              accept-edits · Gemini 4 Neon · high\n";
    try t.expectEqual(State.blocked, classify("antigravity", approval, "").state);
    const trust = "Do you trust the contents of this project?\n> Yes, I trust this folder\n  No, exit\n" ++
        "  ↑/↓ Navigate · enter Confirm\n                              accept-edits · Gemini 4 Neon · high\n";
    try t.expectEqual(State.blocked, classify("antigravity", trust, "").state);
    const idle = classify("antigravity", "● Ran (sleep 8) (ctrl+o to expand)\n  finished\n" ++ box ++ "? for shortcuts      auto · Gemini 4 Neon · high\n", "");
    try t.expectEqual(State.idle, idle.state);
    try t.expect(!idle.interrupted);
    const stopped = classify("antigravity", "  Tidal forces are generated by\n  ⎿  Interrupted · What should Antigravity CLI do instead?\n" ++ box ++ "? for shortcuts\n", "");
    try t.expectEqual(State.idle, stopped.state);
    try t.expect(stopped.interrupted);
    // Just after a prompt is sent the hint is gone for a frame: no claim.
    try t.expectEqual(State.unknown, classify("antigravity", "> Say hello.\n" ++ rule ++ "\n            accept-edits · Gemini 4 Neon · high\n", "").state);
    // A hint quoted higher up in the transcript is not the status line.
    try t.expectEqual(State.unknown, classify("antigravity", "esc to cancel\n? for shortcuts\nsome later output\n", "").state);
}

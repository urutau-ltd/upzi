//! Live refresh loop for the UPS status box.
//!
//! Kept separate from `ups.zig` module because termios, signals and polling
//! are not part of the rendering a status frame.

const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const testing = std.testing;

const protocol = @import("protocol.zig");
const ups = @import("ups.zig");

/// Monitor refresh period. Not configurable for now.
const refresh_ms: i32 = 1000;

/// Set by the SIGINT handler. The handler only flips this. The loop notices it
/// and returns normally, so the terminal is restored by the defers.
var caught: std.atomic.Value(bool) = .init(false);

fn onInt(sig: posix.SIG) callconv(.c) void {
    _ = sig;
    caught.store(true, .monotonic);
}

/// Same as `ups.printStatus` but each print goes inside an undrained buffer
/// and the function just returns the bytes to send. It's split from the loop
/// to make it easier to test without a terminal or UPS present.
fn renderFrame(
    buffer: []u8,
    status: protocol.UpsStatus,
    disable_colour: bool,
) ![]const u8 {
    var writer: Io.Writer = .fixed(buffer);
    try ups.printStatus(&writer, status, disable_colour);
    return writer.buffered();
}

/// Runs the refresh loop intil 'q' is pressed on the keyboard or if a SIGINT
/// is received.
pub fn runLoop(
    /// The UPS file descriptor.
    fd: i32,
    writer: *Io.Writer,
    disable_colour: bool,
) !void {
    caught.store(false, .monotonic);

    const termios = try posix.tcgetattr(posix.STDIN_FILENO);
    defer posix.tcsetattr(
        posix.STDIN_FILENO,
        .NOW,
        termios,
    ) catch {};

    var action: posix.Sigaction = std.mem.zeroes(posix.Sigaction);
    action.handler = .{
        .handler = onInt,
    };

    var old_action: posix.Sigaction = undefined;
    posix.sigaction(.INT, &action, &old_action);
    defer posix.sigaction(.INT, &old_action, null);

    // Single keypresses need raw input. Keep ISIG so Ctrl+C still
    // becomes SIGINT instead of a byte in the read buffer.
    var raw = termios;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;

    raw.cc[@intFromEnum(posix.V.MIN)] = 0;
    raw.cc[@intFromEnum(posix.V.TIME)] = 0;

    try posix.tcsetattr(posix.STDIN_FILENO, .NOW, raw);

    try writer.writeAll("\x1b[?1049h");
    defer {
        writer.writeAll("\x1b[?25h") catch {};
        writer.writeAll("\x1b[?1049l") catch {};
        writer.flush() catch {};
    }

    try writer.writeAll("\x1b[2J");
    try writer.writeAll("\x1b[?25l");
    try writer.flush();

    var frame_buf: [4096]u8 = undefined;
    while (!caught.load(.monotonic)) {
        const status = try ups.query(fd);
        const frame = try renderFrame(&frame_buf, status, disable_colour);

        try writer.writeAll("\x1b[H");
        try writer.writeAll(frame);
        try writer.flush();

        var fds = [_]posix.pollfd{.{
            .fd = posix.STDIN_FILENO,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        _ = try posix.poll(&fds, refresh_ms);

        if (fds[0].revents & posix.POLL.IN != 0) {
            var key: [1]u8 = undefined;
            const n = posix.read(posix.STDIN_FILENO, &key) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => return err,
            };
            if (n == 1 and (key[0] == 'q' or key[0] == 'Q')) break;
        }
    }
}

fn sampleStatus() protocol.UpsStatus {
    return protocol.UpsStatus{
        .input_voltage = 230.0,
        .fault_voltage = 230.0,
        .output_voltage = 230.0,
        .load_percent = 100,
        .frequency = 60.0,
        .battery_voltage = 13.50,
        .temperature = null,
        .utility_fail = false,
        .battery_low = false,
        .boost_buck = false,
        .ups_failed = false,
        .line_interactive = false,
        .test_in_progress = false,
        .shutdown_active = false,
        .beeper_on = false,
    };
}

test "runLoop renders box without colour" {
    var buffer: [4096]u8 = undefined;
    const frame = try renderFrame(
        &buffer,
        sampleStatus(),
        true,
    );

    try testing.expect(std.mem.startsWith(u8, frame, "\n ┌"));
    try testing.expect(
        std.mem.indexOf(u8, frame, "│ Input Fail") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, frame, "\x1b") == null,
    );
}

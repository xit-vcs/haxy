const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const ssh = @import("./serve_ssh_protocol.zig");

// reporting is optional and best effort: a failed report must not fail the work
pub fn report(comptime repo_opts: rp.RepoOpts(.xit), io: std.Io, progress_ctx_maybe: ?repo_opts.ProgressCtx, event: rp.ProgressEvent) void {
    if (repo_opts.ProgressCtx != void) {
        if (progress_ctx_maybe) |progress_ctx| progress_ctx.run(io, event) catch {};
    }
}

// a push's or a clone's progress, sent on the pack stream's sideband
pub const Sideband = struct {
    // a push reports through its deferred response, which knows whether the
    // client wanted sideband at all. a clone has none and writes band 2 itself.
    response: ?*xit.net_server_receive_pack.Response = null,
    writer: *std.Io.Writer,
    // write lines to the writer unframed, for a terminal
    terminal: bool = false,
    // the client to probe, absent when nothing is listening
    sess: ?*ssh.SessionCtx = null,
    // set once it has hung up, so the phase in flight can stop too
    gone: bool = false,
    // a pushed repo's storage and the size it may grow to
    size_limit: ?SizeLimit = null,
    // set once the repo outgrew size_limit, so the phase in flight can stop too
    too_large: bool = false,
    label: []const u8 = "Processing commits",
    count: usize = 0,
    total: usize = 0,
    // the last reported step, so a line is sent only when it changes
    step: usize = 0,
    // the phase counts bytes, and its total is only an upper bound
    bytes: bool = false,

    // how many items a phase with no total advances between reports
    const report_every = 1000;

    pub const SizeLimit = struct {
        file: std.Io.File,
        repo_dir: std.Io.Dir,
        max: u64,
        // the segments below `highest`, which a push never changes
        lower_size: u64,
        // a push appends only to this segment and the ones it starts after it
        highest: u32,

        // made under the push's lock, so no gc or other push changes the segments after
        pub fn init(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, repo_dir: std.Io.Dir, segment_files: *xit.chunk.SegmentFiles, max: u64) !SizeLimit {
            const segments = try xit.chunk.listSegments(io, allocator, repo_dir);
            defer allocator.free(segments);
            var lower_size: u64 = 0;
            for (segments[0..segments.len -| 1]) |segment| lower_size += segment.size;
            // a repo with no segments starts at 0
            const highest: xit.chunk.Segment = if (segments.len > 0) segments[segments.len - 1] else .{ .number = 0, .size = 0 };
            // the size is only checked between objects, so xit holds what the
            // push appends within one to what is left
            segment_files.append_limit = max -| (try file.length(io) + lower_size + highest.size);
            return .{ .file = file, .repo_dir = repo_dir, .max = max, .lower_size = lower_size, .highest = highest.number };
        }
    };

    // fail once the pushed repo's db and segments have outgrown its limit
    pub fn checkSize(self: *Sideband, io: std.Io) !void {
        const limit = self.size_limit orelse return;
        var size = limit.lower_size + try limit.file.length(io);
        for (limit.highest..std.math.maxInt(u32)) |number| {
            var path_buffer: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "segments/{d}", .{number});
            size += (limit.repo_dir.statFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => break,
                else => |e| return e,
            }).size;
        }
        if (size <= limit.max) return;
        self.too_large = true;
        return error.RepoTooLarge;
    }

    // the phases a client is told about, listed so a new kind has to be
    // decided on rather than inherit whatever label was last set. unpacking is
    // left out because it runs while the client is still sending, so its line
    // fights with the client's own upload bar over the same row.
    fn reported(kind: rp.ProgressKind) bool {
        return switch (kind) {
            .writing_object, .checking_object, .walking_commit, .preparing_patch_walk, .walking_patch, .enumerating_object, .compressing_object, .writing_patch, .pruning_database, .compacting_database, .rewriting_segments => true,
            .writing_object_from_pack, .sending_bytes, .receiving_bytes => false,
        };
    }

    pub fn run(self: *Sideband, io: std.Io, event: rp.ProgressEvent) !void {
        // every unpacked object reports, so a push stops soon after crossing the limit
        if (event == .complete_one) try self.checkSize(io);
        // a pack arrives without a pause, so the watchdog holds it to a short limit
        if (self.sess) |sess| switch (event) {
            .start => |start| if (start.kind == .writing_object_from_pack) sess.conn.idle.phase.store(.receiving, .release),
            .end => |kind| if (kind == .writing_object_from_pack) sess.conn.idle.phase.store(.session, .release),
            else => {},
        };
        switch (event) {
            .start => |start| {
                if (!reported(start.kind)) return;
                // a pack phase carries no label of its own; the rest send a
                // .text first
                switch (start.kind) {
                    .writing_object => self.label = "Copying objects",
                    .checking_object => self.label = "Checking connectivity",
                    .walking_commit => self.label = "Walking commits",
                    .preparing_patch_walk => self.label = "Preparing patch walk",
                    .walking_patch => self.label = "Walking patches",
                    .enumerating_object => self.label = "Enumerating objects",
                    .compressing_object => self.label = "Compressing objects",
                    .pruning_database => self.label = "Pruning database",
                    .compacting_database => self.label = "Compacting database",
                    .rewriting_segments => self.label = "Rewriting segments",
                    else => {},
                }
                self.total = start.estimated_total_items;
                self.count = 0;
                self.step = 0;
                self.bytes = start.kind == .compacting_database or start.kind == .rewriting_segments;
            },
            .complete_one => |kind| {
                if (!reported(kind)) return;
                self.count += 1;
            },
            .complete_total => |complete_total| {
                if (!reported(complete_total.kind)) return;
                self.count = complete_total.count;
            },
            .end => |kind| {
                if (!reported(kind)) return;
            },
            // each phase names itself before reporting its count
            .text => |text| {
                self.label = text;
                return;
            },
            else => return,
        }
        // a phase that knows no total counts instead, and stays quiet until it
        // has something to count
        if (self.total == 0 and self.count == 0) return;

        // every report flushes, so one is sent per percent, or per block of
        // items when there is no total to turn into one
        const step: usize = if (self.total > 0) @intCast(@as(u128, self.count) * 100 / self.total) else self.count / report_every;
        if ((event == .complete_one or event == .complete_total) and step == self.step) return;
        self.step = step;

        // reporting is the only moment a transaction looks up from its work
        if (self.sess) |sess| if (sess.peerGone()) {
            self.gone = true;
            return error.ClientGone;
        };

        var buffer: [128]u8 = undefined;
        const suffix = if (event == .end) "\n" else "\r";
        const text = if (self.bytes)
            try std.fmt.bufPrint(&buffer, "{s}: {Bi:.1} of at most {Bi:.1}{s}", .{ self.label, self.count, self.total, suffix })
        else if (self.total > 0)
            try std.fmt.bufPrint(&buffer, "{s}: {d}% ({d}/{d}){s}", .{ self.label, step, self.count, self.total, suffix })
        else
            try std.fmt.bufPrint(&buffer, "{s}: {d}{s}", .{ self.label, self.count, suffix });
        try self.send(text);
    }

    // write a line to the client, or to the terminal
    pub fn send(self: *Sideband, text: []const u8) !void {
        if (self.response) |response| {
            try response.progress(self.writer, text);
        } else if (self.terminal) {
            try self.writer.writeAll(text);
            try self.writer.flush();
        } else {
            try xit.net_server_pkt.sendSideband(self.writer, 2, text);
            try self.writer.flush();
        }
    }
};

// whether the client the work is reporting to has hung up, or its push has
// outgrown the repo size limit. only a sideband reporter probes, so any other
// context never cancels.
pub fn cancelled(comptime repo_opts: rp.RepoOpts(.xit), progress_ctx_maybe: ?repo_opts.ProgressCtx) bool {
    if (repo_opts.ProgressCtx != *Sideband) return false;
    const progress_ctx = progress_ctx_maybe orelse return false;
    return progress_ctx.gone or progress_ctx.too_large;
}

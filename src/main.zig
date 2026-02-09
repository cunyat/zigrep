const std = @import("std");
const io = std.io;
const fs = std.fs;
const process = std.process;
const assert = std.debug.assert;

const zigrep = @import("zigrep");

const Option = struct {
    short: u8,
    long: []const u8,
    short_desc: []const u8,
    long_desc: []const u8,
};

const Options = struct {
    patterns: std.ArrayListUnmanaged([:0]const u8) = .empty,
    paths: std.ArrayListUnmanaged([:0]const u8) = .empty,

    ignore_case: bool = false,
    invert_match: bool = false,

    const default = Options{};

    pub fn format(self: Options, w: *io.Writer) io.Writer.Error!void {
        try w.print("Patterns:\n", .{});
        for (self.patterns.items) |pattern| {
            try w.print(" - {s}[{d}]\n", .{ pattern, pattern.len });
        }

        try w.print("Paths:\n", .{});
        for (self.paths.items) |path| {
            try w.print(" - {s}\n", .{path});
        }

        try w.print("Ignore case: {s}\n", .{if (self.ignore_case) "yes" else "no"});
        try w.print("Invert match: {s}\n", .{if (self.invert_match) "yes" else "no"});
    }

    pub fn validate(self: *const Options) error{MissingPattern}!void {
        if (self.patterns.items.len == 0) {
            return error.MissingPattern;
        }
    }

    pub fn add_pattern(self: *Options, allocator: std.mem.Allocator, pattern: [:0]const u8) error{OutOfMemory}!void {
        const new_pattern = try allocator.dupeZ(u8, pattern);
        try self.patterns.append(allocator, new_pattern);
    }

    pub fn add_path(self: *Options, allocator: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}!void {
        const new_path = try allocator.dupeZ(u8, path);
        try self.paths.append(allocator, new_path);
    }

    pub fn free(self: *Options, allocator: std.mem.Allocator) void {
        while (self.patterns.pop()) |pattern| {
            allocator.free(pattern);
        }

        while (self.paths.pop()) |paths| {
            allocator.free(paths);
        }

        self.patterns.deinit(allocator);
        self.paths.deinit(allocator);

        self.* = undefined;
    }
};

const Command = enum {
    help,
    version,
    search,
};

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{ .verbose_log = true, .page_size = 1024 }) = .init;
    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    const allocator = arena.allocator();

    defer {
        std.log.debug("Arena capacity: {Bi}", .{arena.queryCapacity()});
        arena.deinit();
        // std.log.debug("Total allocated bytes: {Bi}", gpa.total_requested_bytes);
        assert(gpa.deinit() == .ok);
    }

    var args = try process.argsWithAllocator(allocator);
    errdefer args.deinit();

    assert(args.skip());

    var opts: Options = .{};
    defer opts.free(allocator);

    const cmd = parseArgs(allocator, &args, &opts) catch |err| switch (err) {
        error.MissingPattern => process.fatal("Expected at least one pattern to execute the search", .{}),
        error.OutOfMemory => process.fatal("Process got out of memory error!", .{}),
        // parser outputs a detailed error for the user
        error.UnknownOption, error.InvalidOption => process.exit(1),
    };

    args.deinit();

    switch (cmd) {
        .help => {
            std.log.info("Help not ready yet :)", .{});
        },
        .version => {
            std.log.info("Version not ready yet :)", .{});
        },
        .search => {
            std.log.debug("Executing search", .{});
            std.log.debug("Options {f}", .{opts});

            try search(allocator, opts);
        },
    }
}

const Source = struct {
    path: ?[:0]const u8,
    kind: std.fs.File.Kind,
};

fn search(allocator: std.mem.Allocator, opts: Options) !void {
    const paths_len = @max(opts.paths.items.len, 1);
    var sources: std.ArrayListUnmanaged(Source) = try .initCapacity(allocator, paths_len);
    if (opts.paths.items.len == 0) {
        // maybe we want to handle this in a different way when we don't have any path...
        const stat = try fs.cwd().stat();
        sources.appendAssumeCapacity(.{ .path = null, .kind = stat.kind });
        std.log.debug("added source {s}: {s}", .{ @tagName(stat.kind), "(CWD)" });
    }

    for (opts.paths.items) |path| {
        const stat = try fs.cwd().statFile(path);
        sources.appendAssumeCapacity(.{ .path = try allocator.dupeZ(u8, path), .kind = stat.kind });
        std.log.debug("added source {s}: {s}", .{ @tagName(stat.kind), path });
    }

    while (sources.pop()) |source| {
        switch (source.kind) {
            .directory => {
                const path = if (source.path) |path| path else ".";
                const dir = fs.cwd().openDir(path, .{ .iterate = true }) catch |err| {
                    std.log.err("failed to open file {s}: {s}", .{ path, @errorName(err) });

                    if (source.path) |p| allocator.free(p);
                    continue;
                };
                var iter = dir.iterateAssumeFirstIteration();

                while (try iter.next()) |entry| {
                    var p: [:0]u8 = undefined;

                    if (source.path) |parent| {
                        p = try allocator.allocSentinel(u8, parent.len + 1 + entry.name.len, 0);
                        @memcpy(p[0..parent.len], parent);
                        @memcpy(p[parent.len .. parent.len + 1], "/");
                        @memcpy(p[parent.len + 1 ..], entry.name);
                    } else {
                        p = try allocator.dupeZ(u8, entry.name);
                    }

                    try sources.append(allocator, .{ .path = p, .kind = entry.kind });
                }

                if (source.path) |p| allocator.free(p);
            },
            .file => {
                std.log.info("Would serch in file {s}", .{source.path.?});
                if (source.path) |p| allocator.free(p);
            },
            else => {
                std.log.info("Support for {s} file type not available yet :)", .{@tagName(source.kind)});
                if (source.path) |p| allocator.free(p);
            },
        }
    }
}

const ParseArgsError = error{ MissingPattern, OutOfMemory, UnknownOption, InvalidOption };
pub fn parseArgs(allocator: std.mem.Allocator, args: *process.ArgIterator, opts: *Options) ParseArgsError!Command {
    while (args.next()) |arg| {
        // std.log.debug("- Parsing arg '{s}'[{d}]", .{ arg, arg.len });
        if (arg.len <= 0) continue;

        if (arg[0] == '-') {
            if (arg.len < 2) continue; // we have an emtpy '-' option

            if (arg[1] == '-') {
                // long option
                if (std.mem.eql(u8, "--help", arg)) return .help;
                if (std.mem.eql(u8, "--version", arg)) return .version;

                if (std.mem.eql(u8, "--invert-match", arg)) opts.invert_match = true;
                if (std.mem.eql(u8, "--no-invert-match", arg)) opts.invert_match = false;

                if (std.mem.eql(u8, "--ignore-case", arg)) opts.ignore_case = true;
                if (std.mem.eql(u8, "--case-sensitive", arg)) opts.ignore_case = false;

                if (std.mem.eql(u8, "--regexp", arg)) {
                    try opts.add_pattern(allocator, args.next() orelse {
                        std.log.err("Expecting a pattern after --regexp", .{});
                        return error.InvalidOption;
                    });
                } else if (std.mem.startsWith(u8, arg, "--regexp=")) {
                    if (arg.len == "--regexp=".len) {
                        std.log.err("Expecting a pattern after --regexp=", .{});
                        return error.InvalidOption;
                    }
                    try opts.add_pattern(allocator, arg["--regexp=".len..]);
                }
            } else {
                // short option(s)
                for (arg[1..]) |opt| {
                    switch (opt) {
                        'h' => return .help,
                        'V' => return .version,

                        'v' => opts.invert_match = true,
                        'i' => opts.ignore_case = true,
                        's' => opts.ignore_case = false,
                        'e' => {
                            try opts.add_pattern(allocator, args.next() orelse {
                                std.log.err("Expecting a pattern after --regexp", .{});
                                return error.InvalidOption;
                            });
                        },
                        else => {
                            std.log.err("Unknown option {c}", .{opt});
                            return error.UnknownOption;
                        },
                    }
                }
            }
        } else {
            if (opts.patterns.items.len == 0) {
                try opts.add_pattern(allocator, arg);
            } else {
                try opts.add_path(allocator, arg);
            }
        }
    }

    try opts.validate();

    return .search;
}

const usage =
    \\Usage: zigrep [options] pattern [path...]
    \\
;

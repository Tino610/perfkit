const std = @import("std");
const perfkit_cli = @This();
const perfkit_model = @This();
const perfkit_csv = @This();
const perfkit_meta = @This();
const perfkit_io = @This();
const perfkit_io_metrics = @This();
const perfkit_env = @This();
const io = @This();

pub const CliError = error{
    InvalidArgument,
    MissingCommand,
    MissingOptionValue,
    UnknownOption,
    InvalidFormat,
};

pub const CollectOptions = struct {
    tag: []const u8 = "run",
    repeat: usize = 1,
    warmup: usize = 0,
    timeout_ms: ?u64 = null,
    csv_path: ?[]const u8 = null,
    pin: ?[]const u8 = null,
    drop_caches: bool = false,
    sample_ms: u32 = 200,
    no_perf: bool = false,
    quiet_cmd: bool = false,
    verbose: bool = false,
    strace_io: bool = false,
    strace_detail: bool = false,
    shell: bool = false,
    work_units: ?u64 = null,
    work_unit: ?[]const u8 = null,
    cmd_a: ?[]const u8 = null,
    cmd_b: ?[]const u8 = null,
    tag_a: []const u8 = "A",
    tag_b: []const u8 = "B",
    command: []const []const u8 = &.{},
    perf_events: []const []const u8 = &.{},
    strace_wall: bool = false,
    strace_syscalls: ?[]const u8 = null,
    full_report: bool = false,
    summary_csv_path: ?[]const u8 = null,
};

pub const AnalyzeOptions = struct {
    path: []const u8,
    base: ?[]const u8 = null,
    target: ?[]const u8 = null,
    format: enum { table, md } = .table,
    include_strace: bool = false,
    include_failed: bool = false,
    all: bool = false,
};

pub const ExecOptions = struct {
    meta_file: []const u8,
    target_pid_file: ?[]const u8 = null,
    perf_events: []const u8 = "",
    perf_log: []const u8 = "",
    timeout_ms: ?u64 = null,
    sample_ms: u32 = 200,
    quiet_cmd: bool = false,
    command: []const []const u8 = &.{},
};

fn valueAfter(args: []const []const u8, index: *usize) CliError![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.MissingOptionValue;
    return args[index.*];
}

fn parseUsize(text: []const u8) CliError!usize {
    return std.fmt.parseInt(usize, text, 10) catch error.InvalidArgument;
}

fn parseTimeoutMs(text: []const u8) CliError!u64 {
    const seconds = std.fmt.parseFloat(f64, text) catch return error.InvalidArgument;
    if (!std.math.isFinite(seconds) or seconds <= 0) return error.InvalidArgument;
    const milliseconds = @ceil(seconds * 1000.0);
    if (milliseconds > @as(f64, @floatFromInt(std.math.maxInt(u64)))) return error.InvalidArgument;
    return @intFromFloat(milliseconds);
}

fn longValue(arg: []const u8, name: []const u8) ?[]const u8 {
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=')
        return arg[name.len + 1 ..];
    return null;
}

fn isOption(arg: []const u8, short: []const u8, long: []const u8) bool {
    return (short.len != 0 and std.mem.eql(u8, arg, short)) or
        (long.len != 0 and std.mem.eql(u8, arg, long)) or
        (long.len != 0 and longValue(arg, long) != null);
}

fn parseCollectInto(opts: *CollectOptions, arg: []const u8, args: []const []const u8, index: *usize, compare: bool) CliError!bool {
    if (isOption(arg, "-t", "--tag")) {
        opts.tag = if (longValue(arg, "--tag")) |v| v else try valueAfter(args, index);
    } else if (isOption(arg, "-n", "--repeat")) {
        const text = if (longValue(arg, "--repeat")) |v| v else try valueAfter(args, index);
        opts.repeat = try parseUsize(text);
        if (opts.repeat == 0) return error.InvalidArgument;
    } else if (isOption(arg, "", "--warmup")) {
        const text = if (longValue(arg, "--warmup")) |v| v else try valueAfter(args, index);
        opts.warmup = try parseUsize(text);
    } else if (isOption(arg, "", "--timeout")) {
        const text = if (longValue(arg, "--timeout")) |v| v else try valueAfter(args, index);
        opts.timeout_ms = try parseTimeoutMs(text);
    } else if (isOption(arg, "-o", "--csv")) {
        opts.csv_path = if (longValue(arg, "--csv")) |v| v else try valueAfter(args, index);
    } else if (isOption(arg, "", "--pin")) {
        opts.pin = if (longValue(arg, "--pin")) |v| v else try valueAfter(args, index);
    } else if (std.mem.eql(u8, arg, "--drop-caches")) {
        opts.drop_caches = true;
    } else if (isOption(arg, "", "--sample-ms")) {
        const text = if (longValue(arg, "--sample-ms")) |v| v else try valueAfter(args, index);
        const value = try parseUsize(text);
        if (value > std.math.maxInt(u32)) return error.InvalidArgument;
        opts.sample_ms = @intCast(value);
    } else if (isOption(arg, "", "--work-units")) {
        const text = if (longValue(arg, "--work-units")) |v| v else try valueAfter(args, index);
        opts.work_units = try parseUsize(text);
        if (opts.work_units.? == 0) return error.InvalidArgument;
    } else if (isOption(arg, "", "--work-unit")) {
        opts.work_unit = if (longValue(arg, "--work-unit")) |v| v else try valueAfter(args, index);
    } else if (std.mem.eql(u8, arg, "--no-perf")) {
        opts.no_perf = true;
    } else if (std.mem.eql(u8, arg, "--quiet-cmd")) {
        opts.quiet_cmd = true;
    } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
        opts.verbose = true;
    } else if (std.mem.eql(u8, arg, "--strace-io")) {
        if (compare) return error.UnknownOption;
        opts.strace_io = true;
    } else if (std.mem.eql(u8, arg, "--strace-detail")) {
        if (compare) return error.UnknownOption;
        opts.strace_detail = true;
        opts.strace_io = true; // Detail mode implies strace io collection
    } else if (std.mem.eql(u8, arg, "--shell")) {
        if (!compare) return error.UnknownOption;
        opts.shell = true;
    } else if (isOption(arg, "", "--tag-a")) {
        if (!compare) return error.UnknownOption;
        opts.tag_a = if (longValue(arg, "--tag-a")) |v| v else try valueAfter(args, index);
    } else if (isOption(arg, "", "--tag-b")) {
        if (!compare) return error.UnknownOption;
        opts.tag_b = if (longValue(arg, "--tag-b")) |v| v else try valueAfter(args, index);
    } else if (isOption(arg, "", "--a")) {
        if (!compare) return error.UnknownOption;
        opts.cmd_a = if (longValue(arg, "--a")) |v| v else try valueAfter(args, index);
    } else if (isOption(arg, "", "--b")) {
        if (!compare) return error.UnknownOption;
        opts.cmd_b = if (longValue(arg, "--b")) |v| v else try valueAfter(args, index);
    } else {
        return false;
    }
    return true;
}

pub fn parseRun(args: []const []const u8) CliError!CollectOptions {
    var opts = CollectOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 >= args.len) return error.MissingCommand;
            opts.command = args[i + 1 ..];
            return opts;
        }
        if (!try parseCollectInto(&opts, arg, args, &i, false)) {
            if (arg.len > 0 and arg[0] != '-') {
                opts.command = args[i..];
                return opts;
            }
            return error.UnknownOption;
        }
    }
    return error.MissingCommand;
}

pub fn parseCompare(args: []const []const u8) CliError!CollectOptions {
    var opts = CollectOptions{ .repeat = 5 };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (!try parseCollectInto(&opts, args[i], args, &i, true)) return error.UnknownOption;
    }
    if (opts.cmd_a == null or opts.cmd_b == null) return error.MissingCommand;
    if (std.mem.eql(u8, opts.tag_a, opts.tag_b)) return error.InvalidArgument;
    return opts;
}

pub fn parseAnalyze(args: []const []const u8) CliError!AnalyzeOptions {
    var path: ?[]const u8 = null;
    var opts = AnalyzeOptions{ .path = "" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (isOption(arg, "", "--base")) {
            opts.base = if (longValue(arg, "--base")) |v| v else try valueAfter(args, &i);
        } else if (isOption(arg, "", "--target")) {
            opts.target = if (longValue(arg, "--target")) |v| v else try valueAfter(args, &i);
        } else if (isOption(arg, "", "--format")) {
            const format = if (longValue(arg, "--format")) |v| v else try valueAfter(args, &i);
            if (std.mem.eql(u8, format, "table")) opts.format = .table else if (std.mem.eql(u8, format, "md")) opts.format = .md else return error.InvalidFormat;
        } else if (std.mem.eql(u8, arg, "--include-strace")) {
            opts.include_strace = true;
        } else if (std.mem.eql(u8, arg, "--include-failed")) {
            opts.include_failed = true;
        } else if (std.mem.eql(u8, arg, "--all")) {
            opts.all = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.UnknownOption;
        } else if (path == null) {
            path = arg;
        } else {
            return error.UnknownOption;
        }
    }
    if (path == null) return error.MissingCommand;
    opts.path = path.?;
    return opts;
}

pub fn parseExec(args: []const []const u8) CliError!ExecOptions {
    var meta_file: ?[]const u8 = null;
    var opts = ExecOptions{ .meta_file = "" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 >= args.len) return error.MissingCommand;
            if (meta_file == null) return error.MissingOptionValue;
            opts.command = args[i + 1 ..];
            return opts;
        } else if (isOption(arg, "", "--meta-file")) {
            meta_file = if (longValue(arg, "--meta-file")) |v| v else try valueAfter(args, &i);
            opts.meta_file = meta_file.?;
        } else if (isOption(arg, "", "--target-pid-file")) {
            opts.target_pid_file = if (longValue(arg, "--target-pid-file")) |v| v else try valueAfter(args, &i);
        } else if (isOption(arg, "", "--perf-events")) {
            opts.perf_events = if (longValue(arg, "--perf-events")) |v| v else try valueAfter(args, &i);
        } else if (isOption(arg, "", "--perf-log")) {
            opts.perf_log = if (longValue(arg, "--perf-log")) |v| v else try valueAfter(args, &i);
        } else if (isOption(arg, "", "--timeout-ms")) {
            const text = if (longValue(arg, "--timeout-ms")) |v| v else try valueAfter(args, &i);
            opts.timeout_ms = try parseUsize(text);
        } else if (isOption(arg, "", "--timeout")) {
            const text = if (longValue(arg, "--timeout")) |v| v else try valueAfter(args, &i);
            opts.timeout_ms = try parseTimeoutMs(text);
        } else if (isOption(arg, "", "--sample-ms")) {
            const text = if (longValue(arg, "--sample-ms")) |v| v else try valueAfter(args, &i);
            const value = try parseUsize(text);
            if (value > std.math.maxInt(u32)) return error.InvalidArgument;
            opts.sample_ms = @intCast(value);
        } else if (std.mem.eql(u8, arg, "--quiet-cmd")) {
            opts.quiet_cmd = true;
        } else {
            if (meta_file == null) return error.MissingOptionValue;
            if (arg.len > 0 and arg[0] != '-') {
                opts.command = args[i..];
                return opts;
            }
            return error.UnknownOption;
        }
    }
    return error.MissingCommand;
}

test "parse run and compare" {
    const run_args = [_][]const u8{ "--warmup", "1", "--timeout=0.2", "--", "echo", "hello" };
    const run = try parseRun(&run_args);
    try std.testing.expectEqual(@as(usize, 1), run.warmup);
    try std.testing.expectEqual(@as(?u64, 200), run.timeout_ms);
    try std.testing.expectEqualStrings("echo", run.command[0]);

    const compare_args = [_][]const u8{ "--a", "true", "--b=false", "-n", "3" };
    const compare = try parseCompare(&compare_args);
    try std.testing.expectEqual(@as(usize, 3), compare.repeat);
    try std.testing.expectEqualStrings("false", compare.cmd_b.?);
}

test "parse work units options" {
    const run_args = [_][]const u8{ "--work-units", "10000", "--work-unit", "records", "--", "echo", "hello" };
    const run = try parseRun(&run_args);
    try std.testing.expectEqual(@as(?u64, 10000), run.work_units);
    try std.testing.expectEqualStrings("records", run.work_unit.?);

    // Test with = syntax
    const run_args2 = [_][]const u8{ "--work-units=5000", "--work-unit=requests", "--", "true" };
    const run2 = try parseRun(&run_args2);
    try std.testing.expectEqual(@as(?u64, 5000), run2.work_units);
    try std.testing.expectEqualStrings("requests", run2.work_unit.?);

    // Test that work_units=0 is rejected
    const bad_args = [_][]const u8{ "--work-units", "0", "--", "true" };
    try std.testing.expectError(error.InvalidArgument, parseRun(&bad_args));

    // Test compare mode
    const compare_args = [_][]const u8{ "--a", "true", "--b", "false", "--work-units", "1000", "--work-unit", "ops" };
    const compare = try parseCompare(&compare_args);
    try std.testing.expectEqual(@as(?u64, 1000), compare.work_units);
    try std.testing.expectEqualStrings("ops", compare.work_unit.?);
}

test "parse strace detail option" {
    const run_args = [_][]const u8{ "--strace-detail", "--", "echo", "hello" };
    const run = try parseRun(&run_args);
    try std.testing.expect(run.strace_detail);
    try std.testing.expect(run.strace_io); // detail implies io

    // Test that strace-detail is rejected in compare mode
    const compare_args = [_][]const u8{ "--a", "true", "--b", "false", "--strace-detail" };
    try std.testing.expectError(error.UnknownOption, parseCompare(&compare_args));

    // Test strace-io alone does not set detail
    const io_args = [_][]const u8{ "--strace-io", "--", "true" };
    const io_run = try parseRun(&io_args);
    try std.testing.expect(io_run.strace_io);
    try std.testing.expect(!io_run.strace_detail);
}

test "parse analyze and exec" {
    const analyze_args = [_][]const u8{ "rows.csv", "--format", "md", "--all" };
    const analyzed = try parseAnalyze(&analyze_args);
    try std.testing.expectEqualStrings("rows.csv", analyzed.path);
    try std.testing.expect(analyzed.all);

    const exec_args = [_][]const u8{ "--meta-file", "meta.json", "--", "true" };
    const executed = try parseExec(&exec_args);
    try std.testing.expectEqualStrings("meta.json", executed.meta_file);
    try std.testing.expectEqualStrings("true", executed.command[0]);
}

/// The CSV schema is part of the on-disk format.  Keep this array in exactly
/// the same order as CSV_FIELDS in perfkit.
pub const field_count = 82;
pub const CSV_FIELDS = [field_count][]const u8{
    "timestamp",         "tag",               "run_idx",                "exit_code",             "strace_mode",
    "strace_time_kind",  "perf_scope",        "perf_running_pct",       "load_before",           "load_after",
    "wall_s",            "user_s",            "sys_s",                  "sys_pct",               "cpu_total_s",
    "user_par",          "total_par",         "max_rss_kb",             "rss_floor_kb",          "peak_rss_file_kb",
    "peak_rss_anon_kb",  "peak_vma_count",    "vol_cs",                 "invol_cs",              "cpu_migrations",
    "instructions",      "cycles",            "ipc",                    "llc_loads",             "llc_misses",
    "llc_miss_pct",      "dtlb_loads",        "dtlb_misses",            "dtlb_miss_pct",         "branches",
    "branch_misses",     "branch_miss_pct",   "major_pf",               "minor_pf",              "blkio_delay_s",
    "rchar_bytes",       "syscr",             "avg_read_bytes",         "wchar_bytes",           "syscw",
    "avg_write_bytes",   "phys_read_bytes",   "phys_write_bytes",       "cancelled_write_bytes", "net_write_bytes",
    "fs_in_bytes",       "fs_out_bytes",      "mmap_hidden_read_bytes", "tp_syscalls_total",     "tp_mmap",
    "tp_munmap",         "tp_madvise",        "tp_sync",                "tp_page_cache_add",     "tp_block_rq_issue",
    "strace_io_calls",   "strace_io_time_s",  "strace_mmap_calls",      "strace_munmap_calls",   "strace_madvise_calls",
    "strace_sync_calls", "strace_open_calls", "strace_futex_calls",     "host",                  "cpu_model",
    "cpus_allowed",      "cwd",               "command",                "work_units",            "work_unit",
    "runqueue_wait_ns",  "sched_running_ns",  "sched_count",            "thread_count",          "thread_cpu_us",
    "vm_swap_kb",        "memory_growth_kb",
};
pub const csv_fields = CSV_FIELDS;

pub const Field = enum(u8) {
    timestamp = 0,
    tag = 1,
    run_idx = 2,
    exit_code = 3,
    strace_mode = 4,
    strace_time_kind = 5,
    perf_scope = 6,
    perf_running_pct = 7,
    load_before = 8,
    load_after = 9,
    wall_s = 10,
    user_s = 11,
    sys_s = 12,
    sys_pct = 13,
    cpu_total_s = 14,
    user_par = 15,
    total_par = 16,
    max_rss_kb = 17,
    rss_floor_kb = 18,
    peak_rss_file_kb = 19,
    peak_rss_anon_kb = 20,
    peak_vma_count = 21,
    vol_cs = 22,
    invol_cs = 23,
    cpu_migrations = 24,
    instructions = 25,
    cycles = 26,
    ipc = 27,
    llc_loads = 28,
    llc_misses = 29,
    llc_miss_pct = 30,
    dtlb_loads = 31,
    dtlb_misses = 32,
    dtlb_miss_pct = 33,
    branches = 34,
    branch_misses = 35,
    branch_miss_pct = 36,
    major_pf = 37,
    minor_pf = 38,
    blkio_delay_s = 39,
    rchar_bytes = 40,
    syscr = 41,
    avg_read_bytes = 42,
    wchar_bytes = 43,
    syscw = 44,
    avg_write_bytes = 45,
    phys_read_bytes = 46,
    phys_write_bytes = 47,
    cancelled_write_bytes = 48,
    net_write_bytes = 49,
    fs_in_bytes = 50,
    fs_out_bytes = 51,
    mmap_hidden_read_bytes = 52,
    tp_syscalls_total = 53,
    tp_mmap = 54,
    tp_munmap = 55,
    tp_madvise = 56,
    tp_sync = 57,
    tp_page_cache_add = 58,
    tp_block_rq_issue = 59,
    strace_io_calls = 60,
    strace_io_time_s = 61,
    strace_mmap_calls = 62,
    strace_munmap_calls = 63,
    strace_madvise_calls = 64,
    strace_sync_calls = 65,
    strace_open_calls = 66,
    strace_futex_calls = 67,
    host = 68,
    cpu_model = 69,
    cpus_allowed = 70,
    cwd = 71,
    command = 72,
    work_units = 73,
    work_unit = 74,
    runqueue_wait_ns = 75,
    sched_running_ns = 76,
    sched_count = 77,
    thread_count = 78,
    thread_cpu_us = 79,
    vm_swap_kb = 80,
    memory_growth_kb = 81,

    pub fn name(self: Field) []const u8 {
        return CSV_FIELDS[@backingInt(self)];
    }

    pub fn index(self: Field) usize {
        return @backingInt(self);
    }

    pub fn fromName(text: []const u8) ?Field {
        inline for (@typeInfo(Field).@"enum".field_names, 0..) |field_name, i| {
            if (std.mem.eql(u8, text, field_name)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }
};

comptime {
    if (@typeInfo(Field).@"enum".field_names.len != field_count)
        @compileError("Field and CSV_FIELDS must describe the same number of columns");
    for (CSV_FIELDS, 0..) |name, i| {
        const field: Field = @fromBackingInt(@intCast(i));
        if (!std.mem.eql(u8, name, field.name()))
            @compileError("CSV field order does not match Field order");
    }
}

fn emptyRowValues() [field_count][]const u8 {
    var result: [field_count][]const u8 = undefined;
    for (&result) |*value| value.* = "";
    return result;
}

/// The three possible exit states. `missing` also represents an invalid or
/// unknown exit code, so callers must not interpret it as a successful run.
pub const ExitStatus = enum {
    missing,
    success,
    failure,
};

/// A row stores borrowed strings.  Rows returned by csv.parse/read own their
/// strings through CsvData's arena; rows built by a collector may instead refer
/// to collector-owned buffers.
pub const Row = struct {
    values: [field_count][]const u8 = emptyRowValues(),

    pub fn init() Row {
        return .{};
    }

    pub fn fromValues(values: []const []const u8) Row {
        var row = Row.init();
        const count = @min(values.len, field_count);
        for (values[0..count], 0..) |value, i| row.values[i] = value;
        return row;
    }

    pub fn get(self: *const Row, field: Field) []const u8 {
        return self.values[field.index()];
    }

    pub fn getByName(self: *const Row, name: []const u8) ?[]const u8 {
        const field = Field.fromName(name) orelse return null;
        return self.get(field);
    }

    pub fn set(self: *Row, field: Field, value: []const u8) void {
        self.values[field.index()] = value;
    }

    pub fn setByName(self: *Row, name: []const u8, value: []const u8) bool {
        const field = Field.fromName(name) orelse return false;
        self.set(field, value);
        return true;
    }

    /// Python's to_float semantics for analysis: empty or invalid values are
    /// missing, rather than being treated as zero.
    pub fn number(self: *const Row, field: Field) ?f64 {
        return parseNumber(self.get(field));
    }

    pub fn numberByName(self: *const Row, name: []const u8) ?f64 {
        const value = self.getByName(name) orelse return null;
        return parseNumber(value);
    }

    pub fn integer(self: *const Row, field: Field) ?i64 {
        const text = std.mem.trim(u8, self.get(field), " \t\r\n");
        if (text.len == 0) return null;
        return std.fmt.parseInt(i64, text, 10) catch null;
    }

    /// These two predicates intentionally use the CSV's literal markers, just
    /// like the Python analyzer's string comparisons.
    pub fn isStrace(self: *const Row) bool {
        return std.mem.eql(u8, self.get(.strace_mode), "1");
    }

    /// Return the numeric exit status, or `.missing` when the field is empty
    /// or is not a valid integer. In particular, invalid text is never a
    /// successful (zero) exit status.
    pub fn exitStatus(self: *const Row) ExitStatus {
        const code = self.integer(.exit_code) orelse return .missing;
        return if (code == 0) .success else .failure;
    }

    pub fn isSuccessful(self: *const Row) bool {
        return self.exitStatus() == .success;
    }
};

pub fn parseNumber(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(value)) return null;
    return value;
}

fn isNumericField(field: Field) bool {
    return switch (field) {
        // These columns contain text, not a single numeric value. exit_code
        // retains its tri-state missing/invalid semantics.
        .timestamp,
        .tag,
        .strace_time_kind,
        .perf_scope,
        .load_before,
        .load_after,
        .host,
        .cpu_model,
        .cpus_allowed,
        .cwd,
        .command,
        .work_unit,
        .exit_code,
        => false,
        else => true,
    };
}

fn validateNumericField(field: Field, text: []const u8) !void {
    if (!isNumericField(field)) return;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return;
    const value = std.fmt.parseFloat(f64, trimmed) catch return error.InvalidNumber;
    if (!std.math.isFinite(value)) return error.InvalidNumber;
}

/// Summary type shared by collection and analysis.  `values` is retained for
/// the rank test; it may be borrowed or owned by the caller.  Stats produced
/// by analysis.aggSeries own their values and provide Stat.deinit.
pub const Stat = struct {
    n: usize = 0,
    med: f64 = 0,
    min: f64 = 0,
    max: f64 = 0,
    values: []const f64 = &.{},

    pub fn median(self: Stat) f64 {
        return self.med;
    }

    /// Frees values allocated by analysis.aggSeries.  Do not call this for a
    /// Stat whose values slice is borrowed from caller-owned memory.
    pub fn deinit(self: *Stat, allocator: std.mem.Allocator) void {
        if (self.values.len != 0) allocator.free(self.values);
        self.* = .{};
    }
};

test "schema has 82 ordered fields and row accessors" {
    try std.testing.expectEqual(@as(usize, 82), CSV_FIELDS.len);
    try std.testing.expectEqual(@as(usize, 82), @typeInfo(Field).@"enum".field_names.len);
    try std.testing.expectEqualStrings("timestamp", CSV_FIELDS[0]);
    try std.testing.expectEqualStrings("command", CSV_FIELDS[72]);
    try std.testing.expectEqualStrings("work_units", CSV_FIELDS[73]);
    try std.testing.expectEqualStrings("memory_growth_kb", CSV_FIELDS[81]);
    try std.testing.expectEqual(Field.wall_s, Field.fromName("wall_s").?);
    try std.testing.expectEqual(Field.work_units, Field.fromName("work_units").?);

    var row = Row.init();
    try std.testing.expect(row.setByName("wall_s", "1.25"));
    try std.testing.expectEqual(@as(?f64, 1.25), row.number(.wall_s));
    try std.testing.expectEqualStrings("1.25", row.getByName("wall_s").?);
    row.set(.exit_code, "0");
    row.set(.strace_mode, "1");
    try std.testing.expect(row.isSuccessful());
    try std.testing.expect(row.isStrace());
}

test "empty short options and numeric row statuses" {
    try std.testing.expect(!isOption("", "", "--warmup"));
    try std.testing.expect(isOption("--warmup", "", "--warmup"));
    try std.testing.expectEqual(@as(?f64, null), parseNumber("NaN"));
    try std.testing.expectEqual(@as(?f64, null), parseNumber("inf"));
    try std.testing.expectEqual(@as(?f64, null), parseNumber("-Infinity"));
    try std.testing.expectEqual(@as(?f64, null), parseNumber("not-a-number"));
    try std.testing.expectEqual(@as(?f64, 1.25), parseNumber(" 1.25\n"));

    var row = Row.init();
    try std.testing.expectEqual(ExitStatus.missing, row.exitStatus());
    try std.testing.expect(!row.isSuccessful());
    row.set(.exit_code, " \t0\r\n");
    try std.testing.expectEqual(ExitStatus.success, row.exitStatus());
    try std.testing.expect(row.isSuccessful());
    row.set(.exit_code, " -7 ");
    try std.testing.expectEqual(ExitStatus.failure, row.exitStatus());
    try std.testing.expect(!row.isSuccessful());
    row.set(.exit_code, "zero");
    try std.testing.expectEqual(ExitStatus.missing, row.exitStatus());
    try std.testing.expect(!row.isSuccessful());
    row.set(.exit_code, "0.0");
    try std.testing.expectEqual(ExitStatus.missing, row.exitStatus());
}

pub const CsvError = error{
    MissingHeader,
    HeaderMismatch,
    FieldCountMismatch,
    InvalidNumber,
    InvalidCsv,
    UnterminatedQuote,
    WriteFailed,
};

/// Owns all strings and rows returned by parse/read.  The arena makes it
/// straightforward for a caller to keep a group of rows alive while analyzing.
pub const CsvData = struct {
    arena: std.heap.ArenaAllocator,
    rows: []Row,

    pub fn deinit(self: *CsvData) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn finishField(
    allocator: std.mem.Allocator,
    fields: *std.ArrayList([]const u8),
    field: *std.ArrayList(u8),
) !void {
    const owned = try field.toOwnedSlice(allocator);
    try fields.append(allocator, owned);
}

fn consumeNewline(input: []const u8, pos: *usize) void {
    if (input[pos.*] == '\r' and pos.* + 1 < input.len and input[pos.* + 1] == '\n')
        pos.* += 2
    else
        pos.* += 1;
}

/// Parse one CSV record.  The returned strings are allocated from `allocator`.
/// A null result means clean EOF; an empty record is returned as a zero-length
/// slice so callers can skip blank lines like csv.DictReader does.
fn nextRecord(
    allocator: std.mem.Allocator,
    input: []const u8,
    pos: *usize,
) !?[]const []const u8 {
    if (pos.* >= input.len) return null;

    var fields: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var in_quotes = false;
    var closed_quote = false;
    var at_field_start = true;
    var touched = false;

    while (pos.* < input.len) {
        const c = input[pos.*];
        if (in_quotes) {
            touched = true;
            pos.* += 1;
            if (c == '"') {
                if (pos.* < input.len and input[pos.*] == '"') {
                    try field.append(allocator, '"');
                    pos.* += 1;
                } else {
                    in_quotes = false;
                    closed_quote = true;
                }
            } else {
                try field.append(allocator, c);
            }
            continue;
        }

        if (closed_quote) {
            if (c == ',') {
                try finishField(allocator, &fields, &field);
                closed_quote = false;
                at_field_start = true;
                touched = true;
                pos.* += 1;
                continue;
            }
            if (c == '\n' or c == '\r') {
                try finishField(allocator, &fields, &field);
                closed_quote = false;
                consumeNewline(input, pos);
                return try fields.toOwnedSlice(allocator);
            }
            return error.InvalidCsv;
        }

        switch (c) {
            ',' => {
                try finishField(allocator, &fields, &field);
                closed_quote = false;
                at_field_start = true;
                touched = true;
                pos.* += 1;
            },
            '\n', '\r' => {
                consumeNewline(input, pos);
                if (!touched and fields.items.len == 0 and field.items.len == 0) {
                    return try fields.toOwnedSlice(allocator);
                }
                try finishField(allocator, &fields, &field);
                closed_quote = false;
                return try fields.toOwnedSlice(allocator);
            },
            '"' => {
                if (!at_field_start) return error.InvalidCsv;
                in_quotes = true;
                at_field_start = false;
                touched = true;
                pos.* += 1;
            },
            else => {
                try field.append(allocator, c);
                at_field_start = false;
                touched = true;
                pos.* += 1;
            },
        }
    }

    if (in_quotes) return error.UnterminatedQuote;
    if (!touched and fields.items.len == 0 and field.items.len == 0) return null;
    try finishField(allocator, &fields, &field);
    closed_quote = false;
    return try fields.toOwnedSlice(allocator);
}

pub fn headerMatches(record: []const []const u8) bool {
    if (record.len != field_count) return false;
    for (CSV_FIELDS, record) |expected, actual|
        if (!std.mem.eql(u8, expected, actual)) return false;
    return true;
}

pub fn checkHeader(record: []const []const u8) CsvError!void {
    if (!headerMatches(record)) return error.HeaderMismatch;
}

/// Parse a CSV document. Writing still requires the exact current header, but
/// reading accepts older/partial CSVs just like Python's DictReader: known
/// columns are mapped by name and missing values remain empty.
pub fn parse(backing_allocator: std.mem.Allocator, input: []const u8) !CsvData {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var pos: usize = 0;
    var have_header = false;
    var header_len: usize = 0;
    var full_schema = false;
    var column_map: []?Field = &.{};
    var rows: std.ArrayList(Row) = .empty;
    while (try nextRecord(allocator, input, &pos)) |record| {
        if (record.len == 0) continue;
        if (!have_header) {
            column_map = try allocator.alloc(?Field, record.len);
            var known = false;
            for (record, 0..) |name, i| {
                column_map[i] = Field.fromName(name);
                if (column_map[i] != null) known = true;
            }
            if (!known) return error.HeaderMismatch;
            header_len = record.len;
            full_schema = headerMatches(record);
            have_header = true;
            continue;
        }
        if (full_schema) {
            if (record.len != field_count) return error.FieldCountMismatch;
        } else if (record.len > header_len) {
            return error.FieldCountMismatch;
        }
        var row = Row.init();
        for (column_map, 0..) |maybe_field, i| {
            if (i >= record.len) break;
            if (maybe_field) |field| {
                try validateNumericField(field, record[i]);
                row.set(field, record[i]);
            }
        }
        try rows.append(allocator, row);
    }
    if (!have_header) return error.MissingHeader;

    return .{
        .arena = arena,
        .rows = try rows.toOwnedSlice(allocator),
    };
}

pub const parseCsv = parse;

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}

fn seekFd(fd: std.posix.fd_t, offset: std.posix.off_t, whence: c_int) !std.posix.off_t {
    while (true) {
        const rc = std.posix.system.lseek(fd, offset, whence);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn readFdAlloc(allocator: std.mem.Allocator, fd: std.posix.fd_t) ![]u8 {
    _ = try seekFd(fd, 0, std.posix.SEEK.SET);
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buffer: [8192]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &buffer);
        if (n == 0) break;
        try result.appendSlice(allocator, buffer[0..n]);
    }
    return result.toOwnedSlice(allocator);
}

fn readCsvFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .RDONLY },
        0,
    );
    defer closeFd(fd);
    return readFdAlloc(allocator, fd);
}

fn fileLengthFd(fd: std.posix.fd_t) !u64 {
    return @intCast(try seekFd(fd, 0, std.posix.SEEK.END));
}

fn lockFd(fd: std.posix.fd_t) !void {
    while (true) {
        switch (std.posix.errno(std.posix.system.flock(fd, std.posix.LOCK.EX))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn unlockFd(fd: std.posix.fd_t) void {
    _ = std.posix.system.flock(fd, std.posix.LOCK.UN);
}

fn checkParentWritable(allocator: std.mem.Allocator, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    const parent_z = try allocator.dupeSentinel(u8, parent, 0);
    defer allocator.free(parent_z);
    const rc = std.os.linux.access(parent_z.ptr, std.posix.W_OK);
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        else => return error.CsvNotWritable,
    }
}

fn checkHeaderInput(input: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var pos: usize = 0;
    const record = (try nextRecord(arena.allocator(), input, &pos)) orelse return error.MissingHeader;
    try checkHeader(record);
}

fn checkCsvTargetFd(fd: std.posix.fd_t) !void {
    const input = try readFdAlloc(std.heap.page_allocator, fd);
    defer std.heap.page_allocator.free(input);
    if (input.len == 0) return;
    try checkHeaderInput(input);
}

/// Check an existing nonempty CSV header.  A missing or empty path is accepted
/// so appendCsv can create it; an existing header must match exactly.
pub fn checkCsvTarget(path: []const u8) !void {
    const fd = std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .RDWR },
        0,
    ) catch |err| switch (err) {
        error.FileNotFound => {
            try checkParentWritable(std.heap.page_allocator, path);
            return;
        },
        else => return err,
    };
    defer closeFd(fd);
    try lockFd(fd);
    defer unlockFd(fd);
    try checkCsvTargetFd(fd);
}

pub const check_csv_target = checkCsvTarget;

/// A small writer adapter used by the path-based append helper.  The public
/// record writer is generic and also works with std.Io.Writer.
const FdWriter = struct {
    fd: std.posix.fd_t,

    pub fn writeAll(self: *FdWriter, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = std.posix.system.write(self.fd, bytes.ptr + offset, bytes.len - offset);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) return error.WriteFailed;
                    offset += n;
                },
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }

    pub fn writeByte(self: *FdWriter, byte: u8) !void {
        try self.writeAll(&.{byte});
    }
};

fn needsQuoting(value: []const u8) bool {
    for (value) |c|
        if (c == ',' or c == '"' or c == '\n' or c == '\r') return true;
    return false;
}

/// Write one RFC 4180-style record, including its line terminator.
pub fn writeRecord(writer: anytype, values: []const []const u8) !void {
    for (values, 0..) |value, i| {
        if (i != 0) try writer.writeByte(',');
        if (!needsQuoting(value)) {
            try writer.writeAll(value);
            continue;
        }
        try writer.writeByte('"');
        for (value) |c| {
            if (c == '"') try writer.writeByte('"');
            try writer.writeByte(c);
        }
        try writer.writeByte('"');
    }
    try writer.writeAll("\r\n");
}

pub fn writeRow(writer: anytype, row: *const Row) !void {
    try writeRecord(writer, &row.values);
}

pub fn writeHeader(writer: anytype) !void {
    try writeRecord(writer, &CSV_FIELDS);
}

/// Append a row, writing the header first when the destination is new/empty.
/// Existing files are rejected if their header differs from CSV_FIELDS. The
/// descriptor is shared by the header check, length query, and writes, and an
/// exclusive Linux flock makes the whole sequence atomic across processes.
pub fn appendCsv(path: []const u8, row: *const Row) !void {
    const fd = try std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true },
        0o666,
    );
    defer closeFd(fd);
    try lockFd(fd);
    defer unlockFd(fd);

    const input = try readFdAlloc(std.heap.page_allocator, fd);
    defer std.heap.page_allocator.free(input);
    const length = try fileLengthFd(fd);
    var writer = FdWriter{ .fd = fd };
    if (length == 0) {
        try writeHeader(&writer);
    } else {
        try checkHeaderInput(input);
    }
    try writeRow(&writer, row);
}

pub const append_csv = appendCsv;

/// Read and parse a CSV file.  The caller owns the returned CsvData.
pub fn readCsv(allocator: std.mem.Allocator, path: []const u8) !CsvData {
    const input = try readCsvFile(allocator, path);
    defer allocator.free(input);
    return parse(allocator, input);
}

pub const read_csv = readCsv;

test "CSV round trip with quotes, commas, and embedded newline" {
    const allocator = std.testing.allocator;
    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeHeader(&writer);

    var row = Row.init();
    row.set(.tag, "before, \"quoted\"");
    row.set(.command, "printf 'a,b'\nprintf \"c\"");
    row.set(.exit_code, "0");
    try writeRow(&writer, &row);

    var data = try parse(allocator, writer.buffered());
    defer data.deinit();
    try std.testing.expectEqual(@as(usize, 1), data.rows.len);
    try std.testing.expectEqualStrings("before, \"quoted\"", data.rows[0].get(.tag));
    try std.testing.expectEqualStrings("printf 'a,b'\nprintf \"c\"", data.rows[0].get(.command));
}

test "path append checks header and reads rows" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/perfkit.csv", .{tmp.dir.handle});

    var row = Row.init();
    row.set(.tag, "path");
    row.set(.exit_code, "0");
    try appendCsv(path, &row);
    try checkCsvTarget(path);
    var data = try readCsv(allocator, path);
    defer data.deinit();
    try std.testing.expectEqual(@as(usize, 1), data.rows.len);
    try std.testing.expectEqualStrings("path", data.rows[0].get(.tag));
}

const TestAppendCase = struct {
    path: []const u8,
    row: *const Row,
    err: ?anyerror = null,
};

fn testAppendWorker(case: *TestAppendCase) void {
    appendCsv(case.path, case.row) catch |err| {
        case.err = err;
    };
}

test "concurrent CSV appends preserve one header and complete rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/shared.csv", .{tmp.dir.handle});
    var row = Row.init();
    row.set(.tag, "concurrent");
    row.set(.exit_code, "0");

    var cases: [8]TestAppendCase = undefined;
    var threads: [8]std.Thread = undefined;
    for (&cases, 0..) |*case, i| {
        case.* = .{ .path = path, .row = &row };
        threads[i] = try std.Thread.spawn(.{}, testAppendWorker, .{case});
    }
    for (&threads) |*thread| thread.join();
    for (&cases) |*case| {
        if (case.err) |err| return err;
    }

    const input = try readFileAlloc(std.testing.allocator, path);
    defer std.testing.allocator.free(input);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, input, "timestamp,tag,run_idx"));
    var data = try readCsv(std.testing.allocator, path);
    defer data.deinit();
    try std.testing.expectEqual(@as(usize, 8), data.rows.len);
}

test "bad header and malformed records are rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.HeaderMismatch, parse(allocator, "a,b\r\n"));
    try std.testing.expectError(error.MissingHeader, parse(allocator, ""));
    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeHeader(&writer);
    try writer.writeAll("\n\"");
    try std.testing.expectError(error.UnterminatedQuote, parse(allocator, writer.buffered()));
}

test "CSV row widths enforce current and legacy schemas" {
    const allocator = std.testing.allocator;
    {
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        var empty = Row.init();
        try writeRow(&writer, &empty);
        var data = try parse(allocator, writer.buffered());
        defer data.deinit();
        try std.testing.expectEqual(@as(usize, 1), data.rows.len);
    }
    {
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        try writeRecord(&writer, &.{"timestamp"});
        try std.testing.expectError(error.FieldCountMismatch, parse(allocator, writer.buffered()));
    }
    {
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        var extra: [field_count + 1][]const u8 = undefined;
        for (&extra) |*value| value.* = "";
        try writeRecord(&writer, &extra);
        try std.testing.expectError(error.FieldCountMismatch, parse(allocator, writer.buffered()));
    }
    {
        var data = try parse(allocator, "timestamp,tag\r\nonly-timestamp\r\n");
        defer data.deinit();
        try std.testing.expectEqual(@as(usize, 1), data.rows.len);
        try std.testing.expectEqualStrings("", data.rows[0].get(.tag));
    }
    try std.testing.expectError(
        error.FieldCountMismatch,
        parse(allocator, "timestamp,tag\r\na,b,extra\r\n"),
    );
}

test "CSV rejects invalid numeric fields" {
    const allocator = std.testing.allocator;
    {
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        var row = Row.init();
        row.set(.wall_s, "not-a-number");
        try writeRow(&writer, &row);
        try std.testing.expectError(error.InvalidNumber, parse(allocator, writer.buffered()));
    }
    {
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        var row = Row.init();
        row.set(.syscr, "nan");
        try writeRow(&writer, &row);
        try std.testing.expectError(error.InvalidNumber, parse(allocator, writer.buffered()));
    }
    {
        // exit_code retains its explicit unknown-status behavior.
        var storage: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeHeader(&writer);
        var row = Row.init();
        row.set(.exit_code, "zero");
        try writeRow(&writer, &row);
        var data = try parse(allocator, writer.buffered());
        defer data.deinit();
        try std.testing.expectEqual(ExitStatus.missing, data.rows[0].exitStatus());
    }
}

pub const Meta = struct {
    wall_ns: u64 = 0,
    exit_code: ?i32 = null,
    user_us: i64 = 0,
    system_us: i64 = 0,
    max_rss_kb: i64 = 0,
    rss_floor_kb: u64 = 0,
    vm_swap_kb: u64 = 0,
    cpus_allowed: []const u8 = "",
    major_faults: i64 = 0,
    minor_faults: i64 = 0,
    input_blocks: i64 = 0,
    output_blocks: i64 = 0,
    voluntary_context_switches: i64 = 0,
    involuntary_context_switches: i64 = 0,
    timed_out: bool = false,
    background_timeout: bool = false,
    peak_rss_file_kb: u64 = 0,
    peak_rss_anon_kb: u64 = 0,
    peak_vma_count: u64 = 0,
    initial_rss_kb: u64 = 0,
    initial_set: bool = false,
    initial_pss_kb: u64 = 0,
    initial_pss_set: bool = false,
    peak_pss_kb: u64 = 0,
    peak_private_dirty_kb: u64 = 0,
    blkio_delay_s: f64 = 0,
    sampled: bool = false,
    io_valid: bool = false,
    io: perfkit_io_metrics.Counters = .{},
    sched_running_ns: u64 = 0,
    sched_wait_ns: u64 = 0,
    sched_count: u64 = 0,
    has_schedstat: bool = false,
    thread_count: u32 = 0,
    thread_cpu_us: u64 = 0,
};

pub fn writeMeta(path: []const u8, value: Meta) !void {
    const text = try std.fmt.allocPrint(std.heap.c_allocator, "{f}", .{std.json.fmt(value, .{})});
    defer std.heap.c_allocator.free(text);
    try io.writeFileAlloc(path, text);
}

pub fn parseMeta(allocator: std.mem.Allocator, input: []const u8) !Meta {
    var result = Meta{};
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var pair = std.mem.splitScalar(u8, line, '=');
        const key = pair.next() orelse continue;
        const value = pair.next() orelse continue;
        if (std.mem.eql(u8, key, "wall_ns")) {
            result.wall_ns = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "exit_code")) {
            result.exit_code = try std.fmt.parseInt(i32, value, 10);
        } else if (std.mem.eql(u8, key, "user_us")) {
            result.user_us = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "system_us")) {
            result.system_us = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "max_rss_kb")) {
            result.max_rss_kb = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "major_faults")) {
            result.major_faults = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "minor_faults")) {
            result.minor_faults = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "input_blocks")) {
            result.input_blocks = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "output_blocks")) {
            result.output_blocks = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "voluntary_context_switches")) {
            result.voluntary_context_switches = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "involuntary_context_switches")) {
            result.involuntary_context_switches = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, key, "peak_rss_file_kb")) {
            result.peak_rss_file_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "peak_rss_anon_kb")) {
            result.peak_rss_anon_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "peak_vma_count")) {
            result.peak_vma_count = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "initial_rss_kb")) {
            result.initial_rss_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "initial_set")) {
            result.initial_set = !std.mem.eql(u8, value, "0");
        } else if (std.mem.eql(u8, key, "initial_pss_kb")) {
            result.initial_pss_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "initial_pss_set")) {
            result.initial_pss_set = !std.mem.eql(u8, value, "0");
        } else if (std.mem.eql(u8, key, "peak_pss_kb")) {
            result.peak_pss_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "peak_private_dirty_kb")) {
            result.peak_private_dirty_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "blkio_delay_s")) {
            result.blkio_delay_s = try std.fmt.parseFloat(f64, value);
        } else if (std.mem.eql(u8, key, "sampled")) {
            result.sampled = !std.mem.eql(u8, value, "0");
        } else if (std.mem.eql(u8, key, "io_valid")) {
            result.io_valid = !std.mem.eql(u8, value, "0");
        } else if (std.mem.eql(u8, key, "rchar")) {
            result.io.rchar = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "wchar")) {
            result.io.wchar = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "syscr")) {
            result.io.syscr = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "syscw")) {
            result.io.syscw = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "read_bytes")) {
            result.io.read_bytes = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "write_bytes")) {
            result.io.write_bytes = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "cancelled_write_bytes")) {
            result.io.cancelled_write_bytes = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "rss_floor_kb")) {
            result.rss_floor_kb = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "cpus_allowed")) {
            result.cpus_allowed = try allocator.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "timed_out")) {
            result.timed_out = !std.mem.eql(u8, value, "0");
        } else if (std.mem.eql(u8, key, "background_timeout")) {
            result.background_timeout = !std.mem.eql(u8, value, "0");
        }
    }
    return result;
}

pub fn readMeta(allocator: std.mem.Allocator, path: []const u8) !Meta {
    const input = try io.readFileAlloc(allocator, path);
    defer allocator.free(input);
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    var result: Meta = undefined;
    // JSON and the older key=value format are different on-disk formats. Do
    // not turn a malformed JSON document (or an allocation failure while
    // parsing one) into a plausible-looking default metadata value.
    if (trimmed.len != 0 and trimmed[0] == '{') {
        result = try std.json.parseFromSliceLeaky(Meta, allocator, input, .{ .allocate = .alloc_always });
    } else if (trimmed.len != 0 and std.mem.indexOfScalar(u8, trimmed, '=') == null) {
        // A non-empty document without key=value syntax is JSON input, even if
        // it is malformed; trying to parse it as legacy would silently return
        // defaults. Keep empty input compatible with the legacy reader.
        result = try std.json.parseFromSliceLeaky(Meta, allocator, input, .{ .allocate = .alloc_always });
    } else {
        result = try parseMeta(allocator, input);
    }
    if (result.exit_code == null) return error.MissingField;
    return result;
}

test "metadata round trip parser" {
    const value = try parseMeta(std.testing.allocator, "wall_ns=42\nexit_code=124\nuser_us=10\nsystem_us=20\ntimed_out=1\nbackground_timeout=0\nio_valid=1\ninitial_rss_kb=100\ninitial_set=1\ninitial_pss_kb=80\ninitial_pss_set=1\npeak_pss_kb=120\npeak_private_dirty_kb=60\n");
    try std.testing.expectEqual(@as(u64, 42), value.wall_ns);
    try std.testing.expectEqual(@as(?i32, 124), value.exit_code);
    try std.testing.expect(value.timed_out);
    try std.testing.expect(!value.background_timeout);
    try std.testing.expect(value.io_valid);
    try std.testing.expectEqual(@as(u64, 100), value.initial_rss_kb);
    try std.testing.expect(value.initial_set);
    try std.testing.expectEqual(@as(u64, 80), value.initial_pss_kb);
    try std.testing.expect(value.initial_pss_set);
    try std.testing.expectEqual(@as(u64, 120), value.peak_pss_kb);
    try std.testing.expectEqual(@as(u64, 60), value.peak_private_dirty_kb);
}

test "metadata JSON round trip and malformed JSON errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/meta.json", .{tmp.dir.handle});
    try writeMeta(path, .{
        .exit_code = 0,
        .initial_rss_kb = 101,
        .initial_set = true,
        .initial_pss_kb = 81,
        .initial_pss_set = true,
        .peak_pss_kb = 121,
        .peak_private_dirty_kb = 61,
        .io_valid = true,
    });
    const value = try readMeta(std.heap.page_allocator, path);
    try std.testing.expectEqual(@as(u64, 101), value.initial_rss_kb);
    try std.testing.expect(value.initial_set);
    try std.testing.expectEqual(@as(u64, 81), value.initial_pss_kb);
    try std.testing.expect(value.initial_pss_set);
    try std.testing.expectEqual(@as(u64, 121), value.peak_pss_kb);
    try std.testing.expectEqual(@as(u64, 61), value.peak_private_dirty_kb);
    try std.testing.expect(value.io_valid);

    const malformed_path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/bad.json", .{tmp.dir.handle});
    try writeFileAlloc(malformed_path, "{not json");
    try std.testing.expectError(error.SyntaxError, readMeta(std.heap.page_allocator, malformed_path));

    const missing_exit_path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/missing-exit.json", .{tmp.dir.handle});
    try writeFileAlloc(missing_exit_path, "{\"wall_ns\":1}");
    try std.testing.expectError(error.MissingField, readMeta(std.heap.page_allocator, missing_exit_path));
}

pub fn writeAll(fd: c_int, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = std.posix.system.write(fd, bytes.ptr + offset, bytes.len - offset);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                offset += n;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    printTo(1, fmt, args);
}

pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    printTo(2, fmt, args);
}

fn printTo(fd: c_int, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(std.heap.c_allocator, fmt, args) catch return;
    defer std.heap.c_allocator.free(text);
    writeAll(fd, text) catch return;
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .RDONLY },
        0,
    );
    defer closeFd(fd);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buffer: [8192]u8 = undefined;
    while (true) {
        // std.posix.read retries EINTR and preserves the actual read error.
        const n = try std.posix.read(fd, &buffer);
        if (n == 0) break;
        try result.appendSlice(allocator, buffer[0..n]);
    }
    return try result.toOwnedSlice(allocator);
}

pub fn writeFileAlloc(path: []const u8, bytes: []const u8) !void {
    const fd = try std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        0o666,
    );
    defer closeFd(fd);
    try writeAll(fd, bytes);
}

test "format and write helpers compile" {
    _ = print;
    _ = eprint;
}

test "file helpers round trip and propagate errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/io.txt", .{tmp.dir.handle});
    try writeFileAlloc(path, "hello\n");
    const data = try readFileAlloc(std.testing.allocator, path);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("hello\n", data);

    const missing = try std.fmt.bufPrint(&path_buffer, "/proc/self/fd/{d}/missing", .{tmp.dir.handle});
    try std.testing.expectError(error.FileNotFound, readFileAlloc(std.testing.allocator, missing));
    if (writeAll(-1, "x")) |_| {
        return error.ExpectedWriteFailure;
    } else |_| {}
}

pub const Counters = struct {
    rchar: u64 = 0,
    wchar: u64 = 0,
    syscr: u64 = 0,
    syscw: u64 = 0,
    read_bytes: u64 = 0,
    write_bytes: u64 = 0,
    cancelled_write_bytes: u64 = 0,

    pub fn delta(after: Counters, before: Counters) Counters {
        return .{
            .rchar = after.rchar -| before.rchar,
            .wchar = after.wchar -| before.wchar,
            .syscr = after.syscr -| before.syscr,
            .syscw = after.syscw -| before.syscw,
            .read_bytes = after.read_bytes -| before.read_bytes,
            .write_bytes = after.write_bytes -| before.write_bytes,
            .cancelled_write_bytes = after.cancelled_write_bytes -| before.cancelled_write_bytes,
        };
    }

    pub fn sub(input: Counters, overhead: Counters) Counters {
        return .{
            .rchar = input.rchar -| overhead.rchar,
            .wchar = input.wchar -| overhead.wchar,
            .syscr = input.syscr -| overhead.syscr,
            .syscw = input.syscw -| overhead.syscw,
            .read_bytes = input.read_bytes -| overhead.read_bytes,
            .write_bytes = input.write_bytes -| overhead.write_bytes,
            .cancelled_write_bytes = input.cancelled_write_bytes -| overhead.cancelled_write_bytes,
        };
    }

    pub fn add(left: Counters, right: Counters) Counters {
        return .{
            .rchar = left.rchar + right.rchar,
            .wchar = left.wchar + right.wchar,
            .syscr = left.syscr + right.syscr,
            .syscw = left.syscw + right.syscw,
            .read_bytes = left.read_bytes + right.read_bytes,
            .write_bytes = left.write_bytes + right.write_bytes,
            .cancelled_write_bytes = left.cancelled_write_bytes + right.cancelled_write_bytes,
        };
    }
};

fn counterValue(data: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        const text = fields.next() orelse continue;
        return std.fmt.parseInt(u64, text, 10) catch null;
    }
    return null;
}

pub fn parseCounters(data: []const u8) Counters {
    return .{
        .rchar = counterValue(data, "rchar:") orelse 0,
        .wchar = counterValue(data, "wchar:") orelse 0,
        .syscr = counterValue(data, "syscr:") orelse 0,
        .syscw = counterValue(data, "syscw:") orelse 0,
        .read_bytes = counterValue(data, "read_bytes:") orelse 0,
        .write_bytes = counterValue(data, "write_bytes:") orelse 0,
        .cancelled_write_bytes = counterValue(data, "cancelled_write_bytes:") orelse 0,
    };
}

pub fn readPid(allocator: std.mem.Allocator, pid: i32) !Counters {
    const path = try std.fmt.allocPrint(allocator, "/proc/{d}/io", .{pid});
    defer allocator.free(path);
    const data = try io.readFileAlloc(allocator, path);
    defer allocator.free(data);
    return parseCounters(data);
}

test "IO counter parsing and delta" {
    const before = parseCounters("rchar: 100\nwchar: 50\nsyscr: 2\nsyscw: 1\nread_bytes: 10\nwrite_bytes: 20\ncancelled_write_bytes: 3\n");
    const after = parseCounters("rchar: 150\nwchar: 80\nsyscr: 4\nsyscw: 3\nread_bytes: 15\nwrite_bytes: 25\ncancelled_write_bytes: 5\n");
    const delta = Counters.delta(after, before);
    try std.testing.expectEqual(@as(u64, 50), delta.rchar);
    try std.testing.expectEqual(@as(u64, 30), delta.wchar);
    try std.testing.expectEqual(@as(u64, 2), delta.syscr);
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern fn time(timer: ?*i64) i64;
extern fn localtime_r(timer: *const i64, result: *Tm) ?*Tm;
extern fn strftime(buffer: [*]u8, max: usize, format: [*:0]const u8, tm: *const Tm) usize;
extern fn getcwd(buffer: [*]u8, size: usize) ?[*:0]u8;

pub const Environment = struct {
    timestamp: []const u8,
    host: []const u8,
    cpu_model: []const u8,
    cpus_allowed: []const u8,
    cwd: []const u8,
    load: []const u8,

    pub fn deinit(self: *Environment, allocator: std.mem.Allocator) void {
        allocator.free(self.timestamp);
        allocator.free(self.host);
        allocator.free(self.cpu_model);
        allocator.free(self.cpus_allowed);
        allocator.free(self.cwd);
        allocator.free(self.load);
        self.* = undefined;
    }
};

fn timestamp(allocator: std.mem.Allocator) ![]const u8 {
    var now = time(null);
    var tm: Tm = std.mem.zeroes(Tm);
    if (localtime_r(&now, &tm) != null) {
        var buffer: [64]u8 = undefined;
        const length = strftime(&buffer, buffer.len, "%Y-%m-%d %H:%M:%S", &tm);
        if (length != 0) return allocator.dupe(u8, buffer[0..length]);
    }
    return std.fmt.allocPrint(allocator, "{d}", .{now});
}

fn trimmedFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const data = try io.readFileAlloc(allocator, path);
    defer allocator.free(data);
    return allocator.dupe(u8, std.mem.trim(u8, data, " \t\r\n"));
}

fn cpuModel(allocator: std.mem.Allocator) ![]const u8 {
    const data = try io.readFileAlloc(allocator, "/proc/cpuinfo");
    defer allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "model name")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        return allocator.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " \t\r"));
    }
    return allocator.dupe(u8, "unknown");
}

pub fn cpusAllowed(allocator: std.mem.Allocator) ![]const u8 {
    const data = try io.readFileAlloc(allocator, "/proc/self/status");
    defer allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Cpus_allowed_list:")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':').?;
        return allocator.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " \t\r"));
    }
    return allocator.dupe(u8, "");
}

fn currentDirectory(allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    if (getcwd(&buffer, buffer.len) == null) return allocator.dupe(u8, ".");
    return allocator.dupe(u8, std.mem.sliceTo(&buffer, 0));
}

pub fn loadAverage(allocator: std.mem.Allocator) ![]const u8 {
    const data = try io.readFileAlloc(allocator, "/proc/loadavg");
    defer allocator.free(data);
    var fields = std.mem.tokenizeAny(u8, data, " \t\r\n");
    const one = fields.next() orelse return allocator.dupe(u8, "");
    const two = fields.next() orelse return allocator.dupe(u8, one);
    const three = fields.next() orelse return allocator.dupe(u8, one);
    return std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ one, two, three });
}

pub fn collect(allocator: std.mem.Allocator) !Environment {
    return .{
        .timestamp = try timestamp(allocator),
        .host = try trimmedFile(allocator, "/proc/sys/kernel/hostname"),
        .cpu_model = try cpuModel(allocator),
        .cpus_allowed = try cpusAllowed(allocator),
        .cwd = try currentDirectory(allocator),
        .load = try loadAverage(allocator),
    };
}

test "environment collection reads Linux procfs" {
    var value = try collect(std.testing.allocator);
    defer value.deinit(std.testing.allocator);
    try std.testing.expect(value.timestamp.len != 0);
    try std.testing.expect(value.host.len != 0);
    try std.testing.expect(value.cpu_model.len != 0);
    try std.testing.expect(value.cwd.len != 0);
}

const std = @import("std");
const perfkit_runner = @import("perfkit_process.zig");
const perfkit_output = @import("perfkit_data.zig");
const perfkit_cli = @import("perfkit_data.zig");
const perfkit_report = @import("perfkit_analysis.zig");
const perfkit_meta = @import("perfkit_data.zig");

fn optionTakesValue(arg: []const u8) bool {
    const options = [_][]const u8{
        "-t",     "--tag",       "-n",           "--repeat",    "--warmup",          "--timeout",     "-o",         "--csv",
        "--pin",  "--sample-ms", "--work-units", "--work-unit", "--a",               "--b",           "--tag-a",    "--tag-b",
        "--base", "--target",    "--format",     "--meta-file", "--target-pid-file", "--perf-events", "--perf-log", "--timeout-ms",
    };
    for (options) |option| {
        if (std.mem.eql(u8, arg, option)) return true;
    }
    return false;
}

fn helpRequested(args: []const []const u8) bool {
    var skip_value = false;
    for (args) |arg| {
        if (skip_value) {
            skip_value = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return true;
        if (optionTakesValue(arg)) skip_value = true;
    }
    return false;
}

fn knownSubcommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "run") or
        std.mem.eql(u8, command, "compare") or
        std.mem.eql(u8, command, "analyze") or
        std.mem.eql(u8, command, "_exec");
}

pub fn main(init: std.process.Init) !void {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args = try init.arena.allocator().alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, i| args[i] = arg;
    perfkit_runner.installSignalHandlers();

    if (args.len < 2) {
        printHelp();
        std.process.exit(1);
    }
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "help")) {
        printHelp();
        return;
    }

    if (knownSubcommand(args[1]) and helpRequested(args[2..])) {
        printSubcommandHelp(args[1]);
        return;
    }

    if (std.mem.eql(u8, args[1], "run")) {
        const options = try perfkit_runner.prepareOptions(init.arena.allocator(), try perfkit_cli.parseRun(args[2..]));
        const code = try perfkit_runner.runCollect(init.arena.allocator(), options);
        if (code != 0) {
            if (perfkit_runner.stop_signal != 0) perfkit_runner.reRaiseStopSignal();
            std.process.exit(@intCast(code));
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "analyze")) {
        const options = try perfkit_cli.parseAnalyze(args[2..]);
        try perfkit_report.analyze(init.arena.allocator(), options);
        return;
    }
    if (std.mem.eql(u8, args[1], "compare")) {
        const options = try perfkit_runner.prepareOptions(init.arena.allocator(), try perfkit_cli.parseCompare(args[2..]));
        const code = try perfkit_runner.runCompare(init.arena.allocator(), options);
        if (code != 0) {
            if (perfkit_runner.stop_signal != 0) perfkit_runner.reRaiseStopSignal();
            std.process.exit(@intCast(code));
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "_exec")) {
        const options = try perfkit_cli.parseExec(args[2..]);
        var result = try perfkit_runner.executeIsolated(init.arena.allocator(), options.command, .{
            .timeout_ms = options.timeout_ms,
            .quiet = options.quiet_cmd,
            .target_pid_file = options.target_pid_file,
            .sample_ms = options.sample_ms,
            .perf_events = options.perf_events,
            .perf_log = if (options.perf_log.len == 0) null else options.perf_log,
        });
        defer result.sample.deinit(init.arena.allocator());
        try perfkit_meta.writeMeta(options.meta_file, .{
            .wall_ns = result.wall_ns,
            .exit_code = result.exit_code,
            .user_us = result.usage.user_us,
            .system_us = result.usage.system_us,
            .max_rss_kb = result.usage.max_rss_kb,
            .rss_floor_kb = result.rss_floor_kb,
            .vm_swap_kb = result.vm_swap_kb,
            .cpus_allowed = result.cpus_allowed,
            .major_faults = result.usage.major_faults,
            .minor_faults = result.usage.minor_faults,
            .input_blocks = result.usage.input_blocks,
            .output_blocks = result.usage.output_blocks,
            .voluntary_context_switches = result.usage.voluntary_context_switches,
            .involuntary_context_switches = result.usage.involuntary_context_switches,
            .timed_out = result.timed_out,
            .background_timeout = result.background_timeout,
            .peak_rss_file_kb = result.sample.peak_rss_file_kb,
            .peak_rss_anon_kb = result.sample.peak_rss_anon_kb,
            .peak_vma_count = result.sample.peak_vma_count,
            .peak_pss_kb = result.sample.peak_pss_kb,
            .peak_private_dirty_kb = result.sample.peak_private_dirty_kb,
            .blkio_delay_s = result.sample.blkio_delay_s,
            .sampled = result.sample.sampled,
            .initial_rss_kb = result.sample.initial_rss_kb,
            .initial_set = result.sample.initial_set,
            .initial_pss_kb = result.sample.initial_pss_kb,
            .initial_pss_set = result.sample.initial_pss_set,
            .io = result.io,
            .io_valid = result.io_valid,
            .sched_running_ns = if (result.schedstat) |ss| ss.running_ns else 0,
            .sched_wait_ns = if (result.schedstat) |ss| ss.runqueue_wait_ns else 0,
            .sched_count = if (result.schedstat) |ss| ss.sched_count else 0,
            .has_schedstat = result.schedstat != null,
            .thread_count = result.thread_count orelse 0,
            .thread_cpu_us = result.thread_cpu_us orelse 0,
        });
        if (result.exit_code != 0) std.process.exit(@intCast(result.exit_code));
        return;
    }
    perfkit_output.eprint("perfkit: unknown command {s}\n", .{args[1]});
    std.process.exit(1);
}

fn printSubcommandHelp(command: []const u8) void {
    if (std.mem.eql(u8, command, "run")) {
        std.debug.print(
            \\Usage: perfkit run [options] -- <command>
            \\  -t, --tag NAME       CSV group tag (default: run)
            \\  -n, --repeat N       rounds to run (default: 1)
            \\  --warmup N           warmup rounds (not written to CSV)
            \\  --timeout SECONDS    per-round timeout; exit code 124 on expiry
            \\  --drop-caches        clear page cache before rounds (requires root)
            \\  -v, --verbose        print the complete per-round report
            \\  -o, --csv FILE       append metrics to a compatible CSV
            \\  --pin CPUS           pin to taskset CPUs
            \\  --sample-ms MS       procfs sampling interval; 0 disables
            \\  --work-units N       number of work units for efficiency metrics
            \\  --work-unit NAME     unit name (e.g., records, requests)
            \\  --strace-io          collect strace syscall diagnostics
            \\  --strace-detail      per-call latency stats (strace -T, higher overhead)
            \\  --no-perf            disable perf hardware counters
            \\  --quiet-cmd          discard target stdout/stderr
            \\
        , .{});
    } else if (std.mem.eql(u8, command, "compare")) {
        std.debug.print(
            \\Usage: perfkit compare --a '<command>' --b '<command>' [options]
            \\  -n, --repeat N       rounds per command (default: 5)
            \\  --warmup N           warmup rounds for both commands
            \\  --timeout SECONDS    per-round timeout for both commands
            \\  --pin CPUS           pin executor and target to taskset CPUs
            \\  --sample-ms MS       procfs sampling interval; 0 disables
            \\  --work-units N       number of work units for efficiency metrics
            \\  --work-unit NAME     unit name (e.g., records, requests)
            \\  --no-perf            disable perf hardware counters
            \\  --quiet-cmd          discard target stdout/stderr
            \\  -v, --verbose        print the complete per-round report
            \\  --shell              run commands through bash -c
            \\  --tag-a NAME         baseline tag (default: A)
            \\  --tag-b NAME         comparison tag (default: B)
            \\  -o, --csv FILE       append metrics to a compatible CSV
            \\
        , .{});
    } else if (std.mem.eql(u8, command, "analyze")) {
        std.debug.print(
            \\Usage: perfkit analyze <csv-file> [options]
            \\  --base TAG           baseline group
            \\  --target TAG         comparison group
            \\  --format table|md    terminal table or Markdown
            \\  --include-strace     include strace diagnostic rows
            \\  --include-failed     include failed rounds
            \\  --all                include metrics that are zero in every round
            \\
        , .{});
    } else if (std.mem.eql(u8, command, "_exec")) {
        std.debug.print(
            \\Usage: perfkit _exec --meta-file FILE [options] [--] <command>
            \\  --target-pid-file FILE  write target identity JSON
            \\  --perf-events LIST      comma-separated perf events
            \\  --perf-log FILE         perf output path
            \\  --timeout-ms MS         internal timeout in milliseconds
            \\  --sample-ms MS          procfs sampling interval
            \\  --quiet-cmd             discard target output
            \\
        , .{});
    } else {
        printHelp();
    }
}

fn printHelp() void {
    std.debug.print(
        \\perfkit - Linux performance collector (Zig + static musl)
        \\
        \\Usage:
        \\  perfkit run [options] -- <command>
        \\  perfkit compare --a <command> --b <command> [options]
        \\  perfkit analyze <csv-file> [options]
        \\
    , .{});
}

test "help preprocessing ignores option values" {
    const option_value = [_][]const u8{ "--tag", "--help", "--", "/bin/true" };
    try std.testing.expect(!helpRequested(&option_value));
    const equals_value = [_][]const u8{ "--tag=--help", "--", "/bin/true" };
    try std.testing.expect(!helpRequested(&equals_value));
    const direct = [_][]const u8{"--help"};
    try std.testing.expect(helpRequested(&direct));
    try std.testing.expect(knownSubcommand("run"));
    try std.testing.expect(!knownSubcommand("unknown"));
}

test "help smoke" {
    printHelp();
}

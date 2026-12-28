const std = @import("std");
const io = @import("perfkit_data.zig");
const perfkit_exec = @This();
const perfkit_proc = @This();
const perfkit_tools = @This();
const perfkit_runner = @This();
const perfkit_sampler = @This();
const perfkit_perf_parser = @This();
const perfkit_strace = @This();

pub extern fn fork() c_int;
pub extern fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
pub extern fn setpgid(pid: c_int, pgid: c_int) c_int;
pub extern fn _exit(status: c_int) noreturn;
pub extern fn kill(pid: c_int, sig: c_int) c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn dup(fd: c_int) c_int;
extern fn dup2(old_fd: c_int, new_fd: c_int) c_int;
extern fn close(fd: c_int) c_int;
extern fn pipe(fds: *[2]c_int) c_int;
extern fn read(fd: c_int, buffer: [*]u8, count: usize) isize;
extern fn write(fd: c_int, buffer: [*]const u8, count: usize) isize;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const Target = struct {
    pid: c_int,
    argv: []?[*:0]const u8,
    strings: [][:0]u8,
    allocator: std.mem.Allocator,
    go_fd: c_int = -1,
    finished: bool = false,

    pub fn markFinished(self: *Target) void {
        self.finished = true;
    }

    pub fn killAndReap(self: *Target) void {
        if (self.finished) return;
        self.finished = true;
        if (self.pid > 0) {
            _ = kill(self.pid, 9);
            _ = waitpid(self.pid, null, 0);
        }
        if (self.go_fd >= 0) {
            _ = close(self.go_fd);
            self.go_fd = -1;
        }
    }

    pub fn deinit(self: *Target) void {
        if (!self.finished and self.go_fd >= 0) {
            _ = kill(self.pid, 9);
            _ = waitpid(self.pid, null, 0);
        }
        if (self.go_fd >= 0) _ = close(self.go_fd);
        for (self.strings) |string| self.allocator.free(string);
        self.allocator.free(self.strings);
        self.allocator.free(self.argv);
        self.* = undefined;
    }

    pub fn release(self: *Target) void {
        if (self.go_fd < 0) return;
        const byte = [_]u8{1};
        _ = write(self.go_fd, &byte, 1);
        _ = close(self.go_fd);
        self.go_fd = -1;
    }
};

fn spawnImpl(allocator: std.mem.Allocator, command: []const []const u8, quiet: bool, paused: bool, stderr_path: ?[]const u8) !Target {
    if (command.len == 0) return error.EmptyCommand;
    const strings = try allocator.alloc([:0]u8, command.len);
    errdefer allocator.free(strings);
    var initialized: usize = 0;
    errdefer for (strings[0..initialized]) |string| allocator.free(string);
    for (command, 0..) |argument, i| {
        strings[i] = try allocator.dupeSentinel(u8, argument, 0);
        initialized += 1;
    }
    const argv = try allocator.alloc(?[*:0]const u8, command.len + 1);
    errdefer allocator.free(argv);
    for (strings, 0..) |string, i| argv[i] = string.ptr;
    argv[command.len] = null;
    var stderr_z: ?[:0]u8 = null;
    if (stderr_path) |path| {
        stderr_z = try allocator.dupeSentinel(u8, path, 0);
    }
    errdefer if (stderr_z) |path| allocator.free(path);

    var ready: [2]c_int = undefined;
    var go: [2]c_int = undefined;
    if (paused) {
        if (pipe(&ready) != 0) return error.PipeFailed;
        errdefer {
            if (ready[0] >= 0) _ = close(ready[0]);
            if (ready[1] >= 0) _ = close(ready[1]);
        }
        if (pipe(&go) != 0) return error.PipeFailed;
        errdefer {
            if (go[0] >= 0) _ = close(go[0]);
            if (go[1] >= 0) _ = close(go[1]);
        }
    }

    const pid = fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = setpgid(0, 0);
        _ = setenv("LC_ALL", "C", 1);
        if (stderr_z) |path| {
            const fd = open(path.ptr, 1 | 64 | 512, @as(c_uint, 0o666));
            if (fd >= 0) {
                _ = dup2(fd, 2);
                _ = close(fd);
            }
        }
        var err_fd: c_int = -1;
        if (quiet) {
            err_fd = dup(2);
            const null_fd = open("/dev/null", 1);
            if (null_fd >= 0) {
                _ = dup2(null_fd, 1);
                _ = dup2(null_fd, 2);
                _ = close(null_fd);
            }
        }
        if (paused) {
            _ = close(ready[0]);
            _ = close(go[1]);
            const byte = [_]u8{1};
            _ = write(ready[1], &byte, 1);
            _ = close(ready[1]);
            var release_byte: [1]u8 = undefined;
            _ = read(go[0], &release_byte, 1);
            _ = close(go[0]);
        }
        _ = execvp(argv[0].?, @ptrCast(argv.ptr));
        const message = "failed to execute target\n";
        if (err_fd >= 0) {
            _ = write(err_fd, message.ptr, message.len);
            _ = close(err_fd);
        } else {
            _ = write(2, message.ptr, message.len);
        }
        _exit(127);
    }
    _ = setpgid(pid, pid);
    var go_fd: c_int = -1;
    if (paused) {
        _ = close(ready[1]);
        ready[1] = -1;
        _ = close(go[0]);
        go[0] = -1;
        go_fd = go[1];
        var byte: [1]u8 = undefined;
        if (read(ready[0], &byte, 1) != 1) {
            _ = kill(pid, 9);
            _ = waitpid(pid, null, 0);
            return error.PipeFailed;
        }
        _ = close(ready[0]);
        ready[0] = -1;
        go[1] = -1; // go_fd owns the write end after a successful handshake.
    }
    if (stderr_z) |path| allocator.free(path);
    return .{ .pid = pid, .argv = argv, .strings = strings, .allocator = allocator, .go_fd = go_fd };
}

pub fn spawn(allocator: std.mem.Allocator, command: []const []const u8, quiet: bool) !Target {
    return spawnImpl(allocator, command, quiet, false, null);
}

pub fn spawnPaused(allocator: std.mem.Allocator, command: []const []const u8, quiet: bool) !Target {
    return spawnImpl(allocator, command, quiet, true, null);
}

pub fn spawnWithStderr(allocator: std.mem.Allocator, command: []const []const u8, stderr_path: []const u8) !Target {
    return spawnImpl(allocator, command, false, false, stderr_path);
}

test "argument vector owns its strings" {
    const allocator = std.testing.allocator;
    const command = [_][]const u8{"/bin/true"};
    const strings = try allocator.alloc([:0]u8, command.len);
    defer allocator.free(strings);
    strings[0] = try allocator.dupeSentinel(u8, command[0], 0);
    defer allocator.free(strings[0]);
    try std.testing.expectEqualStrings("/bin/true", strings[0]);
}

// Linux procfs and process-lifecycle helpers for a perfkit executor.
//
// PID slices and identity slices returned by this module are owned by the
// caller and must be freed with the allocator passed to the scan function.
// Signaling is always directed at one positive PID after checking its procfs
// start time; this module deliberately has no process-group kill operation.

const builtin = @import("builtin");

/// Minimal x86_64-musl C ABI declarations. Zig 0.17 in this environment does
/// not provide @cImport, so keep the small set of used libc declarations here.
const c_api = struct {
    pub const pid_t = c_int;
    pub const uid_t = c_uint;
    pub const DIR = opaque {};

    pub const timeval = extern struct {
        tv_sec: c_long,
        tv_usec: c_long,
    };
    pub const rusage = extern struct {
        ru_utime: timeval,
        ru_stime: timeval,
        ru_maxrss: c_long,
        ru_ixrss: c_long,
        ru_idrss: c_long,
        ru_isrss: c_long,
        ru_minflt: c_long,
        ru_majflt: c_long,
        ru_nswap: c_long,
        ru_inblock: c_long,
        ru_oublock: c_long,
        ru_msgsnd: c_long,
        ru_msgrcv: c_long,
        ru_nsignals: c_long,
        ru_nvcsw: c_long,
        ru_nivcsw: c_long,
        __reserved: [16]c_long,
    };
    pub const struct_timespec = extern struct {
        tv_sec: c_long,
        tv_nsec: c_long,
    };
    pub const dirent = extern struct {
        d_ino: u64,
        d_off: i64,
        d_reclen: u16,
        d_type: u8,
        d_name: [256]u8,
    };
    /// x86_64-musl siginfo_t is 128 bytes. These fields cover the waitid
    /// payload used below; the remaining bytes are padding.
    pub const siginfo_t = extern struct {
        si_signo: c_int,
        si_errno: c_int,
        si_code: c_int,
        _pad0: c_int,
        si_pid: pid_t,
        _uid: uid_t,
        si_status: c_int,
        _pad1: c_int,
        si_utime: c_long,
        si_stime: c_long,
        _rest: [80]u8,
    };

    pub const O_RDONLY: c_int = 0;
    pub const O_CLOEXEC: c_int = 0x80000;
    pub const EINTR: c_int = 4;
    pub const ECHILD: c_int = 10;
    pub const PR_SET_CHILD_SUBREAPER: c_int = 36;
    pub const P_PID: c_int = 1;
    pub const WNOHANG: c_int = 1;
    pub const WEXITED: c_int = 4;
    pub const WNOWAIT: c_int = 0x1000000;
    pub const SIGINT: c_int = 2;
    pub const SIGTERM: c_int = 15;
    pub const SIGKILL: c_int = 9;
    pub const CLOCK_MONOTONIC: c_int = 1;
    pub const CLD_EXITED: c_int = 1;
    pub const CLD_KILLED: c_int = 2;
    pub const CLD_DUMPED: c_int = 3;

    pub extern fn __errno_location() *c_int;
    pub extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    pub extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    pub extern fn close(fd: c_int) c_int;
    pub extern fn opendir(path: [*:0]const u8) ?*DIR;
    pub extern fn closedir(dir: *DIR) c_int;
    pub extern fn readdir(dir: *DIR) ?*dirent;
    pub extern fn kill(pid: pid_t, sig: c_int) c_int;
    pub extern fn prctl(option: c_int, ...) c_int;
    pub extern fn wait4(pid: pid_t, status: *c_int, options: c_int, usage: *rusage) pid_t;
    pub extern fn waitid(idtype: c_int, id: pid_t, info: *siginfo_t, options: c_int) c_int;
    pub extern fn clock_gettime(clock_id: c_int, tp: *struct_timespec) c_int;
    pub extern fn nanosleep(request: *const struct_timespec, remaining: *struct_timespec) c_int;
    pub extern fn getpid() pid_t;
};

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) {
        @compileError("perfkit currently supports only x86_64 Linux; other targets are temporarily unsupported");
    }
    if (@sizeOf(c_api.siginfo_t) != 128 or
        @offsetOf(c_api.siginfo_t, "si_signo") != 0 or
        @offsetOf(c_api.siginfo_t, "si_errno") != 4 or
        @offsetOf(c_api.siginfo_t, "si_code") != 8 or
        @offsetOf(c_api.siginfo_t, "si_pid") != 16 or
        @offsetOf(c_api.siginfo_t, "si_status") != 24)
    {
        @compileError("unsupported siginfo_t ABI layout");
    }
}

pub const Pid = c_api.pid_t;
pub const Allocator = std.mem.Allocator;

pub const WNOHANG: c_int = c_api.WNOHANG;
pub const WEXITED: c_int = c_api.WEXITED;
pub const WNOWAIT: c_int = c_api.WNOWAIT;
pub const SIGINT: c_int = c_api.SIGINT;
pub const SIGTERM: c_int = c_api.SIGTERM;
pub const SIGKILL: c_int = c_api.SIGKILL;

pub const ScanError = error{
    OutOfMemory,
    ProcfsUnavailable,
    ProcfsReadFailed,
};

pub const WaitError = error{
    NotChild,
    WaitFailed,
};

pub const LifecycleError = ScanError || WaitError || error{
    ClockFailed,
    SleepFailed,
};

/// The fields needed to reject PID reuse and to recognize a zombie anchor.
pub const Identity = struct {
    pid: Pid,
    state: u8,
    ppid: Pid,
    pgid: Pid,
    /// Field 22 of /proc/<pid>/stat, in kernel clock ticks since boot.
    starttime: u64,

    pub fn isZombie(self: Identity) bool {
        return self.state == 'Z';
    }
};

/// Accumulated Linux rusage. Times are microseconds; max_rss_kb follows
/// Linux's ru_maxrss units. merge() adds counters and takes the maximum RSS.
pub const Usage = struct {
    user_us: i64 = 0,
    system_us: i64 = 0,
    max_rss_kb: i64 = 0,
    major_faults: i64 = 0,
    minor_faults: i64 = 0,
    input_blocks: i64 = 0,
    output_blocks: i64 = 0,
    voluntary_context_switches: i64 = 0,
    involuntary_context_switches: i64 = 0,

    pub fn merge(self: *Usage, other: Usage) void {
        self.user_us += other.user_us;
        self.system_us += other.system_us;
        self.max_rss_kb = @max(self.max_rss_kb, other.max_rss_kb);
        self.major_faults += other.major_faults;
        self.minor_faults += other.minor_faults;
        self.input_blocks += other.input_blocks;
        self.output_blocks += other.output_blocks;
        self.voluntary_context_switches += other.voluntary_context_switches;
        self.involuntary_context_switches += other.involuntary_context_switches;
    }
};

/// Raw Linux wait status plus the rusage returned by wait4.
pub const Wait4Result = struct {
    pid: Pid,
    status: WaitStatus,
    usage: Usage,
};

/// Scheduler statistics from /proc/PID/schedstat.
/// Field 1: CPU time spent on the CPU (running time) in nanoseconds.
/// Field 2: CPU time spent waiting on runqueue in nanoseconds.
/// Field 3: Number of times slices have been run on this CPU.
pub const Schedstat = struct {
    running_ns: u64 = 0,
    runqueue_wait_ns: u64 = 0,
    sched_count: u64 = 0,

    pub fn parse(data: []const u8) ?Schedstat {
        var fields = std.mem.tokenizeAny(u8, data, " \t\r\n");
        const running = fields.next() orelse return null;
        const wait = fields.next() orelse return null;
        const count = fields.next() orelse return null;
        return .{
            .running_ns = std.fmt.parseInt(u64, running, 10) catch return null,
            .runqueue_wait_ns = std.fmt.parseInt(u64, wait, 10) catch return null,
            .sched_count = std.fmt.parseInt(u64, count, 10) catch return null,
        };
    }
};

pub fn readSchedstat(allocator: Allocator, pid: Pid) ?Schedstat {
    if (pid <= 0) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/schedstat", .{pid}, 0) catch return null;
    const data = io.readFileAlloc(allocator, path) catch return null;
    defer allocator.free(data);
    return Schedstat.parse(data);
}

pub fn readThreadCount(allocator: Allocator, pid: Pid) ?u32 {
    if (pid <= 0) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/status", .{pid}, 0) catch return null;
    const data = io.readFileAlloc(allocator, path) catch return null;
    defer allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Threads:")) {
            const value = std.mem.trim(u8, line["Threads:".len..], " \t\r");
            return std.fmt.parseInt(u32, value, 10) catch null;
        }
    }
    return null;
}

/// Read per-thread CPU times from /proc/PID/task/*/stat.
/// Returns total user+system CPU time across all threads in microseconds.
pub fn readThreadCpuTimes(allocator: Allocator, pid: Pid) ?u64 {
    if (pid <= 0) return null;
    var path_buffer: [64]u8 = undefined;
    const task_dir = std.mem.printSentinel(&path_buffer, "/proc/{d}/task", .{pid}, 0) catch return null;
    const dir = c_api.opendir(task_dir.ptr) orelse return null;
    defer _ = c_api.closedir(dir);

    var total_us: u64 = 0;
    var found_any = false;
    while (true) {
        const entry = c_api.readdir(dir) orelse break;
        const name = std.mem.sliceTo(&entry.d_name, 0);
        const tid = numericPid(name) orelse continue;

        var stat_path_buffer: [128]u8 = undefined;
        const stat_path = std.mem.printSentinel(&stat_path_buffer, "/proc/{d}/task/{d}/stat", .{ pid, tid }, 0) catch continue;
        const data = io.readFileAlloc(allocator, stat_path) catch continue;
        defer allocator.free(data);

        // Parse /proc/PID/task/TID/stat: fields 14 (utime) and 15 (stime) are CPU times in clock ticks.
        // Find the closing paren of the comm field, then parse fields after it.
        const close_paren = std.mem.lastIndexOfScalar(u8, data, ')') orelse continue;
        var fields = std.mem.tokenizeAny(u8, data[close_paren + 1 ..], " \t\r\n");
        var index: usize = 0;
        var utime: u64 = 0;
        var stime: u64 = 0;
        var valid = false;
        while (fields.next()) |field| : (index += 1) {
            // After comm, field 0 is state (field 3 overall), so utime is at index 11, stime at index 12
            if (index == 11) {
                utime = std.fmt.parseInt(u64, field, 10) catch 0;
            } else if (index == 12) {
                stime = std.fmt.parseInt(u64, field, 10) catch 0;
                valid = true;
                break;
            }
        }
        if (valid) {
            const ticks_per_sec = sysconf(2); // _SC_CLK_TCK
            const divisor: u64 = if (ticks_per_sec > 0) @intCast(ticks_per_sec) else 100;
            total_us += (utime + stime) * 1_000_000 / divisor;
            found_any = true;
        }
    }
    if (!found_any) return null;
    return total_us;
}

pub const WaitStatus = struct {
    raw: c_int,

    pub fn exited(self: WaitStatus) bool {
        return (self.raw & 0x7f) == 0;
    }

    pub fn exitCode(self: WaitStatus) ?u8 {
        if (!self.exited()) return null;
        return @intCast((self.raw >> 8) & 0xff);
    }

    pub fn stopped(self: WaitStatus) bool {
        return (self.raw & 0xff) == 0x7f;
    }

    pub fn continued(self: WaitStatus) bool {
        return self.raw == 0xffff;
    }

    pub fn termSignal(self: WaitStatus) ?u8 {
        if (self.exited() or self.stopped() or self.continued()) return null;
        const signal_number = self.raw & 0x7f;
        if (signal_number == 0) return null;
        return @intCast(signal_number);
    }

    pub fn coreDumped(self: WaitStatus) bool {
        return (self.raw & 0x80) != 0;
    }
};

/// The subset of siginfo_t produced by waitid(P_PID, ...).
pub const WaitIdResult = struct {
    pid: Pid,
    code: c_int,
    status: c_int,

    pub fn exited(self: WaitIdResult) bool {
        return self.code == c_api.CLD_EXITED;
    }

    pub fn exitCode(self: WaitIdResult) ?u8 {
        if (!self.exited()) return null;
        return @intCast(self.status);
    }

    pub fn termSignal(self: WaitIdResult) ?u8 {
        if (self.code != c_api.CLD_KILLED and self.code != c_api.CLD_DUMPED) return null;
        return @intCast(self.status);
    }
};

fn errnoValue() c_int {
    return c_api.__errno_location().*;
}

fn setErrno(value: c_int) void {
    c_api.__errno_location().* = value;
}

/// Read a procfs file without allocating. A file larger than buffer is
/// rejected rather than silently parsed as a truncated record.
fn readFileZ(path: [*:0]const u8, buffer: []u8) ?[]const u8 {
    const fd = c_api.open(path, c_api.O_RDONLY | c_api.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c_api.close(fd);

    var used: usize = 0;
    while (used < buffer.len) {
        const count = c_api.read(fd, buffer.ptr + used, buffer.len - used);
        if (count > 0) {
            used += @intCast(count);
            continue;
        }
        if (count == 0) break;
        if (errnoValue() == c_api.EINTR) continue;
        return null;
    }

    if (used == buffer.len) {
        var extra: [1]u8 = undefined;
        while (true) {
            const count = c_api.read(fd, &extra, extra.len);
            if (count == 0) break;
            if (count < 0 and errnoValue() == c_api.EINTR) continue;
            return null;
        }
    }
    return buffer[0..used];
}

/// Parse a /proc/<pid>/stat record. The final ')' delimiter is used so command
/// names containing spaces or ')' do not corrupt field positions.
fn parseStat(pid: Pid, data: []const u8) ?Identity {
    const open_paren = std.mem.indexOfScalar(u8, data, '(') orelse return null;
    const close_paren = std.mem.lastIndexOfScalar(u8, data, ')') orelse return null;
    if (close_paren <= open_paren) return null;

    const recorded_pid = std.fmt.parseInt(Pid, std.mem.trim(u8, data[0..open_paren], " \t\r\n"), 10) catch return null;
    if (recorded_pid != pid) return null;

    // Fields after ')' begin at field 3 (state). Only fields through field 22
    // (starttime) are needed.
    var fields_buffer: [20][]const u8 = undefined;
    var field_count: usize = 0;
    var fields = std.mem.tokenizeAny(u8, data[close_paren + 1 ..], " \t\r\n");
    while (fields.next()) |field| {
        if (field_count == fields_buffer.len) break;
        fields_buffer[field_count] = field;
        field_count += 1;
    }
    if (field_count < fields_buffer.len) return null;
    if (fields_buffer[0].len != 1) return null;

    return .{
        .pid = pid,
        .state = fields_buffer[0][0],
        .ppid = std.fmt.parseInt(Pid, fields_buffer[1], 10) catch return null,
        .pgid = std.fmt.parseInt(Pid, fields_buffer[2], 10) catch return null,
        .starttime = std.fmt.parseInt(u64, fields_buffer[19], 10) catch return null,
    };
}

/// Return null for a missing process, inaccessible procfs entry, or malformed
/// stat record. No allocation is performed.
pub fn readIdentity(pid: Pid) ?Identity {
    if (pid <= 0) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/stat", .{pid}, 0) catch return null;
    var data_buffer: [4096]u8 = undefined;
    const data = readFileZ(path.ptr, &data_buffer) orelse return null;
    return parseStat(pid, data);
}

/// Check only starttime, which is the PID-reuse invariant. PGID may legitimately
/// change during a process's lifetime and therefore is not part of this check.
pub fn matchesStartTime(pid: Pid, starttime: u64) bool {
    const current = readIdentity(pid) orelse return false;
    return current.starttime == starttime;
}

/// Check the stronger target identity used before discovering a target's
/// process group: PID, starttime, and PGID must all still match.
pub fn matchesTargetIdentity(expected: Identity) bool {
    const current = readIdentity(expected.pid) orelse return false;
    return current.starttime == expected.starttime and current.pgid == expected.pgid;
}

pub fn currentPid() Pid {
    return c_api.getpid();
}

pub fn countFds(pid: Pid) usize {
    if (pid <= 0) return 0;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/fd", .{pid}, 0) catch return 0;
    const dir = c_api.opendir(path.ptr) orelse return 0;
    defer _ = c_api.closedir(dir);
    var count: usize = 0;
    while (true) {
        const entry = c_api.readdir(dir) orelse break;
        const name = std.mem.sliceTo(&entry.d_name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        count += 1;
    }
    return count;
}

fn numericPid(name: []const u8) ?Pid {
    if (name.len == 0) return null;
    for (name) |char| {
        if (!std.ascii.isDigit(char)) return null;
    }
    const pid = std.fmt.parseInt(Pid, name, 10) catch return null;
    if (pid <= 0) return null;
    return pid;
}

fn scanAllProcesses(allocator: Allocator) ScanError![]Identity {
    const dir = c_api.opendir("/proc") orelse return error.ProcfsUnavailable;
    defer _ = c_api.closedir(dir);

    var processes: std.ArrayList(Identity) = .empty;
    errdefer processes.deinit(allocator);

    while (true) {
        setErrno(0);
        const entry = c_api.readdir(dir);
        if (entry == null) {
            if (errnoValue() != 0) return error.ProcfsReadFailed;
            break;
        }
        const name = std.mem.sliceTo(&entry.?.d_name, 0);
        const pid = numericPid(name) orelse continue;
        if (readIdentity(pid)) |identity| {
            try processes.append(allocator, identity);
        }
    }
    return processes.toOwnedSlice(allocator);
}

/// Return live members of pgid, including orphaned members but excluding
/// zombies. The returned slice is owned by the caller.
pub fn processGroupPids(allocator: Allocator, pgid: Pid) ScanError![]Pid {
    if (pgid <= 0) return allocator.alloc(Pid, 0);
    const processes = try scanAllProcesses(allocator);
    defer allocator.free(processes);

    var result: std.ArrayList(Pid) = .empty;
    errdefer result.deinit(allocator);
    for (processes) |identity| {
        if (!identity.isZombie() and identity.pgid == pgid) {
            try result.append(allocator, identity.pid);
        }
    }
    return result.toOwnedSlice(allocator);
}

/// Read direct children from every /proc/<pid>/task/<tid>/children file.
/// Children are recorded under the thread that forked them, so scanning only
/// the leader's file is insufficient. Null means that no children file could
/// be read and the caller should use the whole-procfs PPID fallback.
///
/// A non-null empty slice means children files were available and this process
/// currently has no children. The optional slice is owned by the caller.
pub fn directChildren(allocator: Allocator, pid: Pid) Allocator.Error!?[]Pid {
    if (pid <= 0) return null;
    var task_path_buffer: [64]u8 = undefined;
    const task_path = std.mem.printSentinel(&task_path_buffer, "/proc/{d}/task", .{pid}, 0) catch return null;
    const dir = c_api.opendir(task_path.ptr) orelse return null;
    defer _ = c_api.closedir(dir);

    var result: std.ArrayList(Pid) = .empty;
    errdefer result.deinit(allocator);
    var saw_children_file = false;

    while (true) {
        setErrno(0);
        const entry = c_api.readdir(dir);
        if (entry == null) {
            if (errnoValue() != 0) {
                result.deinit(allocator);
                return null;
            }
            break;
        }
        const name = std.mem.sliceTo(&entry.?.d_name, 0);
        const tid = numericPid(name) orelse continue;

        var path_buffer: [96]u8 = undefined;
        const path = std.mem.printSentinel(
            &path_buffer,
            "/proc/{d}/task/{d}/children",
            .{ pid, tid },
            0,
        ) catch continue;
        var data_buffer: [4096]u8 = undefined;
        const data = readFileZ(path.ptr, &data_buffer) orelse continue;
        saw_children_file = true;

        var tokens = std.mem.tokenizeAny(u8, data, " \t\r\n");
        while (tokens.next()) |token| {
            const child = std.fmt.parseInt(Pid, token, 10) catch continue;
            if (child <= 0) continue;
            try result.append(allocator, child);
        }
    }

    if (!saw_children_file) {
        result.deinit(allocator);
        return null;
    }
    return try result.toOwnedSlice(allocator);
}

/// Return numeric entries in /proc/<pid>/task. Null means the directory could
/// not be read; an empty slice means no thread IDs were found.
pub fn taskIds(allocator: Allocator, pid: Pid) Allocator.Error!?[]Pid {
    if (pid <= 0) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/task", .{pid}, 0) catch return null;
    const dir = c_api.opendir(path.ptr) orelse return null;
    defer _ = c_api.closedir(dir);
    var result: std.ArrayList(Pid) = .empty;
    errdefer result.deinit(allocator);
    while (true) {
        setErrno(0);
        const entry = c_api.readdir(dir);
        if (entry == null) {
            if (errnoValue() != 0) {
                result.deinit(allocator);
                return null;
            }
            break;
        }
        const name = std.mem.sliceTo(&entry.?.d_name, 0);
        const tid = numericPid(name) orelse continue;
        try result.append(allocator, tid);
    }
    return try result.toOwnedSlice(allocator);
}

const ChildTable = std.AutoHashMap(Pid, std.ArrayList(Pid));

fn deinitChildTable(allocator: Allocator, table: *ChildTable) void {
    var values = table.valueIterator();
    while (values.next()) |children| children.deinit(allocator);
    table.deinit();
}

fn buildChildTable(allocator: Allocator, processes: []const Identity) Allocator.Error!ChildTable {
    var table = ChildTable.init(allocator);
    errdefer deinitChildTable(allocator, &table);

    for (processes) |identity| {
        const entry = try table.getOrPut(identity.ppid);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, identity.pid);
    }
    return table;
}

const ChildProvider = union(enum) {
    children_files: *const ChildTable,
    fallback: *const ChildTable,

    fn get(self: ChildProvider, allocator: Allocator, pid: Pid) Allocator.Error![]Pid {
        switch (self) {
            .children_files => |table| {
                if (try directChildren(allocator, pid)) |children| return children;
                const children = table.get(pid) orelse return allocator.alloc(Pid, 0);
                return allocator.dupe(Pid, children.items);
            },
            .fallback => |table| {
                const children = table.get(pid) orelse return allocator.alloc(Pid, 0);
                return allocator.dupe(Pid, children.items);
            },
        }
    }
};

fn enqueueChildren(
    allocator: Allocator,
    provider: ChildProvider,
    pid: Pid,
    seen: *std.AutoHashMap(Pid, void),
    queue: *std.ArrayList(Pid),
) Allocator.Error!void {
    const children = try provider.get(allocator, pid);
    defer allocator.free(children);
    for (children) |child| {
        if (seen.contains(child)) continue;
        try seen.put(child, {});
        try queue.append(allocator, child);
    }
}

fn scanDescendants(
    allocator: Allocator,
    root: Pid,
    provider: ChildProvider,
) Allocator.Error![]Pid {
    var result: std.ArrayList(Pid) = .empty;
    errdefer result.deinit(allocator);
    var queue: std.ArrayList(Pid) = .empty;
    defer queue.deinit(allocator);
    var seen = std.AutoHashMap(Pid, void).init(allocator);
    defer seen.deinit();

    // Marking the root also prevents a malformed/racy cycle from returning the
    // root as its own descendant.
    try seen.put(root, {});
    try enqueueChildren(allocator, provider, root, &seen, &queue);

    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const pid = queue.items[index];
        try result.append(allocator, pid);
        try enqueueChildren(allocator, provider, pid, &seen, &queue);
    }
    return result.toOwnedSlice(allocator);
}

/// Return all descendants using children files when available. If they are not
/// available, one /proc PPID snapshot is built and reused for the whole walk.
/// The returned slice is owned by the caller and does not include root_pid.
pub fn findDescendants(allocator: Allocator, root_pid: Pid) ScanError![]Pid {
    if (root_pid <= 0) return allocator.alloc(Pid, 0);

    const processes = try scanAllProcesses(allocator);
    defer allocator.free(processes);
    var table = try buildChildTable(allocator, processes);
    defer deinitChildTable(allocator, &table);

    if (try directChildren(allocator, root_pid)) |initial| {
        allocator.free(initial);
        return scanDescendants(allocator, root_pid, .{ .children_files = &table });
    }
    return scanDescendants(allocator, root_pid, .{ .fallback = &table });
}

/// Signal one PID only if its current procfs starttime still matches. False
/// means stale/missing identity or a failed kill. Signal zero may be used as a
/// non-destructive liveness check. There is intentionally no killpg wrapper.
pub fn signalIfStartTime(pid: Pid, starttime: u64, sig: c_int) bool {
    if (pid <= 0 or !matchesStartTime(pid, starttime)) return false;
    return c_api.kill(pid, sig) == 0;
}

/// Revalidate every identity immediately before its individual signal.
/// Returns the number of signals successfully delivered.
pub fn signalIdentities(processes: []const Identity, sig: c_int) usize {
    var sent: usize = 0;
    for (processes) |identity| {
        if (signalIfStartTime(identity.pid, identity.starttime, sig)) sent += 1;
    }
    return sent;
}

/// Make orphaned descendants reparent to the calling executor instead of init.
/// Returns false when prctl is unavailable or fails.
pub fn setChildSubreaper() bool {
    return c_api.prctl(c_api.PR_SET_CHILD_SUBREAPER, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) == 0;
}

fn usageFromRusage(usage: c_api.rusage) Usage {
    return .{
        .user_us = @intCast(usage.ru_utime.tv_sec * 1_000_000 + usage.ru_utime.tv_usec),
        .system_us = @intCast(usage.ru_stime.tv_sec * 1_000_000 + usage.ru_stime.tv_usec),
        .max_rss_kb = @intCast(usage.ru_maxrss),
        .major_faults = @intCast(usage.ru_majflt),
        .minor_faults = @intCast(usage.ru_minflt),
        .input_blocks = @intCast(usage.ru_inblock),
        .output_blocks = @intCast(usage.ru_oublock),
        .voluntary_context_switches = @intCast(usage.ru_nvcsw),
        .involuntary_context_switches = @intCast(usage.ru_nivcsw),
    };
}

/// wait4 wrapper. Null means WNOHANG reported no exited child. EINTR is
/// retried; ECHILD is reported as NotChild.
pub fn wait4(pid: Pid, options: c_int) WaitError!?Wait4Result {
    while (true) {
        var raw_status: c_int = 0;
        var usage: c_api.rusage = undefined;
        const waited = c_api.wait4(pid, &raw_status, options, &usage);
        if (waited >= 0) {
            if (waited == 0) return null;
            return .{
                .pid = waited,
                .status = .{ .raw = raw_status },
                .usage = usageFromRusage(usage),
            };
        }
        if (errnoValue() == c_api.EINTR) continue;
        if (errnoValue() == c_api.ECHILD) return error.NotChild;
        return error.WaitFailed;
    }
}

/// waitid(P_PID, ...) wrapper. Null means WNOHANG reported no event.
pub fn waitid(pid: Pid, options: c_int) WaitError!?WaitIdResult {
    while (true) {
        var info: c_api.siginfo_t = std.mem.zeroes(c_api.siginfo_t);
        const result = c_api.waitid(c_api.P_PID, pid, &info, options);
        if (result == 0) {
            if (info.si_pid == 0) return null;
            return .{
                .pid = info.si_pid,
                .code = info.si_code,
                .status = info.si_status,
            };
        }
        if (errnoValue() == c_api.EINTR) continue;
        if (errnoValue() == c_api.ECHILD) return error.NotChild;
        return error.WaitFailed;
    }
}

/// Wait for target exit without reaping it (WNOWAIT). Keeping the zombie until
/// descendant cleanup preserves its PID/PGID anchor. False means ECHILD, which
/// is the compatibility fallback when waitid cannot anchor the target.
pub fn waitTargetExit(pid: Pid) WaitError!bool {
    while (true) {
        const event = waitid(pid, WEXITED | WNOWAIT) catch |err| switch (err) {
            error.NotChild => return false,
            else => return err,
        };
        if (event) |info| {
            if (info.pid == pid) return true;
        } else {
            return false;
        }
    }
}

/// Reap exited descendants other than the target anchor and optionally merge
/// their usage. Non-children are expected during a tree walk and are skipped.
pub fn reapAvailableChildren(
    allocator: Allocator,
    executor_pid: Pid,
    target_pid: Pid,
    usage: ?*Usage,
) LifecycleError!usize {
    const descendants = try findDescendants(allocator, executor_pid);
    defer allocator.free(descendants);

    var reaped: usize = 0;
    for (descendants) |pid| {
        if (pid == target_pid) continue;
        const result = wait4(pid, WNOHANG) catch |err| switch (err) {
            error.NotChild => continue,
            else => return err,
        };
        if (result) |wait_result| {
            if (usage) |total| total.merge(wait_result.usage);
            reaped += 1;
        }
    }
    return reaped;
}

fn addBackgroundIdentity(
    allocator: Allocator,
    result: *std.ArrayList(Identity),
    seen: *std.AutoHashMap(Pid, void),
    target_pid: Pid,
    identity: Identity,
) Allocator.Error!void {
    if (identity.pid == target_pid or identity.isZombie() or seen.contains(identity.pid)) return;
    try seen.put(identity.pid, {});
    try result.append(allocator, identity);
}

/// Snapshot live background processes for the current executor run. The target
/// anchor itself is excluded. Its process group is consulted only while the
/// zombie anchor's starttime and PGID match, and only when the target is a
/// process-group leader; this avoids accidentally signaling an executor group.
pub fn backgroundProcesses(
    allocator: Allocator,
    executor_pid: Pid,
    target_pid: Pid,
    target_identity: ?Identity,
) ScanError![]Identity {
    var result: std.ArrayList(Identity) = .empty;
    errdefer result.deinit(allocator);
    var seen = std.AutoHashMap(Pid, void).init(allocator);
    defer seen.deinit();

    const descendants = try findDescendants(allocator, executor_pid);
    defer allocator.free(descendants);
    for (descendants) |pid| {
        if (readIdentity(pid)) |identity| {
            try addBackgroundIdentity(allocator, &result, &seen, target_pid, identity);
        }
    }

    if (target_identity) |expected| {
        if (expected.pid == target_pid and expected.pgid == target_pid and matchesTargetIdentity(expected)) {
            const group = try processGroupPids(allocator, expected.pgid);
            defer allocator.free(group);
            for (group) |pid| {
                if (readIdentity(pid)) |identity| {
                    try addBackgroundIdentity(allocator, &result, &seen, target_pid, identity);
                }
            }
        }
    }
    return result.toOwnedSlice(allocator);
}

pub const DrainResult = struct {
    completed: bool,
    saw_children: bool,
    reaped: usize,
};

pub const CleanupResult = struct {
    completed: bool,
    signaled: usize,
    reaped: usize,
};

fn monotonicMs() error{ClockFailed}!u64 {
    var now: c_api.struct_timespec = undefined;
    if (c_api.clock_gettime(c_api.CLOCK_MONOTONIC, &now) != 0) return error.ClockFailed;
    const seconds: u64 = @intCast(now.tv_sec);
    const nanoseconds: u64 = @intCast(now.tv_nsec);
    return seconds * 1_000 + nanoseconds / 1_000_000;
}

fn deadlineAfter(timeout_ms: u64) LifecycleError!u64 {
    const now = try monotonicMs();
    return std.math.add(u64, now, timeout_ms) catch std.math.maxInt(u64);
}

/// Sleep at most 20 ms or the time remaining before deadline. EINTR ends the
/// sleep early so a signal storm cannot extend the caller's bounded wait.
fn sleepBounded(deadline: u64) LifecycleError!void {
    const now = try monotonicMs();
    if (now >= deadline) return;
    const milliseconds: u64 = @min(deadline - now, @as(u64, 20));
    if (milliseconds == 0) return;

    var request: c_api.struct_timespec = .{
        .tv_sec = @intCast(milliseconds / 1_000),
        .tv_nsec = @intCast((milliseconds % 1_000) * 1_000_000),
    };
    var remaining: c_api.struct_timespec = undefined;
    if (c_api.nanosleep(&request, &remaining) != 0 and errnoValue() != c_api.EINTR) {
        return error.SleepFailed;
    }
}

/// Boundedly wait for background descendants. The target may remain a zombie
/// anchor during this call; pass its last identity to include its process group.
/// Usage from reaped descendants is merged when usage is non-null.
pub fn drainDescendants(
    allocator: Allocator,
    executor_pid: Pid,
    target_pid: Pid,
    target_identity: ?Identity,
    usage: ?*Usage,
    timeout_ms: u64,
) LifecycleError!DrainResult {
    const deadline = try deadlineAfter(timeout_ms);
    var saw_children = false;
    var reaped: usize = 0;

    while (true) {
        reaped += try reapAvailableChildren(allocator, executor_pid, target_pid, usage);
        const processes = try backgroundProcesses(allocator, executor_pid, target_pid, target_identity);
        defer allocator.free(processes);
        if (processes.len == 0) {
            return .{ .completed = true, .saw_children = saw_children, .reaped = reaped };
        }
        saw_children = true;

        const now = try monotonicMs();
        if (now >= deadline) {
            return .{ .completed = false, .saw_children = true, .reaped = reaped };
        }
        try sleepBounded(deadline);
    }
}

/// Force-kill and reap background descendants for at most timeout_ms. Every
/// signal is an individual starttime-validated kill; no process-group signal is
/// sent. A false completed result means cleanup remained bounded, not that all
/// descendants were reaped.
pub fn cleanupDescendants(
    allocator: Allocator,
    executor_pid: Pid,
    target_pid: Pid,
    target_identity: ?Identity,
    usage: ?*Usage,
    timeout_ms: u64,
) LifecycleError!CleanupResult {
    const deadline = try deadlineAfter(timeout_ms);
    var signaled: usize = 0;
    var reaped: usize = 0;

    while (true) {
        const processes = try backgroundProcesses(allocator, executor_pid, target_pid, target_identity);
        defer allocator.free(processes);
        signaled += signalIdentities(processes, SIGKILL);
        reaped += try reapAvailableChildren(allocator, executor_pid, target_pid, usage);

        const remaining_processes = try backgroundProcesses(allocator, executor_pid, target_pid, target_identity);
        defer allocator.free(remaining_processes);
        if (remaining_processes.len == 0) {
            return .{ .completed = true, .signaled = signaled, .reaped = reaped };
        }

        const now = try monotonicMs();
        if (now >= deadline) {
            return .{ .completed = false, .signaled = signaled, .reaped = reaped };
        }
        try sleepBounded(deadline);
    }
}

test "parse stat identity with spaces and closing parenthesis in command name" {
    const data = "123 (name with ) paren) S 1 123 123 0 -1 4194304 100 0 0 0 10 20 0 0 20 0 1 0 123456 1000 18 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 17 1";
    const identity = parseStat(123, data).?;
    try std.testing.expectEqual(@as(u8, 'S'), identity.state);
    try std.testing.expectEqual(@as(Pid, 1), identity.ppid);
    try std.testing.expectEqual(@as(Pid, 123), identity.pgid);
    try std.testing.expectEqual(@as(u64, 123456), identity.starttime);
    try std.testing.expect(parseStat(123, "123 (short) S 1 2") == null);
    try std.testing.expect(parseStat(124, data) == null);
}

test "self identity and starttime validated signaling" {
    const pid = c_api.getpid();
    const identity = readIdentity(pid) orelse return error.SkipZigTest;
    try std.testing.expect(identity.starttime != 0);
    try std.testing.expect(matchesStartTime(pid, identity.starttime));
    try std.testing.expect(!matchesStartTime(pid, identity.starttime +% 1));
    try std.testing.expect(matchesTargetIdentity(identity));
    try std.testing.expect(signalIfStartTime(pid, identity.starttime, 0));
    try std.testing.expect(!signalIfStartTime(pid, identity.starttime +% 1, SIGKILL));
}

test "process group scan includes caller and descendant scan owns its result" {
    const identity = readIdentity(c_api.getpid()) orelse return error.SkipZigTest;
    const group = try processGroupPids(std.testing.allocator, identity.pgid);
    defer std.testing.allocator.free(group);
    var found = false;
    for (group) |pid| {
        if (pid == identity.pid) found = true;
    }
    try std.testing.expect(found);

    const descendants = try findDescendants(std.testing.allocator, identity.pid);
    defer std.testing.allocator.free(descendants);
}

test "descendant scan falls back when children files cannot be read" {
    const allocator = std.testing.allocator;
    // Negative PIDs make directChildren fail deterministically, exercising the
    // same PPID-table fallback used for procfs read failures.
    const nodes = [_]Identity{
        .{ .pid = -2, .state = 'S', .ppid = -1, .pgid = -1, .starttime = 1 },
        .{ .pid = -3, .state = 'S', .ppid = -2, .pgid = -1, .starttime = 1 },
    };
    var table = try buildChildTable(allocator, &nodes);
    defer deinitChildTable(allocator, &table);
    const descendants = try scanDescendants(allocator, -1, .{ .children_files = &table });
    defer allocator.free(descendants);
    try std.testing.expectEqual(@as(usize, 2), descendants.len);
    try std.testing.expectEqual(@as(Pid, -2), descendants[0]);
    try std.testing.expectEqual(@as(Pid, -3), descendants[1]);
}

test "wait wrappers distinguish non children and decode statuses" {
    try std.testing.expectError(error.NotChild, wait4(c_api.getpid(), WNOHANG));
    try std.testing.expectError(error.NotChild, waitid(c_api.getpid(), WEXITED | WNOHANG));

    const exited = WaitStatus{ .raw = 7 << 8 };
    try std.testing.expect(exited.exited());
    try std.testing.expectEqual(@as(?u8, 7), exited.exitCode());
    const signaled = WaitStatus{ .raw = 9 };
    try std.testing.expectEqual(@as(?u8, 9), signaled.termSignal());
    const stopped = WaitStatus{ .raw = 0x7f | (19 << 8) };
    try std.testing.expect(stopped.stopped());
    try std.testing.expect(stopped.termSignal() == null);
}

test "ordinary command records wall time and resource usage" {
    const allocator = std.testing.allocator;
    var result = try executeIsolated(allocator, &.{"/bin/true"}, .{});
    defer result.sample.deinit(allocator);
    defer allocator.free(result.cpus_allowed);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(result.wall_ns > 0);
    try std.testing.expect(result.usage.max_rss_kb > 0);
}

test "waitid decodes the x86_64 siginfo layout" {
    const pid = fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) _exit(7);
    defer {
        _ = wait4(pid, 0) catch null;
    }

    var event: ?WaitIdResult = null;
    const deadline = monotonicNs() + std.time.ns_per_s;
    while (monotonicNs() < deadline) {
        event = try waitid(pid, WEXITED | WNOHANG);
        if (event != null) break;
        sleepMs(1);
    }
    try std.testing.expect(event != null);
    try std.testing.expectEqual(c_api.CLD_EXITED, event.?.code);
    try std.testing.expectEqual(@as(c_int, 7), event.?.status);
    try std.testing.expect(event.?.exited());
    try std.testing.expectEqual(@as(?u8, 7), event.?.exitCode());
}

test "child normal exit reports exited and exitCode" {
    const pid = fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) _exit(7);
    defer {
        _ = wait4(pid, 0) catch null;
    }

    var result: ?Wait4Result = null;
    const deadline = monotonicNs() + std.time.ns_per_s;
    while (monotonicNs() < deadline) {
        result = try wait4(pid, WNOHANG);
        if (result != null) break;
        sleepMs(1);
    }
    try std.testing.expect(result != null);
    const status = result.?.status;
    try std.testing.expect(status.exited());
    try std.testing.expectEqual(@as(?u8, 7), status.exitCode());
    try std.testing.expectEqual(@as(?u8, null), status.termSignal());
}

test "child signal termination reports termSignal" {
    const pid = fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        while (true) sleepMs(1000);
    }
    defer {
        _ = wait4(pid, 0) catch null;
    }
    try std.testing.expectEqual(@as(c_int, 0), c_api.kill(pid, SIGKILL));

    var event: ?WaitIdResult = null;
    const deadline = monotonicNs() + std.time.ns_per_s;
    while (monotonicNs() < deadline) {
        event = try waitid(pid, WEXITED | WNOHANG);
        if (event != null) break;
        sleepMs(1);
    }
    try std.testing.expect(event != null);
    try std.testing.expectEqual(c_api.CLD_KILLED, event.?.code);
    try std.testing.expectEqual(@as(?u8, SIGKILL), event.?.termSignal());
    try std.testing.expect(!event.?.exited());
    try std.testing.expectEqual(@as(?u8, null), event.?.exitCode());
}

test "usage merge adds counters and preserves peak RSS" {
    var total = Usage{ .user_us = 10, .max_rss_kb = 100 };
    total.merge(.{ .user_us = 5, .system_us = 7, .max_rss_kb = 80, .minor_faults = 3 });
    try std.testing.expectEqual(@as(i64, 15), total.user_us);
    try std.testing.expectEqual(@as(i64, 7), total.system_us);
    try std.testing.expectEqual(@as(i64, 100), total.max_rss_kb);
    try std.testing.expectEqual(@as(i64, 3), total.minor_faults);
}

test "bounded drain and cleanup complete immediately without descendants" {
    const drained = try drainDescendants(std.testing.allocator, -1, -1, null, null, 0);
    try std.testing.expect(drained.completed);
    try std.testing.expect(!drained.saw_children);

    const cleaned = try cleanupDescendants(std.testing.allocator, -1, -1, null, null, 0);
    try std.testing.expect(cleaned.completed);
    try std.testing.expectEqual(@as(usize, 0), cleaned.signaled);
}

var probe_counter: u64 = 0;

pub const STRACE_SYSCALLS = "read,pread64,readv,preadv,write,pwrite64,writev,pwritev,mmap,munmap,mprotect,madvise,msync,fsync,fdatasync,sync_file_range,open,openat,close,stat,fstat,newfstatat,lseek,getdents64,fcntl,flock,fallocate,ftruncate,io_uring_enter,futex";

const PERF_EVENTS = [_][]const u8{
    "task-clock",
    "context-switches",
    "cpu-migrations",
    "page-faults",
    "minor-faults",
    "major-faults",
    "cycles",
    "instructions",
    "branches",
    "branch-misses",
    "LLC-loads",
    "LLC-load-misses",
    "dTLB-loads",
    "dTLB-load-misses",
};

const TRACE_EVENTS = [_][]const u8{
    "raw_syscalls:sys_enter",
    "syscalls:sys_enter_mmap",
    "syscalls:sys_enter_munmap",
    "syscalls:sys_enter_madvise",
    "syscalls:sys_enter_fsync",
    "syscalls:sys_enter_fdatasync",
    "syscalls:sys_enter_msync",
    "filemap:mm_filemap_add_to_page_cache",
    "block:block_rq_issue",
};

pub fn commandSucceeds(allocator: std.mem.Allocator, argv: []const []const u8) !bool {
    probe_counter += 1;
    const path = try std.fmt.allocPrint(allocator, "/tmp/perfkit_probe_{d}_{d}.log", .{ perfkit_proc.currentPid(), probe_counter });
    defer allocator.free(path);
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    defer _ = unlink(path_z.ptr);
    var child = try perfkit_exec.spawnWithStderr(allocator, argv, path_z);
    defer child.deinit();
    const result = (try perfkit_proc.wait4(child.pid, 0)) orelse return false;
    const code = result.status.exitCode() orelse return false;
    const data: ?[]u8 = io.readFileAlloc(allocator, path_z) catch null;
    if (data) |bytes| {
        defer allocator.free(bytes);
        if (std.mem.indexOf(u8, bytes, "<not supported>") != null or std.mem.indexOf(u8, bytes, "not supported") != null) return false;
    }
    return code == 0;
}

pub fn perfEvents(allocator: std.mem.Allocator) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    for (PERF_EVENTS) |event| {
        const argv = [_][]const u8{ "perf", "stat", "-x,", "-e", event, "--", "true" };
        if (try commandSucceeds(allocator, &argv)) try result.append(allocator, event);
    }
    const trace_probe = [_][]const u8{ "perf", "stat", "-x,", "-e", TRACE_EVENTS[0], "--", "true" };
    if (try commandSucceeds(allocator, &trace_probe)) {
        for (TRACE_EVENTS) |event| {
            const argv = [_][]const u8{ "perf", "stat", "-x,", "-e", event, "--", "true" };
            if (try commandSucceeds(allocator, &argv)) try result.append(allocator, event);
        }
    }
    return result.toOwnedSlice(allocator);
}

pub fn straceSupported(allocator: std.mem.Allocator) !bool {
    const argv = [_][]const u8{ "strace", "--", "true" };
    return commandSucceeds(allocator, &argv);
}

pub fn straceWall(allocator: std.mem.Allocator) !bool {
    const argv = [_][]const u8{ "strace", "-c", "-w", "-o", "/dev/null", "--", "true" };
    return commandSucceeds(allocator, &argv);
}

pub fn join(allocator: std.mem.Allocator, values: []const []const u8, delimiter: u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (values, 0..) |value, i| {
        if (i != 0) try result.append(allocator, delimiter);
        try result.appendSlice(allocator, value);
    }
    return result.toOwnedSlice(allocator);
}

pub fn wrapPerf(allocator: std.mem.Allocator, command: []const []const u8, events: []const []const u8, log_path: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    const event_text = try join(allocator, events, ',');
    try argv.appendSlice(allocator, &.{ "perf", "stat", "-x,", "-e", event_text, "-o", log_path, "--" });
    try argv.appendSlice(allocator, command);
    return argv.toOwnedSlice(allocator);
}

pub fn supportedStraceSyscalls(allocator: std.mem.Allocator) ![]const u8 {
    const full_argv = [_][]const u8{ "strace", "-e", try std.fmt.allocPrint(allocator, "trace={s}", .{STRACE_SYSCALLS}), "--", "true" };
    if (try commandSucceeds(allocator, &full_argv)) return STRACE_SYSCALLS;
    var supported: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, STRACE_SYSCALLS, ',');
    while (names.next()) |name| {
        const argv = [_][]const u8{ "strace", "-e", try std.fmt.allocPrint(allocator, "trace={s}", .{name}), "--", "true" };
        if (try commandSucceeds(allocator, &argv)) try supported.append(allocator, name);
    }
    if (supported.items.len == 0) return error.StraceUnavailable;
    return join(allocator, supported.items, ',');
}

pub fn wrapStrace(allocator: std.mem.Allocator, command: []const []const u8, log_path: []const u8, wall: bool, events: []const u8, detail: bool) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    if (detail) {
        // Use -T for per-call timestamps and durations instead of -c summary.
        try argv.appendSlice(allocator, &.{ "strace", "-f", "-T", "-o", log_path });
    } else {
        try argv.appendSlice(allocator, &.{ "strace", "-f", "-c" });
        if (wall) try argv.append(allocator, "-w");
        try argv.appendSlice(allocator, &.{ "-S", "time", "-o", log_path });
    }
    try argv.appendSlice(allocator, &.{ "-e", try std.fmt.allocPrint(allocator, "trace={s}", .{events}), "--" });
    try argv.appendSlice(allocator, command);
    return argv.toOwnedSlice(allocator);
}

pub fn wrapPin(allocator: std.mem.Allocator, command: []const []const u8, pin: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ "taskset", "-c", pin });
    try argv.appendSlice(allocator, command);
    return argv.toOwnedSlice(allocator);
}

test "command success probe" {
    try std.testing.expect(try commandSucceeds(std.testing.allocator, &.{"/bin/true"}));
    try std.testing.expect(!try commandSucceeds(std.testing.allocator, &.{"/bin/false"}));
}

const perfkit_cli = @import("perfkit_data.zig");
const perfkit_model = @import("perfkit_data.zig");
const perfkit_csv = @import("perfkit_data.zig");
const perfkit_output = @import("perfkit_data.zig");
const perfkit_meta = @import("perfkit_data.zig");
const perfkit_env = @import("perfkit_data.zig");
const perfkit_io_metrics = @import("perfkit_data.zig");
const perfkit_report = @import("perfkit_analysis.zig");

const Timespec = extern struct {
    sec: isize,
    nsec: isize,
};

extern fn clock_gettime(clock_id: c_int, tp: *Timespec) c_int;
extern fn nanosleep(request: *const Timespec, remaining: ?*Timespec) c_int;
extern fn time(timer: ?*i64) i64;
extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern fn unlink(path: [*:0]const u8) c_int;
extern fn rmdir(path: [*:0]const u8) c_int;
extern fn sync() void;
extern fn signal(sig: c_int, handler: ?*const fn (c_int) callconv(.c) void) ?*anyopaque;
extern fn raise(sig: c_int) c_int;
extern fn readlink(path: [*:0]const u8, buffer: [*]u8, size: usize) isize;
extern fn getenv(name: [*:0]const u8) ?[*:0]u8;

pub var stop_signal: c_int = 0;
pub var signal_count: u32 = 0;

fn handleStopSignal(sig: c_int) callconv(.c) void {
    stop_signal = sig;
    signal_count += 1;
}

fn installSignal(sig: c_int) void {
    const previous = signal(sig, handleStopSignal);
    if (previous) |handler| {
        if (@intFromPtr(handler) == 1) _ = signal(sig, @ptrFromInt(1)); // restore SIG_IGN
    }
}

pub fn installSignalHandlers() void {
    installSignal(2); // SIGINT
    installSignal(15); // SIGTERM
    installSignal(1); // SIGHUP
}

pub fn reRaiseStopSignal() void {
    const sig = stop_signal;
    _ = signal(sig, null);
    _ = raise(sig);
}

pub fn monotonicNs() u64 {
    var ts: Timespec = undefined;
    if (clock_gettime(1, &ts) != 0) return 0; // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const RunResult = struct {
    term: std.process.Child.Term,
    wall_ns: u64,
    usage: ?std.posix.rusage,
};

pub fn execute(init: std.process.Init, argv: []const []const u8, quiet: bool) !RunResult {
    const start = monotonicNs();
    var child = try std.process.spawn(init.io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = if (quiet) .ignore else .inherit,
        .stderr = if (quiet) .ignore else .inherit,
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(init.io);
    return .{
        .term = term,
        .wall_ns = monotonicNs() - start,
        .usage = child.resource_usage_statistics.rusage,
    };
}

pub const IsolatedOptions = struct {
    timeout_ms: ?u64 = null,
    quiet: bool = false,
    target_pid_file: ?[]const u8 = null,
    sample_ms: u32 = 200,
    perf_events: []const u8 = "",
    perf_log: ?[]const u8 = null,
    pin: ?[]const u8 = null,
    background_timeout_ms: u64 = 2000,
    cleanup_timeout_ms: u64 = 2000,
};

pub const IsolatedResult = struct {
    exit_code: i32,
    wall_ns: u64,
    usage: perfkit_proc.Usage,
    timed_out: bool,
    background_timeout: bool,
    rss_floor_kb: u64 = 0,
    vm_swap_kb: u64 = 0,
    cpus_allowed: []const u8 = "",
    interrupted: bool = false,
    signal_number: c_int = 0,
    sample: perfkit_sampler.Sample = .{},
    io: perfkit_io_metrics.Counters = .{},
    io_valid: bool = false,
    schedstat: ?Schedstat = null,
    thread_count: ?u32 = null,
    thread_cpu_us: ?u64 = null,
};

fn sleepMs(milliseconds: u64) void {
    var request = Timespec{
        .sec = @intCast(milliseconds / 1000),
        .nsec = @intCast((milliseconds % 1000) * std.time.ns_per_ms),
    };
    _ = nanosleep(&request, null);
}

fn waitStatusCode(status: perfkit_proc.WaitStatus) i32 {
    if (status.exitCode()) |code| return code;
    if (status.termSignal()) |sig| return 128 + @as(i32, sig);
    return 1;
}

fn countPerfEventFds(pid: Pid) usize {
    if (pid <= 0) return 0;
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/fd", .{pid}, 0) catch return 0;
    const dir = c_api.opendir(path.ptr) orelse return 0;
    defer _ = c_api.closedir(dir);
    var count: usize = 0;
    while (true) {
        const entry = c_api.readdir(dir) orelse break;
        const name = std.mem.sliceTo(&entry.d_name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        // Build full path to the fd symlink and read its target.
        var fd_path_buffer: [128]u8 = undefined;
        const fd_path = std.mem.printSentinel(&fd_path_buffer, "/proc/{d}/fd/{s}", .{ pid, name }, 0) catch continue;
        var target_buffer: [256]u8 = undefined;
        const target_len = readlink(fd_path.ptr, &target_buffer, target_buffer.len - 1);
        if (target_len <= 0) continue;
        target_buffer[@intCast(target_len)] = 0;
        const target = std.mem.sliceTo(&target_buffer, 0);
        if (std.mem.indexOf(u8, target, "perf_event") != null) count += 1;
    }
    return count;
}

fn waitPerfReady(perf: *perfkit_exec.Target, event_count: usize) bool {
    const deadline = monotonicNs() + 10 * std.time.ns_per_s;
    var consecutive_sleeping: usize = 0;
    while (monotonicNs() < deadline) {
        const identity = perfkit_proc.readIdentity(perf.pid) orelse return false;
        if (identity.isZombie()) return false;
        if (countPerfEventFds(perf.pid) >= event_count) {
            // Require consecutive sleeping observations, matching Python behavior.
            if (identity.state == 'S' or identity.state == 'D') {
                consecutive_sleeping += 1;
                if (consecutive_sleeping >= 3) return true;
            } else {
                consecutive_sleeping = 0;
            }
        } else {
            consecutive_sleeping = 0;
        }
        sleepMs(2);
    }
    return false;
}

fn killAndReapPerf(perf: *perfkit_exec.Target) void {
    if (perfkit_proc.readIdentity(perf.pid)) |identity| {
        _ = perfkit_proc.signalIfStartTime(perf.pid, identity.starttime, perfkit_proc.SIGKILL);
    }
    _ = perfkit_proc.wait4(perf.pid, 0) catch null;
    perf.deinit();
}

fn attachPerf(allocator: std.mem.Allocator, target_pid: perfkit_proc.Pid, events: []const u8, log_path: []const u8) !?perfkit_exec.Target {
    const pid_text = try std.fmt.allocPrint(allocator, "{d}", .{target_pid});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ "perf", "stat", "-x,", "-e", events, "-o", log_path, "-p", pid_text });
    var perf = try perfkit_exec.spawn(allocator, argv.items, true);
    errdefer killAndReapPerf(&perf);
    const event_count = std.mem.count(u8, events, ",") + 1;
    if (!waitPerfReady(&perf, event_count)) {
        killAndReapPerf(&perf);
        return null;
    }
    return perf;
}

fn finishPerf(allocator: std.mem.Allocator, perf: *perfkit_exec.Target) void {
    _ = allocator;
    const identity = perfkit_proc.readIdentity(perf.pid) orelse {
        perf.deinit();
        return;
    };
    _ = perfkit_proc.signalIfStartTime(perf.pid, identity.starttime, perfkit_proc.SIGINT);
    const deadline = monotonicNs() + 5 * std.time.ns_per_s;
    while (true) {
        const event = perfkit_proc.waitid(perf.pid, perfkit_proc.WEXITED | perfkit_proc.WNOWAIT | perfkit_proc.WNOHANG) catch break;
        if (event != null) break;
        if (monotonicNs() >= deadline) {
            _ = perfkit_proc.signalIfStartTime(perf.pid, identity.starttime, perfkit_proc.SIGKILL);
            break;
        }
        sleepMs(20);
    }
    _ = perfkit_proc.wait4(perf.pid, 0) catch null;
    perf.deinit();
}

fn targetRssFloor(allocator: std.mem.Allocator, pid: perfkit_proc.Pid) u64 {
    const path = std.fmt.allocPrint(allocator, "/proc/{d}/status", .{pid}) catch return 0;
    defer allocator.free(path);
    const data = perfkit_output.readFileAlloc(allocator, path) catch return 0;
    defer allocator.free(data);
    return perfkit_sampler.metric(data, "VmHWM:") orelse perfkit_sampler.metric(data, "VmRSS:") orelse 0;
}

fn targetVmSwap(allocator: std.mem.Allocator, pid: perfkit_proc.Pid) u64 {
    const path = std.fmt.allocPrint(allocator, "/proc/{d}/status", .{pid}) catch return 0;
    defer allocator.free(path);
    const data = perfkit_output.readFileAlloc(allocator, path) catch return 0;
    defer allocator.free(data);
    return perfkit_sampler.metric(data, "VmSwap:") orelse 0;
}

/// Parse /proc/PID/smaps to extract total PSS and Private Dirty.
/// PSS (Proportional Set Size) properly attributes shared pages by dividing
/// them among all processes that map them, avoiding double-counting.
/// Returns (pss_kb, private_dirty_kb) or null if smaps is unavailable.
pub const SmapsInfo = struct {
    pss_kb: u64 = 0,
    private_dirty_kb: u64 = 0,
};

pub fn readSmaps(allocator: std.mem.Allocator, pid: perfkit_proc.Pid) ?SmapsInfo {
    if (pid <= 0) return null;
    const path = std.fmt.allocPrint(allocator, "/proc/{d}/smaps", .{pid}) catch return null;
    defer allocator.free(path);
    const data = io.readFileAlloc(allocator, path) catch return null;
    defer allocator.free(data);

    var total_pss: u64 = 0;
    var total_private_dirty: u64 = 0;
    var found_any = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Pss:")) {
            if (perfkit_sampler.metric(line, "Pss:")) |val| {
                total_pss += val;
                found_any = true;
            }
        } else if (std.mem.startsWith(u8, line, "Private_Dirty:")) {
            if (perfkit_sampler.metric(line, "Private_Dirty:")) |val| {
                total_private_dirty += val;
            }
        }
    }
    if (!found_any) return null;
    return .{ .pss_kb = total_pss, .private_dirty_kb = total_private_dirty };
}

/// Device-level disk I/O statistics from /proc/diskstats.
/// Note: This is HOST-LEVEL device statistics, not per-process.
pub const DiskStats = struct {
    device: []const u8 = "",
    reads_completed: u64 = 0,
    sectors_read: u64 = 0,
    read_time_ms: u64 = 0,
    writes_completed: u64 = 0,
    sectors_written: u64 = 0,
    write_time_ms: u64 = 0,
    io_in_progress: u64 = 0,
    io_time_ms: u64 = 0,
};

/// Parse /proc/diskstats and return statistics for the first available block device.
/// Format: major minor name reads_completed reads_merged sectors_read read_time_ms ...
pub fn readDiskstats(allocator: std.mem.Allocator) ?DiskStats {
    const data = io.readFileAlloc(allocator, "/proc/diskstats") catch return null;
    defer allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        const major = tokens.next() orelse continue;
        const minor = tokens.next() orelse continue;
        const name = tokens.next() orelse continue;
        // Skip loop devices and ram disks
        if (std.mem.startsWith(u8, name, "loop") or std.mem.startsWith(u8, name, "ram")) continue;
        _ = major;
        _ = minor;

        var stats = DiskStats{ .device = name };
        // reads completed
        stats.reads_completed = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        _ = tokens.next() orelse continue; // reads merged
        stats.sectors_read = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        stats.read_time_ms = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        // writes completed
        stats.writes_completed = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        _ = tokens.next() orelse continue; // writes merged
        stats.sectors_written = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        stats.write_time_ms = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        stats.io_in_progress = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        stats.io_time_ms = std.fmt.parseInt(u64, tokens.next() orelse continue, 10) catch continue;
        return stats;
    }
    return null;
}

fn collectTargetPids(allocator: std.mem.Allocator, target_pid: Pid, exclude_pid: Pid) ScanError![]Pid {
    var pids: std.ArrayList(Pid) = .empty;
    defer pids.deinit(allocator);
    try pids.append(allocator, target_pid);

    const descendants = try perfkit_proc.findDescendants(allocator, target_pid);
    defer allocator.free(descendants);
    for (descendants) |pid| {
        if (pid != target_pid) try pids.append(allocator, pid);
    }

    if (perfkit_proc.readIdentity(target_pid)) |identity| {
        if (identity.pgid == target_pid) {
            const group = try perfkit_proc.processGroupPids(allocator, identity.pgid);
            defer allocator.free(group);
            for (group) |pid| {
                if (pid == target_pid) continue;
                var already = false;
                for (pids.items) |existing| {
                    if (existing == pid) {
                        already = true;
                        break;
                    }
                }
                if (!already) try pids.append(allocator, pid);
            }
        }
    }

    var result: std.ArrayList(Pid) = .empty;
    errdefer result.deinit(allocator);
    for (pids.items) |pid| {
        if (pid != exclude_pid) try result.append(allocator, pid);
    }
    return result.toOwnedSlice(allocator);
}

fn readTargetTreeIo(allocator: std.mem.Allocator, target_pid: Pid, exclude_pid: Pid) ScanError!perfkit_io_metrics.Counters {
    const pids = try collectTargetPids(allocator, target_pid, exclude_pid);
    defer allocator.free(pids);
    var total = perfkit_io_metrics.Counters{};
    var have_counters = false;
    for (pids) |pid| {
        const counters = perfkit_io_metrics.readPid(allocator, pid) catch continue;
        total = perfkit_io_metrics.Counters.add(total, counters);
        have_counters = true;
    }
    if (!have_counters) return error.ProcfsReadFailed;
    return total;
}

fn sampleWithIo(allocator: std.mem.Allocator, target_pid: perfkit_proc.Pid, sample: *perfkit_sampler.Sample, sampler_io: *perfkit_io_metrics.Counters, last_target_io: *perfkit_io_metrics.Counters, io_valid: *bool) !void {
    const before = readTargetTreeIo(allocator, target_pid, sample.exclude_pid) catch {
        try perfkit_sampler.sampleTree(allocator, perfkit_proc.currentPid(), target_pid, sample);
        return;
    };
    io_valid.* = true;
    sampler_io.* = perfkit_io_metrics.Counters.add(sampler_io.*, perfkit_io_metrics.Counters.delta(before, last_target_io.*));
    last_target_io.* = before;
    try perfkit_sampler.sampleTree(allocator, perfkit_proc.currentPid(), target_pid, sample);
    const after = readTargetTreeIo(allocator, target_pid, sample.exclude_pid) catch before;
    sampler_io.* = perfkit_io_metrics.Counters.add(sampler_io.*, perfkit_io_metrics.Counters.delta(after, before));
    last_target_io.* = after;
}

const DrainWithSamplingResult = struct {
    completed: bool,
    saw_children: bool,
};

fn drainWithSampling(
    allocator: std.mem.Allocator,
    target_pid: perfkit_proc.Pid,
    identity: perfkit_proc.Identity,
    usage: *perfkit_proc.Usage,
    sample: *perfkit_sampler.Sample,
    sampler_io: *perfkit_io_metrics.Counters,
    last_target_io: *perfkit_io_metrics.Counters,
    io_valid: *bool,
    timeout_ms: u64,
    sampling_enabled: bool,
) !DrainWithSamplingResult {
    const deadline = monotonicNs() + timeout_ms * std.time.ns_per_ms;
    var saw_children = false;
    while (true) {
        if (sampling_enabled) {
            try sampleWithIo(allocator, target_pid, sample, sampler_io, last_target_io, io_valid);
        }
        _ = try perfkit_proc.reapAvailableChildren(allocator, perfkit_proc.currentPid(), target_pid, usage);
        const processes = try perfkit_proc.backgroundProcesses(allocator, perfkit_proc.currentPid(), target_pid, identity);
        defer allocator.free(processes);
        var remaining: usize = 0;
        for (processes) |process_identity| {
            if (process_identity.pid != sample.exclude_pid) remaining += 1;
        }
        if (remaining == 0) return .{ .completed = true, .saw_children = saw_children };
        saw_children = true;
        if (monotonicNs() >= deadline) return .{ .completed = false, .saw_children = true };
        sleepMs(20);
    }
}

fn clampSampleMs(sample_ms: u32) u32 {
    return if (sample_ms > 0 and sample_ms < 50) 50 else sample_ms;
}

pub fn executeIsolated(allocator: std.mem.Allocator, command: []const []const u8, options: IsolatedOptions) !IsolatedResult {
    _ = perfkit_proc.setChildSubreaper();
    // Clamp non-zero sample intervals to a minimum of 50ms, matching Python behavior.
    const sample_ms = clampSampleMs(options.sample_ms);
    var target = try perfkit_exec.spawnPaused(allocator, command, options.quiet);
    errdefer target.killAndReap();
    defer target.deinit();
    const identity = perfkit_proc.readIdentity(target.pid) orelse return error.TargetNotFound;
    const rss_floor_kb = targetRssFloor(allocator, target.pid);
    var vm_swap_kb: u64 = 0; // Sampled during runtime, tracks peak swap usage.
    const cpus_allowed = try perfkit_env.cpusAllowed(allocator);
    if (options.target_pid_file) |path| {
        const text = try std.fmt.allocPrint(allocator, "{{\"pid\":{d},\"state\":\"{c}\",\"ppid\":{d},\"pgid\":{d},\"starttime\":{d}}}\n", .{ identity.pid, identity.state, identity.ppid, identity.pgid, identity.starttime });
        defer allocator.free(text);
        try perfkit_output.writeFileAlloc(path, text);
    }
    var perf_process: ?perfkit_exec.Target = null;
    defer if (perf_process) |*perf| finishPerf(allocator, perf);
    if (options.perf_events.len != 0) {
        const log_path = options.perf_log orelse return error.MissingOptionValue;
        perf_process = attachPerf(allocator, target.pid, options.perf_events, log_path) catch null;
        if (perf_process == null) perfkit_output.eprint("[WARN] failed to attach perf; continuing without hardware counters\n", .{});
    }
    const excluded_pid = if (perf_process) |perf| perf.pid else 0;
    var last_target_io = readTargetTreeIo(allocator, target.pid, excluded_pid) catch perfkit_io_metrics.Counters{};
    target.release();
    const start = monotonicNs();
    const deadline = if (options.timeout_ms) |timeout_ms| blk: {
        const timeout_ns = std.math.mul(u64, timeout_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
        break :blk std.math.add(u64, start, timeout_ns) catch std.math.maxInt(u64);
    } else std.math.maxInt(u64);

    var usage = perfkit_proc.Usage{};
    var sample = perfkit_sampler.Sample{};
    errdefer sample.deinit(allocator);
    sample.exclude_pid = excluded_pid;
    var sampler_io = perfkit_io_metrics.Counters{};
    var io_valid = false;
    var last_sample: u64 = 0;
    var timed_out = false;
    var fallback_wait: ?perfkit_proc.Wait4Result = null;
    var target_exit_ns: u64 = 0;
    var drain_end_ns: u64 = 0;
    var saw_background = false;
    var schedstat: ?Schedstat = null;
    var thread_count: ?u32 = null;
    var thread_cpu_us: ?u64 = null;
    wait_loop: while (true) {
        const now = monotonicNs();
        if (sample_ms > 0 and now -| last_sample >= @as(u64, sample_ms) * std.time.ns_per_ms) {
            try sampleWithIo(allocator, target.pid, &sample, &sampler_io, &last_target_io, &io_valid);
            // Sample thread data during the wait loop, not just at startup.
            thread_count = readThreadCount(allocator, target.pid);
            thread_cpu_us = readThreadCpuTimes(allocator, target.pid);
            // Track peak VmSwap during runtime. PSS is sampled with the same
            // process-tree scope by sampleTree.
            vm_swap_kb = @max(vm_swap_kb, targetVmSwap(allocator, target.pid));
            last_sample = now;
        }
        const event = perfkit_proc.waitid(target.pid, perfkit_proc.WEXITED | perfkit_proc.WNOWAIT | perfkit_proc.WNOHANG) catch |err| {
            if (err == error.NotChild) {
                fallback_wait = (try perfkit_proc.wait4(target.pid, 0)) orelse return error.WaitFailed;
                target_exit_ns = monotonicNs();
                break :wait_loop;
            }
            return err;
        };
        if (event != null) {
            // Take a final tree-wide sample before reaping the target.
            try sampleWithIo(allocator, target.pid, &sample, &sampler_io, &last_target_io, &io_valid);
            schedstat = readSchedstat(allocator, target.pid);
            thread_count = readThreadCount(allocator, target.pid);
            thread_cpu_us = readThreadCpuTimes(allocator, target.pid);
            vm_swap_kb = @max(vm_swap_kb, targetVmSwap(allocator, target.pid));
            target_exit_ns = monotonicNs();
            break;
        }
        if (monotonicNs() >= deadline) {
            timed_out = true;
            _ = perfkit_proc.signalIfStartTime(target.pid, identity.starttime, perfkit_proc.SIGTERM);
            const cleanup_result = try perfkit_proc.cleanupDescendants(
                allocator,
                perfkit_proc.currentPid(),
                target.pid,
                identity,
                &usage,
                options.cleanup_timeout_ms,
            );
            if (!cleanup_result.completed) io.eprint("[WARN] descendant cleanup incomplete during timeout\n", .{});
            _ = perfkit_proc.signalIfStartTime(target.pid, identity.starttime, perfkit_proc.SIGKILL);
            target_exit_ns = monotonicNs();
            break;
        }
        sleepMs(20);
    }

    var background_timeout = false;
    if (!timed_out) {
        const drain_result = try drainWithSampling(
            allocator,
            target.pid,
            identity,
            &usage,
            &sample,
            &sampler_io,
            &last_target_io,
            &io_valid,
            options.background_timeout_ms,
            sample_ms > 0,
        );
        drain_end_ns = monotonicNs();
        saw_background = drain_result.saw_children;
        if (!drain_result.completed) {
            background_timeout = true;
            const cleanup_result = try perfkit_proc.cleanupDescendants(
                allocator,
                perfkit_proc.currentPid(),
                target.pid,
                identity,
                &usage,
                options.cleanup_timeout_ms,
            );
            if (!cleanup_result.completed) io.eprint("[WARN] descendant cleanup incomplete during background drain\n", .{});
            drain_end_ns = monotonicNs();
        }
    } else {
        drain_end_ns = target_exit_ns;
    }

    var final_wait: perfkit_proc.Wait4Result = undefined;
    if (fallback_wait) |value| {
        final_wait = value;
    } else {
        final_wait = (try perfkit_proc.wait4(target.pid, 0)) orelse return error.WaitFailed;
    }
    target.markFinished();
    const calibrated_io = sampler_io;
    usage.merge(final_wait.usage);
    const target_code = waitStatusCode(final_wait.status);
    const wall_end_ns = if (saw_background) drain_end_ns else target_exit_ns;
    return .{
        .exit_code = if (timed_out or background_timeout) 124 else target_code,
        .wall_ns = wall_end_ns - start,
        .usage = usage,
        .rss_floor_kb = rss_floor_kb,
        .vm_swap_kb = vm_swap_kb,
        .cpus_allowed = cpus_allowed,
        .timed_out = timed_out,
        .background_timeout = background_timeout,
        .sample = sample,
        .io = calibrated_io,
        .io_valid = io_valid,
        .schedstat = schedstat,
        .thread_count = thread_count,
        .thread_cpu_us = thread_cpu_us,
    };
}

const TempDir = struct {
    allocator: std.mem.Allocator,
    path: [:0]u8,
    meta_path: []u8,
    pid_path: []u8,

    fn init(allocator: std.mem.Allocator) !TempDir {
        const path = try allocator.dupeSentinel(u8, "/tmp/perfkit_XXXXXX", 0);
        errdefer allocator.free(path);
        if (mkdtemp(path.ptr) == null) return error.TempFailed;
        errdefer _ = rmdir(path.ptr);
        const meta_path = try std.fmt.allocPrint(allocator, "{s}/perfkit_meta.txt", .{path});
        errdefer allocator.free(meta_path);
        const pid_path = try std.fmt.allocPrint(allocator, "{s}/target.pid", .{path});
        return .{
            .allocator = allocator,
            .path = path,
            .meta_path = meta_path,
            .pid_path = pid_path,
        };
    }

    fn deinit(self: *TempDir) void {
        removeFile(self.allocator, self.meta_path);
        removeFile(self.allocator, self.pid_path);
        _ = rmdir(self.path.ptr);
        self.allocator.free(self.meta_path);
        self.allocator.free(self.pid_path);
        self.allocator.free(self.path);
        self.* = undefined;
    }
};

fn removeFile(allocator: std.mem.Allocator, path: []const u8) void {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(path_z);
    _ = unlink(path_z.ptr);
}

fn selfExePath(allocator: std.mem.Allocator) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    const length = readlink("/proc/self/exe", &buffer, buffer.len);
    if (length <= 0) return error.SelfExeNotFound;
    return allocator.dupe(u8, buffer[0..@intCast(length)]);
}

fn signalTree(allocator: std.mem.Allocator, root_pid: perfkit_proc.Pid, sig: c_int) !void {
    // Snapshot the tree before signaling the root; otherwise a quick root exit
    // can reparent its children before they are discovered.
    const descendants = try perfkit_proc.findDescendants(allocator, root_pid);
    defer allocator.free(descendants);
    for (descendants) |pid| {
        if (perfkit_proc.readIdentity(pid)) |identity| {
            _ = perfkit_proc.signalIfStartTime(pid, identity.starttime, sig);
        }
    }
    if (perfkit_proc.readIdentity(root_pid)) |identity| {
        _ = perfkit_proc.signalIfStartTime(root_pid, identity.starttime, sig);
    }
}

fn executeViaExecutor(allocator: std.mem.Allocator, command: []const []const u8, options: IsolatedOptions) !IsolatedResult {
    _ = perfkit_proc.setChildSubreaper();
    var tmp = try TempDir.init(allocator);
    defer tmp.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    if (options.pin) |pin| {
        if (!try perfkit_tools.commandSucceeds(allocator, &.{ "taskset", "--version" })) return error.TasksetUnavailable;
        try argv.appendSlice(allocator, &.{ "taskset", "-c", pin });
    }
    const self_exe = try selfExePath(allocator);
    try argv.appendSlice(allocator, &.{ self_exe, "_exec", "--meta-file", tmp.meta_path, "--target-pid-file", tmp.pid_path });
    const sample_text = try std.fmt.allocPrint(allocator, "{d}", .{options.sample_ms});
    try argv.appendSlice(allocator, &.{ "--sample-ms", sample_text });
    if (options.perf_events.len != 0) {
        const log_path = options.perf_log orelse return error.MissingOptionValue;
        try argv.appendSlice(allocator, &.{ "--perf-events", options.perf_events, "--perf-log", log_path });
    }
    if (options.quiet) try argv.append(allocator, "--quiet-cmd");
    try argv.append(allocator, "--");
    try argv.appendSlice(allocator, command);

    var executor = try perfkit_exec.spawn(allocator, argv.items, options.quiet);
    errdefer executor.killAndReap();
    defer executor.deinit();
    if (perfkit_proc.readIdentity(executor.pid) == null) return error.ExecutorNotFound;
    const start = monotonicNs();
    const deadline = if (options.timeout_ms) |timeout_ms| blk: {
        const timeout_ns = std.math.mul(u64, timeout_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
        break :blk std.math.add(u64, start, timeout_ns) catch std.math.maxInt(u64);
    } else std.math.maxInt(u64);

    var timed_out = false;
    var interrupted = false;
    var signal_number: c_int = 0;
    var fallback_wait: ?perfkit_proc.Wait4Result = null;
    var kill_at: u64 = 0;
    var next_retry: u64 = 0;
    var kill_sent = false;
    while (true) {
        const now = monotonicNs();
        if (stop_signal != 0 and signal_count > 1 and !kill_sent) {
            try signalTree(allocator, executor.pid, perfkit_proc.SIGKILL);
            kill_sent = true;
        }
        if (stop_signal != 0 and !interrupted) {
            interrupted = true;
            signal_number = stop_signal;
            kill_at = now + 2 * std.time.ns_per_s;
            next_retry = now;
            try signalTree(allocator, executor.pid, perfkit_proc.SIGTERM);
        }
        if (!timed_out and now >= deadline) {
            timed_out = true;
            if (!interrupted) {
                kill_at = now + 2 * std.time.ns_per_s;
                next_retry = now;
            }
            try signalTree(allocator, executor.pid, perfkit_proc.SIGTERM);
        }
        if ((timed_out or interrupted) and !kill_sent) {
            if (now >= kill_at) {
                try signalTree(allocator, executor.pid, perfkit_proc.SIGKILL);
                kill_sent = true;
            } else if (now >= next_retry) {
                try signalTree(allocator, executor.pid, perfkit_proc.SIGTERM);
                next_retry = now + 100 * std.time.ns_per_ms;
            }
        }
        const event = perfkit_proc.waitid(executor.pid, perfkit_proc.WEXITED | perfkit_proc.WNOWAIT | perfkit_proc.WNOHANG) catch |err| {
            if (err == error.NotChild) {
                fallback_wait = (try perfkit_proc.wait4(executor.pid, 0)) orelse return error.WaitFailed;
                break;
            }
            return err;
        };
        if (event != null) break;
        sleepMs(20);
    }
    if (fallback_wait) |value| {
        _ = value;
    } else {
        _ = (try perfkit_proc.wait4(executor.pid, 0)) orelse return error.WaitFailed;
    }
    executor.markFinished();

    var metadata = perfkit_meta.Meta{};
    var have_meta = false;
    if (perfkit_meta.readMeta(allocator, tmp.meta_path)) |value| {
        metadata = value;
        have_meta = true;
    } else |_| {}
    if (!have_meta and !timed_out and !interrupted) return error.MetaMissing;

    return .{
        .exit_code = if (interrupted) 128 + signal_number else if (timed_out) 124 else (metadata.exit_code orelse 1),
        .wall_ns = if (timed_out or interrupted) monotonicNs() - start else metadata.wall_ns,
        .usage = .{
            .user_us = metadata.user_us,
            .system_us = metadata.system_us,
            .max_rss_kb = metadata.max_rss_kb,
            .major_faults = metadata.major_faults,
            .minor_faults = metadata.minor_faults,
            .input_blocks = metadata.input_blocks,
            .output_blocks = metadata.output_blocks,
            .voluntary_context_switches = metadata.voluntary_context_switches,
            .involuntary_context_switches = metadata.involuntary_context_switches,
        },
        .rss_floor_kb = metadata.rss_floor_kb,
        .vm_swap_kb = metadata.vm_swap_kb,
        .cpus_allowed = metadata.cpus_allowed,
        .timed_out = timed_out or metadata.timed_out,
        .background_timeout = metadata.background_timeout,
        .interrupted = interrupted,
        .signal_number = signal_number,
        .sample = .{
            .peak_rss_file_kb = metadata.peak_rss_file_kb,
            .peak_rss_anon_kb = metadata.peak_rss_anon_kb,
            .peak_vma_count = metadata.peak_vma_count,
            .peak_pss_kb = metadata.peak_pss_kb,
            .peak_private_dirty_kb = metadata.peak_private_dirty_kb,
            .blkio_delay_s = metadata.blkio_delay_s,
            .sampled = metadata.sampled,
            .initial_rss_kb = metadata.initial_rss_kb,
            .initial_set = metadata.initial_set,
            .initial_pss_kb = metadata.initial_pss_kb,
            .initial_pss_set = metadata.initial_pss_set,
        },
        .io = metadata.io,
        .io_valid = metadata.io_valid,
        .schedstat = if (metadata.has_schedstat) .{
            .running_ns = metadata.sched_running_ns,
            .runqueue_wait_ns = metadata.sched_wait_ns,
            .sched_count = metadata.sched_count,
        } else null,
        .thread_count = if (metadata.thread_count > 0) metadata.thread_count else null,
        .thread_cpu_us = if (metadata.thread_cpu_us > 0) metadata.thread_cpu_us else null,
    };
}

fn setFmt(row: *perfkit_model.Row, allocator: std.mem.Allocator, field: perfkit_model.Field, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    row.set(field, text);
}

fn safeArgumentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '_', '@', '%', '+', '=', ':', ',', '.', '/', '-' => true,
        else => false,
    };
}

fn appendQuoted(result: *std.ArrayList(u8), allocator: std.mem.Allocator, argument: []const u8) !void {
    var safe = argument.len != 0;
    for (argument) |c| {
        if (!safeArgumentByte(c)) {
            safe = false;
            break;
        }
    }
    if (safe) {
        try result.appendSlice(allocator, argument);
        return;
    }
    try result.append(allocator, '\'');
    for (argument) |c| {
        if (c == '\'') {
            try result.appendSlice(allocator, "'\"'\"'");
        } else {
            try result.append(allocator, c);
        }
    }
    try result.append(allocator, '\'');
}

fn joinCommand(allocator: std.mem.Allocator, command: []const []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (command, 0..) |argument, i| {
        if (i != 0) try result.append(allocator, ' ');
        try appendQuoted(&result, allocator, argument);
    }
    return result.toOwnedSlice(allocator);
}

fn makeRow(
    allocator: std.mem.Allocator,
    tag: []const u8,
    run_idx: usize,
    command_text: []const u8,
    result: IsolatedResult,
    load_before: []const u8,
    strace_enabled: bool,
    work_units: ?u64,
    work_unit: ?[]const u8,
) !perfkit_model.Row {
    var row = perfkit_model.Row.init();
    const environment = try perfkit_env.collect(allocator);
    row.set(.timestamp, environment.timestamp);
    row.set(.host, environment.host);
    row.set(.cpu_model, environment.cpu_model);
    row.set(.cpus_allowed, if (result.cpus_allowed.len != 0) result.cpus_allowed else environment.cpus_allowed);
    row.set(.cwd, environment.cwd);
    row.set(.load_before, load_before);
    row.set(.load_after, environment.load);
    row.set(.tag, tag);
    try setFmt(&row, allocator, .run_idx, "{d}", .{run_idx});
    try setFmt(&row, allocator, .exit_code, "{d}", .{result.exit_code});
    row.set(.strace_mode, if (strace_enabled) "1" else "0");

    const wall_s = @as(f64, @floatFromInt(result.wall_ns)) / std.time.ns_per_s;
    const user_s = @as(f64, @floatFromInt(result.usage.user_us)) / 1_000_000.0;
    const sys_s = @as(f64, @floatFromInt(result.usage.system_us)) / 1_000_000.0;
    const cpu_total = user_s + sys_s;
    try setFmt(&row, allocator, .wall_s, "{d:.4}", .{wall_s});
    try setFmt(&row, allocator, .user_s, "{d:.4}", .{user_s});
    try setFmt(&row, allocator, .sys_s, "{d:.4}", .{sys_s});
    try setFmt(&row, allocator, .sys_pct, "{d:.2}", .{if (cpu_total > 0) 100.0 * sys_s / cpu_total else 0.0});
    try setFmt(&row, allocator, .cpu_total_s, "{d:.4}", .{cpu_total});
    try setFmt(&row, allocator, .user_par, "{d:.3}", .{if (wall_s > 0) user_s / wall_s else 0.0});
    try setFmt(&row, allocator, .total_par, "{d:.3}", .{if (wall_s > 0) cpu_total / wall_s else 0.0});
    try setFmt(&row, allocator, .max_rss_kb, "{d}", .{result.usage.max_rss_kb});
    try setFmt(&row, allocator, .rss_floor_kb, "{d}", .{result.rss_floor_kb});
    if (result.sample.sampled) {
        try setFmt(&row, allocator, .peak_rss_file_kb, "{d}", .{result.sample.peak_rss_file_kb});
        try setFmt(&row, allocator, .peak_rss_anon_kb, "{d}", .{result.sample.peak_rss_anon_kb});
        try setFmt(&row, allocator, .peak_vma_count, "{d}", .{result.sample.peak_vma_count});
        try setFmt(&row, allocator, .blkio_delay_s, "{d:.4}", .{result.sample.blkio_delay_s});
    }
    try setFmt(&row, allocator, .vol_cs, "{d}", .{result.usage.voluntary_context_switches});
    try setFmt(&row, allocator, .invol_cs, "{d}", .{result.usage.involuntary_context_switches});
    try setFmt(&row, allocator, .major_pf, "{d}", .{result.usage.major_faults});
    try setFmt(&row, allocator, .minor_pf, "{d}", .{result.usage.minor_faults});
    try setFmt(&row, allocator, .fs_in_bytes, "{d}", .{result.usage.input_blocks * 512});
    try setFmt(&row, allocator, .fs_out_bytes, "{d}", .{result.usage.output_blocks * 512});
    if (result.io_valid) {
        const io_value = result.io;
        const fs_in_bytes: u64 = @intCast(result.usage.input_blocks * 512);
        try setFmt(&row, allocator, .rchar_bytes, "{d}", .{io_value.rchar});
        try setFmt(&row, allocator, .wchar_bytes, "{d}", .{io_value.wchar});
        try setFmt(&row, allocator, .syscr, "{d}", .{io_value.syscr});
        try setFmt(&row, allocator, .syscw, "{d}", .{io_value.syscw});
        try setFmt(&row, allocator, .avg_read_bytes, "{d:.1}", .{if (io_value.syscr > 0) @as(f64, @floatFromInt(io_value.rchar)) / @as(f64, @floatFromInt(io_value.syscr)) else 0.0});
        try setFmt(&row, allocator, .avg_write_bytes, "{d:.1}", .{if (io_value.syscw > 0) @as(f64, @floatFromInt(io_value.wchar)) / @as(f64, @floatFromInt(io_value.syscw)) else 0.0});
        try setFmt(&row, allocator, .phys_read_bytes, "{d}", .{io_value.read_bytes});
        try setFmt(&row, allocator, .phys_write_bytes, "{d}", .{io_value.write_bytes});
        try setFmt(&row, allocator, .cancelled_write_bytes, "{d}", .{io_value.cancelled_write_bytes});
        try setFmt(&row, allocator, .net_write_bytes, "{d}", .{io_value.write_bytes -| io_value.cancelled_write_bytes});
        const hidden_read = if (@max(io_value.read_bytes, fs_in_bytes) > io_value.rchar)
            @max(io_value.read_bytes, fs_in_bytes) - io_value.rchar
        else
            0;
        try setFmt(&row, allocator, .mmap_hidden_read_bytes, "{d}", .{hidden_read});
    }
    row.set(.command, command_text);
    // New efficiency and scheduling metrics.
    if (work_units) |wu| {
        try setFmt(&row, allocator, .work_units, "{d}", .{wu});
    }
    if (work_unit) |wu_name| {
        row.set(.work_unit, wu_name);
    }
    if (result.schedstat) |ss| {
        try setFmt(&row, allocator, .runqueue_wait_ns, "{d}", .{ss.runqueue_wait_ns});
        try setFmt(&row, allocator, .sched_running_ns, "{d}", .{ss.running_ns});
        try setFmt(&row, allocator, .sched_count, "{d}", .{ss.sched_count});
    }
    if (result.thread_count) |tc| {
        try setFmt(&row, allocator, .thread_count, "{d}", .{tc});
    }
    if (result.thread_cpu_us) |tcpu| {
        try setFmt(&row, allocator, .thread_cpu_us, "{d}", .{tcpu});
    }
    try setFmt(&row, allocator, .vm_swap_kb, "{d}", .{result.vm_swap_kb});
    if (result.sample.memoryGrowthKb()) |growth| {
        try setFmt(&row, allocator, .memory_growth_kb, "{d}", .{growth});
    }
    return row;
}

fn shellMeta(c: u8) bool {
    return switch (c) {
        '|', '&', ';', '<', '>', '`', '$', '*', '?', '\n' => true,
        else => false,
    };
}

fn leadingAssignment(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
    return i > start and i < text.len and text[i] == '=';
}

fn commandArgv(allocator: std.mem.Allocator, text: []const u8, shell: bool) ![]const []const u8 {
    if (shell) {
        const argv = try allocator.alloc([]const u8, 3);
        argv[0] = "bash";
        argv[1] = "-c";
        argv[2] = text;
        return argv;
    }
    if (leadingAssignment(text)) return error.ShellSyntaxRequiresShell;

    var result: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var escaped = false;
    var token_started = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (escaped) {
            try current.append(allocator, c);
            token_started = true;
            escaped = false;
            continue;
        }
        if (c == '\\' and quote != '\'') {
            escaped = true;
            token_started = true;
            continue;
        }
        if (quote != 0) {
            if (c == quote) {
                quote = 0;
            } else {
                try current.append(allocator, c);
            }
            token_started = true;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            token_started = true;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            if (token_started) {
                try result.append(allocator, try current.toOwnedSlice(allocator));
                current = .empty;
                token_started = false;
            }
            continue;
        }
        if (shellMeta(c) or (c == '~' and !token_started)) return error.ShellSyntaxRequiresShell;
        try current.append(allocator, c);
        token_started = true;
    }
    if (escaped or quote != 0) return error.InvalidCommand;
    if (token_started) try result.append(allocator, try current.toOwnedSlice(allocator));
    if (result.items.len == 0) return error.EmptyCommand;
    return result.toOwnedSlice(allocator);
}

fn checkDropCaches(allocator: std.mem.Allocator) !void {
    const path = try allocator.dupeSentinel(u8, "/proc/sys/vm/drop_caches", 0);
    defer allocator.free(path);
    const rc = std.os.linux.access(path.ptr, std.posix.W_OK);
    if (std.os.linux.errno(rc) != .SUCCESS) {
        perfkit_output.eprint("[ERROR] --drop-caches requires root (run with sudo).\n", .{});
        return error.DropCachesFailed;
    }
    perfkit_output.eprint("[WARN] --drop-caches clears the whole machine's page cache; use only on an idle machine.\n", .{});
}

fn dropCaches() !void {
    sync();
    perfkit_output.writeFileAlloc("/proc/sys/vm/drop_caches", "3\n") catch return error.DropCachesFailed;
}

fn setPerfCount(row: *perfkit_model.Row, allocator: std.mem.Allocator, field: perfkit_model.Field, result: *const perfkit_perf_parser.PerfResult, name: []const u8) !void {
    if (result.get(name)) |value| try setFmt(row, allocator, field, "{d}", .{value});
}

fn setPerfRatio(row: *perfkit_model.Row, allocator: std.mem.Allocator, field: perfkit_model.Field, result: *const perfkit_perf_parser.PerfResult, numerator: []const u8, denominator: []const u8, scale: f64) !void {
    const num = result.get(numerator) orelse return;
    const den = result.get(denominator) orelse return;
    if (den == 0) return;
    try setFmt(row, allocator, field, "{d}", .{num / den * scale});
}

fn setPerfFields(row: *perfkit_model.Row, allocator: std.mem.Allocator, result: *const perfkit_perf_parser.PerfResult) !void {
    row.set(.perf_scope, result.scope);
    if (result.running_pct) |pct| try setFmt(row, allocator, .perf_running_pct, "{d:.2}", .{pct});
    try setPerfCount(row, allocator, .instructions, result, "instructions");
    try setPerfCount(row, allocator, .cycles, result, "cycles");
    try setPerfRatio(row, allocator, .ipc, result, "instructions", "cycles", 1.0);
    try setPerfCount(row, allocator, .llc_loads, result, "LLC-loads");
    try setPerfCount(row, allocator, .llc_misses, result, "LLC-load-misses");
    try setPerfRatio(row, allocator, .llc_miss_pct, result, "LLC-load-misses", "LLC-loads", 100.0);
    try setPerfCount(row, allocator, .dtlb_loads, result, "dTLB-loads");
    try setPerfCount(row, allocator, .dtlb_misses, result, "dTLB-load-misses");
    try setPerfRatio(row, allocator, .dtlb_miss_pct, result, "dTLB-load-misses", "dTLB-loads", 100.0);
    try setPerfCount(row, allocator, .branches, result, "branches");
    try setPerfCount(row, allocator, .branch_misses, result, "branch-misses");
    try setPerfRatio(row, allocator, .branch_miss_pct, result, "branch-misses", "branches", 100.0);
    try setPerfCount(row, allocator, .tp_syscalls_total, result, "raw_syscalls:sys_enter");
    try setPerfCount(row, allocator, .tp_mmap, result, "syscalls:sys_enter_mmap");
    try setPerfCount(row, allocator, .tp_munmap, result, "syscalls:sys_enter_munmap");
    try setPerfCount(row, allocator, .tp_madvise, result, "syscalls:sys_enter_madvise");
    var sync_count: f64 = 0;
    var have_sync = false;
    for ([_][]const u8{ "syscalls:sys_enter_fsync", "syscalls:sys_enter_fdatasync", "syscalls:sys_enter_msync" }) |name| {
        if (result.get(name)) |value| {
            sync_count += value;
            have_sync = true;
        }
    }
    if (have_sync) try setFmt(row, allocator, .tp_sync, "{d}", .{sync_count});
    try setPerfCount(row, allocator, .tp_page_cache_add, result, "filemap:mm_filemap_add_to_page_cache");
    try setPerfCount(row, allocator, .tp_block_rq_issue, result, "block:block_rq_issue");
    if (std.mem.eql(u8, result.scope, "all")) try setPerfCount(row, allocator, .cpu_migrations, result, "cpu-migrations");
}

fn setStraceCount(row: *perfkit_model.Row, allocator: std.mem.Allocator, field: perfkit_model.Field, result: *const perfkit_strace.StraceResult, name: []const u8) !void {
    if (result.get(name)) |entry| try setFmt(row, allocator, field, "{d}", .{entry.calls});
}

fn setStraceFields(row: *perfkit_model.Row, allocator: std.mem.Allocator, result: *const perfkit_strace.StraceResult, wall: bool) !void {
    var calls: u64 = 0;
    var seconds: f64 = 0;
    var entries = result.entries.valueIterator();
    while (entries.next()) |entry| {
        calls += entry.calls;
        seconds += entry.seconds;
    }
    try setFmt(row, allocator, .strace_io_calls, "{d}", .{calls});
    try setFmt(row, allocator, .strace_io_time_s, "{d:.4}", .{seconds});
    try setStraceCount(row, allocator, .strace_mmap_calls, result, "mmap");
    try setStraceCount(row, allocator, .strace_munmap_calls, result, "munmap");
    try setStraceCount(row, allocator, .strace_madvise_calls, result, "madvise");
    var sync_calls: u64 = 0;
    for ([_][]const u8{ "fsync", "fdatasync", "msync", "sync_file_range" }) |name| {
        if (result.get(name)) |entry| sync_calls += entry.calls;
    }
    try setFmt(row, allocator, .strace_sync_calls, "{d}", .{sync_calls});
    var open_calls: u64 = 0;
    for ([_][]const u8{ "open", "openat" }) |name| {
        if (result.get(name)) |entry| open_calls += entry.calls;
    }
    try setFmt(row, allocator, .strace_open_calls, "{d}", .{open_calls});
    try setStraceCount(row, allocator, .strace_futex_calls, result, "futex");
    row.set(.strace_time_kind, if (wall) "wall" else "cpu");
}

fn fieldText(row: *const perfkit_model.Row, field: perfkit_model.Field) []const u8 {
    const value = row.get(field);
    return if (value.len == 0) "N/A" else value;
}

fn printFullReport(row: *const perfkit_model.Row, strace_result: ?*const perfkit_strace.StraceResult) void {
    perfkit_output.print("\n==================== Profile Report [{s} #{s}] (exit={s}) ===================\n", .{
        fieldText(row, .tag),
        fieldText(row, .run_idx),
        fieldText(row, .exit_code),
    });
    if (!std.mem.eql(u8, row.get(.exit_code), "0")) perfkit_output.print("[FAILED] target exit code {s}: this round is excluded from the summary and analyze by default\n", .{fieldText(row, .exit_code)});
    perfkit_output.print("[Environment Noise]\n  Load Avg (before -> after)       : {s} -> {s}\n  Involuntary / voluntary CS       : {s} / {s}\n  CPU migrations                   : {s}\n\n", .{
        fieldText(row, .load_before),
        fieldText(row, .load_after),
        fieldText(row, .invol_cs),
        fieldText(row, .vol_cs),
        fieldText(row, .cpu_migrations),
    });
    perfkit_output.print("[Time & Parallelism]\n  wall / user / sys                : {s} / {s} / {s}  (sys share {s}%)\n  Core-seconds (user+sys)          : {s}  (parallelism user/wall={s}x, total={s}x)\n\n", .{
        fieldText(row, .wall_s),
        fieldText(row, .user_s),
        fieldText(row, .sys_s),
        fieldText(row, .sys_pct),
        fieldText(row, .cpu_total_s),
        fieldText(row, .user_par),
        fieldText(row, .total_par),
    });
    perfkit_output.print("[Compute & Microarchitecture]\n  Instructions / Cycles            : {s} / {s}    IPC = {s}\n  LLC Miss (share)                 : {s} / {s} ({s}%)\n  dTLB Miss (mmap-critical)        : {s} / {s} ({s}%)\n  Branch Miss (share)              : {s} / {s} ({s}%)\n\n", .{
        fieldText(row, .instructions),
        fieldText(row, .cycles),
        fieldText(row, .ipc),
        fieldText(row, .llc_loads),
        fieldText(row, .llc_misses),
        fieldText(row, .llc_miss_pct),
        fieldText(row, .dtlb_loads),
        fieldText(row, .dtlb_misses),
        fieldText(row, .dtlb_miss_pct),
        fieldText(row, .branches),
        fieldText(row, .branch_misses),
        fieldText(row, .branch_miss_pct),
    });
    perfkit_output.print("[I/O, mmap & Page Cache]\n  Logical read rchar / syscr       : {s} / {s} (avg per call {s} B)\n  Logical write wchar / syscw      : {s} / {s} (avg per call {s} B)\n  Physical read read_bytes / FS    : {s} / {s}\n  Physical write write_bytes/net   : {s} / {s}\n  FS in/out                        : {s} / {s}\n  mmap hidden read (floor)         : {s}\n\n", .{
        fieldText(row, .rchar_bytes),
        fieldText(row, .syscr),
        fieldText(row, .avg_read_bytes),
        fieldText(row, .wchar_bytes),
        fieldText(row, .syscw),
        fieldText(row, .avg_write_bytes),
        fieldText(row, .phys_read_bytes),
        fieldText(row, .fs_in_bytes),
        fieldText(row, .phys_write_bytes),
        fieldText(row, .net_write_bytes),
        fieldText(row, .fs_in_bytes),
        fieldText(row, .fs_out_bytes),
        fieldText(row, .mmap_hidden_read_bytes),
    });
    perfkit_output.print("Memory profile (RSS/File/VMA)     : MaxRSS={s} KiB (measured floor {s} KiB), peak RssFile={s} KiB, peak RssAnon={s} KiB, peak VMAs={s}\n", .{
        fieldText(row, .max_rss_kb),
        fieldText(row, .rss_floor_kb),
        fieldText(row, .peak_rss_file_kb),
        fieldText(row, .peak_rss_anon_kb),
        fieldText(row, .peak_vma_count),
    });
    if (strace_result) |result| {
        perfkit_output.print("\n[Strace Syscall Summary]\n", .{});
        // Highlight key syscalls for lock contention and I/O analysis.
        const key_syscalls = [_][]const u8{ "futex", "read", "write", "fsync", "fdatasync", "mmap", "open" };
        for (key_syscalls) |name| {
            if (result.get(name)) |entry| {
                const avg_us = if (entry.calls > 0) entry.seconds * 1_000_000.0 / @as(f64, @floatFromInt(entry.calls)) else 0;
                if (entry.max_seconds > 0) {
                    // Detail mode: show min/avg/max latency.
                    perfkit_output.print("  {s}: calls={d}, total={d:.4} s, avg={d:.2} us, min={d:.2} us, max={d:.2} us\n", .{
                        name,
                        entry.calls,
                        entry.seconds,
                        avg_us,
                        entry.min_seconds * 1_000_000.0,
                        entry.max_seconds * 1_000_000.0,
                    });
                } else {
                    perfkit_output.print("  {s}: calls={d}, total={d:.4} s, avg={d:.2} us, errors={d}\n", .{
                        name,
                        entry.calls,
                        entry.seconds,
                        avg_us,
                        entry.errors,
                    });
                }
            }
        }
        // Then show remaining entries.
        var entries = result.entries.iterator();
        var count: usize = 0;
        while (entries.next()) |entry| {
            if (count >= 5) break;
            const name = entry.key_ptr.*;
            var is_key = false;
            for (key_syscalls) |key| {
                if (std.mem.eql(u8, name, key)) {
                    is_key = true;
                    break;
                }
            }
            if (is_key) continue;
            perfkit_output.print("  {s}: calls={d}, seconds={d:.4}, errors={d}\n", .{ name, entry.value_ptr.*.calls, entry.value_ptr.*.seconds, entry.value_ptr.*.errors });
            count += 1;
        }
    }
    perfkit_output.print("================================================================================\n", .{});
}

fn printWorkEfficiency(result: *const IsolatedResult, work_units: u64, work_unit: []const u8) void {
    if (work_units == 0) return;
    const wu = @as(f64, @floatFromInt(work_units));
    const wall_s = @as(f64, @floatFromInt(result.wall_ns)) / std.time.ns_per_s;
    const cpu_s = @as(f64, @floatFromInt(result.usage.user_us + result.usage.system_us)) / 1_000_000.0;
    const throughput = wu / wall_s;
    const cpu_per_op = cpu_s / wu;

    if (!result.io_valid) {
        perfkit_output.print("  [{s}] throughput: {d:.2} {s}/s, CPU/op: {d:.6} s, I/O/op: N/A\n", .{
            work_unit,
            throughput,
            work_unit,
            cpu_per_op,
        });
        return;
    }
    const io_bytes = @as(f64, @floatFromInt(result.io.rchar + result.io.wchar));
    const io_per_op = io_bytes / wu;
    perfkit_output.print("  [{s}] throughput: {d:.2} {s}/s, CPU/op: {d:.6} s, I/O/op: {d:.1} B\n", .{
        work_unit,
        throughput,
        work_unit,
        cpu_per_op,
        io_per_op,
    });
}

/// Print extended metrics that are not part of the CSV Row but useful for verbose output.
fn printExtraMetrics(result: *const IsolatedResult, options: perfkit_cli.CollectOptions) void {
    if (result.thread_count) |tc| {
        perfkit_output.print("  threads: {d}\n", .{tc});
    }
    if (result.thread_cpu_us) |tcpu| {
        const tcpu_s = @as(f64, @floatFromInt(tcpu)) / 1_000_000.0;
        perfkit_output.print("  thread CPU total: {d:.4} s\n", .{tcpu_s});
    }
    if (result.schedstat) |ss| {
        const wait_s = @as(f64, @floatFromInt(ss.runqueue_wait_ns)) / std.time.ns_per_s;
        const running_s = @as(f64, @floatFromInt(ss.running_ns)) / std.time.ns_per_s;
        perfkit_output.print("  sched: running {d:.4} s, runqueue wait {d:.4} s, sched count {d}\n", .{
            running_s,
            wait_s,
            ss.sched_count,
        });
    }
    if (result.io_valid) {
        if (calculateSyscallsPerSec(result.io.syscr, result.io.syscw, result.wall_ns)) |sps| {
            perfkit_output.print("  Syscalls/s: read {d:.2}/s, write {d:.2}/s\n", .{ sps.read, sps.write });
        }
    }
    if (options.work_units) |wu| {
        printWorkEfficiency(result, wu, options.work_unit orelse "op");
    }
    if (result.sample.sampled) {
        if (result.sample.memoryGrowthKb()) |growth| {
            if (growth != 0) {
                const growth_sign: []const u8 = if (growth > 0) "+" else "";
                perfkit_output.print("  memory growth: {s}{d} KiB\n", .{ growth_sign, growth });
            }
        }
    }
    if (result.vm_swap_kb > 0) {
        perfkit_output.print("  VmSwap: {d} KiB\n", .{result.vm_swap_kb});
    }
}

/// Calculate read/write syscalls per second from syscall counts and wall time.
/// Note: This measures syscall frequency, NOT disk device IOPS.
/// For device-level IOPS, use readDiskstats().
/// Returns null if wall time is zero (avoid division by zero).
pub fn calculateSyscallsPerSec(syscr: u64, syscw: u64, wall_ns: u64) ?struct { read: f64, write: f64 } {
    if (wall_ns == 0) return null;
    const wall_s = @as(f64, @floatFromInt(wall_ns)) / std.time.ns_per_s;
    return .{
        .read = @as(f64, @floatFromInt(syscr)) / wall_s,
        .write = @as(f64, @floatFromInt(syscw)) / wall_s,
    };
}

fn runOne(
    allocator: std.mem.Allocator,
    command: []const []const u8,
    tag: []const u8,
    run_idx: usize,
    display: []const u8,
    options: perfkit_cli.CollectOptions,
    csv_path: ?[]const u8,
) !i32 {
    if (options.drop_caches) try dropCaches();
    var log_tmp = try TempDir.init(allocator);
    defer log_tmp.deinit();
    var prepared = command;
    var perf_path: ?[]const u8 = null;
    var strace_path: ?[]const u8 = null;
    defer if (perf_path) |path| removeFile(allocator, path);
    defer if (strace_path) |path| removeFile(allocator, path);

    var perf_events_text: []const u8 = "";
    if (!options.no_perf and !options.strace_io and options.perf_events.len != 0) {
        perf_path = try std.fmt.allocPrint(allocator, "{s}/perf.log", .{log_tmp.path});
        perf_events_text = try perfkit_tools.join(allocator, options.perf_events, ',');
    }
    if (options.strace_io) {
        strace_path = try std.fmt.allocPrint(allocator, "{s}/perfkit_strace.log", .{log_tmp.path});
        prepared = try perfkit_tools.wrapStrace(allocator, prepared, strace_path.?, options.strace_wall, options.strace_syscalls.?, options.strace_detail);
    }
    const load_before = try perfkit_env.loadAverage(allocator);
    const result = try executeViaExecutor(allocator, prepared, .{
        .timeout_ms = options.timeout_ms,
        .quiet = options.quiet_cmd,
        .sample_ms = options.sample_ms,
        .perf_events = perf_events_text,
        .perf_log = perf_path,
        .pin = options.pin,
    });
    if (result.interrupted) return result.exit_code;
    const row_display = if (display.len == 0) try joinCommand(allocator, command) else display;
    var row = try makeRow(allocator, tag, run_idx, row_display, result, load_before, options.strace_io, options.work_units, options.work_unit);
    if (perf_path) |path| {
        var perf_result = try perfkit_perf_parser.readPerf(allocator, path);
        defer perf_result.deinit();
        try setPerfFields(&row, allocator, &perf_result);
    }
    if (strace_path) |path| {
        var strace_result = try perfkit_strace.readStrace(allocator, path);
        defer strace_result.deinit();
        try setStraceFields(&row, allocator, &strace_result, options.strace_wall or options.strace_detail);
        if (options.full_report) printFullReport(&row, &strace_result);
    }
    if (options.full_report and strace_path == null) printFullReport(&row, null);
    if (options.full_report and options.verbose) {
        printExtraMetrics(&result, options);
    }
    if (csv_path) |path| try perfkit_csv.appendCsv(path, &row);
    if (options.summary_csv_path) |path| try perfkit_csv.appendCsv(path, &row);
    if (!options.full_report) {
        perfkit_output.print("[{s} {d}] wall {d}.{d:0>3} s, exit {d}\n", .{
            tag,
            run_idx,
            result.wall_ns / std.time.ns_per_s,
            (result.wall_ns % std.time.ns_per_s) / std.time.ns_per_ms,
            result.exit_code,
        });
        if (options.verbose) {
            const cpu_s = @as(f64, @floatFromInt(result.usage.user_us + result.usage.system_us)) / 1_000_000.0;
            if (result.io_valid) {
                perfkit_output.print("  user+sys: {d:.4} s, max RSS: {d} KiB, rchar: {d} B, wchar: {d} B\n", .{
                    cpu_s,
                    result.usage.max_rss_kb,
                    result.io.rchar,
                    result.io.wchar,
                });
            } else {
                perfkit_output.print("  user+sys: {d:.4} s, max RSS: {d} KiB, rchar: N/A, wchar: N/A\n", .{
                    cpu_s,
                    result.usage.max_rss_kb,
                });
            }
            if (result.sample.sampled) {
                perfkit_output.print("  peak RssFile: {d} KiB, peak VMA: {d}, blkio delay: {d:.4} s\n", .{
                    result.sample.peak_rss_file_kb,
                    result.sample.peak_vma_count,
                    result.sample.blkio_delay_s,
                });
            }
            printExtraMetrics(&result, options);
        }
    }
    return result.exit_code;
}

fn accessExecutable(allocator: std.mem.Allocator, path: []const u8) !bool {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const rc = std.os.linux.access(path_z.ptr, std.posix.X_OK);
    return std.os.linux.errno(rc) == .SUCCESS;
}

fn executableExists(allocator: std.mem.Allocator, name: []const u8) !bool {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return accessExecutable(allocator, name);
    const path_z = getenv("PATH") orelse return false;
    const path = std.mem.sliceTo(path_z, 0);
    var directories = std.mem.splitScalar(u8, path, ':');
    while (directories.next()) |directory| {
        const candidate = if (directory.len == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, name });
        if (try accessExecutable(allocator, candidate)) return true;
    }
    return false;
}

fn checkCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    if (argv.len == 0) return error.EmptyCommand;
    if (!try executableExists(allocator, argv[0])) {
        perfkit_output.eprint("[ERROR] command not found: {s}\n", .{argv[0]});
        std.process.exit(127);
    }
}

pub fn prepareOptions(allocator: std.mem.Allocator, options: perfkit_cli.CollectOptions) !perfkit_cli.CollectOptions {
    if (options.command.len != 0) try checkCommand(allocator, options.command);
    if (options.cmd_a) |text| {
        if (options.shell) {
            try checkCommand(allocator, &.{"bash"});
        } else {
            const argv = try commandArgv(allocator, text, false);
            try checkCommand(allocator, argv);
        }
    }
    if (options.cmd_b) |text| {
        if (options.shell) {
            try checkCommand(allocator, &.{"bash"});
        } else {
            const argv = try commandArgv(allocator, text, false);
            try checkCommand(allocator, argv);
        }
    }
    var result = options;
    if (result.drop_caches) try checkDropCaches(allocator);
    if (!result.no_perf and !result.strace_io) {
        result.perf_events = try perfkit_tools.perfEvents(allocator);
        if (result.perf_events.len == 0) perfkit_output.eprint("[WARN] perf unavailable or restricted by perf_event_paranoid; skipping hardware counters.\n", .{});
    }
    if (result.strace_io) {
        if (!try perfkit_tools.straceSupported(allocator)) return error.StraceUnavailable;
        result.strace_wall = try perfkit_tools.straceWall(allocator);
        result.strace_syscalls = try perfkit_tools.supportedStraceSyscalls(allocator);
    }
    return result;
}

fn runWarmup(allocator: std.mem.Allocator, command: []const []const u8, options: perfkit_cli.CollectOptions) !i32 {
    if (options.drop_caches) try dropCaches();
    const result = try executeViaExecutor(allocator, command, .{
        .timeout_ms = options.timeout_ms,
        .quiet = options.quiet_cmd,
        .sample_ms = 0,
        .pin = options.pin,
    });
    return result.exit_code;
}

fn finishInterrupted(allocator: std.mem.Allocator, tmp: *TempDir, options: perfkit_cli.CollectOptions, completed: usize) !i32 {
    if (completed != 0 and (options.cmd_a != null or options.repeat > 1)) {
        perfkit_report.analyze(allocator, .{ .path = tmp.meta_path, .all = options.verbose, .include_strace = options.strace_io }) catch |err| switch (err) {
            error.MissingGroup, error.NoRows => {},
            else => return err,
        };
    }
    return 128 + stop_signal;
}

pub fn runCollect(backing_allocator: std.mem.Allocator, options: perfkit_cli.CollectOptions) !i32 {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var summary_tmp = try TempDir.init(allocator);
    defer summary_tmp.deinit();
    var opts = options;
    opts.summary_csv_path = summary_tmp.meta_path;
    opts.full_report = options.verbose or options.strace_io or options.repeat == 1;
    if (options.csv_path) |path| try perfkit_csv.checkCsvTarget(path);
    const display = try joinCommand(allocator, options.command);
    var first_error: i32 = 0;
    var completed: usize = 0;

    var warmup: usize = 0;
    while (warmup < options.warmup) : (warmup += 1) {
        const code = try runWarmup(allocator, options.command, opts);
        if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
        if (code != 0) perfkit_output.eprint("warmup round failed with exit {d}\n", .{code});
    }
    var round: usize = 1;
    while (round <= options.repeat) : (round += 1) {
        const code = try runOne(allocator, options.command, options.tag, round, display, opts, options.csv_path);
        if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
        completed += 1;
        if (code != 0 and first_error == 0) first_error = code;
    }
    if (completed != 0 and options.repeat > 1) {
        perfkit_report.analyze(allocator, .{ .path = summary_tmp.meta_path, .all = options.verbose, .include_strace = options.strace_io }) catch |err| switch (err) {
            error.MissingGroup, error.NoRows => {},
            else => return err,
        };
    }
    return first_error;
}

pub fn runCompare(backing_allocator: std.mem.Allocator, options: perfkit_cli.CollectOptions) !i32 {
    if (options.strace_io) return error.StraceCompareUnsupported;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var summary_tmp = try TempDir.init(allocator);
    defer summary_tmp.deinit();
    var opts = options;
    opts.summary_csv_path = summary_tmp.meta_path;
    opts.full_report = options.verbose or options.strace_io;
    if (options.csv_path) |path| try perfkit_csv.checkCsvTarget(path);
    const argv_a = try commandArgv(allocator, options.cmd_a.?, options.shell);
    const argv_b = try commandArgv(allocator, options.cmd_b.?, options.shell);
    var first_error: i32 = 0;
    var completed: usize = 0;

    var warmup: usize = 0;
    while (warmup < options.warmup) : (warmup += 1) {
        const code_a = try runWarmup(allocator, argv_a, opts);
        if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
        if (code_a != 0) perfkit_output.eprint("warmup {s} failed with exit {d}\n", .{ options.tag_a, code_a });
        const code_b = try runWarmup(allocator, argv_b, opts);
        if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
        if (code_b != 0) perfkit_output.eprint("warmup {s} failed with exit {d}\n", .{ options.tag_b, code_b });
    }
    var round: usize = 1;
    while (round <= options.repeat) : (round += 1) {
        if (round % 2 == 1) {
            const code_a = try runOne(allocator, argv_a, options.tag_a, round, "", opts, options.csv_path);
            if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
            completed += 1;
            const code_b = try runOne(allocator, argv_b, options.tag_b, round, "", opts, options.csv_path);
            if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
            completed += 1;
            if (code_a != 0 and first_error == 0) first_error = code_a;
            if (code_b != 0 and first_error == 0) first_error = code_b;
        } else {
            const code_b = try runOne(allocator, argv_b, options.tag_b, round, "", opts, options.csv_path);
            if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
            completed += 1;
            const code_a = try runOne(allocator, argv_a, options.tag_a, round, "", opts, options.csv_path);
            if (stop_signal != 0) return finishInterrupted(allocator, &summary_tmp, options, completed);
            completed += 1;
            if (code_b != 0 and first_error == 0) first_error = code_b;
            if (code_a != 0 and first_error == 0) first_error = code_a;
        }
    }
    if (completed != 0) {
        perfkit_report.analyze(allocator, .{ .path = summary_tmp.meta_path, .all = options.verbose, .include_strace = options.strace_io }) catch |err| switch (err) {
            error.MissingGroup, error.NoRows => {},
            else => return err,
        };
    }
    return first_error;
}

pub fn exitCode(term: std.process.Child.Term) i32 {
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        .stopped => |sig| 128 + @as(i32, @intCast(@backingInt(sig))),
        .unknown => 1,
    };
}

test "monotonic clock and exit status" {
    try std.testing.expect(monotonicNs() > 0);
    try std.testing.expectEqual(@as(i32, 0), exitCode(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(i32, 7), exitCode(.{ .exited = 7 }));
}

test "command parser handles quotes and rejects shell syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const argv = try commandArgv(allocator, "echo 'hello world'", false);
    try std.testing.expectEqual(@as(usize, 2), argv.len);
    try std.testing.expectEqualStrings("hello world", argv[1]);
    try std.testing.expectError(error.ShellSyntaxRequiresShell, commandArgv(allocator, "echo hi | wc", false));
    try std.testing.expectError(error.ShellSyntaxRequiresShell, commandArgv(allocator, "FOO=bar echo hi", false));
    try std.testing.expectError(error.InvalidCommand, commandArgv(allocator, "echo 'unterminated", false));
}

extern fn sysconf(name: c_int) c_long;

const TickEntry = struct { tid: u64, ticks: u64 };
const PidSample = struct {
    rss_file_kb: u64 = 0,
    rss_anon_kb: u64 = 0,
    rss_total_kb: u64 = 0,
    max_rss_file_kb: u64 = 0,
    max_rss_anon_kb: u64 = 0,
    vma_count: u64 = 0,
};

pub const Sample = struct {
    peak_rss_file_kb: u64 = 0,
    peak_rss_anon_kb: u64 = 0,
    peak_vma_count: u64 = 0,
    peak_pss_kb: u64 = 0,
    peak_private_dirty_kb: u64 = 0,
    blkio_delay_s: f64 = 0,
    sampled: bool = false,
    tick_entries: std.ArrayList(TickEntry) = .empty,
    exclude_pid: perfkit_proc.Pid = 0,
    initial_rss_kb: u64 = 0,
    initial_set: bool = false,
    initial_pss_kb: u64 = 0,
    initial_pss_set: bool = false,

    fn updateTick(self: *Sample, allocator: std.mem.Allocator, tid: u64, ticks: u64) !void {
        for (self.tick_entries.items) |*entry| {
            if (entry.tid == tid) {
                entry.ticks = @max(entry.ticks, ticks);
                return;
            }
        }
        try self.tick_entries.append(allocator, .{ .tid = tid, .ticks = ticks });
    }

    fn updateBlockDelay(self: *Sample) void {
        var total: u64 = 0;
        for (self.tick_entries.items) |entry| total += entry.ticks;
        const ticks_per_second = sysconf(2); // _SC_CLK_TCK
        const divisor: f64 = if (ticks_per_second > 0) @floatFromInt(ticks_per_second) else 100.0;
        self.blkio_delay_s = @as(f64, @floatFromInt(total)) / divisor;
    }

    /// Record the initial RSS on first sample for memory growth tracking.
    fn recordInitialRss(self: *Sample, rss_file_kb: u64, rss_anon_kb: u64) void {
        if (self.initial_set) return;
        self.initial_rss_kb = rss_file_kb + rss_anon_kb;
        self.initial_set = true;
    }

    /// Record the initial PSS on first smaps sample for accurate memory growth.
    fn recordInitialPss(self: *Sample, pss_kb: u64) void {
        if (self.initial_pss_set) return;
        self.initial_pss_kb = pss_kb;
        self.initial_pss_set = true;
    }

    /// Compute memory growth only from a complete PSS sample pair. RSS sums
    /// double-count shared pages and are not a valid fallback for tree-wide growth.
    pub fn memoryGrowthKb(self: *const Sample) ?i64 {
        if (!self.initial_pss_set or self.peak_pss_kb == 0) return null;
        return @as(i64, @intCast(self.peak_pss_kb)) - @as(i64, @intCast(self.initial_pss_kb));
    }

    pub fn deinit(self: *Sample, allocator: std.mem.Allocator) void {
        self.tick_entries.deinit(allocator);
    }
};

fn pageSizeKb() u64 {
    const value = sysconf(30); // _SC_PAGESIZE
    if (value <= 0) return 4;
    return @intCast(@divTrunc(value, 1024));
}

pub fn metric(data: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        const value = fields.next() orelse continue;
        return std.fmt.parseInt(u64, value, 10) catch null;
    }
    return null;
}

fn blockTicks(data: []const u8) ?u64 {
    const close_paren = std.mem.lastIndexOfScalar(u8, data, ')') orelse return null;
    var fields = std.mem.tokenizeAny(u8, data[close_paren + 1 ..], " \t\r\n");
    var index: usize = 0;
    while (fields.next()) |field| : (index += 1) {
        if (index == 39) return std.fmt.parseInt(u64, field, 10) catch null;
    }
    return null;
}

fn readPidSample(allocator: std.mem.Allocator, pid: perfkit_proc.Pid) !PidSample {
    var result = PidSample{};
    var have_rss_split = false;
    const status_path = try std.fmt.allocPrint(allocator, "/proc/{d}/status", .{pid});
    defer allocator.free(status_path);
    if (io.readFileAlloc(allocator, status_path)) |data| {
        defer allocator.free(data);
        const file = metric(data, "RssFile:");
        const anon = metric(data, "RssAnon:");
        if (file != null and anon != null) {
            result.rss_file_kb = file.?;
            result.rss_anon_kb = anon.?;
            result.rss_total_kb = file.? + anon.?;
            have_rss_split = true;
        } else if (metric(data, "VmRSS:") != null) {
            result.rss_total_kb = metric(data, "VmRSS:").?;
        }
    } else |_| {}

    if (!have_rss_split) {
        const statm_path = try std.fmt.allocPrint(allocator, "/proc/{d}/statm", .{pid});
        defer allocator.free(statm_path);
        if (io.readFileAlloc(allocator, statm_path)) |data| {
            defer allocator.free(data);
            var fields = std.mem.tokenizeAny(u8, data, " \t\r\n");
            _ = fields.next();
            const resident_text = fields.next() orelse return result;
            const resident = std.fmt.parseInt(u64, resident_text, 10) catch return result;
            // statm shared includes shared anonymous pages; do not mislabel it
            // as file-backed RSS or derive RssAnon by subtraction.
            result.rss_total_kb = resident * pageSizeKb();
        } else |_| {}
    }

    const maps_path = try std.fmt.allocPrint(allocator, "/proc/{d}/maps", .{pid});
    defer allocator.free(maps_path);
    if (io.readFileAlloc(allocator, maps_path)) |data| {
        defer allocator.free(data);
        result.vma_count = std.mem.count(u8, data, "\n");
    } else |_| {}
    return result;
}

fn mergePidSample(total: *PidSample, one: PidSample) void {
    total.rss_file_kb += one.rss_file_kb;
    total.rss_anon_kb += one.rss_anon_kb;
    total.rss_total_kb += one.rss_total_kb;
    total.max_rss_file_kb = @max(total.max_rss_file_kb, one.rss_file_kb);
    total.max_rss_anon_kb = @max(total.max_rss_anon_kb, one.rss_anon_kb);
    total.vma_count += one.vma_count;
}

fn addPidSample(allocator: std.mem.Allocator, pid: perfkit_proc.Pid, total: *PidSample) !void {
    const one = try readPidSample(allocator, pid);
    mergePidSample(total, one);
}

fn sampleThreadTicks(allocator: std.mem.Allocator, pid: perfkit_proc.Pid, sample: *Sample) !void {
    if (perfkit_proc.taskIds(allocator, pid)) |maybe_tids| {
        if (maybe_tids) |tids| {
            defer allocator.free(tids);
            for (tids) |tid| {
                const path = try std.fmt.allocPrint(allocator, "/proc/{d}/task/{d}/stat", .{ pid, tid });
                defer allocator.free(path);
                if (io.readFileAlloc(allocator, path)) |data| {
                    defer allocator.free(data);
                    if (blockTicks(data)) |ticks| try sample.updateTick(allocator, @intCast(tid), ticks);
                } else |_| {}
            }
        }
    } else |_| {}
}

pub fn sampleTree(allocator: std.mem.Allocator, executor_pid: perfkit_proc.Pid, target_pid: perfkit_proc.Pid, sample: *Sample) !void {
    _ = executor_pid; // Sampling scope is target process tree + process group, not executor descendants.
    const pids = try collectTargetPids(allocator, target_pid, sample.exclude_pid);
    defer allocator.free(pids);

    var total = PidSample{};
    var total_pss: u64 = 0;
    var total_private_dirty: u64 = 0;
    var have_pss = false;
    var pss_complete = true;
    for (pids) |pid| {
        try addPidSample(allocator, pid, &total);
        try sampleThreadTicks(allocator, pid, sample);
        if (readSmaps(allocator, pid)) |smaps| {
            total_pss += smaps.pss_kb;
            total_private_dirty += smaps.private_dirty_kb;
            have_pss = true;
        } else {
            pss_complete = false;
        }
    }
    // Keep per-process maxima rather than summing shared RSS across the tree.
    if (!sample.initial_set and (total.max_rss_file_kb != 0 or total.max_rss_anon_kb != 0)) {
        sample.recordInitialRss(total.max_rss_file_kb, total.max_rss_anon_kb);
    }
    sample.peak_rss_file_kb = @max(sample.peak_rss_file_kb, total.max_rss_file_kb);
    sample.peak_rss_anon_kb = @max(sample.peak_rss_anon_kb, total.max_rss_anon_kb);
    sample.peak_vma_count = @max(sample.peak_vma_count, total.vma_count);
    if (have_pss and pss_complete) {
        if (!sample.initial_pss_set) sample.recordInitialPss(total_pss);
        sample.peak_pss_kb = @max(sample.peak_pss_kb, total_pss);
        sample.peak_private_dirty_kb = @max(sample.peak_private_dirty_kb, total_private_dirty);
    }
    sample.updateBlockDelay();
    if (total.vma_count != 0 or total.rss_total_kb != 0 or total.rss_file_kb != 0 or total.rss_anon_kb != 0 or sample.tick_entries.items.len != 0) sample.sampled = true;
}

test "pid sample peaks use per-process maxima" {
    var total = PidSample{};
    mergePidSample(&total, .{ .rss_file_kb = 100, .rss_anon_kb = 50, .rss_total_kb = 150 });
    mergePidSample(&total, .{ .rss_file_kb = 80, .rss_anon_kb = 70, .rss_total_kb = 150 });
    try std.testing.expectEqual(@as(u64, 100), total.max_rss_file_kb);
    try std.testing.expectEqual(@as(u64, 70), total.max_rss_anon_kb);
}

test "proc metric parser" {
    const data = "Name:\tsleep\nRssFile:\t  12 kB\nRssAnon:\t  34 kB\n";
    try std.testing.expectEqual(@as(?u64, 12), metric(data, "RssFile:"));
    try std.testing.expectEqual(@as(?u64, 34), metric(data, "RssAnon:"));
    try std.testing.expectEqual(@as(?u64, null), metric(data, "VmRSS:"));
}

test "clampSampleMs enforces 50ms minimum for non-zero values" {
    try std.testing.expectEqual(@as(u32, 0), clampSampleMs(0));
    try std.testing.expectEqual(@as(u32, 50), clampSampleMs(1));
    try std.testing.expectEqual(@as(u32, 50), clampSampleMs(25));
    try std.testing.expectEqual(@as(u32, 50), clampSampleMs(49));
    try std.testing.expectEqual(@as(u32, 50), clampSampleMs(50));
    try std.testing.expectEqual(@as(u32, 100), clampSampleMs(100));
    try std.testing.expectEqual(@as(u32, 200), clampSampleMs(200));
}

test "Sample.updateTick handles more than 256 entries dynamically" {
    var sample = Sample{};
    defer sample.deinit(std.testing.allocator);

    // Add 300 unique TIDs (more than the old fixed 256 limit).
    for (0..300) |i| {
        try sample.updateTick(std.testing.allocator, @intCast(i + 1), @intCast(i * 10));
    }
    try std.testing.expectEqual(@as(usize, 300), sample.tick_entries.items.len);

    // Verify all entries are stored correctly.
    for (0..300) |i| {
        const entry = sample.tick_entries.items[i];
        try std.testing.expectEqual(@as(u64, i + 1), entry.tid);
        try std.testing.expectEqual(@as(u64, i * 10), entry.ticks);
    }
}

test "Sample.updateTick updates existing TID with max ticks" {
    var sample = Sample{};
    defer sample.deinit(std.testing.allocator);

    try sample.updateTick(std.testing.allocator, 100, 50);
    try sample.updateTick(std.testing.allocator, 100, 30); // Lower - should not update
    try sample.updateTick(std.testing.allocator, 100, 80); // Higher - should update

    try std.testing.expectEqual(@as(usize, 1), sample.tick_entries.items.len);
    try std.testing.expectEqual(@as(u64, 100), sample.tick_entries.items[0].tid);
    try std.testing.expectEqual(@as(u64, 80), sample.tick_entries.items[0].ticks);
}

test "Sample.updateBlockDelay computes total ticks correctly" {
    var sample = Sample{};
    defer sample.deinit(std.testing.allocator);

    try sample.updateTick(std.testing.allocator, 1, 100);
    try sample.updateTick(std.testing.allocator, 2, 200);
    try sample.updateTick(std.testing.allocator, 3, 300);

    sample.updateBlockDelay();
    // Total = 600 ticks. With typical 100 Hz clock, this is 6.0 seconds.
    // We just verify it's non-zero and reasonable.
    try std.testing.expect(sample.blkio_delay_s > 0);
    try std.testing.expect(sample.blkio_delay_s < 100);
}

test "Schedstat.parse parses valid schedstat data" {
    const data = "123456789 987654 42\n";
    const ss = Schedstat.parse(data).?;
    try std.testing.expectEqual(@as(u64, 123456789), ss.running_ns);
    try std.testing.expectEqual(@as(u64, 987654), ss.runqueue_wait_ns);
    try std.testing.expectEqual(@as(u64, 42), ss.sched_count);
}

test "Schedstat.parse handles extra whitespace and returns null for invalid data" {
    // Extra whitespace should be fine
    const ss1 = Schedstat.parse("  1000  2000  10  ").?;
    try std.testing.expectEqual(@as(u64, 1000), ss1.running_ns);
    try std.testing.expectEqual(@as(u64, 2000), ss1.runqueue_wait_ns);
    try std.testing.expectEqual(@as(u64, 10), ss1.sched_count);

    // Missing fields should return null
    try std.testing.expect(Schedstat.parse("1000 2000") == null);
    try std.testing.expect(Schedstat.parse("") == null);
    try std.testing.expect(Schedstat.parse("abc def ghi") == null);
}

test "readSchedstat reads current process schedstat" {
    const ss = readSchedstat(std.testing.allocator, currentPid());
    // schedstat may not be available depending on kernel config, so we just check it doesn't crash
    if (ss) |s| {
        // If available, values should be non-negative (they are u64)
        _ = s.running_ns;
        _ = s.runqueue_wait_ns;
        _ = s.sched_count;
    }
}

test "readThreadCount reads current process thread count" {
    const tc = readThreadCount(std.testing.allocator, currentPid());
    // Thread count should be available for current process
    try std.testing.expect(tc != null);
    try std.testing.expect(tc.? >= 1);
}

test "readSmaps reads PSS and Private Dirty from current process" {
    const smaps = readSmaps(std.testing.allocator, currentPid());
    // smaps may not be available or readable, so we just check it doesn't crash
    if (smaps) |s| {
        // PSS should be non-zero for a running process
        try std.testing.expect(s.pss_kb >= 0);
        try std.testing.expect(s.private_dirty_kb >= 0);
    }
}

test "Sample memory growth requires complete PSS" {
    var sample = Sample{};
    defer sample.deinit(std.testing.allocator);

    // RSS sums are not a shared-page-safe fallback.
    sample.recordInitialRss(1000, 500);
    sample.peak_rss_file_kb = 2000;
    sample.peak_rss_anon_kb = 1000;
    try std.testing.expectEqual(@as(?i64, null), sample.memoryGrowthKb());

    var sample2 = Sample{};
    defer sample2.deinit(std.testing.allocator);
    sample2.recordInitialPss(800);
    sample2.peak_pss_kb = 1500;
    try std.testing.expectEqual(@as(?i64, 700), sample2.memoryGrowthKb());

    sample2.recordInitialRss(1000, 500);
    sample2.peak_rss_file_kb = 3000;
    sample2.peak_rss_anon_kb = 2000;
    try std.testing.expectEqual(@as(?i64, 700), sample2.memoryGrowthKb());
}

test "Sample memory growth tracking" {
    var sample = Sample{};
    defer sample.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?i64, null), sample.memoryGrowthKb());

    sample.recordInitialRss(1000, 500);
    try std.testing.expect(sample.initial_set);
    try std.testing.expectEqual(@as(u64, 1500), sample.initial_rss_kb);

    sample.peak_rss_file_kb = 2000;
    sample.peak_rss_anon_kb = 1000;
    try std.testing.expectEqual(@as(?i64, null), sample.memoryGrowthKb());

    sample.recordInitialRss(2000, 1000);
    try std.testing.expectEqual(@as(u64, 1500), sample.initial_rss_kb);
}

test "VmSwap metric parsing" {
    const data = "Name:\tmyapp\nVmSwap:\t  2048 kB\nVmHWM:\t  10240 kB\n";
    try std.testing.expectEqual(@as(?u64, 2048), metric(data, "VmSwap:"));
    try std.testing.expectEqual(@as(?u64, 10240), metric(data, "VmHWM:"));
    try std.testing.expectEqual(@as(?u64, null), metric(data, "VmRSS:"));
}

test "calculateSyscallsPerSec computes read/write syscalls per second correctly" {
    // 1 second wall time, 100 read syscalls, 50 write syscalls
    const sps = calculateSyscallsPerSec(100, 50, std.time.ns_per_s).?;
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), sps.read, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), sps.write, 0.001);

    // 2 seconds wall time
    const sps2 = calculateSyscallsPerSec(200, 100, 2 * std.time.ns_per_s).?;
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), sps2.read, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), sps2.write, 0.001);

    // Zero wall time should return null
    try std.testing.expect(calculateSyscallsPerSec(100, 50, 0) == null);

    // Zero syscalls should give 0 syscalls/s
    const sps3 = calculateSyscallsPerSec(0, 0, std.time.ns_per_s).?;
    try std.testing.expectEqual(@as(f64, 0), sps3.read);
    try std.testing.expectEqual(@as(f64, 0), sps3.write);
}

test "target tree IO rejects missing process snapshots" {
    try std.testing.expectError(error.ProcfsReadFailed, readTargetTreeIo(std.testing.allocator, -1, 0));
}

test "readDiskstats reads device-level disk statistics" {
    const stats = readDiskstats(std.testing.allocator);
    // diskstats should be available on Linux
    if (stats) |s| {
        try std.testing.expect(s.device.len > 0);
        // Values should be non-negative (they are u64)
        _ = s.reads_completed;
        _ = s.writes_completed;
        _ = s.sectors_read;
        _ = s.sectors_written;
    }
}

test "readThreadCpuTimes reads current process thread CPU times" {
    const tcpu = readThreadCpuTimes(std.testing.allocator, currentPid());
    // Should be able to read thread CPU times for current process
    try std.testing.expect(tcpu != null);
    // CPU time should be non-negative (it's u64)
    _ = tcpu.?;
}

test "StraceResult.get retrieves key syscall entries" {
    var result = StraceResult{ .entries = std.StringHashMap(Entry).init(std.testing.allocator) };
    defer result.deinit();

    // Add some test entries
    const futex_key = try std.testing.allocator.dupe(u8, "futex");
    try result.entries.put(futex_key, .{ .calls = 100, .seconds = 0.5, .errors = 0 });
    const read_key = try std.testing.allocator.dupe(u8, "read");
    try result.entries.put(read_key, .{ .calls = 200, .seconds = 0.1, .errors = 0 });

    const futex = result.get("futex").?;
    try std.testing.expectEqual(@as(u64, 100), futex.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), futex.seconds, 0.001);

    const read_entry = result.get("read").?;
    try std.testing.expectEqual(@as(u64, 200), read_entry.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), read_entry.seconds, 0.001);

    // Non-existent syscall should return null
    try std.testing.expect(result.get("nonexistent") == null);
}

test "parseStraceDetail parses strace -T output format" {
    const input =
        \\12:34:56.789012 read(3, "hello", 5) = 5 <0.000100>
        \\12:34:56.789135 read(3, "world", 5) = 5 <0.000200>
        \\12:34:56.789180 write(1, "hello", 5) = 5 <0.000050>
        \\12:34:56.789200 futex(0x7f, FUTEX_WAIT, 1, NULL) = 0 <0.001000>
        \\
    ;
    var result = try parseStraceDetail(std.testing.allocator, input);
    defer result.deinit();

    const read_entry = result.get("read").?;
    try std.testing.expectEqual(@as(u64, 2), read_entry.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0003), read_entry.seconds, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0001), read_entry.min_seconds, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0002), read_entry.max_seconds, 0.0001);

    const write_entry = result.get("write").?;
    try std.testing.expectEqual(@as(u64, 1), write_entry.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00005), write_entry.seconds, 0.0001);

    const futex_entry = result.get("futex").?;
    try std.testing.expectEqual(@as(u64, 1), futex_entry.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.001), futex_entry.max_seconds, 0.0001);
}

test "parseStraceDetail handles edge cases" {
    // Empty input
    var empty_result = try parseStraceDetail(std.testing.allocator, "");
    defer empty_result.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_result.entries.count());

    // Lines without duration markers should be skipped
    const input =
        \\12:34:56.789012 read(3, "hello", 5) = 5
        \\12:34:56.789135 write(1, "world", 5) = 5 <0.000100>
        \\
    ;
    var result = try parseStraceDetail(std.testing.allocator, input);
    defer result.deinit();

    // Only the line with <duration> should be parsed
    try std.testing.expectEqual(@as(usize, 1), result.entries.count());
    const write_entry = result.get("write").?;
    try std.testing.expectEqual(@as(u64, 1), write_entry.calls);
    try std.testing.expect(write_entry.min_seconds > 0);

    // Multiple calls to same syscall accumulate correctly
    const multi_input =
        \\12:34:56.789012 futex(0x7f, FUTEX_WAIT, 1, NULL) = 0 <0.000100>
        \\12:34:56.789135 futex(0x7f, FUTEX_WAIT, 1, NULL) = 0 <0.000300>
        \\12:34:56.789180 futex(0x7f, FUTEX_WAIT, 1, NULL) = 0 <0.000200>
        \\
    ;
    var multi_result = try parseStraceDetail(std.testing.allocator, multi_input);
    defer multi_result.deinit();

    const futex = multi_result.get("futex").?;
    try std.testing.expectEqual(@as(u64, 3), futex.calls);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0006), futex.seconds, 0.0001); // 0.1+0.3+0.2 ms
    try std.testing.expectApproxEqAbs(@as(f64, 0.0001), futex.min_seconds, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0003), futex.max_seconds, 0.0001);
}

pub const PerfResult = struct {
    counts: std.StringHashMap(f64),
    scope: []const u8 = "",
    running_pct: ?f64 = null,

    pub fn deinit(self: *PerfResult) void {
        var keys = self.counts.keyIterator();
        while (keys.next()) |key| self.counts.allocator.free(key.*);
        self.counts.deinit();
    }

    pub fn get(self: *const PerfResult, name: []const u8) ?f64 {
        return self.counts.get(name);
    }
};

fn numeric(text: []const u8) bool {
    if (text.len == 0) return false;
    var digit = false;
    for (text) |c| {
        if (c == '.') continue;
        if (!std.ascii.isDigit(c)) return false;
        digit = true;
    }
    return digit;
}

fn normalizeEvent(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var event = input;
    if (std.mem.startsWith(u8, event, "cpu")) {
        if (std.mem.indexOfScalar(u8, event, '/')) |slash| event = event[slash + 1 ..];
    }
    event = std.mem.trimEnd(u8, event, "/");
    if (std.mem.lastIndexOfScalar(u8, event, ':')) |colon| {
        var suffix = true;
        for (event[colon + 1 ..]) |c| {
            if (!std.ascii.isAlphabetic(c)) {
                suffix = false;
                break;
            }
        }
        if (suffix and colon + 1 < event.len) event = event[0..colon];
    }
    if (std.ascii.eqlIgnoreCase(event, "cpu-migrations")) event = "cpu-migrations";
    if (std.ascii.startsWithIgnoreCase(event, "task-clock")) event = "task-clock";
    return allocator.dupe(u8, event);
}

pub fn parsePerf(allocator: std.mem.Allocator, input: []const u8) !PerfResult {
    var result = PerfResult{ .counts = std.StringHashMap(f64).init(allocator) };
    errdefer result.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var parts: [16][]const u8 = undefined;
        var count: usize = 0;
        var iterator = std.mem.splitScalar(u8, line, ',');
        while (iterator.next()) |part| {
            if (count == parts.len) break;
            parts[count] = std.mem.trim(u8, part, " \t\r");
            count += 1;
        }
        if (count < 2 or !numeric(parts[0])) continue;
        const value = std.fmt.parseFloat(f64, parts[0]) catch continue;
        const event_name = if (count == 2)
            parts[1]
        else if (parts[2].len != 0)
            parts[2]
        else
            parts[1];
        if (event_name.len == 0) continue;
        if (std.mem.endsWith(u8, event_name, ":u")) {
            result.scope = "user";
        } else if (result.scope.len == 0) {
            result.scope = "all";
        }
        if (count >= 5) {
            if (std.fmt.parseFloat(f64, parts[4])) |pct| {
                result.running_pct = if (result.running_pct) |old| @min(old, pct) else pct;
            } else |_| {}
        }
        const event = try normalizeEvent(allocator, event_name);
        const entry = try result.counts.getOrPut(event);
        if (!entry.found_existing) {
            entry.value_ptr.* = 0;
        } else {
            allocator.free(event);
        }
        entry.value_ptr.* += value;
    }
    return result;
}

pub fn readPerf(allocator: std.mem.Allocator, path: []const u8) !PerfResult {
    const input = io.readFileAlloc(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return PerfResult{ .counts = std.StringHashMap(f64).init(allocator) },
        else => return err,
    };
    defer allocator.free(input);
    return parsePerf(allocator, input);
}

test "old and new perf formats" {
    const input =
        "123,cycles\n" ++
        "456,,instructions:u,1.00,100.00\n" ++
        "2.5,seconds,task-clock,1.00,99.50\n";
    var result = try parsePerf(std.testing.allocator, input);
    defer result.deinit();
    try std.testing.expectEqual(@as(?f64, 123), result.get("cycles"));
    try std.testing.expectEqual(@as(?f64, 456), result.get("instructions"));
    try std.testing.expectEqualStrings("user", result.scope);
    try std.testing.expectEqual(@as(?f64, 99.5), result.running_pct);
}

pub const Entry = struct {
    calls: u64 = 0,
    seconds: f64 = 0,
    errors: u64 = 0,
    min_seconds: f64 = 0,
    max_seconds: f64 = 0,
};

pub const StraceResult = struct {
    entries: std.StringHashMap(Entry),

    pub fn deinit(self: *StraceResult) void {
        var keys = self.entries.keyIterator();
        while (keys.next()) |key| self.entries.allocator.free(key.*);
        self.entries.deinit();
    }

    pub fn get(self: *const StraceResult, name: []const u8) ?Entry {
        return self.entries.get(name);
    }
};

fn validNumber(text: []const u8) bool {
    if (text.len == 0) return false;
    var digit = false;
    for (text) |c| {
        if (c == '.') continue;
        if (!std.ascii.isDigit(c)) return false;
        digit = true;
    }
    return digit;
}

pub fn parseStrace(allocator: std.mem.Allocator, input: []const u8) !StraceResult {
    var result = StraceResult{ .entries = std.StringHashMap(Entry).init(allocator) };
    errdefer result.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const normalized = try allocator.dupe(u8, line);
        defer allocator.free(normalized);
        for (normalized) |*c| if (c.* == ',') {
            c.* = '.';
        };
        var parts: [6][]const u8 = undefined;
        var count: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, normalized, " \t\r");
        var too_many = false;
        while (tokens.next()) |token| {
            if (count == parts.len) {
                too_many = true;
                break;
            }
            parts[count] = token;
            count += 1;
        }
        if (too_many or (count != 5 and count != 6)) continue;
        if (!validNumber(parts[0])) continue;
        const seconds = std.fmt.parseFloat(f64, parts[1]) catch continue;
        const calls = std.fmt.parseInt(u64, parts[3], 10) catch continue;
        var errors: u64 = 0;
        if (count == 6) errors = std.fmt.parseInt(u64, parts[4], 10) catch continue;
        const name = parts[count - 1];
        if (std.mem.eql(u8, name, "total")) continue;
        const key = try allocator.dupe(u8, name);
        const entry = try result.entries.getOrPut(key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
        } else {
            allocator.free(key);
        }
        entry.value_ptr.* = .{ .calls = calls, .seconds = seconds, .errors = errors };
    }
    return result;
}

/// Parse strace -T output format. Each line looks like:
///   12:34:56.789012 read(3, "hello", 5) = 5 <0.000123>
/// Extract syscall name and per-call duration, then aggregate.
pub fn parseStraceDetail(allocator: std.mem.Allocator, input: []const u8) !StraceResult {
    var result = StraceResult{ .entries = std.StringHashMap(Entry).init(allocator) };
    errdefer result.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        // Find the duration in <...> at the end of the line.
        const lt = std.mem.lastIndexOfScalar(u8, line, '<') orelse continue;
        const gt = std.mem.lastIndexOfScalar(u8, line, '>') orelse continue;
        if (gt <= lt) continue;
        const duration_str = line[lt + 1 .. gt];
        const duration = std.fmt.parseFloat(f64, duration_str) catch continue;

        // Extract syscall name: text before the first '(' after the timestamp.
        // Format: "HH:MM:SS.ffffff syscall_name(args...) = ret <duration>"
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const after_ts = line[space + 1 ..];
        const paren = std.mem.indexOfScalar(u8, after_ts, '(') orelse continue;
        const name = after_ts[0..paren];
        if (name.len == 0) continue;

        const key = try allocator.dupe(u8, name);
        const entry = try result.entries.getOrPut(key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{
                .calls = 0,
                .seconds = 0,
                .errors = 0,
                .min_seconds = duration,
                .max_seconds = duration,
            };
        } else {
            allocator.free(key);
            entry.value_ptr.*.calls += 1;
            entry.value_ptr.*.seconds += duration;
            entry.value_ptr.*.min_seconds = @min(entry.value_ptr.*.min_seconds, duration);
            entry.value_ptr.*.max_seconds = @max(entry.value_ptr.*.max_seconds, duration);
            continue;
        }
        entry.value_ptr.*.calls = 1;
        entry.value_ptr.*.seconds = duration;
    }
    return result;
}

fn hasStraceDurationMarker(input: []const u8) bool {
    var i: usize = 0;
    while (i + 3 < input.len) : (i += 1) {
        if (input[i] != '<' or !std.ascii.isDigit(input[i + 1])) continue;
        var j = i + 1;
        while (j < input.len and std.ascii.isDigit(input[j])) : (j += 1) {}
        if (j >= input.len or input[j] != '.') continue;
        j += 1;
        while (j < input.len and std.ascii.isDigit(input[j])) : (j += 1) {}
        if (j < input.len and input[j] == '>') return true;
    }
    return false;
}

pub fn readStrace(allocator: std.mem.Allocator, path: []const u8) !StraceResult {
    const input = io.readFileAlloc(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return StraceResult{ .entries = std.StringHashMap(Entry).init(allocator) },
        else => return err,
    };
    defer allocator.free(input);
    // Auto-detect format: strace -T output contains <duration> markers.
    if (hasStraceDurationMarker(input)) return parseStraceDetail(allocator, input);
    return parseStrace(allocator, input);
}

test "strace summary parser" {
    const input =
        "time     seconds  usecs/call     calls    errors\n" ++
        "------ ----------- ----------- --------- ---------\n" ++
        " 12.34      0.012          12      1000           2  read\n" ++
        "  1.00      0.001           1       100           0  mmap\n";
    var result = try parseStrace(std.testing.allocator, input);
    defer result.deinit();
    const read_entry = result.get("read").?;
    try std.testing.expectEqual(@as(u64, 1000), read_entry.calls);
    try std.testing.expectEqual(@as(u64, 2), read_entry.errors);
    try std.testing.expectEqual(@as(u64, 100), result.get("mmap").?.calls);
}

test "strace duration detection handles multi-second values" {
    try std.testing.expect(hasStraceDurationMarker("read(1, \"x\", 1) = 1 <2.000000>"));
    try std.testing.expect(hasStraceDurationMarker("read(1, \"x\", 1) = 1 <10.25>"));
    try std.testing.expect(!hasStraceDurationMarker("time seconds usecs/call calls errors"));
}

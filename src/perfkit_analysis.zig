const std = @import("std");
const analysis = @This();

const perfkit_model = @import("perfkit_data.zig");

pub const Row = perfkit_model.Row;
pub const Stat = perfkit_model.Stat;
pub const Field = perfkit_model.Field;
pub const Allocator = std.mem.Allocator;

pub const ValueKind = enum {
    s,
    pct,
    x,
    f3,
    bytes,
    kb,
    cnt,
    number,
};
pub const Kind = ValueKind;

pub const Metric = struct {
    column: Field,
    label: []const u8,
    kind: ValueKind,
    lower_better: ?bool,
};

/// The metric order and labels mirror ANALYSIS_METRICS in perfkit.
pub const ANALYSIS_METRICS = [_]Metric{
    .{ .column = .wall_s, .label = "Wall", .kind = .s, .lower_better = true },
    .{ .column = .user_s, .label = "User CPU", .kind = .s, .lower_better = true },
    .{ .column = .sys_s, .label = "Sys CPU", .kind = .s, .lower_better = true },
    .{ .column = .sys_pct, .label = "Sys %", .kind = .pct, .lower_better = true },
    .{ .column = .cpu_total_s, .label = "Core-seconds (user+sys)", .kind = .s, .lower_better = true },
    .{ .column = .user_par, .label = "User parallelism", .kind = .x, .lower_better = null },
    .{ .column = .instructions, .label = "Instructions (noise-resistant)", .kind = .cnt, .lower_better = true },
    .{ .column = .cycles, .label = "Cycles", .kind = .cnt, .lower_better = true },
    .{ .column = .ipc, .label = "IPC (instr/cycle)", .kind = .f3, .lower_better = false },
    .{ .column = .llc_miss_pct, .label = "LLC miss %", .kind = .pct, .lower_better = true },
    .{ .column = .dtlb_miss_pct, .label = "dTLB miss % (mmap)", .kind = .pct, .lower_better = true },
    .{ .column = .branch_miss_pct, .label = "Branch miss %", .kind = .pct, .lower_better = true },
    .{ .column = .rchar_bytes, .label = "Logical read rchar", .kind = .bytes, .lower_better = true },
    .{ .column = .syscr, .label = "Read syscalls", .kind = .cnt, .lower_better = true },
    .{ .column = .avg_read_bytes, .label = "Avg read size", .kind = .bytes, .lower_better = false },
    .{ .column = .wchar_bytes, .label = "Logical write wchar", .kind = .bytes, .lower_better = true },
    .{ .column = .syscw, .label = "Write syscalls", .kind = .cnt, .lower_better = true },
    .{ .column = .avg_write_bytes, .label = "Avg write size", .kind = .bytes, .lower_better = false },
    .{ .column = .phys_read_bytes, .label = "Physical read read_bytes", .kind = .bytes, .lower_better = true },
    .{ .column = .net_write_bytes, .label = "Net write net_write", .kind = .bytes, .lower_better = true },
    .{ .column = .fs_in_bytes, .label = "FS read (incl. mmap)", .kind = .bytes, .lower_better = true },
    .{ .column = .mmap_hidden_read_bytes, .label = "mmap hidden read (floor)", .kind = .bytes, .lower_better = true },
    .{ .column = .major_pf, .label = "Major Page Faults", .kind = .cnt, .lower_better = true },
    .{ .column = .minor_pf, .label = "Minor Page Faults", .kind = .cnt, .lower_better = true },
    .{ .column = .blkio_delay_s, .label = "Block I/O block time", .kind = .s, .lower_better = true },
    .{ .column = .peak_rss_file_kb, .label = "Peak RssFile (file-backed)", .kind = .kb, .lower_better = null },
    .{ .column = .peak_vma_count, .label = "Peak VMA count", .kind = .cnt, .lower_better = true },
    .{ .column = .tp_syscalls_total, .label = "All syscalls (TP)", .kind = .cnt, .lower_better = true },
    .{ .column = .tp_mmap, .label = "mmap count (TP)", .kind = .cnt, .lower_better = true },
    .{ .column = .tp_page_cache_add, .label = "PageCache add (TP)", .kind = .cnt, .lower_better = true },
    .{ .column = .tp_block_rq_issue, .label = "Block IOPS total (TP)", .kind = .cnt, .lower_better = true },
    .{ .column = .invol_cs, .label = "Involuntary CS (load noise)", .kind = .cnt, .lower_better = true },
    .{ .column = .vol_cs, .label = "Voluntary CS (wait/lock/IO)", .kind = .cnt, .lower_better = true },
};
pub const analysis_metrics = ANALYSIS_METRICS;

pub const VERDICT_METRICS = [_]Metric{
    .{ .column = .wall_s, .label = "wall", .kind = .s, .lower_better = true },
    .{ .column = .cpu_total_s, .label = "Core-seconds", .kind = .s, .lower_better = true },
    .{ .column = .instructions, .label = "instructions", .kind = .cnt, .lower_better = true },
};
pub const verdict_metrics = VERDICT_METRICS;

pub fn isPerfScoped(field: Field) bool {
    return switch (field) {
        .instructions, .cycles, .ipc, .llc_miss_pct, .dtlb_miss_pct, .branch_miss_pct => true,
        else => false,
    };
}

pub const MinMax = struct { min: f64, max: f64 };

fn lessFloat(_: void, a: f64, b: f64) bool {
    return a < b;
}

fn absolute(value: f64) f64 {
    return if (value < 0) -value else value;
}

pub fn minMax(values: []const f64) ?MinMax {
    if (values.len == 0) return null;
    var result = MinMax{ .min = values[0], .max = values[0] };
    for (values[1..]) |value| {
        if (value < result.min) result.min = value;
        if (value > result.max) result.max = value;
    }
    return result;
}

/// Return a summary with borrowed `values`.  The input slice is not modified.
pub fn summarize(allocator: Allocator, values: []const f64) !?Stat {
    if (values.len == 0) return null;
    const sorted = try allocator.dupe(f64, values);
    defer allocator.free(sorted);
    std.mem.sort(f64, sorted, {}, lessFloat);
    const middle = sorted.len / 2;
    const med = if (sorted.len % 2 == 1)
        sorted[middle]
    else
        (sorted[middle - 1] + sorted[middle]) / 2.0;
    return Stat{
        .n = values.len,
        .med = med,
        .min = sorted[0],
        .max = sorted[sorted.len - 1],
        .values = values,
    };
}

pub fn medianValues(allocator: Allocator, values: []const f64) !?f64 {
    const stat = try summarize(allocator, values) orelse return null;
    return stat.med;
}

/// Aggregate numeric, non-empty row fields.  The returned Stat owns values;
/// call Stat.deinit when finished (or use an arena for the whole analysis).
pub fn aggSeries(allocator: Allocator, rows: []const Row, field: Field) !?Stat {
    var values: std.ArrayList(f64) = .empty;
    errdefer values.deinit(allocator);
    for (rows) |*row|
        if (row.number(field)) |value| try values.append(allocator, value);
    if (values.items.len == 0) {
        values.deinit(allocator);
        return null;
    }
    const owned = try values.toOwnedSlice(allocator);
    errdefer allocator.free(owned);
    return try summarize(allocator, owned);
}

pub const agg_series = aggSeries;

pub fn aggSeriesByName(allocator: Allocator, rows: []const Row, name: []const u8) !?Stat {
    const field = Field.fromName(name) orelse return null;
    return aggSeries(allocator, rows, field);
}

const RankedValue = struct { value: f64, index: usize };

fn lessRanked(_: void, a: RankedValue, b: RankedValue) bool {
    if (a.value == b.value) return a.index < b.index;
    return a.value < b.value;
}

/// Fill average ranks (multiplied by two to keep them integral) and tie sizes.
fn rankData(values: []const f64, ranks: []usize, ties: []usize, items: []RankedValue) usize {
    for (values, 0..) |value, i| items[i] = .{ .value = value, .index = i };
    std.mem.sort(RankedValue, items, {}, lessRanked);
    var tie_count: usize = 0;
    var start: usize = 0;
    while (start < values.len) {
        var end = start + 1;
        while (end < values.len and items[end].value == items[start].value) end += 1;
        const rank_twice = start + end + 1;
        for (items[start..end]) |item| ranks[item.index] = rank_twice;
        ties[tie_count] = end - start;
        tie_count += 1;
        start = end;
    }
    return tie_count;
}

fn clampProbability(value: f64) f64 {
    if (value < 0) return 0;
    if (value > 1) return 1;
    return value;
}

/// erfc for nonnegative x, using the regularized incomplete gamma relation
/// erfc(x) = Q(1/2, x*x).  This avoids a libc dependency in the Zig module.
pub fn erfcPositive(x: f64) f64 {
    if (x <= 0) return 1;
    const a: f64 = 0.5;
    const xx = x * x;
    const log_sqrt_pi = 0.5723649429247000871;
    const tiny: f64 = 1.0e-300;
    const eps: f64 = 1.0e-15;

    if (xx < 1.0) {
        var ap = a;
        var sum = 1.0 / a;
        var delta = sum;
        var n: usize = 1;
        while (n <= 10000) : (n += 1) {
            ap += 1.0;
            delta *= xx / ap;
            sum += delta;
            if (absolute(delta) <= absolute(sum) * eps) break;
        }
        const lower = sum * @exp(-xx + a * @log(xx) - log_sqrt_pi);
        return clampProbability(1.0 - lower);
    }

    // Lentz continued fraction for the upper incomplete gamma.
    var b = xx + 1.0 - a;
    var c: f64 = 1.0 / tiny;
    var d: f64 = 1.0 / b;
    var h: f64 = d;
    var i: usize = 1;
    while (i <= 10000) : (i += 1) {
        const fi: f64 = @floatFromInt(i);
        const an = -fi * (fi - a);
        b += 2.0;
        d = an * d + b;
        if (absolute(d) < tiny) d = tiny;
        c = b + an / c;
        if (absolute(c) < tiny) c = tiny;
        d = 1.0 / d;
        const delta = d * c;
        h *= delta;
        if (absolute(delta - 1.0) <= eps) break;
    }
    const upper = @exp(-xx + a * @log(xx) - log_sqrt_pi) * h;
    return clampProbability(upper);
}

/// Two-sided Mann–Whitney rank-sum p-value.  Combined samples up to 40 use
/// the exact conditional distribution (including tied ranks); larger samples
/// use the tie-corrected normal approximation with continuity correction.
pub fn mannWhitneyP(allocator: Allocator, base_values: []const f64, target_values: []const f64) !f64 {
    const n_base = base_values.len;
    const n_target = target_values.len;
    if (n_base == 0 or n_target == 0) return 1.0;
    const total_n = n_base + n_target;

    const values = try allocator.alloc(f64, total_n);
    defer allocator.free(values);
    @memcpy(values[0..n_base], base_values);
    @memcpy(values[n_base..], target_values);
    const items = try allocator.alloc(RankedValue, total_n);
    defer allocator.free(items);
    const ranks = try allocator.alloc(usize, total_n);
    defer allocator.free(ranks);
    const ties = try allocator.alloc(usize, total_n);
    defer allocator.free(ties);
    const tie_count = rankData(values, ranks, ties, items);

    var observed_rank_twice: usize = 0;
    var max_rank_twice: usize = 0;
    for (ranks, 0..) |rank, i| {
        max_rank_twice += rank;
        if (i < n_base) observed_rank_twice += rank;
    }

    if (total_n <= 40) {
        const stride = max_rank_twice + 1;
        const distribution = try allocator.alloc(u64, (n_base + 1) * stride);
        defer allocator.free(distribution);
        @memset(distribution, 0);
        distribution[0] = 1;
        var processed: usize = 0;
        for (ranks) |weight| {
            processed += 1;
            var selected = @min(n_base, processed);
            while (selected > 0) : (selected -= 1) {
                const previous = (selected - 1) * stride;
                const current = selected * stride;
                var rank_sum = max_rank_twice - weight + 1;
                while (rank_sum > 0) {
                    rank_sum -= 1;
                    const count = distribution[previous + rank_sum];
                    if (count != 0) distribution[current + rank_sum + weight] += count;
                }
            }
        }
        const observed_distribution = distribution[n_base * stride ..][0..stride];
        var total: u64 = 0;
        var lower: u64 = 0;
        var upper: u64 = 0;
        for (observed_distribution, 0..) |count, rank_sum| {
            total += count;
            if (rank_sum <= observed_rank_twice) lower += count;
            if (rank_sum >= observed_rank_twice) upper += count;
        }
        const smaller = @min(lower, upper);
        return clampProbability(2.0 * @as(f64, @floatFromInt(smaller)) / @as(f64, @floatFromInt(total)));
    }

    const nb: f64 = @floatFromInt(n_base);
    const nt: f64 = @floatFromInt(n_target);
    const nn: f64 = @floatFromInt(total_n);
    const mean_u = nb * nt / 2.0;
    const observed_u = @as(f64, @floatFromInt(observed_rank_twice)) / 2.0 - nb * (nb + 1.0) / 2.0;
    var tie_term: f64 = 0.0;
    for (ties[0..tie_count]) |size| {
        const s: f64 = @floatFromInt(size);
        tie_term += s * s * s - s;
    }
    const variance = nb * nt / 12.0 * ((nn + 1.0) - tie_term / (nn * (nn - 1.0)));
    if (variance <= 0) return 1.0;
    const z = (absolute(observed_u - mean_u) - 0.5) / @sqrt(variance);
    if (z <= 0) return 1.0;
    return clampProbability(erfcPositive(z / @sqrt(2.0)));
}

pub const mann_whitney_p = mannWhitneyP;

pub const Mark = enum {
    none,
    improved,
    regressed,
    insignificant,
    insufficient,
};

pub fn markText(mark: Mark) []const u8 {
    return switch (mark) {
        .none => "",
        .improved => "✓",
        .regressed => "!",
        .insignificant => "~",
        .insufficient => "?",
    };
}

pub const Delta = struct {
    text: []u8,
    mark: Mark,
    allocator: Allocator,

    pub fn deinit(self: *Delta) void {
        self.allocator.free(self.text);
        self.* = undefined;
    }
};

fn finishDelta(output: *std.Io.Writer.Allocating, mark: Mark) !Delta {
    return .{
        .text = try output.toOwnedSlice(),
        .mark = mark,
        .allocator = output.allocator,
    };
}

fn writeChangeText(writer: anytype, base: Stat, target: Stat, kind: ValueKind) !void {
    const diff = target.med - base.med;
    if (base.med == 0) {
        if (diff == 0) {
            try writer.writeAll("0.0%");
        } else {
            if (diff > 0) try writer.writeByte('+');
            try writeValue(writer, diff, kind);
            try writer.writeAll(" (baseline is 0)");
        }
        return;
    }
    const pct = 100.0 * diff / absolute(base.med);
    if (pct > 0) try writer.writeByte('+');
    try writer.print("{d:.1}%", .{pct});
}

/// Calculate the median change and its verdict mark.  The returned text is
/// owned by `allocator`; call Delta.deinit when finished.
pub fn calcDelta(
    allocator: Allocator,
    base: ?Stat,
    target: ?Stat,
    lower_better: ?bool,
    kind: ValueKind,
) !Delta {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    const base_stat = base orelse {
        try writer.writeAll("N/A");
        return finishDelta(&output, .none);
    };
    const target_stat = target orelse {
        try writer.writeAll("N/A");
        return finishDelta(&output, .none);
    };

    try writeChangeText(writer, base_stat, target_stat, kind);
    const diff = target_stat.med - base_stat.med;
    const direction = lower_better orelse return finishDelta(&output, .none);
    if (@min(base_stat.n, target_stat.n) < 4) return finishDelta(&output, .insufficient);
    if (diff == 0) return finishDelta(&output, .none);
    if (base_stat.values.len == 0 or target_stat.values.len == 0) return finishDelta(&output, .insignificant);
    // For zero baseline, skip the percentage threshold (cannot compute pct) but
    // still run sample count and Mann-Whitney significance checks.
    if (base_stat.med != 0) {
        const pct = 100.0 * diff / absolute(base_stat.med);
        if (absolute(pct) < 3.0) return finishDelta(&output, .none);
    }
    const p = try mannWhitneyP(allocator, base_stat.values, target_stat.values);
    if (p >= 0.05) return finishDelta(&output, .insignificant);
    const improved = (diff < 0) == direction;
    return finishDelta(&output, if (improved) .improved else .regressed);
}

pub const calc_delta = calcDelta;

pub fn writeDelta(writer: anytype, delta: *const Delta) !void {
    try writer.writeAll(delta.text);
    if (delta.mark != .none) {
        try writer.writeByte(' ');
        try writer.writeAll(markText(delta.mark));
    }
}

fn roundHalfEven(value: f64) f64 {
    const lower = @floor(value);
    const fraction = value - lower;
    if (fraction < 0.5) return lower;
    if (fraction > 0.5) return lower + 1.0;
    const integer: u64 = @intFromFloat(lower);
    return if (integer % 2 == 0) lower else lower + 1.0;
}

fn writeUnsigned(writer: anytype, value: f64, rounded: bool) !void {
    const whole: u64 = if (rounded)
        @intFromFloat(roundHalfEven(value))
    else
        @intFromFloat(@trunc(value));
    try writer.print("{d}", .{whole});
}

fn writeBytes(value: f64, writer: anytype) !void {
    const sign = if (value < 0) "-" else "";
    const magnitude = absolute(value);
    const units = [_][]const u8{ "GiB", "MiB", "KiB" };
    const divisors = [_]f64{ 1024.0 * 1024.0 * 1024.0, 1024.0 * 1024.0, 1024.0 };
    for (units, divisors) |unit, divisor| {
        if (magnitude >= divisor) {
            try writer.print("{s}{d:.2} {s}", .{ sign, magnitude / divisor, unit });
            return;
        }
    }
    try writer.writeAll(sign);
    try writeUnsigned(writer, magnitude, false);
    try writer.writeAll(" B");
}

fn writeCount(value: f64, writer: anytype) !void {
    const sign = if (value < 0) "-" else "";
    const magnitude = absolute(value);
    const units = [_][]const u8{ "G", "M", "K" };
    const divisors = [_]f64{ 1.0e9, 1.0e6, 1.0e3 };
    for (units, divisors) |unit, divisor| {
        if (magnitude >= divisor) {
            try writer.print("{s}{d:.2} {s}", .{ sign, magnitude / divisor, unit });
            return;
        }
    }
    try writer.writeAll(sign);
    try writeUnsigned(writer, magnitude, true);
}

/// Format one optional value using the same display kinds as the report.
pub fn writeValue(writer: anytype, optional_value: ?f64, kind: ValueKind) !void {
    const value = optional_value orelse {
        try writer.writeAll("N/A");
        return;
    };
    switch (kind) {
        .s => try writer.print("{d:.3} s", .{value}),
        .pct => try writer.print("{d:.2}%", .{value}),
        .x => try writer.print("{d:.2}x", .{value}),
        .f3 => try writer.print("{d:.3}", .{value}),
        .bytes => try writeBytes(value, writer),
        .kb => try writeBytes(value * 1024.0, writer),
        .cnt => try writeCount(value, writer),
        .number => try writer.print("{d:.2}", .{value}),
    }
}

pub fn fmtValue(allocator: Allocator, value: ?f64, kind: ValueKind) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try writeValue(&output.writer, value, kind);
    return output.toOwnedSlice();
}

fn isClose(a: f64, b: f64) bool {
    return absolute(a - b) <= 1.0e-6 * @max(absolute(a), absolute(b));
}

pub fn writeStatCell(writer: anytype, optional_stat: ?Stat, kind: ValueKind) !void {
    const stat = optional_stat orelse {
        try writer.writeAll("N/A");
        return;
    };
    if (stat.n == 1 or isClose(stat.min, stat.max)) {
        try writeValue(writer, stat.med, kind);
        return;
    }
    try writeValue(writer, stat.med, kind);
    try writer.writeAll(" [");
    try writeValue(writer, stat.min, kind);
    try writer.writeAll("–");
    try writeValue(writer, stat.max, kind);
    try writer.writeByte(']');
}

pub fn fmtCell(allocator: Allocator, stat: ?Stat, kind: ValueKind) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try writeStatCell(&output.writer, stat, kind);
    return output.toOwnedSlice();
}

pub const FilterOptions = struct {
    include_failed: bool = false,
    include_strace: bool = false,
};

pub fn includeRow(row: *const Row, options: FilterOptions) bool {
    if (!options.include_strace and row.isStrace()) return false;
    if (!options.include_failed and !row.isSuccessful()) return false;
    return true;
}

/// Return a new slice of row copies; row strings remain borrowed from input.
pub fn filterRows(allocator: Allocator, rows: []const Row, options: FilterOptions) ![]Row {
    var result: std.ArrayList(Row) = .empty;
    errdefer result.deinit(allocator);
    for (rows) |row|
        if (includeRow(&row, options)) try result.append(allocator, row);
    return result.toOwnedSlice(allocator);
}

pub const filter_rows = filterRows;

pub const TableRow = []const []const u8;

fn isWideCodepoint(cp: u21) bool {
    return cp >= 0x1100 and (cp <= 0x115f or cp == 0x2329 or cp == 0x232a or
        (cp >= 0x2e80 and cp <= 0xa4cf and cp != 0x303f) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe19) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1f64f) or
        (cp >= 0x20000 and cp <= 0x3fffd));
}

pub fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const sequence_length = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            width += 1;
            continue;
        };
        const length: usize = sequence_length;
        if (i + length > text.len) {
            i += 1;
            width += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i .. i + length]) catch {
            i += 1;
            width += 1;
            continue;
        };
        width += if (isWideCodepoint(cp)) 2 else 1;
        i += length;
    }
    return width;
}

fn writeSpaces(writer: anytype, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try writer.writeByte(' ');
}

fn writeDashes(writer: anytype, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try writer.writeByte('-');
}

fn writePadded(writer: anytype, text: []const u8, width: usize) !void {
    try writer.writeAll(text);
    const text_width = displayWidth(text);
    if (text_width < width) try writeSpaces(writer, width - text_width);
}

fn writeTableSeparator(writer: anytype, widths: []const usize) !void {
    try writer.writeAll("+-");
    for (widths, 0..) |width, i| {
        if (i != 0) try writer.writeAll("-+-");
        try writeDashes(writer, width);
    }
    try writer.writeAll("-+\n");
}

/// Write an aligned terminal table.  Rows may have fewer cells than headers.
pub fn writeTable(writer: anytype, headers: []const []const u8, rows: []const TableRow) !void {
    const widths = try std.heap.page_allocator.alloc(usize, headers.len);
    defer std.heap.page_allocator.free(widths);
    @memset(widths, 0);
    for (headers, 0..) |header, i| widths[i] = displayWidth(header);
    for (rows) |row|
        for (row, 0..) |cell, i| {
            if (i >= widths.len) break;
            widths[i] = @max(widths[i], displayWidth(cell));
        };

    try writeTableSeparator(writer, widths);
    try writer.writeAll("| ");
    for (headers, 0..) |header, i| {
        if (i != 0) try writer.writeAll(" | ");
        try writePadded(writer, header, widths[i]);
    }
    try writer.writeAll(" |\n");
    try writeTableSeparator(writer, widths);
    for (rows) |row| {
        try writer.writeAll("| ");
        for (row, 0..) |cell, i| {
            if (i >= widths.len) break;
            if (i != 0) try writer.writeAll(" | ");
            try writePadded(writer, cell, widths[i]);
        }
        try writer.writeAll(" |\n");
    }
    try writeTableSeparator(writer, widths);
}

pub fn writeMarkdownTable(writer: anytype, headers: []const []const u8, rows: []const TableRow) !void {
    try writer.writeAll("| ");
    for (headers, 0..) |header, i| {
        if (i != 0) try writer.writeAll(" | ");
        try writer.writeAll(header);
    }
    try writer.writeAll(" |\n| ");
    for (headers, 0..) |_, i| {
        if (i != 0) try writer.writeAll(" | ");
        try writer.writeAll("---");
    }
    try writer.writeAll(" |\n");
    for (rows) |row| {
        try writer.writeAll("| ");
        for (row, 0..) |cell, i| {
            if (i != 0) try writer.writeAll(" | ");
            try writer.writeAll(cell);
        }
        try writer.writeAll(" |\n");
    }
}

pub const writeMarkdown = writeMarkdownTable;

test "median and min/max" {
    const allocator = std.testing.allocator;
    const values = [_]f64{ 4, 1, 3, 2 };
    const stat = (try summarize(allocator, &values)).?;
    try std.testing.expectEqual(@as(usize, 4), stat.n);
    try std.testing.expectEqual(@as(f64, 2.5), stat.med);
    try std.testing.expectEqual(@as(f64, 1), stat.min);
    try std.testing.expectEqual(@as(f64, 4), stat.max);
    try std.testing.expectEqual(@as(?f64, null), try medianValues(allocator, &.{}));
}

test "exact Mann Whitney and tie handling" {
    const allocator = std.testing.allocator;
    const base = [_]f64{ 1, 2, 3 };
    const target = [_]f64{ 4, 5, 6 };
    const p = try mannWhitneyP(allocator, &base, &target);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), p, 1.0e-12);
    const tied_base = [_]f64{ 1, 1, 2 };
    const tied_target = [_]f64{ 1, 2, 3 };
    const tied_p = try mannWhitneyP(allocator, &tied_base, &tied_target);
    try std.testing.expect(tied_p >= 0 and tied_p <= 1);
}

test "delta threshold and verdict marks" {
    const allocator = std.testing.allocator;
    const base_values = [_]f64{ 1, 2, 3, 4 };
    const target_values = [_]f64{ 5, 6, 7, 8 };
    const base = Stat{ .n = 4, .med = 2.5, .min = 1, .max = 4, .values = &base_values };
    const target = Stat{ .n = 4, .med = 6.5, .min = 5, .max = 8, .values = &target_values };
    var delta = try calcDelta(allocator, base, target, true, .s);
    defer delta.deinit();
    try std.testing.expectEqualStrings("+160.0%", delta.text);
    try std.testing.expectEqual(Mark.regressed, delta.mark);

    const flat_base = Stat{ .n = 4, .med = 100, .values = &base_values };
    const flat_target = Stat{ .n = 4, .med = 102, .values = &target_values };
    var flat = try calcDelta(allocator, flat_base, flat_target, true, .number);
    defer flat.deinit();
    try std.testing.expectEqualStrings("+2.0%", flat.text);
    try std.testing.expectEqual(Mark.none, flat.mark);

    const zero_base = Stat{ .n = 4, .med = 0, .values = &base_values };
    const nonzero_target = Stat{ .n = 4, .med = 1, .values = &target_values };
    var zero = try calcDelta(allocator, zero_base, nonzero_target, true, .s);
    defer zero.deinit();
    try std.testing.expectEqualStrings("+1.000 s (baseline is 0)", zero.text);
    // Zero baseline now proceeds to Mann-Whitney; diff > 0 with lower_better=true is a regression.
    try std.testing.expectEqual(Mark.regressed, zero.mark);
}

test "filtering and table formatting" {
    const allocator = std.testing.allocator;
    var good = Row.init();
    good.set(.tag, "A");
    good.set(.exit_code, "0");
    var failed = Row.init();
    failed.set(.tag, "A");
    failed.set(.exit_code, "1");
    var diagnostic = Row.init();
    diagnostic.set(.tag, "A");
    diagnostic.set(.exit_code, "0");
    diagnostic.set(.strace_mode, "1");
    const rows = [_]Row{ good, failed, diagnostic };
    const filtered = try filterRows(allocator, &rows, .{});
    defer allocator.free(filtered);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);

    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    const headers = [_][]const u8{ "Metric", "A" };
    const table_rows = [_]TableRow{&.{ "Wall", "1.000 s" }};
    try writeTable(&writer, &headers, &table_rows);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Metric") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Wall") != null);
}

test "BottleneckKind labels" {
    try std.testing.expectEqualStrings("CPU Bound", BottleneckKind.cpu_bound.label());
    try std.testing.expectEqualStrings("Memory Bound", BottleneckKind.memory_bound.label());
    try std.testing.expectEqualStrings("I/O Bound", BottleneckKind.io_bound.label());
    try std.testing.expectEqualStrings("Lock Contention", BottleneckKind.lock_contention.label());
    try std.testing.expectEqualStrings("Scheduling Contention", BottleneckKind.scheduling_contention.label());
    try std.testing.expectEqualStrings("Other", BottleneckKind.other.label());
}

test "writeDiagnostics detects scheduling contention from involuntary CS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.invol_cs, "5000"); // High involuntary CS
    row.set(.vol_cs, "100");
    row.set(.user_par, "0.30"); // Low parallelism for high confidence
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: Scheduling Contention") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "confidence: high") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Evidence:") != null);
}

test "writeDiagnostics detects memory bound from LLC miss and major faults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.llc_miss_pct, "15.0"); // High LLC miss rate
    row.set(.major_pf, "500"); // High major faults
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: Memory Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "confidence: high") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "llc_miss_pct=15.0") != null);
}

test "writeDiagnostics detects IO bound from small reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.syscr, "50000"); // Many read syscalls
    row.set(.avg_read_bytes, "100"); // Small average read size
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: I/O Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "confidence: high") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Evidence:") != null);
}

test "writeDiagnostics detects CPU bound from high parallelism and IPC" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.user_par, "0.90"); // High parallelism
    row.set(.ipc, "2.5"); // High IPC
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: CPU Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "confidence: high") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "compute-bound") != null);
}

test "Confidence labels" {
    try std.testing.expectEqualStrings("high", Confidence.high.label());
    try std.testing.expectEqualStrings("medium", Confidence.medium.label());
    try std.testing.expectEqualStrings("low", Confidence.low.label());
}

test "writeDiagnostics detects scheduling contention from runqueue wait" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.runqueue_wait_ns, "200000000"); // 200ms runqueue wait
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: Scheduling Contention") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "runqueue_wait") != null);
}

test "writeDiagnostics detects memory pressure from high swap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.vm_swap_kb, "204800"); // 200 MB swap
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: Memory Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "vm_swap") != null);
}

test "writeDiagnostics detects memory growth from large increase" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.memory_growth_kb, "102400"); // 100 MB growth
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: Memory Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "memory_growth") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "memory leak") != null);
}

test "writeDiagnostics detects CPU bound from thread parallelism" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var row = Row.init();
    row.set(.tag, "test");
    row.set(.thread_cpu_us, "3000000"); // 3 seconds thread CPU
    row.set(.wall_s, "1.0"); // 1 second wall
    const rows = [_]Row{row};

    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    _ = try writeDiagnostics(&writer, allocator, "test", &rows, null);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "Suspected: CPU Bound") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "thread_cpu/wall") != null);
}

test "normal approximation and erfc reference values" {
    const allocator = std.testing.allocator;
    try std.testing.expectApproxEqAbs(@as(f64, 0.15729920705028513), erfcPositive(1.0), 1.0e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.004677734981047266), erfcPositive(2.0), 1.0e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00002209049699858544), erfcPositive(3.0), 1.0e-12);

    var base: [21]f64 = undefined;
    var target: [21]f64 = undefined;
    for (&base, 0..) |*value, i| value.* = @floatFromInt(i);
    for (&target, 0..) |*value, i| value.* = @floatFromInt(i + 21);
    const p = try mannWhitneyP(allocator, &base, &target);
    try std.testing.expect(p < 0.001);
    const same = [_]f64{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
    try std.testing.expectEqual(@as(f64, 1), try mannWhitneyP(allocator, &same, &same));
}

test "aggregation owns values and formatting helpers work" {
    const allocator = std.testing.allocator;
    var first = Row.init();
    first.set(.wall_s, "1.5");
    first.set(.rchar_bytes, "1024");
    var second = Row.init();
    second.set(.wall_s, "2.5");
    second.set(.rchar_bytes, "not-a-number");
    const rows = [_]Row{ first, second };
    var stat = (try aggSeries(allocator, &rows, .wall_s)).?;
    defer stat.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), stat.n);
    try std.testing.expectEqual(@as(f64, 2.0), stat.med);

    const bytes = try fmtValue(allocator, 1024, .bytes);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("1.00 KiB", bytes);
    const count = try fmtValue(allocator, 1500, .cnt);
    defer allocator.free(count);
    try std.testing.expectEqualStrings("1.50 K", count);
    const rounded_count = try fmtValue(allocator, 2.5, .cnt);
    defer allocator.free(rounded_count);
    try std.testing.expectEqualStrings("2", rounded_count);
    const cell = try fmtCell(allocator, stat, .s);
    defer allocator.free(cell);
    try std.testing.expectEqualStrings("2.000 s [1.500 s–2.500 s]", cell);

    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    const headers = [_][]const u8{ "Metric", "A" };
    const table_rows = [_]TableRow{&.{ "Wall", "2.000 s" }};
    try writeMarkdownTable(&writer, &headers, &table_rows);
    try std.testing.expectEqualStrings(
        "| Metric | A |\n| --- | --- |\n| Wall | 2.000 s |\n",
        writer.buffered(),
    );
}

const perfkit_cli = @import("perfkit_data.zig");
const perfkit_csv = @import("perfkit_data.zig");
const perfkit_output = @import("perfkit_data.zig");

fn uniqueTags(allocator: std.mem.Allocator, rows: []const perfkit_model.Row) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        const tag = row.get(.tag);
        var seen = false;
        for (tags.items) |existing| {
            if (std.mem.eql(u8, existing, tag)) {
                seen = true;
                break;
            }
        }
        if (!seen) try tags.append(allocator, tag);
    }
    return tags.toOwnedSlice(allocator);
}

fn writeOmittedTags(base_tag: []const u8, target_tag: []const u8, tags: []const []const u8) void {
    var first = true;
    for (tags) |tag| {
        if (std.mem.eql(u8, tag, base_tag) or std.mem.eql(u8, tag, target_tag)) continue;
        if (first) {
            perfkit_output.eprint("[INFO] comparing {s} -> {s}; tags not shown: ", .{ base_tag, target_tag });
            first = false;
        } else {
            perfkit_output.eprint(", ", .{});
        }
        perfkit_output.eprint("{s}", .{tag});
    }
    if (!first) perfkit_output.eprint(" (use --base/--target).\n", .{});
}

fn changeText(allocator: std.mem.Allocator, delta: *const analysis.Delta) ![]const u8 {
    const separator = if (delta.mark == .none) "" else " ";
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
        delta.text,
        separator,
        analysis.markText(delta.mark),
    });
}

fn firstValue(rows: []const perfkit_model.Row, field: perfkit_model.Field) []const u8 {
    for (rows) |row| {
        const value = row.get(field);
        if (value.len != 0) return value;
    }
    return "";
}

fn writeGroupContext(writer: anytype, tag: []const u8, rows: []const perfkit_model.Row) !void {
    if (rows.len == 0) return;
    const command = firstValue(rows, .command);
    if (command.len == 0) return;
    if (command.len > 120) {
        try writer.print("  * {s}: {s}...\n", .{ tag, command[0..117] });
    } else {
        try writer.print("  * {s}: {s}\n", .{ tag, command });
    }
    for (rows) |row| {
        const other = row.get(.command);
        if (other.len != 0 and !std.mem.eql(u8, other, command)) {
            try writer.writeAll("  [note: this tag mixes different commands; the median may be meaningless]\n");
            break;
        }
    }
}

fn hasMultipleValues(rows: []const perfkit_model.Row, field: perfkit_model.Field) bool {
    var first: ?[]const u8 = null;
    for (rows) |row| {
        const value = row.get(field);
        if (value.len == 0) continue;
        if (first) |initial| {
            if (!std.mem.eql(u8, initial, value)) return true;
        } else {
            first = value;
        }
    }
    return false;
}

fn writeEnvironmentMismatch(writer: anytype, base_rows: []const perfkit_model.Row, target_rows: []const perfkit_model.Row) !void {
    const fields = [_]perfkit_model.Field{ .host, .cpu_model, .cpus_allowed };
    const labels = [_][]const u8{ "host", "CPU model", "available CPUs" };
    for (fields, labels) |field, label| {
        if (target_rows.len == 0) {
            if (hasMultipleValues(base_rows, field)) {
                try writer.print("  * [environment mismatch] {s}: {s} has multiple values in one group; the data should not be compared directly\n", .{ label, firstValue(base_rows, field) });
            }
            continue;
        }
        const base = firstValue(base_rows, field);
        const target = firstValue(target_rows, field);
        if (hasMultipleValues(base_rows, field) or hasMultipleValues(target_rows, field) or !std.mem.eql(u8, base, target)) {
            try writer.print("  * [environment mismatch] {s}: {s} vs {s}; the data should not be compared directly\n", .{ label, base, target });
        }
    }
}

fn differentPerfScopes(allocator: std.mem.Allocator, base_rows: []const perfkit_model.Row, target_rows: []const perfkit_model.Row) !bool {
    var scopes: std.ArrayList([]const u8) = .empty;
    for ([_][]const perfkit_model.Row{ base_rows, target_rows }) |rows| {
        for (rows) |row| {
            if (row.number(.instructions) == null) continue;
            const scope = if (row.get(.perf_scope).len == 0) "unknown" else row.get(.perf_scope);
            var seen = false;
            for (scopes.items) |existing| {
                if (std.mem.eql(u8, existing, scope)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try scopes.append(allocator, scope);
        }
    }
    return scopes.items.len > 1;
}

fn medianField(allocator: std.mem.Allocator, rows: []const perfkit_model.Row, field: perfkit_model.Field) !?f64 {
    const stat = try analysis.aggSeries(allocator, rows, field);
    if (stat) |value| return value.med;
    return null;
}

fn writeOutliers(writer: anytype, allocator: std.mem.Allocator, tag: []const u8, rows: []const perfkit_model.Row, header_written: *bool) !void {
    if (rows.len < 3) return;
    const med = (try medianField(allocator, rows, .invol_cs)) orelse return;
    var notes: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        const value = row.number(.invol_cs) orelse continue;
        if (value < 100 or value <= 3 * med) continue;
        const wall = try analysis.fmtValue(allocator, row.number(.wall_s), .s);
        const note = try std.fmt.allocPrint(allocator, "[{s}] {s} #{s}: involuntary CS {d}, median {d}, wall={s}", .{
            tag,
            row.get(.timestamp),
            row.get(.run_idx),
            value,
            med,
            wall,
        });
        try notes.append(allocator, note);
    }
    if (notes.items.len == 0) return;
    if (!header_written.*) {
        try writer.writeAll("\n[Rounds possibly disturbed (still counted in the statistics; re-run them instead of deleting rows)]\n");
        header_written.* = true;
    }
    for (notes.items) |note| try writer.print("  * {s}\n", .{note});
}

fn diagnosticNote(writer: anytype, wrote: *bool, comptime fmt: []const u8, args: anytype) !void {
    if (!wrote.*) {
        try writer.writeAll("\n[Automatic diagnosis hints]\n");
        wrote.* = true;
    }
    try writer.print("  * " ++ fmt ++ "\n", args);
}

/// Diagnostic note with bottleneck category classification.
fn categorizedNote(writer: anytype, wrote: *bool, kind: BottleneckKind, comptime fmt: []const u8, args: anytype) !void {
    if (!wrote.*) {
        try writer.writeAll("\n[Automatic diagnosis hints]\n");
        wrote.* = true;
    }
    try writer.print("  * [{s}] " ++ fmt ++ "\n", .{kind.label()} ++ args);
}

/// Confidence level for bottleneck diagnosis.
pub const Confidence = enum {
    high,
    medium,
    low,

    pub fn label(self: Confidence) []const u8 {
        return switch (self) {
            .high => "high",
            .medium => "medium",
            .low => "low",
        };
    }
};

/// Suspected bottleneck note with confidence level and evidence.
/// Outputs: "[Suspected: Category (confidence: X)] evidence: ..."
fn suspectedNote(writer: anytype, wrote: *bool, kind: BottleneckKind, confidence: Confidence, comptime evidence_fmt: []const u8, evidence_args: anytype, comptime suggestion_fmt: []const u8, suggestion_args: anytype) !void {
    if (!wrote.*) {
        try writer.writeAll("\n[Automatic diagnosis hints - suspected bottlenecks with evidence]\n");
        wrote.* = true;
    }
    try writer.print("  * [Suspected: {s} (confidence: {s})]\n", .{ kind.label(), confidence.label() });
    try writer.print("      Evidence: " ++ evidence_fmt ++ "\n", evidence_args);
    try writer.print("      Suggestion: " ++ suggestion_fmt ++ "\n", suggestion_args);
}

/// Bottleneck categories for automatic diagnosis.
pub const BottleneckKind = enum {
    cpu_bound,
    memory_bound,
    io_bound,
    lock_contention,
    scheduling_contention,
    other,

    pub fn label(self: BottleneckKind) []const u8 {
        return switch (self) {
            .cpu_bound => "CPU Bound",
            .memory_bound => "Memory Bound",
            .io_bound => "I/O Bound",
            .lock_contention => "Lock Contention",
            .scheduling_contention => "Scheduling Contention",
            .other => "Other",
        };
    }
};

fn writeDiagnostics(writer: anytype, allocator: std.mem.Allocator, tag: []const u8, rows: []const perfkit_model.Row, base_rows: ?[]const perfkit_model.Row) !bool {
    var wrote = false;

    // Collect all metrics needed for multi-metric joint judgment.
    const sys_pct = try medianField(allocator, rows, .sys_pct);
    const invol_cs = try medianField(allocator, rows, .invol_cs);
    const user_par = try medianField(allocator, rows, .user_par);
    const ipc = try medianField(allocator, rows, .ipc);
    const llc_miss_pct = try medianField(allocator, rows, .llc_miss_pct);
    const major_faults = try medianField(allocator, rows, .major_pf);
    const minor_faults = try medianField(allocator, rows, .minor_pf);
    const dtlb_miss_pct = try medianField(allocator, rows, .dtlb_miss_pct);
    const syscr = try medianField(allocator, rows, .syscr);
    const syscw = try medianField(allocator, rows, .syscw);
    const avg_read = try medianField(allocator, rows, .avg_read_bytes);
    const avg_write = try medianField(allocator, rows, .avg_write_bytes);
    const blkio_delay = try medianField(allocator, rows, .blkio_delay_s);
    // New metrics from CSV expansion.
    const runqueue_wait_ns = try medianField(allocator, rows, .runqueue_wait_ns);
    const thread_cpu_us = try medianField(allocator, rows, .thread_cpu_us);
    const vm_swap_kb = try medianField(allocator, rows, .vm_swap_kb);
    const memory_growth_kb = try medianField(allocator, rows, .memory_growth_kb);

    // === Lock Contention: multi-metric judgment ===
    // High sys CPU + high involuntary CS + (optionally high futex calls with strace)
    if (sys_pct != null and invol_cs != null) {
        const sys_val = sys_pct.?;
        const invol_val = invol_cs.?;
        if (sys_val >= 20.0 and invol_val >= 500) {
            try suspectedNote(writer, &wrote, .lock_contention, .high,
                "sys_pct={d:.1}%, invol_cs={d}", .{ sys_val, invol_val },
                "check for lock contention or hot syscalls with --strace-io", .{});
        } else if (sys_val >= 20.0) {
            try suspectedNote(writer, &wrote, .lock_contention, .low,
                "sys_pct={d:.1}%", .{sys_val},
                "high sys CPU may come from syscalls, memory management, or filesystem; use --strace-io for details", .{});
        }
    }

    // === Scheduling Contention: involuntary CS + low parallelism ===
    if (invol_cs != null and user_par != null) {
        const invol_val = invol_cs.?;
        const par_val = user_par.?;
        if (invol_val >= 1000 and par_val < 0.5) {
            try suspectedNote(writer, &wrote, .scheduling_contention, .high,
                "invol_cs={d}, user/wall={d:.2}x", .{ invol_val, par_val },
                "CPU scheduling contention or oversubscription likely", .{});
        } else if (invol_val >= 1000) {
            try suspectedNote(writer, &wrote, .scheduling_contention, .medium,
                "invol_cs={d}", .{invol_val},
                "high involuntary context switches indicate preemption", .{});
        }
    }

    // === Memory Bound: LLC miss + major faults + TLB pressure ===
    if (llc_miss_pct != null and major_faults != null) {
        const llc_val = llc_miss_pct.?;
        const major_val = major_faults.?;
        if (llc_val >= 10.0 and major_val >= 100) {
            try suspectedNote(writer, &wrote, .memory_bound, .high,
                "llc_miss_pct={d:.1}%, major_pf={d}", .{ llc_val, major_val },
                "memory-bandwidth or cache-capacity bound; consider THP/HugePages", .{});
        }
    }
    if (dtlb_miss_pct != null and minor_faults != null) {
        const dtlb_val = dtlb_miss_pct.?;
        const minor_val = minor_faults.?;
        if (dtlb_val >= 1.0 or minor_val >= 200000) {
            try suspectedNote(writer, &wrote, .memory_bound, .medium,
                "dtlb_miss_pct={d:.2}%, minor_pf={d}", .{ dtlb_val, minor_val },
                "heavy page-fault/TLB pressure; consider THP/HugePages", .{});
        }
    }

    // === New metric-based diagnostics ===
    // Scheduling contention: high runqueue wait time
    if (runqueue_wait_ns != null and runqueue_wait_ns.? >= 100_000_000) { // >= 100ms
        const wait_s = runqueue_wait_ns.? / std.time.ns_per_s;
        try suspectedNote(writer, &wrote, .scheduling_contention, .medium,
            "runqueue_wait={d:.2} s", .{wait_s},
            "high CPU runqueue wait indicates scheduling contention or CPU oversubscription", .{});
    }

    // Memory pressure: high swap usage
    if (vm_swap_kb != null and vm_swap_kb.? >= 102400) { // >= 100 MB
        try suspectedNote(writer, &wrote, .memory_bound, .medium,
            "vm_swap={d} KiB", .{vm_swap_kb.?},
            "significant swap usage indicates memory pressure; consider reducing memory footprint", .{});
    }

    // Memory growth: large memory growth may indicate a leak
    if (memory_growth_kb != null and memory_growth_kb.? >= 51200) { // >= 50 MB
        try suspectedNote(writer, &wrote, .memory_bound, .low,
            "memory_growth={d} KiB", .{memory_growth_kb.?},
            "large memory growth may indicate a memory leak; check allocation patterns", .{});
    }

    // Parallelism efficiency: thread CPU time vs wall time
    if (thread_cpu_us != null) {
        const wall_s = try medianField(allocator, rows, .wall_s);
        if (wall_s != null and wall_s.? > 0) {
            const thread_cpu_s = thread_cpu_us.? / 1_000_000.0;
            const parallelism = thread_cpu_s / wall_s.?;
            if (parallelism >= 2.0) {
                try suspectedNote(writer, &wrote, .cpu_bound, .medium,
                    "thread_cpu/wall={d:.2}x", .{parallelism},
                    "high thread-level parallelism indicates multi-threaded compute workload", .{});
            }
        }
    }

    // === I/O Bound: small syscalls + high syscall count ===
    if (syscr != null and avg_read != null) {
        const syscr_val = syscr.?;
        const avg_val = avg_read.?;
        if (syscr_val >= 10000 and avg_val < 16384) {
            try suspectedNote(writer, &wrote, .io_bound, .high,
                "syscr={d}, avg_read={d:.1} B", .{ syscr_val, avg_val },
                "many small reads; larger user-space buffers or sequential prefetch will help", .{});
        }
    }
    if (syscw != null and avg_write != null) {
        const syscw_val = syscw.?;
        const avg_val = avg_write.?;
        if (syscw_val >= 10000 and avg_val < 16384) {
            try suspectedNote(writer, &wrote, .io_bound, .high,
                "syscw={d}, avg_write={d:.1} B", .{ syscw_val, avg_val },
                "many small writes; consider batching buffered writes", .{});
        }
    }
    // I/O wait: high blkio delay
    if (blkio_delay != null and blkio_delay.? >= 0.1) {
        try suspectedNote(writer, &wrote, .io_bound, .medium,
            "blkio_delay={d:.4} s", .{blkio_delay.?},
            "significant block I/O wait; check disk I/O patterns", .{});
    }

    // === CPU Bound: high parallelism + high IPC ===
    if (user_par != null and ipc != null) {
        const par_val = user_par.?;
        const ipc_val = ipc.?;
        if (par_val >= 0.8 and ipc_val >= 1.0) {
            try suspectedNote(writer, &wrote, .cpu_bound, .high,
                "user/wall={d:.2}x, IPC={d:.2}", .{ par_val, ipc_val },
                "compute-bound workload", .{});
        }
    }

    // === Write amplification ===
    const logical_write = try medianField(allocator, rows, .wchar_bytes);
    const net_write = try medianField(allocator, rows, .net_write_bytes);
    if (logical_write != null and net_write != null and syscw != null) {
        const logical_val = logical_write.?;
        const net_val = net_write.?;
        const syscw_val = syscw.?;
        if (net_val > logical_val * 1.5 and net_val > 10 * 1024 * 1024) {
            if (net_val > (logical_val + syscw_val * 8192) * 1.2) {
                try suspectedNote(writer, &wrote, .io_bound, .medium,
                    "net_write={d} B, logical_write={d} B", .{ net_val, logical_val },
                    "probably mmap writes, not write() amplification", .{});
            } else {
                try suspectedNote(writer, &wrote, .io_bound, .medium,
                    "net_write={d} B, logical_write={d} B", .{ net_val, logical_val },
                    "possible write amplification; check fsync and random overwrites", .{});
            }
        }
    }

    // === mmap hidden reads ===
    const hidden_read = try medianField(allocator, rows, .mmap_hidden_read_bytes);
    if (hidden_read != null and hidden_read.? >= 10 * 1024 * 1024) {
        try suspectedNote(writer, &wrote, .memory_bound, .medium,
            "mmap_hidden_read={d} B", .{hidden_read.?},
            "potential mmap/non-read() disk reads; inspect Major Faults and madvise hints", .{});
    }

    // === Hardware counters running low ===
    const running = try medianField(allocator, rows, .perf_running_pct);
    if (running) |value| {
        if (value < 90.0) try diagnosticNote(writer, &wrote, "[{s}] hardware counters running only {d:.1}%: hardware metrics are estimates.", .{ tag, value });
    }

    // === A/B comparison diagnosis ===
    if (base_rows) |base| {
        const base_instructions = try medianField(allocator, base, .instructions);
        const target_instructions = try medianField(allocator, rows, .instructions);
        const base_wall = try medianField(allocator, base, .wall_s);
        const target_wall = try medianField(allocator, rows, .wall_s);
        if (base_instructions != null and target_instructions != null and base_wall != null and target_wall != null and base_instructions.? > 0 and base_wall.? > 0) {
            const instruction_change = (target_instructions.? - base_instructions.?) / base_instructions.? * 100.0;
            const wall_change = (target_wall.? - base_wall.?) / base_wall.? * 100.0;
            if (instruction_change <= -10.0 and wall_change > -5.0) {
                try suspectedNote(writer, &wrote, .scheduling_contention, .medium,
                    "instructions {d:.1}%, wall {d:.1}%", .{ instruction_change, wall_change },
                    "likely preemption noise, I/O blocking, or an untouched serial path", .{});
            }
        }
    }
    return wrote;
}

fn tagExists(tags: []const []const u8, tag: []const u8) bool {
    for (tags) |candidate| {
        if (std.mem.eql(u8, candidate, tag)) return true;
    }
    return false;
}

pub fn analyze(backing_allocator: std.mem.Allocator, options: perfkit_cli.AnalyzeOptions) !void {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var data = try perfkit_csv.readCsv(allocator, options.path);
    defer data.deinit();
    var filtered_rows: std.ArrayList(perfkit_model.Row) = .empty;
    var skipped_strace: usize = 0;
    var failed: std.StringHashMap(usize) = .init(allocator);
    defer failed.deinit();
    for (data.rows) |*row| {
        if (!options.include_strace and row.isStrace()) {
            skipped_strace += 1;
            continue;
        }
        if (!options.include_failed and !row.isSuccessful()) {
            const tag = row.get(.tag);
            const entry = try failed.getOrPut(tag);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
            continue;
        }
        try filtered_rows.append(allocator, row.*);
    }
    if (skipped_strace != 0) perfkit_output.eprint("[INFO] automatically excluded {d} strace diagnostic records (add --include-strace to include).\n", .{skipped_strace});
    if (failed.count() != 0) {
        perfkit_output.eprint("[WARN] excluded records where the target failed (non-zero exit code): ", .{});
        var iterator = failed.iterator();
        var first = true;
        while (iterator.next()) |entry| {
            if (!first) perfkit_output.eprint(", ", .{});
            first = false;
            perfkit_output.eprint("{s}={d}", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        perfkit_output.eprint(" (add --include-failed to include).\n", .{});
    }
    const tags = try uniqueTags(allocator, filtered_rows.items);
    if (tags.len == 0) {
        perfkit_output.eprint("[ERROR] no analyzable records in the CSV.\n", .{});
        return error.NoRows;
    }
    if (options.base != null and options.target != null and std.mem.eql(u8, options.base.?, options.target.?)) return error.SameTag;
    if (options.base) |tag| {
        if (!tagExists(tags, tag)) return error.MissingGroup;
    }
    if (options.target) |tag| {
        if (!tagExists(tags, tag)) return error.MissingGroup;
    }

    var base_tag = options.base orelse tags[0];
    var target_tag = options.target orelse tags[tags.len - 1];
    var do_delta = tags.len > 1;
    if (tags.len > 1) {
        if (options.base == null and options.target != null) {
            for (tags) |tag| {
                if (!std.mem.eql(u8, tag, target_tag)) {
                    base_tag = tag;
                    break;
                }
            }
        }
        if (options.target == null and options.base != null) {
            var i = tags.len;
            while (i > 0) {
                i -= 1;
                if (!std.mem.eql(u8, tags[i], base_tag)) {
                    target_tag = tags[i];
                    break;
                }
            }
        }
        if (std.mem.eql(u8, base_tag, target_tag)) return error.SameTag;
    } else {
        base_tag = tags[0];
        target_tag = tags[0];
        do_delta = false;
    }
    if (tags.len > 2) writeOmittedTags(base_tag, target_tag, tags);

    var base_rows: std.ArrayList(perfkit_model.Row) = .empty;
    var target_rows: std.ArrayList(perfkit_model.Row) = .empty;
    for (filtered_rows.items) |*row| {
        const tag = row.get(.tag);
        if (std.mem.eql(u8, tag, base_tag)) {
            try base_rows.append(allocator, row.*);
        } else if (do_delta and std.mem.eql(u8, tag, target_tag)) {
            try target_rows.append(allocator, row.*);
        }
    }
    if (base_rows.items.len == 0 or (do_delta and target_rows.items.len == 0)) return error.MissingGroup;
    const scope_mismatch = do_delta and try differentPerfScopes(allocator, base_rows.items, target_rows.items);

    var report: std.Io.Writer.Allocating = .init(allocator);
    defer report.deinit();
    if (do_delta) {
        try report.writer.print("\n[Verdict] {s} vs {s}:\n", .{ target_tag, base_tag });
        if (base_rows.items.len < 4 or target_rows.items.len < 4) {
            try report.writer.print(" fewer than 4 rounds per group, indeterminate (recommend at least 5 per group)\n", .{});
        } else {
            for (analysis.VERDICT_METRICS) |metric| {
                if (scope_mismatch and analysis.isPerfScoped(metric.column)) {
                    try report.writer.print("  {s}: scopes differ, not comparable\n", .{metric.label});
                    continue;
                }
                const base_stat = try analysis.aggSeries(allocator, base_rows.items, metric.column);
                const target_stat = try analysis.aggSeries(allocator, target_rows.items, metric.column);
                const delta = try analysis.calcDelta(allocator, base_stat, target_stat, metric.lower_better, metric.kind);
                if (!std.mem.eql(u8, delta.text, "N/A")) {
                    try report.writer.print("  {s}: {s} {s}\n", .{ metric.label, delta.text, analysis.markText(delta.mark) });
                }
            }
        }
    } else {
        try report.writer.print("\n[Summary] {s}, cells are median [min–max]\n", .{base_tag});
    }
    try writeGroupContext(&report.writer, base_tag, base_rows.items);
    if (do_delta) try writeGroupContext(&report.writer, target_tag, target_rows.items);
    try writeEnvironmentMismatch(&report.writer, base_rows.items, target_rows.items);
    try report.writer.writeByte('\n');

    var headers: std.ArrayList([]const u8) = .empty;
    try headers.append(allocator, "Metric");
    const base_header = try std.fmt.allocPrint(allocator, "{s} (n={d})", .{ base_tag, base_rows.items.len });
    try headers.append(allocator, base_header);
    if (do_delta) {
        const target_header = try std.fmt.allocPrint(allocator, "{s} (n={d})", .{ target_tag, target_rows.items.len });
        try headers.append(allocator, target_header);
        try headers.append(allocator, "Change (median)");
    }

    var table_rows: std.ArrayList(analysis.TableRow) = .empty;
    var zero_labels: std.ArrayList([]const u8) = .empty;
    for (analysis.ANALYSIS_METRICS) |metric| {
        const base_stat = try analysis.aggSeries(allocator, base_rows.items, metric.column);
        const target_stat = if (do_delta) try analysis.aggSeries(allocator, target_rows.items, metric.column) else null;
        if (base_stat == null and target_stat == null) continue;
        const base_zero = if (base_stat) |stat| stat.min == 0 and stat.max == 0 else false;
        const target_zero = if (target_stat) |stat| stat.min == 0 and stat.max == 0 else false;
        if (!options.all and base_stat != null and (!do_delta or target_stat != null) and base_zero and (!do_delta or target_zero)) {
            try zero_labels.append(allocator, metric.label);
            continue;
        }
        const base_cell = try analysis.fmtCell(allocator, base_stat, metric.kind);
        const target_cell = if (do_delta) try analysis.fmtCell(allocator, target_stat, metric.kind) else "";
        var change: []const u8 = "";
        if (do_delta) {
            if (scope_mismatch and analysis.isPerfScoped(metric.column)) {
                change = "scopes differ";
            } else {
                const delta = try analysis.calcDelta(allocator, base_stat, target_stat, metric.lower_better, metric.kind);
                change = try changeText(allocator, &delta);
            }
        }
        const cells = try allocator.alloc([]const u8, if (do_delta) 4 else 2);
        cells[0] = metric.label;
        cells[1] = base_cell;
        if (do_delta) {
            cells[2] = target_cell;
            cells[3] = change;
        }
        try table_rows.append(allocator, cells);
    }
    if (options.format == .md) {
        try analysis.writeMarkdownTable(&report.writer, headers.items, table_rows.items);
    } else {
        try analysis.writeTable(&report.writer, headers.items, table_rows.items);
    }
    if (zero_labels.items.len != 0) {
        try report.writer.writeAll("\nzero in all rounds, not listed: ");
        for (zero_labels.items, 0..) |label, i| {
            if (i != 0) try report.writer.writeAll(", ");
            try report.writer.writeAll(label);
        }
        try report.writer.writeByte('\n');
    }
    if (do_delta) try report.writer.writeAll("\nmarks: ✓ improved  ! regressed  ~ difference not statistically significant  ? fewer than 4 rounds per group, indeterminate\n");
    var outlier_header = false;
    try writeOutliers(&report.writer, allocator, base_tag, base_rows.items, &outlier_header);
    if (do_delta) try writeOutliers(&report.writer, allocator, target_tag, target_rows.items, &outlier_header);
    if (scope_mismatch) try report.writer.writeAll("  * [compare diagnosis] the two groups have different perf scopes; hardware counts are not comparable.\n");
    _ = try writeDiagnostics(&report.writer, allocator, if (do_delta) target_tag else base_tag, if (do_delta) target_rows.items else base_rows.items, if (do_delta and !scope_mismatch) base_rows.items else null);

    const text = try report.toOwnedSlice();
    perfkit_output.writeAll(1, text);
}

test "report module compiles" {
    _ = analyze;
}

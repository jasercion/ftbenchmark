const std = @import("std");

const Color = [3]u8;

pub const StepStat = struct {
    name: []const u8,
    duration_ns: i128,
    peak_rss_kb: ?u64,
    cpu_usage_percent: ?f64,
    success: bool,
};

pub const TestReport = struct {
    name: []const u8,
    title: []const u8,
    steps: []const StepStat,
};

const Canvas = struct {
    allocator: std.mem.Allocator,
    width: usize,
    height: usize,
    pixels: []u8,

    fn init(allocator: std.mem.Allocator, width: usize, height: usize, fill_color: Color) !Canvas {
        const pixels = try allocator.alloc(u8, width * height * 3);
        var canvas = Canvas{ .allocator = allocator, .width = width, .height = height, .pixels = pixels };
        canvas.fill(fill_color);
        return canvas;
    }

    fn deinit(self: *Canvas) void {
        self.allocator.free(self.pixels);
    }

    fn fill(self: *Canvas, color: Color) void {
        var y: usize = 0;
        while (y < self.height) : (y += 1) {
            var x: usize = 0;
            while (x < self.width) : (x += 1) self.pixel(x, y, color);
        }
    }

    fn pixel(self: *Canvas, x: usize, y: usize, color: Color) void {
        if (x >= self.width or y >= self.height) return;
        const index = (y * self.width + x) * 3;
        @memcpy(self.pixels[index .. index + 3], &color);
    }

    fn rect(self: *Canvas, x: usize, y: usize, width: usize, height: usize, color: Color) void {
        const end_y = @min(y +| height, self.height);
        const end_x = @min(x +| width, self.width);
        var row = y;
        while (row < end_y) : (row += 1) {
            var column = x;
            while (column < end_x) : (column += 1) self.pixel(column, row, color);
        }
    }

    fn text(self: *Canvas, x: usize, y: usize, value: []const u8, color: Color, max_chars: usize) void {
        var cursor = x;
        for (value[0..@min(value.len, max_chars)]) |raw_char| {
            const char = if (raw_char >= 'a' and raw_char <= 'z') raw_char - ('a' - 'A') else raw_char;
            const columns = glyph(char);
            for (columns, 0..) |bits, column| {
                var row: usize = 0;
                while (row < 7) : (row += 1) {
                    if ((bits & (@as(u8, 1) << @intCast(row))) != 0) self.pixel(cursor + column, y + row, color);
                }
            }
            cursor += 6;
            if (cursor >= self.width) return;
        }
    }
};

const background: Color = .{ 250, 252, 255 };
const ink: Color = .{ 36, 48, 65 };
const muted: Color = .{ 105, 119, 137 };
const grid: Color = .{ 221, 228, 236 };
const blue: Color = .{ 54, 117, 204 };
const green: Color = .{ 45, 154, 111 };
const red: Color = .{ 202, 75, 75 };

/// Return the directory containing the results file, or `.` for a bare filename.
pub fn outputDirFor(allocator: std.mem.Allocator, output_file: []const u8) ![]const u8 {
    const dirname = std.fs.path.dirname(output_file) orelse return try allocator.dupe(u8, ".");
    if (dirname.len == 0) return try allocator.dupe(u8, ".");
    return try allocator.dupe(u8, dirname);
}

pub fn generateTestReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    test_name: []const u8,
    title: []const u8,
    steps: []const StepStat,
) !void {
    const safe_name = try safeFileName(allocator, test_name);
    defer allocator.free(safe_name);

    var table = try drawTable(allocator, title, steps);
    defer table.deinit();
    try writeCanvas(allocator, io, output_dir, safe_name, "table", &table);

    var duration_chart = try drawBarChart(allocator, title, steps, .duration);
    defer duration_chart.deinit();
    try writeCanvas(allocator, io, output_dir, safe_name, "duration_chart", &duration_chart);

    var memory_chart = try drawBarChart(allocator, title, steps, .memory);
    defer memory_chart.deinit();
    try writeCanvas(allocator, io, output_dir, safe_name, "memory_chart", &memory_chart);

    var cpu_chart = try drawBarChart(allocator, title, steps, .cpu);
    defer cpu_chart.deinit();
    try writeCanvas(allocator, io, output_dir, safe_name, "cpu_chart", &cpu_chart);
}

pub fn generateComparisonReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    reports: []const TestReport,
) !void {
    var rows = std.array_list.Managed(StepStat).init(allocator);
    defer rows.deinit();
    for (reports) |test_report| {
        var total_duration: i128 = 0;
        var peak_memory: ?u64 = null;
        var success = true;
        for (test_report.steps) |step| {
            total_duration += step.duration_ns;
            success = success and step.success;
            if (step.peak_rss_kb) |rss| {
                peak_memory = @max(peak_memory orelse 0, rss);
            }
        }
        try rows.append(.{
            .name = test_report.name,
            .duration_ns = total_duration,
            .peak_rss_kb = peak_memory,
            .cpu_usage_percent = averageCpuUsage(test_report.steps),
            .success = success,
        });
    }

    var table = try drawTable(allocator, "SUBTEST COMPARISON", rows.items);
    defer table.deinit();
    try writeCanvas(allocator, io, output_dir, "summary", "table", &table);

    var duration_chart = try drawBarChart(allocator, "SUBTEST DURATION COMPARISON", rows.items, .duration);
    defer duration_chart.deinit();
    try writeCanvas(allocator, io, output_dir, "summary", "duration_chart", &duration_chart);

    var memory_chart = try drawBarChart(allocator, "SUBTEST MEMORY COMPARISON", rows.items, .memory);
    defer memory_chart.deinit();
    try writeCanvas(allocator, io, output_dir, "summary", "memory_chart", &memory_chart);

    var cpu_chart = try drawBarChart(allocator, "SUBTEST CPU USAGE COMPARISON", rows.items, .cpu);
    defer cpu_chart.deinit();
    try writeCanvas(allocator, io, output_dir, "summary", "cpu_chart", &cpu_chart);
}

fn averageCpuUsage(steps: []const StepStat) ?f64 {
    if (steps.len == 0) return null;
    var total_duration_ns: i128 = 0;
    var weighted_cpu: f64 = 0;
    for (steps) |step| {
        const cpu = step.cpu_usage_percent orelse return null;
        if (step.duration_ns < 0 or !std.math.isFinite(cpu) or cpu < 0) return null;
        total_duration_ns += step.duration_ns;
        weighted_cpu += cpu * @as(f64, @floatFromInt(step.duration_ns));
    }
    if (total_duration_ns <= 0) return null;
    return weighted_cpu / @as(f64, @floatFromInt(total_duration_ns));
}

fn safeFileName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const result = try allocator.alloc(u8, name.len);
    for (name, 0..) |char, index| {
        result[index] = if ((char >= 'a' and char <= 'z') or (char >= 'A' and char <= 'Z') or
            (char >= '0' and char <= '9') or char == '_' or char == '-') char else '_';
    }
    return result;
}

fn writeCanvas(
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    prefix: []const u8,
    suffix: []const u8,
    canvas: *const Canvas,
) !void {
    const filename = try std.fmt.allocPrint(allocator, "{s}_{s}.png", .{ prefix, suffix });
    defer allocator.free(filename);
    const path = try std.fs.path.join(allocator, &.{ output_dir, filename });
    defer allocator.free(path);
    const png = try encodePng(allocator, canvas);
    defer allocator.free(png);

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writer.interface.writeAll(png);
    try writer.interface.flush();
}

fn drawTable(allocator: std.mem.Allocator, title: []const u8, steps: []const StepStat) !Canvas {
    const width: usize = 1080;
    const height = 116 + steps.len * 42;
    var canvas = try Canvas.init(allocator, width, height, background);
    errdefer canvas.deinit();
    canvas.text(24, 20, title, ink, 100);
    canvas.text(24, 58, "STEP", muted, 28);
    canvas.text(650, 58, "DURATION", muted, 18);
    canvas.text(810, 58, "CPU %", muted, 10);
    canvas.text(900, 58, "MEMORY", muted, 12);
    canvas.text(1000, 58, "STATUS", muted, 12);
    canvas.rect(20, 78, width - 40, 1, grid);

    for (steps, 0..) |step, index| {
        const y = 94 + index * 42;
        const duration = try std.fmt.allocPrint(allocator, "{d:.3} SEC", .{durationSeconds(step.duration_ns)});
        defer allocator.free(duration);
        const memory = if (step.peak_rss_kb) |rss|
            try std.fmt.allocPrint(allocator, "{d:.1} MB", .{@as(f64, @floatFromInt(rss)) / 1024.0})
        else
            try allocator.dupe(u8, "N/A");
        defer allocator.free(memory);
        const cpu = if (step.cpu_usage_percent) |percent|
            try std.fmt.allocPrint(allocator, "{d:.1}%", .{percent})
        else
            try allocator.dupe(u8, "N/A");
        defer allocator.free(cpu);
        canvas.text(24, y, step.name, ink, 96);
        canvas.text(650, y, duration, ink, 24);
        canvas.text(810, y, cpu, ink, 14);
        canvas.text(900, y, memory, ink, 20);
        canvas.text(1000, y, if (step.success) "OK" else "FAILED", if (step.success) green else red, 12);
        canvas.rect(20, y + 26, width - 40, 1, grid);
    }
    return canvas;
}

const ChartMetric = enum { duration, memory, cpu };

fn drawBarChart(
    allocator: std.mem.Allocator,
    title: []const u8,
    steps: []const StepStat,
    metric: ChartMetric,
) !Canvas {
    const width: usize = 1080;
    const height = @max(@as(usize, 360), 112 + steps.len * 52);
    var canvas = try Canvas.init(allocator, width, height, background);
    errdefer canvas.deinit();
    canvas.text(24, 20, title, ink, 100);
    canvas.text(24, 48, switch (metric) {
        .duration => "SECONDS",
        .memory => "MEGABYTES",
        .cpu => "CPU PERCENT",
    }, muted, 24);

    const label_width: usize = 252;
    const bar_x = label_width + 24;
    const bar_max_width = width - bar_x - 170;
    const top = 88;
    const row_height: usize = 52;
    var maximum: f64 = 0;
    for (steps) |step| maximum = @max(maximum, chartValue(step, metric) orelse 0);
    const scale_max = if (maximum == 0) 1 else maximum;

    for (steps, 0..) |step, index| {
        const y = top + index * row_height;
        const value = chartValue(step, metric);
        canvas.text(24, y + 7, step.name, ink, 38);
        canvas.rect(bar_x, y + 5, bar_max_width, 22, grid);
        if (value) |number| {
            const bar_width = if (number == 0) 0 else @max(@as(usize, 2), @as(usize, @intFromFloat((number / scale_max) * @as(f64, @floatFromInt(bar_max_width)))));
            canvas.rect(bar_x, y + 5, bar_width, 22, if (step.success) blue else red);
            const label = switch (metric) {
                .duration => try std.fmt.allocPrint(allocator, "{d:.3} S", .{number}),
                .memory => try std.fmt.allocPrint(allocator, "{d:.1} MB", .{number}),
                .cpu => try std.fmt.allocPrint(allocator, "{d:.1}%", .{number}),
            };
            defer allocator.free(label);
            canvas.text(bar_x + bar_max_width + 14, y + 12, label, ink, 24);
        } else {
            canvas.text(bar_x + bar_max_width + 14, y + 12, "N/A", muted, 12);
        }
        canvas.rect(bar_x, y + 37, bar_max_width, 1, grid);
    }
    return canvas;
}

fn chartValue(step: StepStat, metric: ChartMetric) ?f64 {
    return switch (metric) {
        .duration => durationSeconds(step.duration_ns),
        .memory => if (step.peak_rss_kb) |rss| @as(f64, @floatFromInt(rss)) / 1024.0 else null,
        .cpu => step.cpu_usage_percent,
    };
}

fn durationSeconds(duration_ns: i128) f64 {
    return @as(f64, @floatFromInt(@max(0, duration_ns))) / 1_000_000_000.0;
}

fn encodePng(allocator: std.mem.Allocator, canvas: *const Canvas) ![]u8 {
    var raw = std.array_list.Managed(u8).init(allocator);
    defer raw.deinit();
    const row_size = canvas.width * 3;
    try raw.ensureTotalCapacity(canvas.height * (row_size + 1));
    var y: usize = 0;
    while (y < canvas.height) : (y += 1) {
        try raw.append(0);
        const start = y * row_size;
        try raw.appendSlice(canvas.pixels[start .. start + row_size]);
    }

    var zlib = std.array_list.Managed(u8).init(allocator);
    defer zlib.deinit();
    try zlib.appendSlice(&.{ 0x78, 0x01 });
    var offset: usize = 0;
    while (offset < raw.items.len) {
        const block_len = @min(raw.items.len - offset, 65535);
        const final_block = offset + block_len == raw.items.len;
        try zlib.append(if (final_block) 1 else 0);
        const len: u16 = @intCast(block_len);
        const nlen = ~len;
        try zlib.append(@truncate(len));
        try zlib.append(@truncate(len >> 8));
        try zlib.append(@truncate(nlen));
        try zlib.append(@truncate(nlen >> 8));
        try zlib.appendSlice(raw.items[offset .. offset + block_len]);
        offset += block_len;
    }
    const adler = adler32(raw.items);
    try appendU32Big(&zlib, adler);

    var png = std.array_list.Managed(u8).init(allocator);
    errdefer png.deinit();
    try png.appendSlice(&.{ 137, 80, 78, 71, 13, 10, 26, 10 });
    var header: [13]u8 = undefined;
    writeU32Big(header[0..4], @intCast(canvas.width));
    writeU32Big(header[4..8], @intCast(canvas.height));
    header[8] = 8;
    header[9] = 2;
    header[10] = 0;
    header[11] = 0;
    header[12] = 0;
    try appendChunk(&png, "IHDR", &header);
    try appendChunk(&png, "IDAT", zlib.items);
    try appendChunk(&png, "IEND", &.{});
    return png.toOwnedSlice();
}

fn appendChunk(output: *std.array_list.Managed(u8), chunk_type: *const [4]u8, data: []const u8) !void {
    try appendU32Big(output, @intCast(data.len));
    try output.appendSlice(chunk_type);
    try output.appendSlice(data);
    var crc: u32 = 0xffff_ffff;
    crc = updateCrc32(crc, chunk_type);
    crc = updateCrc32(crc, data);
    try appendU32Big(output, ~crc);
}

fn updateCrc32(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    for (bytes) |byte| {
        crc ^= byte;
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) crc = if ((crc & 1) != 0) (crc >> 1) ^ 0xedb8_8320 else crc >> 1;
    }
    return crc;
}

fn adler32(bytes: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (bytes) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

fn appendU32Big(output: *std.array_list.Managed(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    writeU32Big(&bytes, value);
    try output.appendSlice(&bytes);
}

fn writeU32Big(bytes: []u8, value: u32) void {
    bytes[0] = @truncate(value >> 24);
    bytes[1] = @truncate(value >> 16);
    bytes[2] = @truncate(value >> 8);
    bytes[3] = @truncate(value);
}

fn glyph(char: u8) [5]u8 {
    return switch (char) {
        'A' => .{ 0x7e, 0x11, 0x11, 0x11, 0x7e },
        'B' => .{ 0x7f, 0x49, 0x49, 0x49, 0x36 },
        'C' => .{ 0x3e, 0x41, 0x41, 0x41, 0x22 },
        'D' => .{ 0x7f, 0x41, 0x41, 0x22, 0x1c },
        'E' => .{ 0x7f, 0x49, 0x49, 0x49, 0x41 },
        'F' => .{ 0x7f, 0x09, 0x09, 0x09, 0x01 },
        'G' => .{ 0x3e, 0x41, 0x49, 0x49, 0x7a },
        'H' => .{ 0x7f, 0x08, 0x08, 0x08, 0x7f },
        'I' => .{ 0x00, 0x41, 0x7f, 0x41, 0x00 },
        'J' => .{ 0x20, 0x40, 0x41, 0x3f, 0x01 },
        'K' => .{ 0x7f, 0x08, 0x14, 0x22, 0x41 },
        'L' => .{ 0x7f, 0x40, 0x40, 0x40, 0x40 },
        'M' => .{ 0x7f, 0x02, 0x0c, 0x02, 0x7f },
        'N' => .{ 0x7f, 0x04, 0x08, 0x10, 0x7f },
        'O' => .{ 0x3e, 0x41, 0x41, 0x41, 0x3e },
        'P' => .{ 0x7f, 0x09, 0x09, 0x09, 0x06 },
        'Q' => .{ 0x3e, 0x41, 0x51, 0x21, 0x5e },
        'R' => .{ 0x7f, 0x09, 0x19, 0x29, 0x46 },
        'S' => .{ 0x46, 0x49, 0x49, 0x49, 0x31 },
        'T' => .{ 0x01, 0x01, 0x7f, 0x01, 0x01 },
        'U' => .{ 0x3f, 0x40, 0x40, 0x40, 0x3f },
        'V' => .{ 0x1f, 0x20, 0x40, 0x20, 0x1f },
        'W' => .{ 0x3f, 0x40, 0x38, 0x40, 0x3f },
        'X' => .{ 0x63, 0x14, 0x08, 0x14, 0x63 },
        'Y' => .{ 0x07, 0x08, 0x70, 0x08, 0x07 },
        'Z' => .{ 0x61, 0x51, 0x49, 0x45, 0x43 },
        '0' => .{ 0x3e, 0x51, 0x49, 0x45, 0x3e },
        '1' => .{ 0x00, 0x42, 0x7f, 0x40, 0x00 },
        '2' => .{ 0x42, 0x61, 0x51, 0x49, 0x46 },
        '3' => .{ 0x21, 0x41, 0x45, 0x4b, 0x31 },
        '4' => .{ 0x18, 0x14, 0x12, 0x7f, 0x10 },
        '5' => .{ 0x27, 0x45, 0x45, 0x45, 0x39 },
        '6' => .{ 0x3c, 0x4a, 0x49, 0x49, 0x30 },
        '7' => .{ 0x01, 0x71, 0x09, 0x05, 0x03 },
        '8' => .{ 0x36, 0x49, 0x49, 0x49, 0x36 },
        '9' => .{ 0x06, 0x49, 0x49, 0x29, 0x1e },
        ' ' => .{ 0, 0, 0, 0, 0 },
        '-' => .{ 0x08, 0x08, 0x08, 0x08, 0x08 },
        '_' => .{ 0x40, 0x40, 0x40, 0x40, 0x40 },
        '.' => .{ 0, 0x60, 0x60, 0, 0 },
        ':' => .{ 0, 0x36, 0x36, 0, 0 },
        '/' => .{ 0x20, 0x10, 0x08, 0x04, 0x02 },
        '%' => .{ 0x63, 0x13, 0x08, 0x64, 0x63 },
        '(' => .{ 0, 0x1c, 0x22, 0x41, 0 },
        ')' => .{ 0, 0x41, 0x22, 0x1c, 0 },
        '?' => .{ 0x02, 0x01, 0x51, 0x09, 0x06 },
        else => .{ 0x02, 0x01, 0x51, 0x09, 0x06 },
    };
}

test "PNG encoder writes a valid signature" {
    var canvas = try Canvas.init(std.testing.allocator, 2, 2, background);
    defer canvas.deinit();
    const png = try encodePng(std.testing.allocator, &canvas);
    defer std.testing.allocator.free(png);
    try std.testing.expectEqualSlices(u8, &.{ 137, 80, 78, 71, 13, 10, 26, 10 }, png[0..8]);
}

test "output directory comes from results file path" {
    const allocator = std.testing.allocator;
    const current_dir = try outputDirFor(allocator, "results.txt");
    defer allocator.free(current_dir);
    try std.testing.expectEqualStrings(".", current_dir);

    const nested_dir = try outputDirFor(allocator, "reports/results.txt");
    defer allocator.free(nested_dir);
    try std.testing.expectEqualStrings("reports", nested_dir);
}

test "CPU chart values preserve multicore percentages" {
    const step = StepStat{
        .name = "parallel step",
        .duration_ns = 1_000_000_000,
        .peak_rss_kb = null,
        .cpu_usage_percent = 235.5,
        .success = true,
    };
    try std.testing.expectEqual(@as(?f64, 235.5), chartValue(step, .cpu));
}

test "subtest CPU average is duration weighted and requires every measurement" {
    const steps = [_]StepStat{
        .{ .name = "short", .duration_ns = 1_000_000_000, .peak_rss_kb = null, .cpu_usage_percent = 10, .success = true },
        .{ .name = "long", .duration_ns = 3_000_000_000, .peak_rss_kb = null, .cpu_usage_percent = 50, .success = true },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 40), averageCpuUsage(&steps).?, 0.0001);

    var missing = steps;
    missing[1].cpu_usage_percent = null;
    try std.testing.expectEqual(@as(?f64, null), averageCpuUsage(&missing));

    var zero_duration = steps;
    zero_duration[0].duration_ns = 0;
    zero_duration[1].duration_ns = 0;
    try std.testing.expectEqual(@as(?f64, null), averageCpuUsage(&zero_duration));
}

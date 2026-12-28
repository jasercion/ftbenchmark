// src/fermitools_benchmark.zig
// Zig program to run Fermi LAT Binned Likelihood Tutorial commands with benchmarking
// Tutorial: https://fermi.gsfc.nasa.gov/ssc/data/analysis/scitools/binned_likelihood_tutorial.html

const std = @import("std");
const builtin = @import("builtin");
const fs = std.fs;
const process = std.process;
const mem = std.mem;
const fmt = std.fmt;
const http = std.http;
const report = @import("report.zig");

const linux_memory_marker = "__FTBENCH_MAX_RSS_KB__=";
const linux_cpu_marker = "__FTBENCH_CPU_PERCENT__=";
const max_stderr_excerpt_bytes = 4096;

pub const Subtest = struct {
    name: []const u8,
    description: []const u8,
    appendCommands: *const fn (allocator: mem.Allocator, commands: *std.array_list.Managed(CommandDef), config: Config) anyerror!void,
    generateReport: *const fn (allocator: mem.Allocator, io: std.Io, output_dir: []const u8, steps: []const report.StepStat) anyerror!void,
};

pub const available_subtests = [_]Subtest{
    .{
        .name = "binned_likelihood",
        .description = "Fermi LAT Binned Likelihood Tutorial",
        .appendCommands = @import("binned_likelihood.zig").appendCommands,
        .generateReport = @import("binned_likelihood.zig").generateReport,
    },
    .{
        .name = "bex_fermi",
        .description = "Fermi LAT BEX Aperture Photometry & Probability Analysis",
        .appendCommands = @import("bex_fermi.zig").appendCommands,
        .generateReport = @import("bex_fermi.zig").generateReport,
    },
};

var app_io: std.Io = undefined;
var app_environ_map: *const process.Environ.Map = undefined;

/// Represents the result of a single command execution
const CommandResult = struct {
    name: []const u8,
    command: []const u8,
    subtest: []const u8 = "",
    exit_code: u8,
    duration_ns: i128,
    stdout_size: usize,
    stderr_size: usize,
    stderr_text: ?[]const u8,
    peak_rss_kb: ?u64,
    cpu_usage_percent: ?f64,
    success: bool,
    error_message: ?[]const u8,
};

/// Configuration for benchmark execution
pub const Config = struct {
    // Data input path (directory containing input files)
    data_path: []const u8 = ".",
    scripts_dir: []const u8 = "scripts",

    /// Get the full path to a file in the data directory
    pub fn getDataPath(self: Config, allocator: mem.Allocator, filename: []const u8) ![]const u8 {
        if (mem.eql(u8, self.data_path, ".")) {
            return try allocator.dupe(u8, filename);
        }
        return try fs.path.join(allocator, &.{ self.data_path, filename });
    }
};

/// Main benchmark runner
pub fn main(init: process.Init) !void {
    app_io = init.io;
    app_environ_map = init.environ_map;
    var allocator_state = std.heap.SafeAllocator.init(std.heap.page_allocator, .{});
    defer _ = allocator_state.deinit();
    const allocator = allocator_state.allocator();

    // Parse command line arguments
    var args = std.array_list.Managed([]const u8).init(allocator);
    defer args.deinit();
    var arg_iterator = process.Args.Iterator.init(init.minimal.args);
    while (arg_iterator.next()) |arg| {
        try args.append(arg);
    }

    var output_file: []const u8 = "benchmark_results.txt";
    var dry_run = false;
    var verbose = false;
    var data_path: []const u8 = ".";
    var requested_scripts_dir: ?[]const u8 = null;
    var selected_subtests = std.array_list.Managed([]const u8).init(allocator);
    defer selected_subtests.deinit();

    var i: usize = 1;
    while (i < args.items.len) : (i += 1) {
        if (mem.eql(u8, args.items[i], "--output") or mem.eql(u8, args.items[i], "-o")) {
            i += 1;
            if (i < args.items.len) {
                output_file = args.items[i];
            }
        } else if (mem.eql(u8, args.items[i], "--data-path") or mem.eql(u8, args.items[i], "-d")) {
            i += 1;
            if (i < args.items.len) {
                data_path = args.items[i];
            }
        } else if (mem.eql(u8, args.items[i], "--scripts-dir")) {
            i += 1;
            if (i < args.items.len) {
                requested_scripts_dir = args.items[i];
            }
        } else if (mem.eql(u8, args.items[i], "--subtest") or
            mem.eql(u8, args.items[i], "--subtests") or
            mem.eql(u8, args.items[i], "-s") or
            mem.eql(u8, args.items[i], "--test") or
            mem.eql(u8, args.items[i], "--tests") or
            mem.eql(u8, args.items[i], "-t") or
            mem.eql(u8, args.items[i], "--suite") or
            mem.eql(u8, args.items[i], "--suites"))
        {
            i += 1;
            if (i < args.items.len) {
                var iterator = mem.tokenizeScalar(u8, args.items[i], ',');
                while (iterator.next()) |sub_item| {
                    const trimmed = mem.trim(u8, sub_item, " \t\r\n");
                    if (trimmed.len > 0) {
                        try selected_subtests.append(trimmed);
                    }
                }
            }
        } else if (mem.eql(u8, args.items[i], "--dry-run")) {
            dry_run = true;
        } else if (mem.eql(u8, args.items[i], "--verbose") or mem.eql(u8, args.items[i], "-v")) {
            verbose = true;
        } else if (mem.eql(u8, args.items[i], "--help") or mem.eql(u8, args.items[i], "-h")) {
            try printUsage();
            return;
        }
    }

    // Validate selected subtests
    for (selected_subtests.items) |subtest_name| {
        if (!isValidSubtestName(subtest_name)) {
            var buffer: [4096]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(app_io, &buffer);
            try stderr.interface.print("Error: Unknown subtest '{s}'. Available subtests:\n", .{subtest_name});
            for (available_subtests) |avail| {
                try stderr.interface.print("  - {s}: {s}\n", .{ avail.name, avail.description });
            }
            try stderr.interface.flush();
            return;
        }
    }

    // Validate data path exists
    if (!mem.eql(u8, data_path, ".")) {
        std.Io.Dir.cwd().access(app_io, data_path, .{}) catch |err| {
            var buffer: [4096]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(app_io, &buffer);
            try stderr.interface.print("Error: Data path '{s}' is not accessible: {s}\n", .{ data_path, @errorName(err) });
            try stderr.interface.flush();
            return;
        };
    }

    const scripts_dir = resolveScriptsDir(allocator, requested_scripts_dir) catch |err| {
        var buffer: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(app_io, &buffer);
        try stderr.interface.print("Error: Could not locate scripts/bex_lightcurve.py: {s}\n", .{@errorName(err)});
        try stderr.interface.flush();
        return;
    };
    defer allocator.free(scripts_dir);

    var config = Config{
        .data_path = data_path,
        .scripts_dir = scripts_dir,
    };
    _ = &config;

    // Download missing data files
    try downloadMissingDataFiles(&config, allocator);

    var results = std.array_list.Managed(CommandResult).init(allocator);
    defer {
        for (results.items) |result| {
            if (result.stderr_text) |stderr_text| allocator.free(stderr_text);
        }
        results.deinit();
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(app_io, &stdout_buffer);

    try stdout.interface.print(
        \\===============================================================
        \\  Fermi LAT Benchmark Runner
        \\===============================================================
        \\
        \\Configuration:
        \\  Data Path: {s}
        \\  Scripts Dir: {s}
        \\  Subtests:  
    , .{ config.data_path, config.scripts_dir });
    if (selected_subtests.items.len == 0) {
        try stdout.interface.print("all (", .{});
        for (available_subtests, 0..) |st, idx| {
            if (idx > 0) try stdout.interface.print(", ", .{});
            try stdout.interface.print("{s}", .{st.name});
        }
        try stdout.interface.print(")\n", .{});
    } else {
        for (selected_subtests.items, 0..) |st, idx| {
            if (idx > 0) try stdout.interface.print(", ", .{});
            try stdout.interface.print("{s}", .{st});
        }
        try stdout.interface.print("\n", .{});
    }
    try stdout.interface.print(
        \\  Output: {s}
        \\  Dry Run: {}
        \\
        \\
    , .{
        output_file,
        dry_run,
    });
    try stdout.interface.flush();

    // Build all commands
    const commands = try buildCommands(allocator, config, selected_subtests.items);
    defer {
        for (commands) |cmd| {
            allocator.free(cmd.command);
        }
        allocator.free(commands);
    }

    // Execute commands
    const total_start: i128 = @intCast(std.Io.Clock.now(.awake, app_io).nanoseconds);

    for (commands, 0..) |cmd, idx| {
        try stdout.interface.print("\n[{}/{}] Running: {s}\n", .{ idx + 1, commands.len, cmd.name });
        if (verbose) {
            try stdout.interface.print("  Command: {s}\n", .{cmd.command});
        }

        var result = if (dry_run)
            createDryRunResult(cmd.name, cmd.command)
        else
            executeCommand(allocator, cmd.name, cmd.command);
        result.subtest = cmd.subtest;

        try results.append(result);

        if (result.success) {
            const duration_ms = @as(f64, @floatFromInt(result.duration_ns)) / 1_000_000.0;
            try stdout.interface.print("  ✓ Completed in {d:.2} ms\n", .{duration_ms});
        } else {
            try stdout.interface.print("  ✗ Failed: {s}\n", .{result.error_message orelse "Unknown error"});
        }
        if (result.peak_rss_kb) |rss_kb| {
            try stdout.interface.print("  Peak memory: {} KiB ({d:.2} MiB)\n", .{ rss_kb, @as(f64, @floatFromInt(rss_kb)) / 1024.0 });
        } else {
            try stdout.interface.print("  Peak memory: unavailable\n", .{});
        }
        if (result.cpu_usage_percent) |cpu| {
            try stdout.interface.print("  CPU usage: {d:.1}%\n", .{cpu});
        } else {
            try stdout.interface.print("  CPU usage: unavailable\n", .{});
        }
    }

    const total_end: i128 = @intCast(std.Io.Clock.now(.awake, app_io).nanoseconds);
    const total_duration_ns = total_end - total_start;

    // Write results to file
    try writeResults(allocator, output_file, results.items, total_duration_ns, config);
    generateReports(allocator, output_file, results.items);

    try stdout.interface.print(
        \\
        \\===============================================================
        \\  Benchmark Complete
        \\===============================================================
        \\  Total Duration: {d:.2} seconds
        \\  Commands Executed: {}
        \\  Successful: {}
        \\  Failed: {}
        \\  Results written to: {s}
        \\===============================================================
        \\
    , .{
        @as(f64, @floatFromInt(total_duration_ns)) / 1_000_000_000.0,
        results.items.len,
        countSuccessful(results.items),
        results.items.len - countSuccessful(results.items),
        output_file,
    });
    try stdout.interface.flush();
}

fn printUsage() !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(app_io, &buffer);
    try stdout.interface.print(
        \\Fermi LAT Benchmark Runner
        \\
        \\Usage: fermi_benchmark [OPTIONS]
        \\
        \\Options:
        \\  -d, --data-path <DIR>    Directory containing input data files (default: current directory)
        \\  --scripts-dir <DIR>      Directory containing BEX helper scripts (auto-detected by default)
        \\  -o, --output <FILE>      Output file for benchmark results (default: benchmark_results.txt)
        \\  -s, --subtest <NAMES>    Select subtest(s) to run (e.g. binned_likelihood, bex_fermi, or comma-separated; default: all)
        \\  --dry-run                Print commands without executing them
        \\  -v, --verbose            Show detailed command output
        \\  -h, --help               Show this help message
        \\
        \\Available Subtests:
        \\  binned_likelihood        Fermi LAT Binned Likelihood Tutorial
        \\  bex_fermi                Fermi LAT BEX Aperture Photometry & Probability Analysis
        \\
        \\Requirements:
        \\  - Fermitools must be installed and configured
        \\  - Required data files must be in the data path directory:
        \\      * L181126210218F4F0ED2738_PH*.fits (photon event files)
        \\      * L181126210218F4F0ED2738_SC00.fits (spacecraft file)
        \\      * gll_psc_v32.xml (LAT catalog file)
        \\      * scripts/make4FGLxml.py and scripts/bex_lightcurve.py (BEX helpers)
        \\      * Python with astropy and numpy (BEX helpers)
        \\
        \\Example:
        \\  fermi_benchmark --data-path /path/to/fermi/data --output results.txt
        \\  fermi_benchmark -d ~/fermi_data -s binned_likelihood -v --dry-run
        \\  fermi_benchmark -s binned_likelihood,bex_fermi --dry-run
        \\
    , .{});
    try stdout.interface.flush();
}

/// Helper to match subtest names case-insensitively and treating '_' and '-' interchangeably
pub fn matchSubtestName(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const norm_a = if (ca == '-') '_' else std.ascii.toLower(ca);
        const norm_b = if (cb == '-') '_' else std.ascii.toLower(cb);
        if (norm_a != norm_b) return false;
    }
    return true;
}

/// Check if a subtest name is recognized among available subtests
pub fn isValidSubtestName(name: []const u8) bool {
    for (available_subtests) |avail| {
        if (matchSubtestName(avail.name, name)) return true;
    }
    return false;
}

/// Check if a given subtest is selected by the user
pub fn isSubtestSelected(name: []const u8, selected: []const []const u8) bool {
    if (selected.len == 0) return true;
    for (selected) |sel| {
        if (matchSubtestName(name, sel)) return true;
    }
    return false;
}

/// Command definition for building shell commands
pub const CommandDef = struct {
    name: []const u8,
    command: []const u8,
    subtest: []const u8 = "",
};

/// Build analysis commands based on registered subtest modules and user selection.
/// If `selected_subtests` is empty, all registered subtests are included.
///
/// Additional subtests can be added in `available_subtests` by exposing:
/// `pub fn appendCommands(allocator: mem.Allocator, commands: *std.array_list.Managed(CommandDef), config: Config) !void`
pub fn buildCommands(allocator: mem.Allocator, config: Config, selected_subtests: []const []const u8) ![]CommandDef {
    var commands = std.array_list.Managed(CommandDef).init(allocator);
    errdefer {
        for (commands.items) |cmd| {
            allocator.free(cmd.command);
        }
        commands.deinit();
    }

    for (available_subtests) |subtest| {
        if (isSubtestSelected(subtest.name, selected_subtests)) {
            const first_command = commands.items.len;
            try subtest.appendCommands(allocator, &commands, config);
            for (commands.items[first_command..]) |*command| command.subtest = subtest.name;
        }
    }

    return commands.toOwnedSlice();
}

/// Execute a shell command and return its result.
fn executeCommand(allocator: mem.Allocator, name: []const u8, command: []const u8) CommandResult {
    const start_time: i128 = @intCast(std.Io.Clock.now(.awake, app_io).nanoseconds);
    const system_time_available = blk: {
        std.Io.Dir.cwd().access(app_io, "/usr/bin/time", .{}) catch break :blk false;
        break :blk true;
    };
    var conda_time_path: ?[]u8 = null;
    defer if (conda_time_path) |path| allocator.free(path);
    const time_path = if (system_time_available)
        "/usr/bin/time"
    else if (app_environ_map.get("CONDA_PREFIX")) |conda_prefix| blk: {
        const path = fmt.allocPrint(allocator, "{s}/bin/time", .{conda_prefix}) catch break :blk "/usr/bin/time";
        std.Io.Dir.cwd().access(app_io, path, .{}) catch {
            allocator.free(path);
            break :blk "/usr/bin/time";
        };
        conda_time_path = path;
        break :blk path;
    } else "/usr/bin/time";

    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ time_path, "-l", "/bin/sh", "-c", command }
    else
        &.{
            time_path,
            "-f",
            "\n" ++ linux_memory_marker ++ "%M\n" ++ linux_cpu_marker ++ "%P",
            "/bin/sh",
            "-c",
            command,
        };

    const result = std.process.run(allocator, app_io, .{ .argv = argv }) catch |err| {
        const end_time: i128 = @intCast(std.Io.Clock.now(.awake, app_io).nanoseconds);
        return CommandResult{
            .name = name,
            .command = command,
            .exit_code = 255,
            .duration_ns = end_time - start_time,
            .stdout_size = 0,
            .stderr_size = 0,
            .stderr_text = null,
            .peak_rss_kb = null,
            .cpu_usage_percent = null,
            .success = false,
            .error_message = @errorName(err),
        };
    };

    const end_time: i128 = @intCast(std.Io.Clock.now(.awake, app_io).nanoseconds);

    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };

    const memory_marker = if (builtin.os.tag == .macos)
        "maximum resident set size (kbytes):"
    else
        linux_memory_marker;
    const marker_start = mem.lastIndexOf(u8, result.stderr, memory_marker);
    const peak_rss_kb = if (marker_start) |start| blk: {
        const value_start = start + memory_marker.len;
        const value_end = mem.indexOfScalarPos(u8, result.stderr, value_start, '\n') orelse result.stderr.len;
        const value = mem.trim(u8, result.stderr[value_start..value_end], " \t\r\n");
        break :blk fmt.parseInt(u64, value, 10) catch null;
    } else null;
    const mac_timing = if (builtin.os.tag == .macos) findMacTiming(result.stderr) else null;
    const cpu_usage_percent = if (builtin.os.tag == .macos)
        if (mac_timing) |timing| timing.cpu_usage_percent else null
    else
        parseLinuxCpuUsage(result.stderr);
    const stderr_size = if (builtin.os.tag == .macos)
        result.stderr.len
    else
        linuxStderrSize(result.stderr);
    const stderr_excerpt = commandStderrExcerpt(result.stderr, builtin.os.tag == .macos);
    const stderr_text = if (exit_code != 0 and stderr_excerpt.len > 0)
        allocator.dupe(u8, stderr_excerpt) catch null
    else
        null;

    const command_result = CommandResult{
        .name = name,
        .command = command,
        .exit_code = exit_code,
        .duration_ns = end_time - start_time,
        .stdout_size = result.stdout.len,
        .stderr_size = stderr_size,
        .stderr_text = stderr_text,
        .peak_rss_kb = peak_rss_kb,
        .cpu_usage_percent = cpu_usage_percent,
        .success = exit_code == 0,
        .error_message = if (exit_code != 0) "Non-zero exit code" else null,
    };
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    return command_result;
}

const MacTiming = struct {
    cpu_usage_percent: ?f64,
};

fn parseLinuxCpuUsage(stderr: []const u8) ?f64 {
    const marker_start = mem.lastIndexOf(u8, stderr, linux_cpu_marker) orelse return null;
    const value_start = marker_start + linux_cpu_marker.len;
    const value_end = mem.indexOfScalarPos(u8, stderr, value_start, '\n') orelse stderr.len;
    const value = mem.trim(u8, stderr[value_start..value_end], " \t\r\n");
    if (value.len < 2 or value[value.len - 1] != '%') return null;
    const percent = fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return null;
    if (!std.math.isFinite(percent) or percent < 0) return null;
    return percent;
}

fn findMacTiming(stderr: []const u8) ?MacTiming {
    var lines = mem.splitScalar(u8, stderr, '\n');
    var found: ?MacTiming = null;
    while (lines.next()) |line| {
        const real_label = mem.indexOf(u8, line, " real") orelse continue;
        const user_label = mem.indexOf(u8, line, " user") orelse continue;
        const sys_label = mem.indexOf(u8, line, " sys") orelse continue;
        if (!(real_label < user_label and user_label < sys_label)) continue;

        const real = parseMacTimeValue(line[0..real_label]);
        const user = parseMacTimeValue(line[real_label + " real".len .. user_label]);
        const system = parseMacTimeValue(line[user_label + " user".len .. sys_label]);
        const cpu_usage_percent = if (real) |elapsed| blk: {
            if (elapsed <= 0) break :blk null;
            const user_time = user orelse break :blk null;
            const system_time = system orelse break :blk null;
            const percent = (user_time + system_time) / elapsed * 100.0;
            if (!std.math.isFinite(percent)) break :blk null;
            break :blk percent;
        } else null;
        found = .{ .cpu_usage_percent = cpu_usage_percent };
    }
    return found;
}

fn parseMacTimeValue(value: []const u8) ?f64 {
    const number = mem.trim(u8, value, " \t\r\n");
    const parsed = fmt.parseFloat(f64, number) catch return null;
    if (!std.math.isFinite(parsed) or parsed < 0) return null;
    return parsed;
}

fn linuxStderrSize(stderr: []const u8) usize {
    const memory_start = mem.lastIndexOf(u8, stderr, "\n" ++ linux_memory_marker);
    const cpu_start = mem.lastIndexOf(u8, stderr, "\n" ++ linux_cpu_marker);
    const start = if (memory_start) |memory|
        if (cpu_start) |cpu| @min(memory, cpu) else memory
    else
        cpu_start orelse return stderr.len;
    return start;
}

fn commandStderrExcerpt(stderr: []const u8, macos: bool) []const u8 {
    const output = if (macos) blk: {
        var offset: usize = 0;
        while (offset < stderr.len) {
            const line_end = mem.indexOfScalarPos(u8, stderr, offset, '\n') orelse stderr.len;
            if (mem.indexOf(u8, stderr[offset..line_end], " real") != null) break :blk stderr[0..offset];
            offset = if (line_end < stderr.len) line_end + 1 else line_end;
        }
        break :blk stderr;
    } else stderr[0..linuxStderrSize(stderr)];

    if (output.len <= max_stderr_excerpt_bytes) return output;
    var start = output.len - max_stderr_excerpt_bytes;
    if (mem.indexOfScalarPos(u8, output, start, '\n')) |newline| start = newline + 1;
    return output[start..];
}

fn resolveScriptsDir(allocator: mem.Allocator, requested_dir: ?[]const u8) ![]u8 {
    if (requested_dir) |path| {
        return (try validScriptsDirAlloc(allocator, path)) orelse error.ScriptsDirectoryNotFound;
    }

    const executable_dir = try process.executableDirPathAlloc(app_io, allocator);
    defer allocator.free(executable_dir);
    const executable_candidates = [_][]const u8{ "scripts", "../scripts", "../../scripts" };
    for (executable_candidates) |relative_path| {
        const candidate = try fs.path.join(allocator, &.{ executable_dir, relative_path });
        defer allocator.free(candidate);
        if (try validScriptsDirAlloc(allocator, candidate)) |resolved| return resolved;
    }

    const cwd = try process.currentPathAlloc(app_io, allocator);
    defer allocator.free(cwd);
    const cwd_candidate = try fs.path.join(allocator, &.{ cwd, "scripts" });
    defer allocator.free(cwd_candidate);
    return (try validScriptsDirAlloc(allocator, cwd_candidate)) orelse error.ScriptsDirectoryNotFound;
}

fn validScriptsDirAlloc(allocator: mem.Allocator, path: []const u8) !?[]u8 {
    const script_path = try fs.path.join(allocator, &.{ path, "bex_lightcurve.py" });
    defer allocator.free(script_path);
    std.Io.Dir.cwd().access(app_io, script_path, .{}) catch return null;
    const real_path = try std.Io.Dir.cwd().realPathFileAlloc(app_io, path, allocator);
    defer allocator.free(real_path);
    return try allocator.dupe(u8, real_path);
}

/// Download missing data files function and http requester
fn downloadMissingDataFiles(config: *Config, allocator: mem.Allocator) !void {
    const binned_config = @import("binned_likelihood.zig").BinnedLikelihoodConfig{};
    const data_files = [_][]const u8{ binned_config.spacecraft_file, binned_config.input_model, binned_config.catalog_file };

    for (data_files) |filename| {
        const local_path = try config.getDataPath(allocator, filename);
        defer allocator.free(local_path);

        const file_exists = blk: {
            std.Io.Dir.cwd().access(app_io, local_path, .{}) catch |err| {
                if (err == error.FileNotFound) {
                    break :blk false;
                }
                return err;
            };
            break :blk true;
        };

        if (!file_exists) {
            std.debug.print("Downloading missing file: {s}\n", .{filename});

            const url = if (std.mem.eql(u8, filename, binned_config.catalog_file))
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ binned_config.catalog_url, filename })
            else
                try std.fmt.allocPrint(allocator, "{s}{s}", .{ binned_config.data_url, filename });
            defer allocator.free(url);
            try downloadFile(allocator, url, local_path);

            std.debug.print("Successfully downloaded: {s}\n", .{filename});
        } else {
            std.debug.print("File exists {s}\n", .{filename});
        }
    }
}

fn downloadFile(allocator: mem.Allocator, url: []const u8, dest_path: []const u8) !void {
    std.debug.print("Downloading: {s}\n", .{url});

    // Try curl first
    if (runDownloadCommand(allocator, &[_][]const u8{ "curl", "-L", "-f", "-s", "-o", dest_path, url })) |_| {
        return;
    } else |_| {
        // Fall back to wget
        const result = try std.process.run(allocator, app_io, .{
            .argv = &[_][]const u8{ "wget", "-q", "-O", dest_path, url },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        const failed = switch (result.term) {
            .exited => |code| code != 0,
            else => true,
        };
        if (failed) {
            std.debug.print("Download failed. stderr: {s}\n", .{result.stderr});
            return error.DownloadFailed;
        }
    }
}

fn runDownloadCommand(allocator: mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(allocator, app_io, .{
        .argv = argv,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const failed = switch (result.term) {
        .exited => |code| code != 0,
        else => true,
    };
    if (failed) {
        return error.CommandFailed;
    }
}

/// Create a dry-run result (no actual execution)
fn createDryRunResult(name: []const u8, command: []const u8) CommandResult {
    return CommandResult{
        .name = name,
        .command = command,
        .exit_code = 0,
        .duration_ns = 0,
        .stdout_size = 0,
        .stderr_size = 0,
        .stderr_text = null,
        .peak_rss_kb = null,
        .cpu_usage_percent = null,
        .success = true,
        .error_message = null,
    };
}

/// Write benchmark results to file
fn writeResults(
    allocator: mem.Allocator,
    filename: []const u8,
    results: []const CommandResult,
    total_duration_ns: i128,
    config: Config,
) !void {
    _ = allocator;
    const file = try std.Io.Dir.cwd().createFile(app_io, filename, .{});
    defer file.close(app_io);

    var buffer: [4096]u8 = undefined;
    var writer = file.writer(app_io, &buffer);

    // Write header
    try writer.interface.print(
        \\================================================================================
        \\  FERMITOOLS BENCHMARK RESULTS
        \\================================================================================
        \\
        \\Configuration:
        \\  Data Path:   {s}
        \\  Scripts Dir: {s}
        \\
        \\================================================================================
        \\  INDIVIDUAL COMMAND RESULTS
        \\================================================================================
        \\
    , .{
        config.data_path,
        config.scripts_dir,
    });

    // Write individual results
    var total_successful: usize = 0;
    var total_command_time: i128 = 0;

    for (results, 0..) |result, idx| {
        const duration_sec = @as(f64, @floatFromInt(result.duration_ns)) / 1_000_000_000.0;
        total_command_time += result.duration_ns;

        const status = if (result.success) "SUCCESS" else "FAILED";
        if (result.success) total_successful += 1;

        try writer.interface.print(
            \\
            \\Step {}: {s}
            \\  Status:      {s}
            \\  Exit Code:   {}
            \\  Duration:    {d:.3} seconds
            \\  Stdout Size: {} bytes
            \\  Stderr Size: {} bytes
            \\  Command:
            \\    {s}
            \\
        , .{
            idx + 1,
            result.name,
            status,
            result.exit_code,
            duration_sec,
            result.stdout_size,
            result.stderr_size,
            result.command,
        });

        if (result.peak_rss_kb) |rss_kb| {
            try writer.interface.print("  Peak Memory: {} KiB ({d:.2} MiB)\n", .{ rss_kb, @as(f64, @floatFromInt(rss_kb)) / 1024.0 });
        } else {
            try writer.interface.print("  Peak Memory: unavailable\n", .{});
        }

        if (result.cpu_usage_percent) |cpu| {
            try writer.interface.print("  CPU Usage:   {d:.1}%\n", .{cpu});
        } else {
            try writer.interface.print("  CPU Usage:   unavailable\n", .{});
        }

        if (result.error_message) |msg| {
            try writer.interface.print("  Error:       {s}\n", .{msg});
        }
        if (result.stderr_text) |stderr_text| {
            try writer.interface.print("  Stderr:\n", .{});
            var line_start: usize = 0;
            while (line_start < stderr_text.len) {
                const line_end = mem.indexOfScalarPos(u8, stderr_text, line_start, '\n') orelse stderr_text.len;
                try writer.interface.print("    {s}\n", .{stderr_text[line_start..line_end]});
                line_start = if (line_end < stderr_text.len) line_end + 1 else line_end;
            }
        }
    }

    // Write summary
    const total_sec = @as(f64, @floatFromInt(total_duration_ns)) / 1_000_000_000.0;
    const cmd_time_sec = @as(f64, @floatFromInt(total_command_time)) / 1_000_000_000.0;

    try writer.interface.print(
        \\
        \\================================================================================
        \\  SUMMARY
        \\================================================================================
        \\
        \\Total Commands:    {}
        \\Successful:        {}
        \\Failed:            {}
        \\Success Rate:      {d:.1}%
        \\
        \\Command Time:      {d:.3} seconds
        \\Total Wall Time:   {d:.3} seconds
        \\Overhead:          {d:.3} seconds
        \\
        \\================================================================================
        \\  TIMING BREAKDOWN
        \\================================================================================
        \\
    , .{
        results.len,
        total_successful,
        results.len - total_successful,
        if (results.len > 0) @as(f64, @floatFromInt(total_successful)) / @as(f64, @floatFromInt(results.len)) * 100.0 else 0.0,
        cmd_time_sec,
        total_sec,
        total_sec - cmd_time_sec,
    });

    // Write table header
    try writer.interface.print("{s:<6} {s:<40} {s:<12} {s:<10}\n", .{ "Step", "Command", "Time (s)", "% Total" });
    try writer.interface.print("{s}\n", .{"----------------------------------------------------------------------"});

    // Timing breakdown table
    for (results, 0..) |result, idx| {
        const duration_sec = @as(f64, @floatFromInt(result.duration_ns)) / 1_000_000_000.0;
        const percent = if (total_command_time > 0)
            @as(f64, @floatFromInt(result.duration_ns)) / @as(f64, @floatFromInt(total_command_time)) * 100.0
        else
            0.0;

        // Truncate name if too long
        var name_buf: [40]u8 = undefined;
        const display_name: []const u8 = if (result.name.len > 38) blk: {
            @memcpy(name_buf[0..37], result.name[0..37]);
            name_buf[37] = '.';
            name_buf[38] = '.';
            name_buf[39] = '.';
            break :blk name_buf[0..40];
        } else result.name;

        try writer.interface.print("{:<6} {s:<40} {d:<12.3} {d:<10.1}\n", .{
            idx + 1,
            display_name,
            duration_sec,
            percent,
        });
    }

    try writer.interface.print("{s}\n", .{"----------------------------------------------------------------------"});
    try writer.interface.print("{s:<6} {s:<40} {d:<12.3} {s:<10}\n", .{ "TOTAL", "", cmd_time_sec, "100.0" });

    try writer.interface.print(
        \\
        \\================================================================================
        \\  END OF REPORT
        \\================================================================================
        \\
    , .{});
    try writer.interface.flush();
}

fn generateReports(allocator: mem.Allocator, output_file: []const u8, results: []const CommandResult) void {
    const output_dir = report.outputDirFor(allocator, output_file) catch |err| {
        warnReportError("output directory", err);
        return;
    };
    defer allocator.free(output_dir);

    var reports = std.array_list.Managed(report.TestReport).init(allocator);
    defer {
        for (reports.items) |test_report| allocator.free(test_report.steps);
        reports.deinit();
    }

    for (available_subtests) |subtest| {
        var step_count: usize = 0;
        for (results) |result| {
            if (mem.eql(u8, result.subtest, subtest.name)) step_count += 1;
        }
        if (step_count == 0) continue;

        const steps = allocator.alloc(report.StepStat, step_count) catch |err| {
            warnReportError(subtest.name, err);
            continue;
        };
        var index: usize = 0;
        for (results) |result| {
            if (!mem.eql(u8, result.subtest, subtest.name)) continue;
            steps[index] = .{
                .name = result.name,
                .duration_ns = result.duration_ns,
                .peak_rss_kb = result.peak_rss_kb,
                .cpu_usage_percent = result.cpu_usage_percent,
                .success = result.success,
            };
            index += 1;
        }

        subtest.generateReport(allocator, app_io, output_dir, steps) catch |err| warnReportError(subtest.name, err);
        reports.append(.{
            .name = subtest.name,
            .title = subtest.description,
            .steps = steps,
        }) catch |err| {
            allocator.free(steps);
            warnReportError("comparison report", err);
        };
    }

    report.generateComparisonReport(allocator, app_io, output_dir, reports.items) catch |err| {
        warnReportError("comparison report", err);
    };
}

fn warnReportError(context: []const u8, err: anyerror) void {
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(app_io, &buffer);
    stderr.interface.print("Warning: report generation failed for {s}: {s}\n", .{ context, @errorName(err) }) catch {};
    stderr.interface.flush() catch {};
}

/// Count successful commands
fn countSuccessful(results: []const CommandResult) usize {
    var count: usize = 0;
    for (results) |r| {
        if (r.success) count += 1;
    }
    return count;
}

test "command building all subtests" {
    const allocator = std.testing.allocator;
    const config = Config{};

    const commands = try buildCommands(allocator, config, &.{});
    defer {
        for (commands) |cmd| {
            allocator.free(cmd.command);
        }
        allocator.free(commands);
    }

    // 9 commands from binned_likelihood + 12 commands from bex_fermi = 21
    try std.testing.expectEqual(@as(usize, 21), commands.len);
    for (commands[0..9]) |command| try std.testing.expectEqualStrings("binned_likelihood", command.subtest);
    for (commands[9..]) |command| try std.testing.expectEqualStrings("bex_fermi", command.subtest);
}

test "command building binned_likelihood only" {
    const allocator = std.testing.allocator;
    const config = Config{};

    const commands = try buildCommands(allocator, config, &.{"binned_likelihood"});
    defer {
        for (commands) |cmd| {
            allocator.free(cmd.command);
        }
        allocator.free(commands);
    }

    try std.testing.expectEqual(@as(usize, 9), commands.len);
}

test "command building bex_fermi only" {
    const allocator = std.testing.allocator;
    const config = Config{};

    const commands = try buildCommands(allocator, config, &.{"bex_fermi"});
    defer {
        for (commands) |cmd| {
            allocator.free(cmd.command);
        }
        allocator.free(commands);
    }

    try std.testing.expectEqual(@as(usize, 12), commands.len);
}

test "subtest name matching" {
    try std.testing.expect(matchSubtestName("binned_likelihood", "binned_likelihood"));
    try std.testing.expect(matchSubtestName("binned_likelihood", "binned-likelihood"));
    try std.testing.expect(matchSubtestName("binned_likelihood", "BINNED_LIKELIHOOD"));
    try std.testing.expect(matchSubtestName("bex_fermi", "bex-fermi"));
    try std.testing.expect(matchSubtestName("bex_fermi", "BEX_FERMI"));
    try std.testing.expect(!matchSubtestName("binned_likelihood", "bex_fermi"));

    try std.testing.expect(isValidSubtestName("binned_likelihood"));
    try std.testing.expect(isValidSubtestName("bex_fermi"));
    try std.testing.expect(!isValidSubtestName("unknown_subtest"));

    try std.testing.expect(isSubtestSelected("binned_likelihood", &.{}));
    try std.testing.expect(isSubtestSelected("binned_likelihood", &.{"binned_likelihood"}));
    try std.testing.expect(isSubtestSelected("binned_likelihood", &.{"binned-likelihood"}));
    try std.testing.expect(!isSubtestSelected("binned_likelihood", &.{"bex_fermi"}));
    try std.testing.expect(isSubtestSelected("binned_likelihood", &.{ "bex_fermi", "binned_likelihood" }));
}

test "config getDataPath" {
    const allocator = std.testing.allocator;

    // Test with default path
    const config1 = Config{};
    const path1 = try config1.getDataPath(allocator, "test.fits");
    defer allocator.free(path1);
    try std.testing.expectEqualStrings("test.fits", path1);

    // Test with custom path
    const config2 = Config{ .data_path = "/data/fermi" };
    const path2 = try config2.getDataPath(allocator, "test.fits");
    defer allocator.free(path2);
    try std.testing.expectEqualStrings("/data/fermi/test.fits", path2);
}

test "Linux CPU usage marker parsing" {
    try std.testing.expectEqual(@as(?f64, 87.5), parseLinuxCpuUsage("command output\n" ++ linux_cpu_marker ++ "87.5%\n"));
    try std.testing.expectEqual(@as(?f64, 250), parseLinuxCpuUsage(linux_cpu_marker ++ "250%"));
    try std.testing.expectEqual(@as(?f64, null), parseLinuxCpuUsage(linux_cpu_marker ++ "bad%"));
    try std.testing.expectEqual(@as(?f64, null), parseLinuxCpuUsage(linux_cpu_marker ++ "NaN%"));
    try std.testing.expectEqual(@as(?f64, null), parseLinuxCpuUsage("no timing data"));
}

test "macOS CPU usage is derived from real user and system time" {
    const timing = findMacTiming("0.40 real 0.60 user 0.20 sys\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?f64, 200), timing.cpu_usage_percent);

    const zero_elapsed = findMacTiming("0.00 real 0.00 user 0.00 sys\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?f64, null), zero_elapsed.cpu_usage_percent);

    const malformed = findMacTiming("bad real 0.10 user 0.10 sys\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?f64, null), malformed.cpu_usage_percent);
    try std.testing.expectEqual(@as(?MacTiming, null), findMacTiming("time output without usage"));
}

test "Linux timing markers do not count as command stderr" {
    const stderr = "command error\n\n" ++ linux_memory_marker ++ "1024\n" ++ linux_cpu_marker ++ "100%\n";
    try std.testing.expectEqual("command error\n".len, linuxStderrSize(stderr));
    const plain_stderr = "command error without markers";
    try std.testing.expectEqual(plain_stderr.len, linuxStderrSize(plain_stderr));
}

test "command stderr excerpt trims timing data and is bounded" {
    const linux_stderr = "first error\n\n" ++ linux_memory_marker ++ "1024\n" ++ linux_cpu_marker ++ "100%\n";
    try std.testing.expectEqualStrings("first error\n", commandStderrExcerpt(linux_stderr, false));

    const mac_stderr = "first error\n0.02 real 0.01 user 0.01 sys\nmaximum resident set size (kbytes): 1024\n";
    try std.testing.expectEqualStrings("first error\n", commandStderrExcerpt(mac_stderr, true));

    const long_stderr = try std.testing.allocator.alloc(u8, max_stderr_excerpt_bytes + 100);
    defer std.testing.allocator.free(long_stderr);
    @memset(long_stderr, 'x');
    const excerpt = commandStderrExcerpt(long_stderr, false);
    try std.testing.expectEqual(max_stderr_excerpt_bytes, excerpt.len);
    try std.testing.expectEqualStrings(long_stderr[100..], excerpt);
}

test {
    _ = report;
}

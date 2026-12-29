const std = @import("std");
const benchmark = @import("fermitools_benchmark.zig");
const report = @import("report.zig");

const mem = std.mem;
const fmt = std.fmt;

pub fn generateReport(
    allocator: mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    steps: []const report.StepStat,
) !void {
    try report.generateTestReport(allocator, io, output_dir, "bex_fermi", "BEX FERMI", steps);
}

/// Configuration options specific to BEX Fermi aperture photometry & probability analysis.
pub const BexConfig = struct {
    // Source identification & position
    source_name: []const u8 = "3C279",
    target_name: []const u8 = "4FGL J1256.1-0547",
    ra: f64 = 193.98,
    dec: f64 = -5.82,

    // File names & lists
    ft1_list: []const u8 = "plist.dat",
    spacecraft_file: []const u8 = "L181126210218F4F0ED2738_SC00.fits",
    catalog_file: []const u8 = "gll_psc_v32.xml",
    input_model: []const u8 = "bex_LATxmlmodel.xml",
    python: []const u8 = "python",

    // Intermediate and output files
    eventfile_raw: []const u8 = "bex_eventfile0.0.fits",
    eventfile_filtered: []const u8 = "bex_eventfile0.fits",
    eventfile_cut: []const u8 = "bex_temp2.fits",
    eventfile_gti: []const u8 = "bex_temp3.fits",
    eventfile_prob: []const u8 = "bex_eventfile2.fits",
    lc_file: []const u8 = "lc_bex.fits",
    lc_bary_file: []const u8 = "lc_bex_bary.fits",
    time_file: []const u8 = "bex_times.txt",
    output_file: []const u8 = "lc_3C279.dmp1.out",

    // Time & binning parameters
    bin_size: f64 = 500.0,
    tmin: f64 = 0.0,
    tmax: f64 = 0.0,

    // Aperture & energy parameters
    roi: f64 = 3.0,
    roi_inner: f64 = 0.0,
    pthreshold: f64 = 0.0,
    emin: f64 = 100.0,
    emax: f64 = 500000.0,

    // Filtering constraints
    zenith_limit: f64 = 105.0,
    rock: f64 = 90.0,
    bore: f64 = 180.0,
    sun_minimum: f64 = 5.0,
    spectral_index: f64 = -2.1,

    // IRF & Event selection
    irf_code: u32 = 9,
    irfs: []const u8 = "CALDB",
    evclass: u32 = 128,
    evtype: u32 = 3,

    // Pipeline feature flags
    use_probability: bool = true,
    dodiffuse: bool = true,
    barycenter: bool = true,
};

/// Append the Fermi LAT BEX (probability-weighted aperture photometry) commands.
/// Compatible with benchmark.Config and the fermitools_benchmark command set interface.
pub fn appendCommands(
    allocator: mem.Allocator,
    commands: *std.array_list.Managed(benchmark.CommandDef),
    config: benchmark.Config,
) !void {
    const bex_config = BexConfig{};
    try appendBexCommands(allocator, commands, config, bex_config);
}

/// Append BEX Fermi pipeline commands with explicit BexConfig settings.
pub fn appendBexCommands(
    allocator: mem.Allocator,
    commands: *std.array_list.Managed(benchmark.CommandDef),
    config: benchmark.Config,
    bex: BexConfig,
) !void {
    const spacecraft_path = try config.getDataPath(allocator, bex.spacecraft_file);
    defer allocator.free(spacecraft_path);

    const catalog_path = try config.getDataPath(allocator, bex.catalog_file);
    defer allocator.free(catalog_path);
    const inputmodel_path = bex.input_model;

    const lightcurve_script = try fmt.allocPrint(allocator, "{s}/bex_lightcurve.py", .{config.scripts_dir});
    defer allocator.free(lightcurve_script);

    // 1. Create photon file list (if needed)
    if (mem.eql(u8, config.data_path, ".")) {
        try commands.append(.{
            .name = "Create photon events list",
            .command = try fmt.allocPrint(allocator, "ls *_PH*.fits > {s}", .{bex.ft1_list}),
        });
    } else {
        try commands.append(.{
            .name = "Create photon events list",
            .command = try fmt.allocPrint(allocator, "ls {s}/*_PH*.fits > {s}", .{ config.data_path, bex.ft1_list }),
        });
    }

    // 2. gtselect - Initial ROI and energy selection
    try commands.append(.{
        .name = "gtselect - Initial selection",
        .command = try fmt.allocPrint(allocator,
            \\gtselect chatter=2 \
            \\  infile=@{s} outfile={s} \
            \\  ra={d:.4} dec={d:.4} rad={d:.1} \
            \\  tmin=0 tmax=0 \
            \\  emin={d:.0} emax={d:.0} zmax=180 \
            \\  evclass={} evtype={}
        , .{
            bex.ft1_list,
            bex.eventfile_raw,
            bex.ra,
            bex.dec,
            bex.roi,
            bex.emin,
            bex.emax,
            bex.evclass,
            bex.evtype,
        }),
    });

    // Optional annulus selection with fselect
    const selected_ft1 = if (bex.roi_inner > 0) blk: {
        try commands.append(.{
            .name = "fselect - Annulus selection",
            .command = try fmt.allocPrint(allocator,
                \\fselect infile={s} outfile={s} \
                \\  expr="circle({d:.4},{d:.4},{d:.1},RA,DEC) && !circle({d:.4},{d:.4},{d:.1},RA,DEC)"
            , .{
                bex.eventfile_raw,
                bex.eventfile_filtered,
                bex.ra,
                bex.dec,
                bex.roi,
                bex.ra,
                bex.dec,
                bex.roi_inner,
            }),
        });
        break :blk bex.eventfile_filtered;
    } else bex.eventfile_raw;

    // Determine the usable photon time range from the event and spacecraft files.
    try commands.append(.{
        .name = "Determine light-curve time range",
        .command = try fmt.allocPrint(allocator, "'{s}' '{s}' times --photon '{s}' --spacecraft '{s}' --barycenter {s} --tmin {d:.1} --tmax {d:.1} --output '{s}'", .{
            bex.python,
            lightcurve_script,
            selected_ft1,
            spacecraft_path,
            if (bex.barycenter) "true" else "false",
            bex.tmin,
            bex.tmax,
            bex.time_file,
        }),
    });

    // 3. gtselect - Time and zenith cuts
    try commands.append(.{
        .name = "gtselect - Time and zenith cuts",
        .command = try fmt.allocPrint(allocator,
            \\read tstart tstop < '{s}' && \
            \\gtselect chatter=2 \
            \\  infile={s} outfile={s} \
            \\  ra={d:.4} dec={d:.4} rad={d:.1} \
            \\  tmin=$tstart tmax=$tstop \
            \\  emin={d:.0} emax={d:.0} zmax={d:.0} \
            \\  evclass={} evtype={}
        , .{
            bex.time_file,
            selected_ft1,
            bex.eventfile_cut,
            bex.ra,
            bex.dec,
            bex.roi,
            bex.emin,
            bex.emax,
            bex.zenith_limit,
            bex.evclass,
            bex.evtype,
        }),
    });

    // 4. gtmktime - Apply GTI, rock angle, zenith, sun, and boresight filters
    try commands.append(.{
        .name = "gtmktime - Apply GTI and pointing filters",
        .command = try fmt.allocPrint(allocator,
            \\gtmktime chatter=2 scfile={s} \
            \\  filter="(DATA_QUAL>0) && ABS(ROCK_ANGLE)<{d:.0} && (LAT_CONFIG==1) && (angsep(RA_ZENITH,DEC_ZENITH,{d:.4},{d:.4})+{d:.1}<{d:.0}) && (angsep({d:.4},{d:.4},RA_SUN,DEC_SUN)>{d:.1}+{d:.1}) && (angsep({d:.4},{d:.4},RA_SCZ,DEC_SCZ)<{d:.0})" \
            \\  roicut=n \
            \\  evfile={s} \
            \\  outfile={s}
        , .{
            spacecraft_path,
            bex.rock,
            bex.ra,
            bex.dec,
            bex.roi,
            bex.zenith_limit,
            bex.ra,
            bex.dec,
            bex.sun_minimum,
            bex.roi,
            bex.ra,
            bex.dec,
            bex.bore,
            bex.eventfile_cut,
            bex.eventfile_gti,
        }),
    });

    // 5. Probability photometry steps (diffuse response & source probabilities)
    if (bex.use_probability) {
        try commands.append(.{
            .name = "make4FGLxml - Generate source model",
            .command = try fmt.allocPrint(allocator, "PYTHONPATH='{s}' '{s}' -c \"import sys; from make4FGLxml import srcList; srcList(sys.argv[1], sys.argv[2], sys.argv[3]).makeModel(psForce=True, E2CAT=True, oldNames=True, makeRegion=False)\" '{s}' '{s}' '{s}'", .{ config.scripts_dir, bex.python, catalog_path, bex.eventfile_gti, inputmodel_path }),
        });

        if (bex.dodiffuse) {
            try commands.append(.{
                .name = "gtdiffrsp - Calculate diffuse response",
                .command = try fmt.allocPrint(allocator,
                    \\gtdiffrsp chatter=2 \
                    \\  evfile={s} scfile={s} \
                    \\  srcmdl={s} irfs={s}
                , .{
                    bex.eventfile_gti,
                    spacecraft_path,
                    inputmodel_path,
                    bex.irfs,
                }),
            });
        }

        try commands.append(.{
            .name = "gtsrcprob - Compute source probabilities",
            .command = try fmt.allocPrint(allocator,
                \\gtsrcprob chatter=2 \
                \\  evfile={s} outfile={s} \
                \\  scfile={s} srcmdl={s} irfs={s}
            , .{
                bex.eventfile_gti,
                bex.eventfile_prob,
                spacecraft_path,
                inputmodel_path,
                bex.irfs,
            }),
        });
    }

    // 6. gtbin - Create light curve
    try commands.append(.{
        .name = "gtbin LC - Create light curve",
        .command = try fmt.allocPrint(allocator,
            \\read tstart tstop < '{s}' && \
            \\gtbin chatter=2 algorithm=LC \
            \\  evfile={s} outfile={s} scfile={s} \
            \\  tbinalg=LIN tstart=$tstart tstop=$tstop dtime={d:.1}
        , .{
            bex.time_file,
            bex.eventfile_gti,
            bex.lc_file,
            spacecraft_path,
            bex.bin_size,
        }),
    });

    // 7. gtexposure - Calculate exposure for light curve bins
    if (bex.use_probability) {
        try commands.append(.{
            .name = "gtexposure - Calculate exposure with model",
            .command = try fmt.allocPrint(allocator,
                \\gtexposure chatter=2 \
                \\  infile={s} scfile={s} \
                \\  irfs={s} srcmdl={s} target="{s}"
            , .{
                bex.lc_file,
                spacecraft_path,
                bex.irfs,
                inputmodel_path,
                bex.target_name,
            }),
        });
    } else {
        try commands.append(.{
            .name = "gtexposure - Calculate exposure with spectral index",
            .command = try fmt.allocPrint(allocator,
                \\gtexposure chatter=2 \
                \\  infile={s} scfile={s} \
                \\  irfs={s} srcmdl=none specin={d:.2}
            , .{
                bex.lc_file,
                spacecraft_path,
                bex.irfs,
                bex.spectral_index,
            }),
        });
    }

    // 8. gtbary - Apply barycentric correction
    if (bex.barycenter) {
        try commands.append(.{
            .name = "gtbary - Apply barycenter correction",
            .command = try fmt.allocPrint(allocator,
                \\gtbary chatter=2 \
                \\  evfile={s} outfile={s} scfile={s} \
                \\  ra={d:.4} dec={d:.4} tcorrect=BARY
            , .{
                bex.lc_file,
                bex.lc_bary_file,
                spacecraft_path,
                bex.ra,
                bex.dec,
            }),
        });
    }

    try commands.append(.{
        .name = "pweight - Write probability-weighted light curve",
        .command = try fmt.allocPrint(allocator, "'{s}' '{s}' lc --light-curve '{s}' --event-probabilities '{s}' --bary-light-curve '{s}' --source-column '{s}' --base-name '{s}' --output '{s}' --use-probability {s} --threshold {d:.4}", .{
            bex.python,
            lightcurve_script,
            bex.lc_file,
            bex.eventfile_prob,
            if (bex.barycenter) bex.lc_bary_file else "",
            bex.target_name,
            bex.source_name,
            bex.output_file,
            if (bex.use_probability) "true" else "false",
            bex.pthreshold,
        }),
    });
}

test "bex appendCommands" {
    const allocator = std.testing.allocator;
    const config = benchmark.Config{ .scripts_dir = "/test/bex-scripts" };
    var commands = std.array_list.Managed(benchmark.CommandDef).init(allocator);
    defer {
        for (commands.items) |cmd| {
            allocator.free(cmd.command);
        }
        commands.deinit();
    }

    try appendCommands(allocator, &commands, config);
    try std.testing.expectEqual(@as(usize, 12), commands.items.len);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[2].command, "--barycenter true") != null);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[3].command, "tmin=$tstart tmax=$tstop") != null);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[5].command, "srcList(sys.argv[1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[2].command, "/test/bex-scripts/bex_lightcurve.py") != null);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[5].command, "PYTHONPATH='/test/bex-scripts'") != null);
    try std.testing.expect(std.mem.startsWith(u8, commands.items[6].command, "gtdiffrsp"));
    try std.testing.expect(std.mem.startsWith(u8, commands.items[7].command, "gtsrcprob"));
    try std.testing.expect(std.mem.indexOf(u8, commands.items[9].command, "target=\"4FGL J1256.1-0547\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, commands.items[11].command, "--source-column '4FGL J1256.1-0547'") != null);
}

test "bex custom config with annulus and diffuse" {
    const allocator = std.testing.allocator;
    const config = benchmark.Config{};
    var commands = std.array_list.Managed(benchmark.CommandDef).init(allocator);
    defer {
        for (commands.items) |cmd| {
            allocator.free(cmd.command);
        }
        commands.deinit();
    }

    const custom = BexConfig{
        .roi_inner = 0.5,
        .dodiffuse = true,
        .use_probability = true,
        .barycenter = true,
    };

    try appendBexCommands(allocator, &commands, config, custom);
    try std.testing.expectEqual(@as(usize, 13), commands.items.len);
}

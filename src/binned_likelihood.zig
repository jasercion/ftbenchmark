const std = @import("std");
const benchmark = @import("fermitools_benchmark.zig");

const mem = std.mem;
const fmt = std.fmt;

/// Configuration options specific to the Fermi LAT Binned Likelihood analysis.
pub const BinnedLikelihoodConfig = struct {
    // Data file names
    data_url: []const u8 = "https://fermi.gsfc.nasa.gov/ssc/data/analysis/scitools/data/BinnedLikelihood/",
    catalog_url: []const u8 = "https://fermi.gsfc.nasa.gov/ssc/data/access/lat/14yr_catalog/",
    spacecraft_file: []const u8 = "L181126210218F4F0ED2738_SC00.fits",
    events_list: []const u8 = "binned_events.txt",
    filtered_file: []const u8 = "3C279_binned_filtered.fits",
    gti_file: []const u8 = "3C279_binned_gti.fits",
    cmap_file: []const u8 = "3C279_binned_cmap.fits",
    ccube_file: []const u8 = "3C279_binned_ccube.fits",
    ltcube_file: []const u8 = "3C279_binned_ltcube.fits",
    expcube_file: []const u8 = "3C279_binned_allsky_expcube.fits",
    srcmaps_file: []const u8 = "3C279_binned_srcmaps.fits",
    input_model: []const u8 = "3C279_input_model.xml",
    output_model: []const u8 = "3C279_binned_output.xml",
    catalog_file: []const u8 = "gll_psc_v32.xml",

    // Analysis parameters
    ra: f64 = 193.98,
    dec: f64 = -5.82,
    radius: f64 = 15.0,
    emin: f64 = 100.0,
    emax: f64 = 500000.0,
    zmax: f64 = 90.0,
    evclass: u32 = 128,
    evtype: u32 = 3,
    irfs: []const u8 = "P8R3_SOURCE_V3",

    // Binning parameters
    nxpix: u32 = 150,
    nypix: u32 = 150,
    binsz: f64 = 0.2,
    ebins: u32 = 37,
    coordsys: []const u8 = "CEL",
    proj: []const u8 = "AIT",

    // Livetime cube parameters
    dcostheta: f64 = 0.025,
    pixelsize: f64 = 1.0,

    // Exposure map parameters (all-sky)
    exp_nxpix: u32 = 1800,
    exp_nypix: u32 = 900,
    exp_evttype: []const u8 = "INDEF",
};

pub const BinnedConfig = BinnedLikelihoodConfig;

/// Append the Fermi LAT binned likelihood tutorial commands.
pub fn appendCommands(
    allocator: mem.Allocator,
    commands: *std.array_list.Managed(benchmark.CommandDef),
    config: benchmark.Config,
) !void {
    const binned_config = BinnedLikelihoodConfig{};
    try appendBinnedLikelihoodCommands(allocator, commands, config, binned_config);
}

pub const appendBinnedCommands = appendBinnedLikelihoodCommands;

/// Append Binned Likelihood tutorial commands with explicit BinnedLikelihoodConfig settings.
pub fn appendBinnedLikelihoodCommands(
    allocator: mem.Allocator,
    commands: *std.array_list.Managed(benchmark.CommandDef),
    config: benchmark.Config,
    binned: BinnedLikelihoodConfig,
) !void {
    // Get full paths for input files
    const spacecraft_path = try config.getDataPath(allocator, binned.spacecraft_file);
    defer allocator.free(spacecraft_path);

    const inputmodel_path = try config.getDataPath(allocator, binned.input_model);
    defer allocator.free(inputmodel_path);

    // 1. Create events list file (if needed)
    // Use the data path for finding photon files
    if (mem.eql(u8, config.data_path, ".")) {
        try commands.append(.{
            .name = "Create events list",
            .command = try fmt.allocPrint(allocator, "ls *_PH*.fits > {s}", .{binned.events_list}),
        });
    } else {
        try commands.append(.{
            .name = "Create events list",
            .command = try fmt.allocPrint(allocator, "ls {s}/*_PH*.fits > {s}", .{ config.data_path, binned.events_list }),
        });
    }

    // 2. gtselect - Filter events
    try commands.append(.{
        .name = "gtselect - Filter events",
        .command = try fmt.allocPrint(allocator,
            \\gtselect infile=@{s} outfile={s} \
            \\  ra={d:.4} dec={d:.4} rad={d:.1} \
            \\  tmin=INDEF tmax=INDEF \
            \\  emin={d:.0} emax={d:.0} zmax={d:.0} \
            \\  evclass={} evtype={}
        , .{
            config.events_list,
            config.filtered_file,
            config.ra,
            config.dec,
            config.radius,
            config.emin,
            config.emax,
            config.zmax,
            config.evclass,
            config.evtype,
        }),
        , .{
            binned.events_list,
            binned.filtered_file,
            binned.ra,
            binned.dec,
            binned.radius,
            binned.emin,
            binned.emax,
            binned.zmax,
            binned.evclass,
            binned.evtype,
        }),
    });

    // 3. gtmktime - Apply GTI filter
    try commands.append(.{
        .name = "gtmktime - Apply GTI filter",
        .command = try fmt.allocPrint(allocator,
            \\gtmktime scfile={s} \
            \\  filter="(DATA_QUAL>0)&&(LAT_CONFIG==1)" \
            \\  roicut=no \
            \\  evfile={s} \
            \\  outfile={s}
        , .{
            spacecraft_path,
            config.filtered_file,
            config.gti_file,
        }),
        , .{
            spacecraft_path,
            binned.filtered_file,
            binned.gti_file,
        }),
    });

    // 4. gtbin CMAP - Create 2D counts map
    try commands.append(.{
        .name = "gtbin CMAP - Create counts map",
        .command = try fmt.allocPrint(allocator,
            \\gtbin algorithm=CMAP \
            \\  evfile={s} outfile={s} scfile=NONE \
            \\  nxpix={} nypix={} binsz={d:.2} \
            \\  coordsys={s} xref={d:.4} yref={d:.4} \
            \\  axisrot=0 proj={s}
        , .{
            binned.gti_file,
            binned.cmap_file,
            binned.nxpix,
            binned.nypix,
            binned.binsz,
            binned.coordsys,
            binned.ra,
            binned.dec,
            binned.proj,
        }),
    });

    // 5. gtbin CCUBE - Create 3D counts cube
    try commands.append(.{
        .name = "gtbin CCUBE - Create counts cube",
        .command = try fmt.allocPrint(allocator,
            \\gtbin algorithm=CCUBE \
            \\  evfile={s} outfile={s} scfile=NONE \
            \\  nxpix={} nypix={} binsz={d:.2} \
            \\  coordsys={s} xref={d:.4} yref={d:.4} \
            \\  axisrot=0 proj={s} \
            \\  ebinalg=LOG emin={d:.0} emax={d:.0} enumbins={}
        , .{
            binned.gti_file,
            binned.ccube_file,
            binned.nxpix,
            binned.nypix,
            binned.binsz,
            binned.coordsys,
            binned.ra,
            binned.dec,
            binned.proj,
            binned.emin,
            binned.emax,
            binned.ebins,
        }),
    });

    // 6. gtltcube - Compute livetime cube
    try commands.append(.{
        .name = "gtltcube - Compute livetime cube",
        .command = try fmt.allocPrint(allocator,
            \\gtltcube zmax={d:.0} \
            \\  evfile={s} scfile={s} \
            \\  outfile={s} \
            \\  dcostheta={d:.3} binsz={d:.1}
        , .{
            binned.zmax,
            binned.gti_file,
            spacecraft_path,
            binned.ltcube_file,
            binned.dcostheta,
            binned.pixelsize,
        }),
    });

    // 7. gtexpcube2 - Compute all-sky exposure map
    try commands.append(.{
        .name = "gtexpcube2 - Compute exposure map",
        .command = try fmt.allocPrint(allocator,
            \\gtexpcube2 infile={s} cmap=none \
            \\  outfile={s} irfs={s} evtype={s} \
            \\  nxpix={} nypix={} binsz={d:.2} \
            \\  coordsys={s} xref={d:.4} yref={d:.4} \
            \\  axisrot=0 proj={s} \
            \\  emin={d:.0} emax={d:.0} enumbins={}
        , .{
            binned.ltcube_file,
            binned.expcube_file,
            binned.irfs,
            binned.exp_evttype,
            binned.exp_nxpix,
            binned.exp_nypix,
            binned.binsz,
            binned.coordsys,
            binned.ra,
            binned.dec,
            binned.proj,
            binned.emin,
            binned.emax,
            binned.ebins,
        }),
    });

    // 8. gtsrcmaps - Compute source maps
    try commands.append(.{
        .name = "gtsrcmaps - Compute source maps",
        .command = try fmt.allocPrint(allocator,
            \\gtsrcmaps expcube={s} \
            \\  cmap={s} \
            \\  srcmdl={s} \
            \\  bexpmap={s} \
            \\  outfile={s} \
            \\  irfs=CALDB
        , .{
            binned.ltcube_file,
            binned.ccube_file,
            inputmodel_path,
            binned.expcube_file,
            binned.srcmaps_file,
        }),
    });

    // 9. gtlike - Perform likelihood fit
    try commands.append(.{
        .name = "gtlike - Perform likelihood fit",
        .command = try fmt.allocPrint(allocator,
            \\gtlike refit=no plot=no \
            \\  statistic=BINNED \
            \\  cmap={s} \
            \\  bexpmap={s} \
            \\  expcube={s} \
            \\  srcmdl={s} \
            \\  sfile={s} \
            \\  irfs=CALDB \
            \\  optimizer=NEWMINUIT
        , .{
            binned.srcmaps_file,
            binned.expcube_file,
            binned.ltcube_file,
            inputmodel_path,
            binned.output_model,
        }),
    });
}

test "binned appendCommands" {
    const allocator = std.testing.allocator;
    const config = benchmark.Config{};
    var commands = std.array_list.Managed(benchmark.CommandDef).init(allocator);
    defer {
        for (commands.items) |cmd| {
            allocator.free(cmd.command);
        }
        commands.deinit();
    }

    try appendCommands(allocator, &commands, config);
    try std.testing.expectEqual(@as(usize, 9), commands.items.len);
}

test "binned custom config" {
    const allocator = std.testing.allocator;
    const config = benchmark.Config{};
    var commands = std.array_list.Managed(benchmark.CommandDef).init(allocator);
    defer {
        for (commands.items) |cmd| {
            allocator.free(cmd.command);
        }
        commands.deinit();
    }

    const custom = BinnedLikelihoodConfig{
        .nxpix = 200,
        .nypix = 200,
    };

    try appendBinnedLikelihoodCommands(allocator, &commands, config, custom);
    try std.testing.expectEqual(@as(usize, 9), commands.items.len);
}

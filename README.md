# ftbenchmark
Scripts to benchmark the Fermitools on different systems.  

## Build Requirements
Zig=0.17

## Run Requirements
### Linux
`time` utility accessible in `/usr/bin/time` 
### MacOS
GNU `time` installed in the active conda environment: `conda install time`. When available, the benchmark uses `$CONDA_PREFIX/bin/time`; otherwise it falls back to macOS `/usr/bin/time -l`, which does not provide GNU `%M`/`%P` output (peak memory is unavailable, but CPU usage is derived from BSD timing data).

## Building the software
Clone the repository and run `zig build` in the top level directory.  The `fermi_benchmark` executable will be generated in the `zig-out/bin` directory.

## Installing Release Binaries
Download and unpack the tagged release tarball appropriate for your system architecture.  Currently x86_64 Linux builds and aarch64 MacOS builds are generated.  The unpacked tarball will contain a `bin` directory with the static-linked executable as well as a `data` directory containing input files for benchmarking.

## Running the software

`fermi_benchmark -d <path to data directory> -o <name of output file`

### Options
- -d, --data-path - Path to the top level input data directory
- -o, --output - Name of output file containing benchmarking statistics
- -s, --subtest - Select which subtest(s) to run (e.g. `binned_likelihood`, `bex_fermi`, or comma-separated; default: all)
- --dry-run - Run the benchmarks without executing the commands
- -v, --verbose - Show detailed command output
- -h, --help - Show help message and available subtests

## CPU usage metrics
Each executed command reports average CPU usage alongside elapsed time and peak memory. Linux reads the CPU percentage from GNU `time` (`%P`); macOS uses GNU `time` (`%P` and `%M`) from the active conda environment when available, and otherwise calculates CPU usage from `time -l` user + system CPU time divided by real elapsed time. Peak memory is unavailable with the BSD fallback. CPU usage is not capped at 100%, so multi-core commands can exceed 100%.

Measurements that are missing or invalid are shown as unavailable. CPU usage is unavailable in dry-run mode, and on macOS when the reported elapsed time rounds to zero. Per-subtest comparison values are weighted by each step's duration and are only shown when every step has a valid CPU measurement.

Generated PNG reports include a CPU column in each table and a `*_cpu_chart.png` chart for each subtest, plus `summary_cpu_chart.png` for subtest comparisons.

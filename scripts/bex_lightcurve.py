#!/usr/bin/env python3

import argparse
from pathlib import Path

import numpy as np
from astropy.io import fits

MJDREF = 51910.0 + 7.428703703703703e-4


def get_fits_keyword(filename, keyword):
    with fits.open(filename) as hdus:
        for hdu in hdus:
            if keyword in hdu.header:
                return float(hdu.header[keyword])
    raise KeyError(f"{keyword} not found in {filename}")


def determine_times(args):
    tstart = get_fits_keyword(args.photon, "TSTART")
    tstop = get_fits_keyword(args.photon, "TSTOP")
    sc_start = get_fits_keyword(args.spacecraft, "TSTART")
    sc_stop = get_fits_keyword(args.spacecraft, "TSTOP")

    if args.barycenter:
        if tstart <= sc_start:
            tstart = sc_start + 60.0
        if tstop >= sc_stop:
            tstop = sc_stop - 60.0
    if args.tmin != 0:
        tstart = max(tstart, args.tmin)
    if args.tmax != 0:
        tstop = min(tstop, args.tmax)
    if tstart >= tstop:
        raise ValueError(f"Invalid light-curve time range: {tstart} to {tstop}")

    Path(args.output).write_text(f"{tstart:.15g} {tstop:.15g}\n")


def copy_column(table, name):
    return np.asarray(table[name], dtype=np.float64).copy()


def make_light_curve(args):
    with fits.open(args.light_curve) as lc_hdul:
        lc_data = lc_hdul["RATE"].data
        lc_header = lc_hdul["RATE"].header
        lc_time = copy_column(lc_data, "TIME")
        exposure = copy_column(lc_data, "EXPOSURE")
        timedel = copy_column(lc_data, "TIMEDEL")
        n_bins = len(lc_data)
        if n_bins == 0:
            raise ValueError("The light curve has no bins")
        if n_bins == 1:
            half_bin_size = timedel[0] / 2.0
        else:
            binsize = (float(lc_header["TSTOP"]) - float(lc_header["TSTART"])) / (n_bins - 1.0)
            half_bin_size = binsize / 2.0
        gti_data = lc_hdul["GTI"].data
        gti_start = copy_column(gti_data, "START")
        gti_stop = copy_column(gti_data, "STOP")

        if args.use_probability:
            with fits.open(args.event_probabilities) as event_hdul:
                event_data = event_hdul["EVENTS"].data
                probability = copy_column(event_data, args.source_column)
                photon_time = copy_column(event_data, "TIME")

            bin_lower = lc_time - half_bin_size
            bin_upper = lc_time + half_bin_size
            exact_bins = np.searchsorted(bin_lower, photon_time, side="right") - 1
            exact_bins = np.clip(exact_bins, 0, n_bins - 1)
            valid_bin = (photon_time >= bin_lower[exact_bins]) & (photon_time <= bin_upper[exact_bins])

            in_gti = np.zeros(len(photon_time), dtype=bool)
            for start, stop in zip(gti_start, gti_stop):
                in_gti |= (photon_time >= start) & (photon_time <= stop)

            valid = valid_bin & in_gti & (probability > args.threshold)
            counts = np.zeros(n_bins, dtype=np.float64)
            np.add.at(counts, exact_bins[valid], probability[valid])
        else:
            counts = copy_column(lc_data, "COUNTS")

    if args.bary_light_curve and Path(args.bary_light_curve).exists():
        with fits.open(args.bary_light_curve) as bary_hdul:
            times = copy_column(bary_hdul["RATE"].data, "TIME")
        if len(times) != len(counts):
            raise ValueError("Barycentered time and light-curve bin counts differ")
    else:
        times = lc_time

    valid_exposure = exposure > 0
    exposure_sum = float(np.sum(exposure[valid_exposure]))
    count_sum = float(np.sum(counts[valid_exposure]))
    mean_rate = count_sum / exposure_sum if exposure_sum > 0 else 0.0

    with open(args.output, "w") as output:
        output.write(f"{args.base_name}\n")
        output.write("Time (MJD)\n")
        output.write("Rate (ph/cm^2/s)\n")
        for i in range(len(times)):
            if exposure[i] <= 0:
                continue
            popcounts = mean_rate * exposure[i]
            population_error = np.sqrt(popcounts) / exposure[i]
            upper_error = 0.5 + np.sqrt(counts[i] + 0.25)
            lower_error = -0.5 + np.sqrt(counts[i] + 0.25)
            count_rate_error = np.sqrt((upper_error**2 + lower_error**2) / 2.0) / exposure[i]
            rate = counts[i] / exposure[i]
            time_mjd = times[i] / 86400.0 + MJDREF
            half_bin_days = timedel[i] / (2.0 * 86400.0)
            output.write(
                f"{time_mjd:.10f} {rate:.10e} {count_rate_error:.10e} "
                f"{half_bin_days:.10f} {population_error:.10e} {exposure[i]:.10e}\n"
            )


def parse_bool(value):
    if value.lower() not in ("true", "false"):
        raise argparse.ArgumentTypeError("expected true or false")
    return value.lower() == "true"


def main():
    parser = argparse.ArgumentParser(description="BEX light-curve time and probability helpers")
    subparsers = parser.add_subparsers(dest="action", required=True)

    times_parser = subparsers.add_parser("times")
    times_parser.add_argument("--photon", required=True)
    times_parser.add_argument("--spacecraft", required=True)
    times_parser.add_argument("--barycenter", type=parse_bool, required=True)
    times_parser.add_argument("--tmin", type=float, default=0.0)
    times_parser.add_argument("--tmax", type=float, default=0.0)
    times_parser.add_argument("--output", required=True)

    lc_parser = subparsers.add_parser("lc")
    lc_parser.add_argument("--light-curve", required=True)
    lc_parser.add_argument("--event-probabilities", default="")
    lc_parser.add_argument("--bary-light-curve", default="")
    lc_parser.add_argument("--source-column", default="")
    lc_parser.add_argument("--base-name", required=True)
    lc_parser.add_argument("--output", required=True)
    lc_parser.add_argument("--use-probability", type=parse_bool, default=True)
    lc_parser.add_argument("--threshold", type=float, default=0.0)

    args = parser.parse_args()
    if args.action == "times":
        determine_times(args)
    else:
        if args.use_probability and (not args.event_probabilities or not args.source_column):
            parser.error("--event-probabilities and --source-column are required in probability mode")
        make_light_curve(args)


if __name__ == "__main__":
    main()
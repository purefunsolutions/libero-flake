#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
"""What a Libero build used of the device, and its timing.

    libero-report-summary [--json] DIR...

DIR is a runner's output directory. From its reports/: the Resource Usage
of <top>_compile_netlist_resources.rpt (4LUT, DFF, RAM1K18, RAM64x18,
MACC), with the 4LUTs the RAM and math blocks' interface logic takes; and
from max_report.json, SmartTime's post-layout paths, the worst setup
slack with its clock and the shortest period that clock could have. A
Markdown table row per directory: design, 4LUT, DFF, RAM1K18, RAM64x18,
MACC, clock, worst setup slack, fmax; with --json, everything as JSON.
The design is the bundle's name in manifest.txt.
"""

import argparse
import glob
import json
import os
import re
import sys


class ReportError(Exception):
    pass


def table(text, title):
    """A +---+ table's rows after the line `title`, as lists of cells."""
    lines = text.splitlines()
    try:
        start = lines.index(title)
    except ValueError:
        raise ReportError("no %r table" % title) from None
    rows = []
    for line in lines[start + 1 :]:
        if not line.strip():
            break
        if line.startswith("|"):
            rows.append([cell.strip() for cell in line.strip("|").split("|")])
    if len(rows) < 2:
        raise ReportError("an empty %r table" % title)
    return rows[1:]


def resources(reports):
    found = glob.glob(os.path.join(reports, "*_compile_netlist_resources.rpt"))
    if len(found) != 1:
        raise ReportError("%d resource reports in %s" % (len(found), reports))
    with open(found[0], encoding="utf-8") as f:
        text = f.read()
    used = {row[0]: int(row[1]) for row in table(text, "Resource Usage")}
    logic = {
        row[0]: int(row[1]) for row in table(text, "Detailed Logic Resource Usage")
    }
    try:
        return {
            "4LUT": used["4LUT"],
            "DFF": used["DFF"],
            "RAM1K18": used.get("RAM1K18", 0),
            "RAM64x18": used.get("RAM64x18", 0),
            "MACC": used.get("MACC", 0),
            "interface 4LUT": sum(
                n for kind, n in logic.items() if kind.endswith("Interface Logic")
            ),
        }
    except KeyError as e:
        raise ReportError("no %s in the Resource Usage table" % e) from None


def timing(reports):
    path = os.path.join(reports, "max_report.json")
    try:
        with open(path, encoding="utf-8") as f:
            paths = json.load(f)["paths"]
    except OSError:
        raise ReportError("no max_report.json in %s" % reports) from None
    column = {name: i for i, name in enumerate(paths["pathlist_header"])}
    setups = [row for row in paths["data"] if row[column["Check Type"]] == "Setup"]
    if not setups:
        raise ReportError("no setup paths in max_report.json")
    clocks = {}
    for row in setups:
        clock = row[column["Destination Clock"]]
        slack = float(row[column["Slack (ns)"]])
        if clock not in clocks or slack < clocks[clock]["slack"]:
            clocks[clock] = {
                "slack": slack,
                "constraint": float(row[column["Clock Constraint (ns)"]]),
                "minimum period": float(row[column["Minimum Period (ns)"]]),
            }
    worst = min(clocks, key=lambda clock: clocks[clock]["slack"])
    return worst, clocks


def design(directory):
    try:
        with open(os.path.join(directory, "manifest.txt"), encoding="utf-8") as f:
            for line in f:
                m = re.match(
                    r"bundle: .*/[0-9a-z]{32}-(.+)-libero-project-[^/]*$", line.strip()
                )
                if m:
                    return m.group(1)
    except OSError:
        pass
    return os.path.basename(os.path.normpath(directory))


def summary(directory):
    reports = os.path.join(directory, "reports")
    worst, clocks = timing(reports)
    return {
        "design": design(directory),
        **resources(reports),
        "clock": worst,
        "clocks": clocks,
    }


def row(s):
    c = s["clocks"][s["clock"]]
    return "| %s | %d | %d | %d | %d | %d | %g MHz | %.3f ns | %.1f MHz |" % (
        s["design"],
        s["4LUT"],
        s["DFF"],
        s["RAM1K18"],
        s["RAM64x18"],
        s["MACC"],
        round(1000 / c["constraint"], 3),
        c["slack"],
        1000 / c["minimum period"],
    )


def main():
    parser = argparse.ArgumentParser(
        description="A Libero build's resources and worst setup slack, "
        "from a runner's output directory."
    )
    parser.add_argument("--json", action="store_true", help="everything, as JSON")
    parser.add_argument("dirs", nargs="+", metavar="DIR")
    args = parser.parse_args()
    try:
        found = [summary(d) for d in args.dirs]
    except ReportError as e:
        print("libero-report-summary: %s" % e, file=sys.stderr)
        return 1
    if args.json:
        json.dump(found, sys.stdout, indent=2, sort_keys=True)
        print()
    else:
        for s in found:
            print(row(s))
    return 0


if __name__ == "__main__":
    sys.exit(main())

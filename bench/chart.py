#!/usr/bin/env python3
"""Chart the total memory of two benchmark families at several fleet sizes.

Each argument is the JSON that one run of bench.py wrote to standard output.
The runs must differ in their number of guests.

    nix run ./bench#chart -- result-*.json --output chart.png
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from dataclasses import dataclass
from pathlib import Path

import matplotlib.pyplot as plt
from matplotlib.axes import Axes
from matplotlib.figure import Figure
from matplotlib.ticker import MultipleLocator

MIB = 1 << 20

# Each family has a row of bars, one bar per fleet size.
SUPERVM_ROW, BASELINE_ROW = 1, 0
# The share of the distance between the rows that one row's bars may fill.
ROW_FILL = 0.72

STYLE: dict[str, object] = {
    "font.family": "serif",
    "font.serif": ("STIXGeneral", "DejaVu Serif"),
    "font.size": 14,
    "axes.labelsize": 14,
    "axes.edgecolor": "#333333",
    "axes.linewidth": 0.8,
    "xtick.color": "#333333",
    "ytick.color": "#222222",
    "xtick.labelsize": 12,
    "ytick.labelsize": 13,
    "figure.facecolor": "white",
    "axes.facecolor": "white",
    "savefig.facecolor": "white",
}

type Rgb = tuple[float, float, float]


@dataclass(frozen=True)
class Oklch:
    """A color in a space where equal steps look equal."""

    lightness: float
    chroma: float
    hue_degrees: float

    def to_srgb(self) -> Rgb:
        """By the reference matrices of Oklab. The color must be one sRGB can show."""
        hue = math.radians(self.hue_degrees)
        a, b = self.chroma * math.cos(hue), self.chroma * math.sin(hue)
        long = (self.lightness + 0.3963377774 * a + 0.2158037573 * b) ** 3
        medium = (self.lightness - 0.1055613458 * a - 0.0638541728 * b) ** 3
        short = (self.lightness - 0.0894841775 * a - 1.2914855480 * b) ** 3

        def encode(linear: float) -> float:
            if linear <= 0.0031308:
                return 12.92 * linear
            return 1.055 * linear ** (1 / 2.4) - 0.055

        return (
            encode(4.0767416621 * long - 3.3077115913 * medium + 0.2309699292 * short),
            encode(-1.2684380046 * long + 2.6097574011 * medium - 0.3413193965 * short),
            encode(-0.0041960863 * long - 0.7034186147 * medium + 1.7076147010 * short),
        )


SMALLEST_FLEET_FILL = Oklch(lightness=0.78, chroma=0.08, hue_degrees=245.0)
LARGEST_FLEET_FILL = Oklch(lightness=0.50, chroma=0.12, hue_degrees=245.0)


def bar_colors(fleet_count: int) -> list[tuple[Rgb, Rgb]]:
    """A fill and a darker edge for each fleet size, the smallest fleet first."""
    first, last = SMALLEST_FLEET_FILL, LARGEST_FLEET_FILL
    colors = []
    for index in range(fleet_count):
        position = index / (fleet_count - 1) if fleet_count > 1 else 0.5
        fill = Oklch(
            first.lightness + (last.lightness - first.lightness) * position,
            first.chroma + (last.chroma - first.chroma) * position,
            first.hue_degrees,
        )
        edge = Oklch(fill.lightness - 0.12, fill.chroma * 0.75, fill.hue_degrees)
        colors.append((fill.to_srgb(), edge.to_srgb()))
    return colors


class Options(argparse.Namespace):
    results: list[Path]
    output: Path
    family: str
    baseline: str
    baseline_label: str
    title: str
    note: str


def parse_options(argv: list[str]) -> Options:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    add = parser.add_argument
    add("results", type=Path, nargs="+", metavar="RESULT.json", help="outputs of bench.py")
    add("--output", type=Path, required=True, help="the PNG to write")
    add("--family", default="shared", help="the family charted as SuperVM")
    add("--baseline", default="stock", help="the family charted beside it")
    add("--baseline-label", default="crosvm")
    add("--title", default="Aggregate Memory Usage by VM Count")
    add("--note", default="* idle guests; VMs and their host services; lower is better")
    return parser.parse_args(argv, namespace=Options())


class ChartError(Exception):
    """The results cannot be charted. The message says why."""


@dataclass(frozen=True)
class Fleet:
    """What the two families held in total when each ran this many guests."""

    guests: int
    supervm_mib: float
    baseline_mib: float

    @property
    def label(self) -> str:
        return "1 VM" if self.guests == 1 else f"{self.guests} VMs"


def family_total(result_path: Path, family: str) -> tuple[int, float]:
    """How many guests the family ran in this result, and what they held in MiB."""
    try:
        result: object = json.loads(result_path.read_text())
    except (OSError, ValueError) as error:
        raise ChartError(f"{result_path}: {error}") from error
    match result.get(family) if isinstance(result, dict) else None:
        case {"guests": int(guests), "total_bytes": int(total_bytes)}:
            return guests, total_bytes / MIB
    raise ChartError(f"{result_path}: no measurement of the {family} family")


def total_mib_by_guests(options: Options, family: str) -> dict[int, float]:
    totals: dict[int, float] = {}
    for result_path in options.results:
        guests, total_mib = family_total(result_path, family)
        if guests in totals:
            raise ChartError(f"{result_path}: a second result for a fleet of {guests}")
        totals[guests] = total_mib
    return totals


def read_fleets(options: Options) -> list[Fleet]:
    """One fleet per number of guests, the smallest first."""
    supervm = total_mib_by_guests(options, options.family)
    baseline = total_mib_by_guests(options, options.baseline)
    if supervm.keys() != baseline.keys():
        raise ChartError("the two families were measured at different numbers of guests")
    return [Fleet(guests, supervm[guests], baseline[guests]) for guests in sorted(supervm)]


def tick_spacing(largest_mib: float) -> float:
    """A round distance between ticks that puts about six below the largest value."""
    rough = largest_mib / 6
    magnitude = 10 ** math.floor(math.log10(rough))
    return magnitude * next(step for step in (1, 2, 2.5, 5, 10) if rough / magnitude <= step)


def draw_bars(axis: Axes, fleets: list[Fleet]) -> None:
    gap = min(0.035, ROW_FILL / (len(fleets) * 5))
    height = min(0.30, (ROW_FILL - gap * (len(fleets) - 1)) / len(fleets))
    for index, (fleet, (fill, edge)) in enumerate(
        zip(fleets, bar_colors(len(fleets)), strict=True)
    ):
        # The smallest fleet's bar is the highest in each row.
        offset = ((len(fleets) - 1) / 2 - index) * (height + gap)
        bars = {
            SUPERVM_ROW + offset: fleet.supervm_mib,
            BASELINE_ROW + offset: fleet.baseline_mib,
        }
        axis.barh(
            list(bars),
            list(bars.values()),
            height=height,
            label=fleet.label,
            color=fill,
            edgecolor=edge,
            linewidth=0.4,
            zorder=3,
        )
        for y, total_mib in bars.items():
            axis.annotate(
                f"{total_mib:.1f} MiB",
                xy=(total_mib, y),
                xytext=(7, 0),
                textcoords="offset points",
                va="center",
                fontsize=11,
                color="#222222",
                clip_on=False,
            )


def draw(options: Options, fleets: list[Fleet]) -> Figure:
    plt.style.use(STYLE)
    figure, axis = plt.subplots(figsize=(8, 4.5), dpi=150)
    figure.subplots_adjust(left=0.18, right=0.78, top=0.82, bottom=0.20)
    figure.suptitle(options.title, x=0.50, y=0.93, fontsize=20)
    figure.text(
        0.02, 0.025, options.note, color="#555555", fontsize=10, fontstyle="italic", va="bottom"
    )

    draw_bars(axis, fleets)

    largest_mib = max(max(fleet.supervm_mib, fleet.baseline_mib) for fleet in fleets)
    spacing = tick_spacing(largest_mib)
    # Room to the right of the longest bar for its label.
    axis.set_xlim(0, math.ceil(largest_mib * 1.22 / spacing) * spacing)
    axis.xaxis.set_major_locator(MultipleLocator(spacing))
    axis.set_xlabel("Cumulative Memory (MiB)", labelpad=9)
    axis.set_yticks((SUPERVM_ROW, BASELINE_ROW), ("SuperVM", options.baseline_label))
    axis.grid(axis="x", color="#cccccc", linewidth=0.65, linestyle=(0, (2, 2)), zorder=0)
    axis.legend(loc="center left", bbox_to_anchor=(1.01, 0.5), frameon=False, fontsize=12)
    axis.spines["top"].set_visible(False)
    axis.spines["right"].set_visible(False)
    axis.tick_params(axis="y", length=0, pad=10)
    axis.tick_params(axis="x", direction="out", length=3, width=0.7, pad=5)
    return figure


def description(options: Options, fleets: list[Fleet]) -> str:
    """The chart's figures as text, for the image's metadata."""
    return "; ".join(
        f"{fleet.label}: SuperVM {fleet.supervm_mib:.1f} MiB, "
        f"{options.baseline_label} {fleet.baseline_mib:.1f} MiB"
        for fleet in fleets
    )


def main(argv: list[str]) -> int:
    options = parse_options(argv)
    try:
        fleets = read_fleets(options)
    except ChartError as error:
        print(f"chart: {error}", file=sys.stderr)
        return 1
    figure = draw(options, fleets)
    options.output.parent.mkdir(parents=True, exist_ok=True)
    metadata = {"Title": options.title, "Description": f"{description(options, fleets)}."}
    figure.savefig(options.output, dpi=150, metadata=metadata)
    plt.close(figure)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
"""Turn the NixOS rainbow snowflake into constants for the Clash renderer.

Reads nix-snowflake-rainbow.svg from NixOS/nixos-artwork and writes
Geometry.hs: the edges of its six lambdas and their linear gradients as
linear functions of the pixel position, which the renderer turns about the
centre of the screen. The logo is placed as `rsvg-convert --page-width W
--page-height H --left L --top T -w S -h S` places it, so the two renderings
can be compared; with --rotate N, it writes the SVG turned by N/1024 of a
turn instead, for rsvg-convert.

Every function is given by its gradient at angle 0, in 1/16 of its unit per
pixel, and its value at the centre of the screen, which turning the logo
doesn't change: turning it by an angle turns the gradients. The renderer
evaluates them at pixel centres. They are:

- the edges of the lambdas, E in 1/4096 pixel: the distance to the edge's
  line, oriented so that E >= 0 below the edge in the logo's own frame;
- the logo's own column, v in 1/4096 pixel, 0 at the centre;
- the gradient parameter t of each lambda in 1/65536, which the renderer
  clamps to [0, 1]. Each of its two segments has a start and, per channel
  of the panel's RGB 5-6-5, a base and a slope in the channel's levels:
  level = (d*slope + base) >> n with d = t - start and n the colour shift.
  The base includes half a level, which rounds the level.

A pixel counts an edge when the edge crosses the logo's column through the
pixel above it: E >= 0, and v between the columns of the edge's ends, which
are rounded to 1/16 pixel. A pixel is inside a lambda when an odd number of
its edges count, the even-odd rule of the SVG. The ray is vertical in the
logo's frame because every edge is far from vertical there, which keeps
the rounding of the functions and the columns from adding stray pixels.

Only what this SVG uses is supported, and anything else is refused: paths
of straight lines, similarity transforms, linear gradients with three opaque
stops, opaque fills.
"""

import argparse
import hashlib
import math
import re
import sys
import xml.etree.ElementTree as ET

SVG = "{http://www.w3.org/2000/svg}"
XLINK = "{http://www.w3.org/1999/xlink}href"

EDGE_ONE = 1 << 12  # edge functions and the column: 1/4096 pixel
FILL_ONE = 1 << 16  # gradient parameter: 1/65536
SLOPE_BITS = 18  # signed slopes, one SmartFusion 2 math block operand
PRODUCT_BITS = 36  # signed products of two operands
LEVELS = (31, 63, 31)  # the panel's RGB 5-6-5
BASE_BITS = 8  # fraction bits of a level the colours' bases keep
SLOPE_SPARE = 4  # low bits of the colours' slopes rounded off
GRADIENT_BITS = 18  # signed gradients, one math block operand too
GRADIENT_EXTRA = 4  # fraction bits of the gradients beyond their unit
SINE_ONE = 1 << 16  # sines and cosines: 1/65536
ANGLES = 1024  # angles in a turn
FINE_BITS = 4  # the fine part of an angle: its last 4 bits
COLUMN_SHIFT = 8  # the edges' ends are in 1/16 pixel: v >> 8
RAY_CLEARANCE = 20  # degrees between the vertical ray and every edge


class GeometryError(Exception):
    pass


def check(condition, message):
    if not condition:
        raise GeometryError(message)


# Affine maps (a, b, c, d, e, f) as in SVG's matrix(): x' = a*x + c*y + e.
IDENTITY = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)


def compose(m, n):
    """The map that applies n first, then m."""
    a, b, c, d, e, f = m
    p, q, r, s, t, u = n
    return (
        a * p + c * q,
        b * p + d * q,
        a * r + c * s,
        b * r + d * s,
        a * t + c * u + e,
        b * t + d * u + f,
    )


def apply(m, point):
    a, b, c, d, e, f = m
    x, y = point
    return (a * x + c * y + e, b * x + d * y + f)


def parse_transform(text):
    result = IDENTITY
    text = (text or "").strip()
    for name, args in re.findall(r"(\w+)\s*\(([^)]*)\)", text):
        v = [float(x) for x in re.split(r"[\s,]+", args.strip())]
        if name == "matrix" and len(v) == 6:
            m = tuple(v)
        elif name == "translate" and len(v) in (1, 2):
            m = (1.0, 0.0, 0.0, 1.0, v[0], v[1] if len(v) == 2 else 0.0)
        elif name == "scale" and len(v) in (1, 2):
            m = (v[0], 0.0, 0.0, v[1] if len(v) == 2 else v[0], 0.0, 0.0)
        elif name == "rotate" and len(v) in (1, 3):
            angle = math.radians(v[0])
            cos, sin = math.cos(angle), math.sin(angle)
            m = (cos, sin, -sin, cos, 0.0, 0.0)
            if len(v) == 3:
                m = compose(
                    compose((1.0, 0.0, 0.0, 1.0, v[1], v[2]), m),
                    (1.0, 0.0, 0.0, 1.0, -v[1], -v[2]),
                )
        else:
            raise GeometryError(f"unsupported transform: {name}({args})")
        result = compose(result, m)
    check(
        re.fullmatch(r"(\s*\w+\s*\([^)]*\)\s*,?)*\s*", text),
        f"unparsed transform: {text!r}",
    )
    return result


def check_similarity(m, what):
    """Rotations, uniform scales and translations keep gradients linear."""
    a, b, c, d, _, _ = m
    scale = math.hypot(a, b)
    check(
        math.isclose(math.hypot(c, d), scale, rel_tol=1e-9)
        and abs(a * c + b * d) <= 1e-9 * scale * scale,
        f"{what}: not a similarity transform",
    )


def style(element):
    """The element's style attribute as a dict."""
    items = (item.split(":", 1) for item in (element.get("style") or "").split(";"))
    return {k.strip(): v.strip() for k, v in (i for i in items if len(i) == 2)}


def check_opaque(element, what):
    s = style(element)
    for key in ("opacity", "fill-opacity", "stop-opacity"):
        value = s.get(key, element.get(key, "1"))
        check(float(value) == 1, f"{what}: {key} {value}")
    check(s.get("display", "inline") != "none", f"{what}: hidden")


def path_polygon(d, what):
    """The vertices of a path made of one closed run of straight lines."""
    check(re.fullmatch(r"[MmLlZz0-9eE.,+\-\s]*", d), f"{what}: not straight lines")
    tokens = re.findall(r"[MmLlZz]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?", d)
    points, current, command, closed = [], (0.0, 0.0), None, False
    i = 0
    while i < len(tokens):
        check(not closed, f"{what}: data after the closepath")
        token = tokens[i]
        if token in "MmLlZz":
            check(token in "Mm" or points, f"{what}: must start with a moveto")
            check(token not in "Mm" or not points, f"{what}: more than one subpath")
            command = token
            i += 1
            if token in "Zz":
                closed = True
            continue
        check(command is not None and i + 1 < len(tokens), f"{what}: bad path data")
        x, y = float(tokens[i]), float(tokens[i + 1])
        i += 2
        if command in "ml":
            current = (current[0] + x, current[1] + y)
        else:
            current = (x, y)
        points.append(current)
        # Coordinates after a moveto are linetos.
        command = {"m": "l", "M": "L"}.get(command, command)
    check(closed, f"{what}: path not closed")
    if math.dist(points[0], points[-1]) < 1e-9:
        points.pop()
    check(len(points) >= 3, f"{what}: fewer than three vertices")
    return points


def segments_cross(p, q, r, s):
    def orient(a, b, c):
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])

    return (
        orient(p, q, r) * orient(p, q, s) < 0 and orient(r, s, p) * orient(r, s, q) < 0
    )


def contains(polygon, point):
    inside = False
    for (x0, y0), (x1, y1) in zip(polygon, polygon[1:] + polygon[:1]):
        crosses = (y0 > point[1]) != (y1 > point[1])
        if crosses and point[0] < x0 + (point[1] - y0) * (x1 - x0) / (y1 - y0):
            inside = not inside
    return inside


def edges_of(polygon):
    return list(zip(polygon, polygon[1:] + polygon[:1]))


class Svg:
    def __init__(self, path):
        self.root = ET.parse(path).getroot()
        check(self.root.tag == SVG + "svg", "not an SVG document")
        self.gradients = {
            g.get("id"): g for g in self.root.iter(SVG + "linearGradient")
        }

    def screen(self, width, height, left, top, size):
        """User space of the root to screen pixels, as rsvg-convert places it."""
        root = self.root
        check(
            root.get("preserveAspectRatio") in (None, "xMidYMid meet", "xMidYMid"),
            "unsupported preserveAspectRatio",
        )
        doc_w = float(root.get("width").removesuffix("px"))
        doc_h = float(root.get("height").removesuffix("px"))
        vx, vy, vw, vh = (float(v) for v in root.get("viewBox").split())
        meet = min(doc_w / vw, doc_h / vh)
        view = (
            meet,
            0.0,
            0.0,
            meet,
            (doc_w - meet * vw) / 2 - meet * vx,
            (doc_h - meet * vh) / 2 - meet * vy,
        )
        page = (size / doc_w, 0.0, 0.0, size / doc_h, float(left), float(top))
        m = compose(page, view)
        check_similarity(m, "the placement")
        return m

    def attribute(self, gradient, name):
        """A gradient's attribute, inherited through its xlink:href chain."""
        while gradient is not None:
            if gradient.get(name) is not None:
                return gradient.get(name)
            href = gradient.get(XLINK)
            gradient = self.gradients[href[1:]] if href else None
        return None

    def stops(self, gradient):
        while not gradient.findall(SVG + "stop"):
            href = gradient.get(XLINK)
            check(href, f"gradient {gradient.get('id')} has no stops")
            gradient = self.gradients[href[1:]]
        stops = []
        for stop in gradient.findall(SVG + "stop"):
            check_opaque(stop, f"stop {stop.get('id')}")
            offset = stop.get("offset")
            offset = float(offset[:-1]) / 100 if offset.endswith("%") else float(offset)
            colour = style(stop).get("stop-color", stop.get("stop-color"))
            check(
                re.fullmatch(r"#[0-9a-fA-F]{6}", colour or ""),
                f"stop colour {colour}",
            )
            stops.append((offset, tuple(int(colour[i : i + 2], 16) for i in (1, 3, 5))))
        return stops

    def lambdas(self, screen):
        """(name, polygon, gradient start, gradient end, stops), in screen pixels."""
        found = []

        def walk(element, ctm):
            check_opaque(element, element.get("id") or element.tag)
            ctm = compose(ctm, parse_transform(element.get("transform")))
            if element.tag == SVG + "path":
                found.append(self.lambda_of(element, ctm))
            for child in element:
                if child.tag in (SVG + "g", SVG + "path"):
                    walk(child, ctm)

        walk(self.root, screen)
        return found

    def lambda_of(self, path, ctm):
        name = path.get("id")
        s = style(path)
        check(s.get("stroke", "none") == "none", f"{name}: stroked")
        fill = re.fullmatch(r"url\(#([^)]+)\)", s.get("fill", ""))
        check(fill, f"{name}: not filled with a gradient")
        gradient = self.gradients[fill.group(1)]
        check(
            self.attribute(gradient, "gradientUnits") == "userSpaceOnUse",
            f"{name}: gradient not in user space",
        )
        check(
            self.attribute(gradient, "spreadMethod") in (None, "pad"),
            f"{name}: gradient does not pad",
        )
        check_similarity(ctm, name)
        polygon = [apply(ctm, p) for p in path_polygon(path.get("d"), name)]
        to_screen = compose(
            ctm, parse_transform(self.attribute(gradient, "gradientTransform"))
        )
        check_similarity(to_screen, f"{name}'s gradient")
        g1, g2 = (
            apply(
                to_screen,
                (
                    float(self.attribute(gradient, f"x{i}")),
                    float(self.attribute(gradient, f"y{i}")),
                ),
            )
            for i in (1, 2)
        )
        return name, polygon, g1, g2, self.stops(gradient)


def check_shapes(lambdas):
    polygons = [polygon for _, polygon, _, _, _ in lambdas]
    for k, polygon in enumerate(polygons):
        sides = edges_of(polygon)
        for i, (p, q) in enumerate(sides):
            for r, s in sides[i + 2 :] if i else sides[2:-1]:
                check(not segments_cross(p, q, r, s), f"lambda {k} is not simple")
        for other in polygons[k + 1 :]:
            for p, q in sides:
                for r, s in edges_of(other):
                    check(not segments_cross(p, q, r, s), "lambdas overlap")
            check(
                not contains(other, polygon[0]) and not contains(polygon, other[0]),
                "lambdas overlap",
            )


def signed_bits(values):
    """Bits of the smallest signed type holding all values."""
    low, high = min(values), max(values)
    bits = 1
    while not -(1 << (bits - 1)) <= low <= high < (1 << (bits - 1)):
        bits += 1
    return bits


def invert(m):
    a, b, c, d, e, f = m
    det = a * d - b * c
    return (
        d / det,
        -b / det,
        -c / det,
        a / det,
        (c * f - d * e) / det,
        (b * e - a * f) / det,
    )


def gradient(vector, unit):
    """A gradient at angle 0 as the renderer keeps it: in 1/16 of the
    function's unit per pixel."""
    stored = tuple(round(unit * (1 << GRADIENT_EXTRA) * c) for c in vector)
    check(signed_bits(stored) <= GRADIENT_BITS, "a gradient is too steep")
    return stored


def edge_function(p, q):
    """Gradient and value at the centre of the edge function of p -> q, both
    in screen pixels from the centre."""
    dx, dy = q[0] - p[0], q[1] - p[1]
    length = math.hypot(dx, dy)
    check(
        abs(dx) >= math.sin(math.radians(RAY_CLEARANCE)) * length,
        "an edge is too close to the vertical ray",
    )
    sign = 1 if dx > 0 else -1
    normal = (-sign * dy / length, sign * dx / length)
    at_centre = round(-EDGE_ONE * (normal[0] * p[0] + normal[1] * p[1]))
    return gradient(normal, EDGE_ONE), at_centre


def fill_function(g1, g2, stops):
    """The gradient parameter's function and the two segments, with g1 and
    g2 in screen pixels from the centre."""
    vx, vy = g2[0] - g1[0], g2[1] - g1[1]
    norm = vx * vx + vy * vy
    at_centre = round(-FILL_ONE * (g1[0] * vx + g1[1] * vy) / norm)
    check(len(stops) == 3, "gradients need three stops")
    offsets = [round(FILL_ONE * o) for o, _ in stops]
    check(
        offsets[0] == 0 and 0 < offsets[1] < FILL_ONE and offsets[2] == FILL_ONE,
        "gradient stops must be at 0, between, and 1",
    )
    colours = [c for _, c in stops]
    segments = [
        (
            offsets[i],
            offsets[i + 1] - offsets[i],
            colours[i],
            [b - a for a, b in zip(colours[i], colours[i + 1])],
        )
        for i in range(2)
    ]
    return (gradient((vx / norm, vy / norm), FILL_ONE), at_centre), segments


def scaled_segment(segment, shift):
    """A segment in the panel's levels: per channel, the base with half a
    level for rounding, and the slope, both shifted left by shift. The
    bases keep 1/256 of a level and the slopes lose their last bits, which
    changes no colour by more than 1/100 of a level and leaves the bits it
    drops constant: they cost no logic."""
    start, length, base, deltas = segment
    bases = [
        (round(b * levels / 255 * (1 << BASE_BITS)) << (shift - BASE_BITS))
        + (1 << (shift - 1))
        for b, levels in zip(base, LEVELS)
    ]
    slopes = [
        round(delta * levels / 255 * (1 << (shift - SLOPE_SPARE)) / length)
        << SLOPE_SPARE
        for delta, levels in zip(deltas, LEVELS)
    ]
    return start, bases, slopes


def segment_fits(segment, shift):
    """Whether the segment, scaled by shift, fits the math blocks: its
    slopes an operand, its colours a product. d runs from 0 to the
    segment's length: t is clamped to [0, 1]."""
    _, length, _, _ = segment
    _, bases, slopes = scaled_segment(segment, shift)
    colours = [b + d * m for b, m in zip(bases, slopes) for d in (0, length)]
    return signed_bits(slopes) <= SLOPE_BITS and signed_bits(colours) <= PRODUCT_BITS


def colour_shift(segments):
    """The largest shift at which every segment fits the math blocks. The
    smallest is BASE_BITS, which the bases' fractions take."""
    shift = BASE_BITS
    check(all(segment_fits(s, shift) for s in segments), "a slope is too steep")
    while all(segment_fits(s, shift + 1) for s in segments):
        shift += 1
    return shift


def trig_tables():
    """The sines of the coarse angles, a whole turn of them, and the cosines
    and sines of the fine ones, in 1/65536."""
    coarse = ANGLES >> FINE_BITS
    fine = 1 << FINE_BITS

    def unit(f, i, n):
        return round(SINE_ONE * f(2 * math.pi * i / n))

    return (
        [unit(math.sin, h, coarse) for h in range(coarse)],
        [unit(math.cos, f, ANGLES) for f in range(fine)],
        [unit(math.sin, f, ANGLES) for f in range(fine)],
    )


def trig(tables, angle):
    """The renderer's sine and cosine of angle/ANGLES of a turn: the coarse
    angle's unit vector turned by the fine angle, with the same integer
    arithmetic as `trig` in NixosLogo.hs."""
    coarse_sine, fine_cosine, fine_sine = tables
    h, f = angle >> FINE_BITS, angle & ((1 << FINE_BITS) - 1)
    hs, hc = coarse_sine[h], coarse_sine[(h + len(coarse_sine) // 4) % len(coarse_sine)]
    fc, fs = fine_cosine[f], fine_sine[f]
    shift = SINE_ONE.bit_length() - 1
    half = 1 << (shift - 1)
    return (hc * fs + hs * fc + half) >> shift, (hc * fc - hs * fs + half) >> shift


def rotated(tables, angle, function, last):
    """What the renderer makes of a function at an angle, with the same
    integer arithmetic as `rotated` in NixosLogo.hs: its steps along a row
    and down a column of the window, its value at the window's first pixel,
    its step from the end of a row to the start of the next, and the other
    values the rotation unit holds: twice the value at the centre, and that
    less twice the change from the first pixel to the centre."""
    (gx, gy), at_centre = function
    s, c = trig(tables, angle)
    shift = SINE_ONE.bit_length() - 1 + GRADIENT_EXTRA
    half = 1 << (shift - 1)
    along = (gx * c - gy * s + half) >> shift
    down = (gx * s + gy * c + half) >> shift
    twice = 2 * at_centre - last * (along + down)
    return along, down, twice >> 1, down - last * along, [2 * at_centre, twice]


def widths(tables, functions, size, constants=()):
    """Bits of the values the renderer keeps of these functions at every
    angle, in the window and one row past it (its pipeline looks ahead),
    with their steps to the next row and the constants it compares them
    with; bits of their steps along a row; and bits of the rotation unit's
    results."""
    last = size - 1
    kept, alongs, results = list(constants), [], []
    for angle in range(ANGLES):
        for function in functions:
            along, down, start, row_step, others = rotated(
                tables, angle, function, last
            )
            kept += [start + i * along + j * down for i in (0, last) for j in (0, size)]
            kept.append(row_step)
            alongs.append(along)
            results += [along, down, start, row_step, function[1], *others]
    return signed_bits(kept), signed_bits(alongs), signed_bits(results)


def haskell_int(value):
    return f"({value})" if value < 0 else str(value)


def haskell_vec(items, indent):
    pad = " " * indent
    return (
        "\n" + pad + ("\n" + pad + ":> ").join(items) + "\n" + pad + ":> Nil"
        if items
        else "Nil"
    )


def haskell_numbers(values, indent, per_line=8):
    """A Vec of numbers, several to a line."""
    pad = " " * indent
    lines = [
        " :> ".join(map(haskell_int, values[i : i + per_line]))
        for i in range(0, len(values), per_line)
    ]
    return "\n" + pad + ("\n" + pad + ":> ").join(lines) + "\n" + pad + ":> Nil"


def placement(svg, width, height, left, top, size):
    """The screen, checked: the logo turns about its centre within the
    square of the screen's height in its middle."""
    check(
        width >= height and width % 2 == 0 and height % 2 == 0,
        "the screen must be landscape, with even sides",
    )
    return svg.screen(width, height, left, top, size), (width / 2, height / 2)


def compute(svg_path, width, height, left, top, size):
    """The lambdas; per lambda, its edges, the columns of their ends and its
    fill; the column function, the sine and cosine tables, the colour shift
    and the widths."""
    svg = Svg(svg_path)
    to_screen, centre = placement(svg, width, height, left, top, size)
    lambdas = svg.lambdas(to_screen)
    check(len(lambdas) == 6, f"expected six lambdas, found {len(lambdas)}")
    check_shapes(lambdas)
    sides = len(lambdas[0][1])
    check(
        all(len(polygon) == sides for _, polygon, _, _, _ in lambdas),
        "the lambdas have different numbers of edges",
    )
    radius = max(
        math.dist(centre, p) for _, polygon, _, _, _ in lambdas for p in polygon
    )
    check(
        radius <= height / 2,
        f"the logo, {radius:.2f} pixels from the centre, can't turn on the screen",
    )

    def relative(p):
        return (p[0] - centre[0], p[1] - centre[1])

    edges, columns, fills = [], [], []
    for _, polygon, g1, g2, stops in lambdas:
        points = [relative(p) for p in polygon]
        edges.append([edge_function(p, q) for p, q in edges_of(points)])
        columns.append([round(p[0] * (EDGE_ONE >> COLUMN_SHIFT)) for p in points])
        fills.append(fill_function(relative(g1), relative(g2), stops))
    column = (gradient((1, 0), EDGE_ONE), 0)

    tables = trig_tables()
    shift = colour_shift([s for _, segments in fills for s in segments])
    edge_widths = widths(tables, [f for lambda_ in edges for f in lambda_], height)
    # The renderer clamps t to [0, FILL_ONE] and compares it with the
    # segments' starts.
    starts = [start for _, segments in fills for start, _, _, _ in segments]
    fill_widths = widths(
        tables, [f for f, _ in fills], height, constants=[FILL_ONE, *starts]
    )
    column_widths = widths(tables, [column], height)
    check(
        signed_bits([c for lambda_ in columns for c in lambda_])
        <= column_widths[0] - COLUMN_SHIFT,
        "the edges' ends are off the screen",
    )
    rotation_bits = max(
        w for ws in (edge_widths, fill_widths, column_widths) for w in ws
    )
    return (
        lambdas,
        radius,
        sides,
        edges,
        columns,
        column,
        fills,
        tables,
        shift,
        (edge_widths, fill_widths, column_widths, rotation_bits),
    )


def generate(svg_path, width, height, left, top, size):
    (
        lambdas,
        radius,
        sides,
        edges,
        columns,
        column,
        fills,
        (coarse_sine, fine_cosine, fine_sine),
        shift,
        (edge_widths, fill_widths, column_widths, rotation_bits),
    ) = compute(svg_path, width, height, left, top, size)

    def linear(function):
        (gx, gy), at_centre = function
        return f"Linear {haskell_int(gx)} {haskell_int(gy)} {haskell_int(at_centre)}"

    def segment(s):
        start, bases, slopes = scaled_segment(s, shift)
        return (
            f"Segment {start} ({' :> '.join(map(haskell_int, bases))} :> Nil)"
            f" ({' :> '.join(map(haskell_int, slopes))} :> Nil)"
        )

    edge_lines = [
        "(" + " :> ".join(linear(f) for f in lambda_) + " :> Nil)" for lambda_ in edges
    ]
    column_lines = [
        "(" + " :> ".join(map(haskell_int, lambda_)) + " :> Nil)" for lambda_ in columns
    ]
    fill_lines = [
        f"Fill ({linear(f)}) ({' :> '.join(segment(s) for s in segments)} :> Nil)"
        for f, segments in fills
    ]
    with open(svg_path, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    names = ", ".join(name for name, _, _, _, _ in lambdas)
    return f"""\
-- Generated by flake-geometry.py from nix-snowflake-rainbow.svg (sha256
-- {digest}), the NixOS logo, placed at
-- left {left:g}, top {top:g}, size {size:g} on a {width}x{height} screen.
-- It turns about the screen's centre, which it reaches {radius:.2f} pixels from.
-- Lambdas, in SVG order: {names}.
{{-# LANGUAGE DataKinds #-}}
{{-# LANGUAGE NoImplicitPrelude #-}}

module Geometry where

import Clash.Prelude

type Width = {width}

type Height = {height}

-- | The square the logo turns in, Window pixels on a side, in the middle of
-- the screen: from column WindowLeft and row 0.
type Window = {height}

type WindowLeft = {(width - height) // 2}

-- | Wide enough for every value of the functions in the window, and one row
-- past it, and for their steps to the next row, at every angle; and for
-- their steps along a row.
type EdgeValue = Signed {edge_widths[0]}

type EdgeStep = Signed {edge_widths[1]}

type FillValue = Signed {fill_widths[0]}

type FillStep = Signed {fill_widths[1]}

type ColumnValue = Signed {column_widths[0]}

type ColumnStep = Signed {column_widths[1]}

-- | Wide enough for the rotation unit's results.
type RotationValue = Signed {rotation_bits}

type Lambdas = {len(lambdas)}

-- | The edges of each lambda.
type Sides = {sides}

-- | Bits of an angle, angles in a turn, and bits of an angle's fine part,
-- its lowest.
type AngleBits = {ANGLES.bit_length() - 1}

type Angles = {ANGLES}

type FineBits = {FINE_BITS}

-- | A linear function of the pixel position, at angle 0: its gradient, in
-- 1/2^gradientExtra of its unit per pixel, and its value at the centre of the
-- screen, which turning the logo doesn't change.
data Linear = Linear
  {{ gradientX :: Signed {GRADIENT_BITS},
    gradientY :: Signed {GRADIENT_BITS},
    atCentre :: RotationValue
  }}

gradientExtra :: Int
gradientExtra = {GRADIENT_EXTRA}

-- | A gradient segment from t = 'from' (1/65536) on: per channel of the
-- panel's RGB 5-6-5, the colour is (d * slope + base) >> colourShift with
-- d = t - from, clamped to the channel's levels. The base includes half a
-- level, which rounds the colour.
data Segment = Segment
  {{ from :: FillValue,
    base :: Vec 3 (Signed {PRODUCT_BITS}),
    slope :: Vec 3 (Signed {SLOPE_BITS})
  }}

-- | A lambda's gradient parameter t, in 1/65536, which the renderer clamps
-- to [0, 65536], and its two segments.
data Fill = Fill
  {{ fillFunction :: Linear,
    segments :: Vec 2 Segment
  }}

colourShift :: Int
colourShift = {shift}

-- | The edges of each lambda, in order around it: edge j runs from end j to
-- end j + 1. Their functions E, in 1/4096 pixel, are E >= 0 below the edge
-- in the logo's frame.
edges :: Vec Lambdas (Vec Sides Linear)
edges ={haskell_vec(edge_lines, 2)}

-- | The logo's own column v, in 1/4096 pixel, 0 at the centre.
columnFunction :: Linear
columnFunction = {linear(column)}

-- | The columns of the edges' ends in the logo's frame, in 1/4096 pixel
-- shifted right by columnShift: 1/16 pixel.
columnShift :: Int
columnShift = {COLUMN_SHIFT}

endColumns :: Vec Lambdas (Vec Sides ColumnValue)
endColumns ={haskell_vec(column_lines, 2)}

fills :: Vec Lambdas Fill
fills ={haskell_vec(fill_lines, 2)}

-- | The sines of the coarse angles, a whole turn of them, in 1/65536.
coarseSine :: Vec {len(coarse_sine)} (Signed 18)
coarseSine ={haskell_numbers(coarse_sine, 2)}

-- | The cosines and sines of the fine angles, in 1/65536.
fineCosine :: Vec {len(fine_cosine)} (Signed 18)
fineCosine ={haskell_numbers(fine_cosine, 2)}

fineSine :: Vec {len(fine_sine)} (Signed 18)
fineSine ={haskell_numbers(fine_sine, 2)}
"""


def rotated_svg(svg_path, width, height, left, top, size, angle):
    """The SVG with its content turned by angle/ANGLES of a turn, clockwise
    on the screen, about the centre of the screen."""
    svg = Svg(svg_path)
    to_screen, centre = placement(svg, width, height, left, top, size)
    to_user = invert(compose(to_screen, parse_transform(svg.root.get("transform"))))
    cu, cv = apply(to_user, centre)
    degrees = 360 * angle / ANGLES
    group = ET.Element(SVG + "g", {"transform": f"rotate({degrees!r} {cu!r} {cv!r})"})
    for child in list(svg.root):
        svg.root.remove(child)
        group.append(child)
    svg.root.append(group)
    ET.register_namespace("", SVG[1:-1])
    ET.register_namespace("xlink", XLINK[1:].split("}")[0])
    return ET.tostring(svg.root, encoding="unicode") + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("svg")
    parser.add_argument("--width", type=int, required=True)
    parser.add_argument("--height", type=int, required=True)
    parser.add_argument("--left", type=float, required=True)
    parser.add_argument("--top", type=float, required=True)
    parser.add_argument("--size", type=float, required=True)
    parser.add_argument(
        "--rotate",
        type=int,
        metavar="N",
        help=f"write the SVG turned by N/{ANGLES} of a turn instead",
    )
    args = parser.parse_args()
    place = (args.width, args.height, args.left, args.top, args.size)
    try:
        if args.rotate is None:
            sys.stdout.write(generate(args.svg, *place))
        else:
            sys.stdout.write(rotated_svg(args.svg, *place, args.rotate))
    except GeometryError as e:
        sys.exit(f"flake-geometry: {e}")


if __name__ == "__main__":
    main()

"""Draw a screen's ANSI text as a PNG, so a person or a model can look at it.

TUI tests write what a view draws to $ALBEDO_SHOT_DIR/<name>.ans (see shot in
cli/internal/testutil/tuishots/gallery.go). This turns every .ans in a directory, or the
files named, into a .svg and a .png beside it. Needs rsvg-convert.

    ALBEDO_SHOT_DIR=/tmp/shots go -C cli test ./internal/tui/... -run TestShotGallery
    python3 test/manual/tui_shot.py /tmp/shots

For a directory it also makes contact sheets per screen, sheet-<screen>-<page>.png,
six states to a sheet so a model can read them (images over 2000px a side are
refused). The screen is the file name up to the first "-". Screens register
their states with tuishots.Register in the tests.

ALBEDO_SHOT_THEME=light, set for both commands, draws the light theme.

--blockout draws text as flat bars, the way the Flow Block wireframe font does,
so a screen's layout can be judged without reading it. Box drawing, bars,
arrows and separators stay as glyphs. It writes <name>.blockout.png and
sheet-<screen>-blockout-<page>.png beside the plain ones.
"""

import html
import os
import re
import sys
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import subproc

BG, FG = "#1e1e2e", "#cdd6f4"
SHEET_TILES = 6  # two columns of three: a sheet stays under a model's 2000px edge limit
FONTS = ["/System/Library/Fonts/Menlo.ttc", "/System/Library/Fonts/Monaco.ttf"]
BASIC = {
    30: "#45475a", 31: "#f38ba8", 32: "#a6e3a1", 33: "#f9e2af",
    34: "#89b4fa", 35: "#cba6f7", 36: "#94e2d5", 37: "#bac2de",
    90: "#585b70", 91: "#f38ba8", 92: "#a6e3a1", 93: "#f9e2af",
    94: "#89b4fa", 95: "#cba6f7", 96: "#94e2d5", 97: "#a6adc8",
}  # fmt: skip
# ALBEDO_SHOT_THEME=light draws on catppuccin latte, the theme the gallery mixes
# its ink from under the same setting (TestInk in tuishots/gallery.go).
LIGHT = os.environ.get("ALBEDO_SHOT_THEME") == "light"
if LIGHT:
    BG, FG = "#eff1f5", "#4c4f69"
    BASIC = {
        30: "#5c5f77", 31: "#d20f39", 32: "#40a02b", 33: "#df8e1d",
        34: "#1e66f5", 35: "#8839ef", 36: "#179299", 37: "#acb0be",
        90: "#6c6f85", 91: "#d20f39", 92: "#40a02b", 93: "#df8e1d",
        94: "#1e66f5", 95: "#8839ef", 96: "#179299", 97: "#bcc0cc",
    }  # fmt: skip
SHEET_BG = "#dce0e8" if LIGHT else "#11111b"
TOKEN = re.compile(
    r"\x1b\[([0-9;:]*)m|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b_.*?\x1b\\|(.)", re.S
)

Style = dict[str, str | bool | None]


def xterm(n: int) -> str:
    if n < 8:
        return BASIC[30 + n]
    if n < 16:
        return BASIC[82 + n]
    if n < 232:
        n -= 16
        levels = (0, 95, 135, 175, 215, 255)
        return f"#{levels[n // 36]:02x}{levels[n // 6 % 6]:02x}{levels[n % 6]:02x}"
    v = 8 + 10 * (n - 232)
    return f"#{v:02x}{v:02x}{v:02x}"


def fresh() -> Style:
    return {
        "fg": None,
        "bg": None,
        "bold": False,
        "faint": False,
        "under": False,
        "reverse": False,
    }


_ATTR_ON = {1: "bold", 2: "faint", 4: "under", 7: "reverse"}
_RESET_KEYS: dict[int, dict[str, str | bool | None]] = {
    22: {"bold": False, "faint": False},
    24: {"under": False},
    27: {"reverse": False},
    39: {"fg": None},
    49: {"bg": None},
}


def _apply_extended_color(style: Style, key: str, params: list[int], index: int) -> int:
    if params[index + 1] == 2:
        r, g, b = params[index + 2 : index + 5]
        style[key] = f"#{r:02x}{g:02x}{b:02x}"
        return 4
    if params[index + 1] == 5:
        style[key] = xterm(params[index + 2])
        return 2
    return 0


def _apply_basic_param(style: Style, p: int) -> None:
    if p == 0:
        style.update(fresh())
    elif p in _ATTR_ON:
        style[_ATTR_ON[p]] = True
    elif p in _RESET_KEYS:
        style.update(_RESET_KEYS[p])
    elif 30 <= p <= 37 or 90 <= p <= 97:
        style["fg"] = BASIC[p]
    elif 40 <= p <= 47 or 100 <= p <= 107:
        style["bg"] = BASIC[p - 10]


def apply(style: Style, params: list[int]) -> None:
    i = 0
    while i < len(params):
        p = params[i]
        if p in (38, 48):
            i += _apply_extended_color(style, "fg" if p == 38 else "bg", params, i)
        else:
            _apply_basic_param(style, p)
        i += 1


def width_of(char: str) -> int:
    if unicodedata.combining(char):
        return 0
    return 2 if unicodedata.east_asian_width(char) in "WF" else 1


def is_text(char: str) -> bool:
    kind = unicodedata.category(char)[0]
    return kind in "LN" or (char.isascii() and kind in "PS")


def _parse_ansi_cells(
    lines: list[str],
) -> tuple[list[tuple[int, int, str, Style, int]], int]:
    cells: list[tuple[int, int, str, Style, int]] = []
    columns = 0
    for y, line in enumerate(lines):
        style, x = fresh(), 0
        for match in TOKEN.finditer(line):
            if match.group(2) is not None:
                w = width_of(match.group(2))
                cells.append((x, y, match.group(2), dict(style), w))
                x += w
            elif match.group(1) is not None:
                params = [
                    int(p) if p else 0 for p in re.split(r"[;:]", match.group(1) or "0")
                ]
                apply(style, params)
        columns = max(columns, x)
    return cells, columns


def _render_cell_svg(
    x: int,
    y: int,
    char: str,
    style: Style,
    w: int,
    *,
    cw: int,
    ch: int,
    pad: int,
    blockout: bool,
) -> list[str]:
    parts: list[str] = []
    fg, bg = style["fg"] or FG, style["bg"]
    if style["reverse"]:
        fg, bg = bg or BG, fg
    if bg:
        parts.append(
            f'<rect x="{pad + x * cw}" y="{pad + y * ch}" '
            f'width="{cw * w + 0.5}" height="{ch + 0.5}" fill="{bg}"/>'
        )
    if char == " ":
        return parts
    faint = ' opacity="0.6"' if style["faint"] else ""
    if blockout and is_text(char):
        top, bottom = (0.42, 0.70) if style["bold"] else (0.45, 0.68)
        parts.append(
            f'<rect x="{pad + x * cw}" y="{pad + y * ch + ch * top:.1f}" '
            f'width="{cw * w + 0.3}" height="{ch * (bottom - top):.1f}" '
            f'fill="{fg}"{faint}/>'
        )
        return parts
    extra = (' font-weight="bold"' if style["bold"] else "") + faint
    extra += ' text-decoration="underline"' if style["under"] else ""
    parts.append(
        f'<text x="{pad + x * cw + cw * w / 2}" '
        f'y="{pad + y * ch + ch * 0.75}" '
        f'text-anchor="middle" fill="{fg}"{extra}>{html.escape(char)}</text>'
    )
    return parts


def to_svg(
    text: str,
    cw: int = 9,
    ch: int = 19,
    pad: int = 18,
    size: int = 15,
    blockout: bool = False,
) -> str:
    lines = text.rstrip("\n").split("\n")
    cells, columns = _parse_ansi_cells(lines)
    out = [
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" '
            f'width="{pad * 2 + columns * cw}" height="{pad * 2 + len(lines) * ch}">'
        ),
        f'<rect width="100%" height="100%" rx="10" fill="{BG}"/>',
        f'<g font-family="Menlo" font-size="{size}" xml:space="preserve">',
    ]
    for x, y, char, style, w in cells:
        out.extend(
            _render_cell_svg(
                x, y, char, style, w, cw=cw, ch=ch, pad=pad, blockout=blockout
            )
        )
    out.append("</g></svg>")
    return "\n".join(out)


def main(args: list[str]) -> int:
    blockout = "--blockout" in args
    args = [a for a in args if a != "--blockout"]
    suffix = ".blockout" if blockout else ""
    sources = [
        p
        for a in args
        for p in (sorted(Path(a).glob("*.ans")) if Path(a).is_dir() else [Path(a)])
    ]
    if not sources:
        print(__doc__, file=sys.stderr)
        return 2
    sheets: dict[tuple[Path, str], list[Path]] = {}
    for source in sources:
        svg = source.with_suffix(suffix + ".svg")
        png = source.with_suffix(suffix + ".png")
        if not png.exists() or png.stat().st_mtime < source.stat().st_mtime:
            drawn = to_svg(source.read_text(encoding="utf-8"), blockout=blockout)
            svg.write_text(drawn, encoding="utf-8")
            subproc.run(
                ["rsvg-convert", str(svg), "-o", str(png)],
                check=True,
            )
        screen = re.split(r"-", source.stem, maxsplit=1)[0] + suffix.replace(".", "-")
        sheets.setdefault((source.parent, screen), []).append(png)
    for (folder, screen), pngs in sheets.items():
        font = next((f for f in FONTS if Path(f).exists()), None)
        montage = ["magick", "montage", "-pointsize", "16", "-fill", FG]
        montage += ["-font", font, "-label", "%t"] if font else ["-label", ""]
        montage += [
            "-background",
            SHEET_BG,
            "-tile",
            "2x3",
            "-geometry",
            "970x>+12+12",
            "-depth",
            "8",
        ]
        for page, start in enumerate(range(0, len(pngs), SHEET_TILES), 1):
            sheet = folder / f"sheet-{screen}-{page}.png"
            subproc.run(
                [*montage, *map(str, pngs[start : start + SHEET_TILES]), str(sheet)],
                check=True,
            )
            print(sheet)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

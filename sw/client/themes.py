"""
@file themes.py
@brief Selectable looks for transform_gui.py (Aero, Light, Dark, Matrix)
@author Waylon Cude
@details
Ordinary Tk widgets are opaque rectangles, so the whole interface is drawn
on one canvas instead: a background image with the glass panels baked into
it, and canvas-item widgets (buttons, checkboxes, a slider) built from
images with real transparency. A Theme holds every colour and the function
that paints the backdrop; the widgets and drawing code are shared.

@note Assistance of AI tools from Anthropic Claude has been used in the development of this script.
"""
import math
import random
import tkinter.font as tkfont
from dataclasses import dataclass
from typing import Callable

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageTk


@dataclass
class Theme:
    name: str
    fonts: tuple                # preferred families, first installed wins
    base: str                   # canvas colour shown before the background renders
    ink: str                    # main text
    ink_soft: str               # hints
    title: str                  # image box titles
    title_shadow: str | None
    buttons: dict               # palette -> state -> (top, bottom, border, text colour)
    button_shine: str | None    # light text shadow under button labels
    gloss: dict                 # state -> (shine alpha at top, at bottom); (0, 0) is flat
    glow: tuple                 # hover halo colour
    radius: float               # button corner radius as a fraction of its height
    check: dict                 # top, bottom, border, tick
    slider: dict                # groove, fill and knob as (top, bottom, border)
    panel: dict                 # top, bottom, border, gloss, gloss_alpha, radius
    frame: dict                 # same keys as panel
    shadow: tuple               # (colour, strength 0..255)
    entry: dict                 # tk.Entry options
    menu: dict                  # tk.Menu options
    backdrop: Callable          # (width, height, scale) -> RGB image
    button_alpha: int = 255     # opacity of button faces, so the backdrop can show through


def pick_family(root, families):
    """The first installed family from families, else Tk's default."""
    have = set(tkfont.families(root))
    for family in families:
        if family in have:
            return family
    return tkfont.nametofont("TkDefaultFont").actual()["family"]


# --- image primitives --------------------------------------------------------

def _rgba(c, a=255):
    return tuple(c) if len(c) == 4 else (*c, a)


def vgradient(size, stops):
    """RGBA image with a vertical gradient through (position 0..1, colour) stops."""
    w, h = max(1, size[0]), max(1, size[1])
    stops = [(p, _rgba(c)) for p, c in stops]
    col = Image.new("RGBA", (1, h))
    px = col.load()
    for y in range(h):
        t = y / (h - 1) if h > 1 else 0.0
        for (p0, c0), (p1, c1) in zip(stops, stops[1:]):
            if t <= p1:
                f = 0.0 if p1 == p0 else (t - p0) / (p1 - p0)
                px[0, y] = tuple(round(a + (b - a) * f) for a, b in zip(c0, c1))
                break
        else:
            px[0, y] = stops[-1][1]
    return col.resize((w, h), Image.NEAREST)


def rounded_mask(size, radius):
    """Anti-aliased rounded-rectangle mask; only the corners are supersampled."""
    w, h = size
    r = int(min(radius, w // 2, h // 2))
    mask = Image.new("L", (w, h), 255)
    if r < 1:
        return mask
    ss = 4
    disc = Image.new("L", (2 * r * ss, 2 * r * ss), 0)
    ImageDraw.Draw(disc).ellipse((0, 0, 2 * r * ss - 1, 2 * r * ss - 1), fill=255)
    disc = disc.resize((2 * r, 2 * r), Image.LANCZOS)
    mask.paste(disc.crop((0, 0, r, r)), (0, 0))
    mask.paste(disc.crop((r, 0, 2 * r, r)), (w - r, 0))
    mask.paste(disc.crop((0, r, r, 2 * r)), (0, h - r))
    mask.paste(disc.crop((r, r, 2 * r, 2 * r)), (w - r, h - r))
    return mask


def _inset_mask(size, radius, inset):
    w, h = size
    mask = Image.new("L", size, 0)
    if w > 2 * inset and h > 2 * inset:
        mask.paste(rounded_mask((w - 2 * inset, h - 2 * inset), max(0, radius - inset)), (inset, inset))
    return mask


def _with_alpha(img, mask):
    img = img.copy()
    img.putalpha(ImageChops.multiply(img.getchannel("A"), mask))
    return img


def glass(size, radius, top, bottom, border, border_w=1, gloss=0.5, gloss_alpha=(170, 40)):
    """
    A rounded shape: gradient body, a separate border ring (so a see-through
    body is not tinted by the border), and an optional white shine over the
    top `gloss` fraction with a crisp lower edge.
    """
    w, h = size
    outer = rounded_mask(size, radius)
    inner = _inset_mask(size, radius, border_w)
    out = _with_alpha(vgradient(size, [(0, top), (1, bottom)]), inner)
    ring = ImageChops.subtract(outer, inner)
    out.alpha_composite(_with_alpha(Image.new("RGBA", size, _rgba(border)), ring))
    if gloss > 0 and max(gloss_alpha) > 0:
        shine = Image.new("RGBA", size, (255, 255, 255, 0))
        gh = max(1, int(h * gloss))
        shine.paste(vgradient((w, gh), [(0, (255, 255, 255, gloss_alpha[0])),
                                        (1, (255, 255, 255, gloss_alpha[1]))]), (0, 0))
        out.alpha_composite(_with_alpha(shine, _inset_mask(size, radius, border_w + 1)))
    return out


def button_image(theme, size, palette, state, glow):
    """Button face plus a margin of `glow` pixels, lit with a halo on hover."""
    w, h = size
    top, bottom, border, _text = theme.buttons[palette][state]
    top, bottom = _rgba(top, theme.button_alpha), _rgba(bottom, theme.button_alpha)
    img = Image.new("RGBA", (w + 2 * glow, h + 2 * glow), (*theme.glow, 0))
    if state == "hover" and glow:
        halo = Image.new("L", img.size, 0)
        halo.paste(rounded_mask(size, h * theme.radius), (glow, glow))
        img.putalpha(halo.filter(ImageFilter.GaussianBlur(glow / 1.5)).point(lambda v: v * 0.8))
    face = glass(size, h * theme.radius, top, bottom, border, border_w=max(1, round(glow / 4)),
                 gloss=0.48, gloss_alpha=theme.gloss[state])
    img.alpha_composite(face, (glow, glow))
    return img


def tick_box(theme, size, checked):
    c = theme.check
    img = glass((size, size), size * min(0.25, theme.radius), c["top"], c["bottom"], c["border"],
                border_w=max(1, size // 14), gloss=0.5, gloss_alpha=theme.gloss["normal"])
    if checked:
        ss = 4
        tick = Image.new("RGBA", (size * ss, size * ss), (*c["tick"], 0))
        pts = [(0.24, 0.52), (0.43, 0.72), (0.78, 0.28)]
        ImageDraw.Draw(tick).line([(x * size * ss, y * size * ss) for x, y in pts],
                                  fill=(*c["tick"], 255), width=max(2, int(size * ss * 0.15)), joint="curve")
        img.alpha_composite(tick.resize((size, size), Image.LANCZOS))
    return img


# --- backdrops -----------------------------------------------------------------

def _glow_blobs(img, blobs, scale_div=8):
    """Soft coloured light: blobs of (fx, fy, fradius, colour, strength), blurred at low resolution."""
    W, H = img.size
    tw, th = max(1, W // scale_div), max(1, H // scale_div)
    for fx, fy, fr, colour, strength in blobs:
        m = Image.new("L", (tw, th), 0)
        r = fr * max(tw, th)
        ImageDraw.Draw(m).ellipse((fx * tw - r, fy * th - r, fx * tw + r, fy * th + r), fill=strength)
        m = m.filter(ImageFilter.GaussianBlur(max(1, r * 0.6)))
        img.paste(colour, (0, 0), m.resize((W, H), Image.BILINEAR))
    return img


# Soft tints for the bubbles: aqua, cyan, lime, pink, violet, gold.
BUBBLE_TINTS = [(123, 226, 246), (144, 204, 246), (165, 232, 152), (239, 170, 215),
                (193, 170, 246), (239, 218, 145)]

# Bubble positions as fractions of the window, so they stay put across resizes.
# Mostly small bubbles with a few large ones, each with a body tint and a
# second tint for the iridescent sheen along its lower edge.
_rng = random.Random(544)
BUBBLES = [(_rng.uniform(0.0, 1.0), _rng.uniform(0.0, 0.92), 0.006 + 0.05 * _rng.random() ** 2.2,
            _rng.choice(BUBBLE_TINTS), _rng.choice(BUBBLE_TINTS))
           for _ in range(85)]


def _mix(a, b, t):
    return tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def _draw_bubble(draw, cx, cy, r, tint, sheen):
    rim = _mix(tint, (255, 255, 255), 0.35)
    draw.ellipse((cx - r, cy - r, cx + r, cy + r), fill=(*tint, 26),
                 outline=(*rim, 125), width=max(1, round(r * 0.04)))
    ir = r * 0.8
    draw.arc((cx - ir, cy - ir, cx + ir, cy + ir), 15, 80, fill=(*sheen, 105),
             width=max(1, round(r * 0.06)))
    draw.arc((cx - ir, cy - ir, cx + ir, cy + ir), 190, 230, fill=(*_mix(sheen, tint, 0.5), 60),
             width=max(1, round(r * 0.04)))
    hr = r * 0.32
    hx, hy = cx - r * 0.38, cy - r * 0.42
    draw.ellipse((hx - hr, hy - hr * 0.7, hx + hr, hy + hr * 0.7), fill=(255, 255, 255, 140))


def _hill(sky, bbox, light, dark, shine_drop):
    """Paste a gradient-filled ellipse with a glossy crescent along its top edge."""
    w, h = sky.size
    mask = Image.new("L", sky.size, 0)
    ImageDraw.Draw(mask).ellipse(bbox, fill=255)
    top = max(0.0, min(1.0, bbox[1] / h))
    sky.paste(vgradient(sky.size, [(0, light), (top, light), (1, dark)]).convert("RGB"), (0, 0), mask)
    lower = Image.new("L", sky.size, 0)
    x0, y0, x1, y1 = bbox
    ImageDraw.Draw(lower).ellipse((x0, y0 + shine_drop, x1, y1 + shine_drop), fill=255)
    crescent = ImageChops.subtract(mask, lower).filter(ImageFilter.GaussianBlur(max(1, shine_drop / 4)))
    sky.paste((255, 255, 255), (0, 0), crescent.point(lambda v: v * 0.45))


def aero_backdrop(W, H, scale):
    """Sky with sun rays, glossy hills and soap bubbles."""
    lw, lh = max(1, W // 2), max(1, H // 2)
    # Drawn as RGB: ImageDraw only blends translucent shapes onto RGB images.
    sky = vgradient((lw, lh), [(0, (14, 104, 196)), (0.5, (88, 180, 236)),
                               (0.82, (196, 236, 252)), (1, (232, 248, 255))]).convert("RGB")

    # Sun glow and rays from the top-left, blurred at 1/8 scale.
    tw, th = max(1, W // 8), max(1, H // 8)
    light = Image.new("L", (tw, th), 0)
    d = ImageDraw.Draw(light)
    sx, sy, reach = tw * 0.08, -th * 0.04, 2.5 * max(tw, th)
    for i, deg in enumerate((12, 24, 33, 47, 58, 70)):
        a0, a1 = math.radians(deg - 2.5), math.radians(deg + 2.5)
        d.polygon([(sx, sy), (sx + reach * math.cos(a0), sy + reach * math.sin(a0)),
                   (sx + reach * math.cos(a1), sy + reach * math.sin(a1))], fill=30 if i % 2 else 46)
    light = light.filter(ImageFilter.GaussianBlur(max(1, min(tw, th) * 0.04)))
    # Sun sized from the short side and capped, so it stays a corner glow when fullscreen.
    sun = Image.new("L", (tw, th), 0)
    sr = min(min(tw, th) * 0.18, 40 * scale)
    ImageDraw.Draw(sun).ellipse((sx - sr, sy - sr, sx + sr, sy + sr), fill=190)
    light = ImageChops.lighter(light, sun.filter(ImageFilter.GaussianBlur(max(1, sr * 0.35))))
    sky.paste((255, 255, 255), (0, 0), light.resize((lw, lh), Image.BILINEAR))

    _hill(sky, (int(lw * 0.3), int(lh * 0.84), int(lw * 1.35), int(lh * 1.45)),
          (150, 214, 78), (52, 140, 30), max(2, lh * 0.012))
    _hill(sky, (int(-lw * 0.25), int(lh * 0.79), int(lw * 0.8), int(lh * 1.4)),
          (178, 232, 98), (70, 160, 36), max(2, lh * 0.012))

    # Bubbles at full resolution so their outlines stay crisp.
    bg = sky.resize((W, H), Image.BILINEAR)
    d = ImageDraw.Draw(bg, "RGBA")
    m = min(W, H)
    for fx, fy, fr, tint, sheen in BUBBLES:
        _draw_bubble(d, fx * W, fy * H, max(6, fr * m), tint, sheen)
    return bg


def light_backdrop(W, H, scale):
    """Soft paper-white gradient with faint pastel light."""
    bg = vgradient((W, H), [(0, (247, 249, 252)), (1, (230, 235, 242))]).convert("RGB")
    return _glow_blobs(bg, [(0.15, 0.1, 0.35, (210, 228, 255), 120),
                            (0.9, 0.85, 0.4, (226, 236, 250), 140)])


def dark_backdrop(W, H, scale):
    """Near-black gradient with dim indigo and teal light."""
    bg = vgradient((W, H), [(0, (30, 32, 40)), (1, (14, 15, 19))]).convert("RGB")
    return _glow_blobs(bg, [(0.1, 0.05, 0.4, (64, 72, 170), 70),
                            (0.95, 0.95, 0.45, (20, 110, 120), 55)])


def matrix_backdrop(W, H, scale):
    """Plain black."""
    return Image.new("RGB", (W, H), (0, 0, 0))


# --- themes --------------------------------------------------------------------

def _states(normal, hover, pressed, disabled):
    return {"normal": normal, "hover": hover, "pressed": pressed, "disabled": disabled}


AERO = Theme(
    name="Aero",
    fonts=("Segoe UI", "Frutiger", "Myriad Pro", "Noto Sans", "Open Sans", "Cantarell", "DejaVu Sans"),
    base="#5ab4ec", ink="#0b3a5a", ink_soft="#4a7898", title="#ffffff", title_shadow="#0b3a5a",
    buttons={
        "primary": _states(((236, 249, 255), (118, 198, 240), (38, 118, 178), "#0b3a5a"),
                           ((226, 251, 255), (64, 188, 242), (18, 106, 188), "#0b3a5a"),
                           ((92, 168, 222), (176, 228, 251), (18, 88, 150), "#0b3a5a"),
                           ((238, 242, 245), (196, 208, 217), (152, 170, 184), "#8ea6b8")),
        "accent": _states(((238, 255, 226), (112, 204, 72), (50, 128, 32), "#0b3a5a"),
                          ((228, 255, 212), (78, 198, 40), (36, 120, 20), "#0b3a5a"),
                          ((92, 168, 52), (172, 230, 132), (30, 100, 18), "#0b3a5a"),
                          ((238, 242, 238), (200, 212, 200), (150, 170, 150), "#8ea6b8")),
    },
    button_shine="#ffffff",
    gloss={"normal": (200, 60), "hover": (210, 70), "pressed": (90, 20), "disabled": (150, 40)},
    glow=(120, 220, 255), radius=0.32,
    check={"top": (255, 255, 255), "bottom": (200, 228, 245), "border": (52, 124, 176), "tick": (34, 150, 34)},
    slider={"groove": ((150, 176, 196), (232, 244, 250), (84, 126, 158)),
            "fill": ((130, 226, 255), (24, 136, 220), (18, 96, 168)),
            "knob": ((252, 255, 255), (110, 196, 240), (26, 104, 166))},
    panel={"top": (255, 255, 255, 150), "bottom": (255, 255, 255, 105), "border": (255, 255, 255, 220),
           "gloss": 0.3, "gloss_alpha": (120, 10), "radius": 14},
    frame={"top": (255, 255, 255, 165), "bottom": (232, 246, 255, 115), "border": (255, 255, 255, 235),
           "gloss": 0.12, "gloss_alpha": (140, 30), "radius": 8},
    shadow=((8, 40, 72), 55),
    entry={"background": "white", "foreground": "#0b3a5a", "insertbackground": "#0b3a5a",
           "highlightbackground": "#7fb8dc", "highlightcolor": "#2a8fd8"},
    menu={"background": "#eef8ff", "foreground": "#0b3a5a", "activebackground": "#5ab4ec",
          "activeforeground": "white", "selectcolor": "#0b3a5a"},
    backdrop=aero_backdrop,
    button_alpha=205,
)

LIGHT = Theme(
    name="Light",
    fonts=("Inter", "Segoe UI", "Noto Sans", "Cantarell", "DejaVu Sans"),
    base="#eef1f5", ink="#1f2933", ink_soft="#7b8794", title="#1f2933", title_shadow=None,
    buttons={
        "primary": _states(((255, 255, 255), (243, 245, 248), (204, 210, 218), "#1f2933"),
                           ((240, 246, 255), (228, 239, 255), (92, 142, 222), "#1f2933"),
                           ((216, 230, 252), (224, 236, 254), (70, 120, 205), "#1f2933"),
                           ((246, 247, 249), (240, 242, 245), (222, 226, 231), "#b0b8c1")),
        "accent": _states(((74, 140, 246), (52, 116, 226), (40, 98, 200), "#ffffff"),
                          ((92, 156, 252), (64, 130, 238), (40, 98, 200), "#ffffff"),
                          ((44, 104, 206), (52, 116, 226), (30, 82, 176), "#ffffff"),
                          ((200, 214, 236), (190, 205, 230), (176, 192, 220), "#f2f5fa")),
    },
    button_shine=None,
    gloss={state: (0, 0) for state in ("normal", "hover", "pressed", "disabled")},
    glow=(120, 165, 240), radius=0.22,
    check={"top": (255, 255, 255), "bottom": (246, 248, 250), "border": (160, 170, 182), "tick": (52, 116, 226)},
    slider={"groove": ((222, 227, 233), (232, 236, 241), (200, 207, 216)),
            "fill": ((92, 156, 252), (52, 116, 226), (40, 98, 200)),
            "knob": ((255, 255, 255), (244, 246, 249), (160, 170, 182))},
    panel={"top": (255, 255, 255, 240), "bottom": (253, 254, 255, 235), "border": (214, 220, 228, 255),
           "gloss": 0, "gloss_alpha": (0, 0), "radius": 12},
    frame={"top": (255, 255, 255, 250), "bottom": (250, 251, 253, 250), "border": (214, 220, 228, 255),
           "gloss": 0, "gloss_alpha": (0, 0), "radius": 8},
    shadow=((60, 72, 92), 45),
    entry={"background": "white", "foreground": "#1f2933", "insertbackground": "#1f2933",
           "highlightbackground": "#ccd2da", "highlightcolor": "#3474e2"},
    menu={"background": "white", "foreground": "#1f2933", "activebackground": "#3474e2",
          "activeforeground": "white", "selectcolor": "#3474e2"},
    backdrop=light_backdrop,
)

DARK = Theme(
    name="Dark",
    fonts=("Inter", "Segoe UI", "Noto Sans", "Cantarell", "DejaVu Sans"),
    base="#1a1c22", ink="#e4e7ec", ink_soft="#8a93a0", title="#e4e7ec", title_shadow="#000000",
    buttons={
        "primary": _states(((60, 64, 74), (50, 54, 63), (74, 79, 91), "#e4e7ec"),
                           ((68, 74, 88), (56, 62, 75), (98, 156, 255), "#ffffff"),
                           ((40, 44, 52), (46, 50, 59), (80, 132, 230), "#e4e7ec"),
                           ((44, 46, 52), (40, 42, 48), (54, 57, 64), "#5c6370")),
        "accent": _states(((76, 140, 255), (54, 112, 232), (44, 96, 210), "#ffffff"),
                          ((96, 156, 255), (66, 126, 244), (120, 176, 255), "#ffffff"),
                          ((46, 98, 210), (54, 112, 232), (36, 84, 190), "#ffffff"),
                          ((50, 60, 84), (44, 52, 74), (60, 70, 96), "#7d8698")),
    },
    button_shine=None,
    gloss={"normal": (22, 0), "hover": (28, 0), "pressed": (0, 0), "disabled": (0, 0)},
    glow=(80, 150, 255), radius=0.22,
    check={"top": (40, 43, 50), "bottom": (34, 37, 43), "border": (96, 102, 116), "tick": (98, 166, 255)},
    slider={"groove": ((24, 26, 31), (34, 37, 43), (60, 64, 74)),
            "fill": ((96, 156, 255), (54, 112, 232), (44, 96, 210)),
            "knob": ((228, 231, 236), (190, 196, 206), (120, 126, 138))},
    panel={"top": (42, 45, 53, 238), "bottom": (36, 39, 46, 238), "border": (66, 71, 82, 255),
           "gloss": 0.3, "gloss_alpha": (10, 0), "radius": 12},
    frame={"top": (36, 39, 46, 245), "bottom": (30, 33, 39, 245), "border": (70, 75, 87, 255),
           "gloss": 0, "gloss_alpha": (0, 0), "radius": 8},
    shadow=((0, 0, 0), 130),
    entry={"background": "#1c1e23", "foreground": "#e4e7ec", "insertbackground": "#e4e7ec",
           "highlightbackground": "#464b57", "highlightcolor": "#4c8cff"},
    menu={"background": "#2a2d35", "foreground": "#e4e7ec", "activebackground": "#3670e8",
          "activeforeground": "white", "selectcolor": "#62a6ff"},
    backdrop=dark_backdrop,
)

MATRIX_GREEN = "#00ff5a"
MATRIX = Theme(
    name="Matrix",
    fonts=("DejaVu Sans Mono", "Consolas", "Liberation Mono", "Noto Sans Mono", "Courier New"),
    base="#000000", ink=MATRIX_GREEN, ink_soft="#00983a", title=MATRIX_GREEN, title_shadow="#003310",
    buttons={
        "primary": _states(((0, 26, 8), (0, 14, 4), (0, 170, 56), MATRIX_GREEN),
                           ((0, 56, 16), (0, 32, 9), (120, 255, 150), "#b4ffc8"),
                           ((0, 96, 28), (0, 60, 18), (0, 255, 90), "#ffffff"),
                           ((0, 12, 4), (0, 8, 2), (0, 60, 20), "#00591f")),
        "accent": _states(((0, 60, 18), (0, 34, 10), (0, 230, 80), "#b4ffc8"),
                          ((0, 90, 26), (0, 52, 15), (160, 255, 180), "#ffffff"),
                          ((0, 130, 40), (0, 80, 24), (0, 255, 90), "#ffffff"),
                          ((0, 12, 4), (0, 8, 2), (0, 60, 20), "#00591f")),
    },
    button_shine=None,
    gloss={state: (0, 0) for state in ("normal", "hover", "pressed", "disabled")},
    glow=(0, 255, 90), radius=0.1,
    check={"top": (0, 10, 3), "bottom": (0, 6, 2), "border": (0, 190, 64), "tick": (0, 255, 90)},
    slider={"groove": ((0, 8, 2), (0, 16, 5), (0, 120, 40)),
            "fill": ((0, 255, 90), (0, 170, 56), (0, 255, 90)),
            "knob": ((0, 40, 12), (0, 20, 6), (0, 255, 90))},
    panel={"top": (0, 10, 3, 242), "bottom": (0, 6, 2, 242), "border": (0, 200, 70, 220),
           "gloss": 0, "gloss_alpha": (0, 0), "radius": 4},
    frame={"top": (0, 8, 2, 240), "bottom": (0, 4, 1, 240), "border": (0, 230, 80, 255),
           "gloss": 0, "gloss_alpha": (0, 0), "radius": 3},
    shadow=((0, 255, 90), 55),          # a green glow rather than a shadow
    entry={"background": "#000000", "foreground": MATRIX_GREEN, "insertbackground": MATRIX_GREEN,
           "highlightbackground": "#007a2b", "highlightcolor": MATRIX_GREEN},
    menu={"background": "#000000", "foreground": MATRIX_GREEN, "activebackground": "#00591f",
          "activeforeground": "#ffffff", "selectcolor": MATRIX_GREEN},
    backdrop=matrix_backdrop,
)

THEMES = {t.name: t for t in (AERO, LIGHT, DARK, MATRIX)}
DEFAULT_THEME = DARK.name


def render_background(theme, size, panels, frames, scale):
    """The theme's backdrop with drop shadows, glass panels and image frames baked in."""
    W, H = size
    bg = theme.backdrop(W, H, scale).convert("RGBA")

    # Soft drop shadows under every panel and frame, blurred at 1/4 scale.
    q = 4
    shadow = Image.new("L", (max(1, W // q), max(1, H // q)), 0)
    sd = ImageDraw.Draw(shadow)
    drop = 3 * scale / q
    colour, strength = theme.shadow
    for x0, y0, x1, y1 in panels + frames:
        sd.rounded_rectangle((x0 / q, y0 / q + drop, x1 / q, y1 / q + drop),
                             theme.panel["radius"] * scale / q, fill=strength)
    shadow = shadow.filter(ImageFilter.GaussianBlur(max(1, 2.5 * scale))).resize((W, H), Image.BILINEAR)
    bg.paste(colour, (0, 0), shadow)

    rim = max(1, round(scale))
    for rects, style in ((panels, theme.panel), (frames, theme.frame)):
        for x0, y0, x1, y1 in rects:
            bg.alpha_composite(glass((x1 - x0, y1 - y0), style["radius"] * scale, style["top"], style["bottom"],
                                     style["border"], border_w=rim, gloss=style["gloss"],
                                     gloss_alpha=style["gloss_alpha"]), (x0, y0))
    return ImageTk.PhotoImage(bg.convert("RGB"))


# --- canvas widgets --------------------------------------------------------------
# Widgets that follow a Tk variable register their traces through `trace`,
# a function (variable, callback) supplied by the app, so the app can remove
# them all when it rebuilds the interface for another theme.

class GlowText:
    """Canvas text with an optional offset shadow, readable over a busy backdrop."""

    def __init__(self, canvas, theme, text, font, anchor="nw", offset=1):
        self.canvas, self.offset = canvas, offset
        self.shadow = canvas.create_text(0, 0, text=text, font=font, fill=theme.title_shadow or "",
                                         anchor=anchor, state="normal" if theme.title_shadow else "hidden")
        self.text = canvas.create_text(0, 0, text=text, font=font, fill=theme.title, anchor=anchor)

    def place(self, x, y):
        self.canvas.coords(self.shadow, x + self.offset, y + self.offset)
        self.canvas.coords(self.text, x, y)


class CanvasButton:
    """A push button made of canvas items."""

    def __init__(self, canvas, theme, text, command, font, size, palette="primary", scale=1.0):
        self.canvas, self.theme, self.command, self.size = canvas, theme, command, size
        self.palette = palette
        self.enabled = True
        self.hover = self.pressed = False
        self.glow = max(2, round(4 * scale))
        self.tag = f"button{id(self)}"
        self.images = {state: ImageTk.PhotoImage(button_image(theme, size, palette, state, self.glow))
                       for state in theme.buttons[palette]}
        self.img = canvas.create_image(0, 0, anchor="nw", tags=self.tag)
        self.shine = canvas.create_text(0, 0, text=text, font=font, fill=theme.button_shine or "",
                                        state="normal" if theme.button_shine else "hidden", tags=self.tag)
        self.label = canvas.create_text(0, 0, text=text, font=font, tags=self.tag)
        canvas.tag_bind(self.tag, "<Enter>", self.on_enter)
        canvas.tag_bind(self.tag, "<Leave>", self.on_leave)
        canvas.tag_bind(self.tag, "<ButtonPress-1>", self.on_press)
        canvas.tag_bind(self.tag, "<ButtonRelease-1>", self.on_release)
        self.redraw()

    def place(self, x, y):
        w, h = self.size
        self.x, self.y = x, y
        self.canvas.coords(self.img, x - self.glow, y - self.glow)
        self.canvas.coords(self.shine, x + w / 2, y + h / 2 + 1)
        self.canvas.coords(self.label, x + w / 2, y + h / 2)

    def set_label(self, text):
        self.canvas.itemconfigure(self.shine, text=text)
        self.canvas.itemconfigure(self.label, text=text)

    def set_enabled(self, enabled):
        self.enabled = enabled
        self.pressed = False
        self.redraw()

    def invoke(self):
        if self.enabled:
            self.command()

    def redraw(self):
        if not self.enabled:
            state = "disabled"
        elif self.pressed:
            state = "pressed"
        elif self.hover:
            state = "hover"
        else:
            state = "normal"
        self.canvas.itemconfigure(self.img, image=self.images[state])
        self.canvas.itemconfigure(self.label, fill=self.theme.buttons[self.palette][state][3])

    def _set_cursor(self, cursor):
        if self.canvas.cget("cursor") != "watch":
            self.canvas.configure(cursor=cursor)

    def on_enter(self, _event):
        self.hover = True
        if self.enabled:
            self._set_cursor("hand2")
        self.redraw()

    def on_leave(self, _event):
        self.hover = False
        self._set_cursor("")
        self.redraw()

    def on_press(self, _event):
        if self.enabled:
            self.pressed = True
            self.redraw()

    def on_release(self, event):
        was_pressed, self.pressed = self.pressed, False
        # The canvas keeps sending events to the pressed item, so check the
        # pointer is still over the button before firing.
        over = any(self.tag in self.canvas.gettags(i)
                   for i in self.canvas.find_overlapping(event.x, event.y, event.x, event.y))
        self.hover = over
        self.redraw()
        if was_pressed and over and self.enabled:
            self.command()


class CanvasCheck:
    """A checkbox bound to a BooleanVar; the label is clickable too."""

    def __init__(self, canvas, theme, text, variable, font, box, trace):
        self.canvas, self.variable, self.box = canvas, variable, box
        self.tag = f"check{id(self)}"
        self.images = {state: ImageTk.PhotoImage(tick_box(theme, box, state)) for state in (False, True)}
        self.img = canvas.create_image(0, 0, anchor="nw", tags=self.tag)
        self.label = canvas.create_text(0, 0, text=text, font=font, fill=theme.ink, anchor="w", tags=self.tag)
        canvas.tag_bind(self.tag, "<ButtonPress-1>", lambda e: variable.set(not variable.get()))
        canvas.tag_bind(self.tag, "<Enter>", lambda e: canvas.configure(cursor="hand2"))
        canvas.tag_bind(self.tag, "<Leave>", lambda e: canvas.configure(cursor=""))
        trace(variable, self.redraw)
        self.redraw()

    def place(self, x, y):
        self.canvas.coords(self.img, x, y)
        self.canvas.coords(self.label, x + self.box * 1.4, y + self.box / 2)

    def redraw(self):
        self.canvas.itemconfigure(self.img, image=self.images[bool(self.variable.get())])


class CanvasSlider:
    """A groove with a coloured fill and a round knob, bound to an IntVar."""

    def __init__(self, canvas, theme, variable, from_, to, width, knob, trace):
        self.canvas, self.variable = canvas, variable
        self.from_, self.to, self.width, self.knob = from_, to, width, knob
        self.track_h = max(4, knob // 3)
        self.tag = f"slider{id(self)}"
        self.x = self.cy = 0
        th = self.track_h
        s = theme.slider
        self.groove = ImageTk.PhotoImage(glass((width, th), th / 2, *s["groove"], gloss=0))
        self.fill_src = glass((width, th), th / 2, *s["fill"], gloss=0.5, gloss_alpha=theme.gloss["normal"])
        self.fill_photo = None
        self.knob_photo = ImageTk.PhotoImage(glass((knob, knob), knob / 2, *s["knob"], gloss=0.5,
                                                   gloss_alpha=theme.gloss["hover"]))
        self.track_item = canvas.create_image(0, 0, anchor="w", image=self.groove, tags=self.tag)
        self.fill_item = canvas.create_image(0, 0, anchor="w", tags=self.tag)
        self.knob_item = canvas.create_image(0, 0, anchor="center", image=self.knob_photo, tags=self.tag)
        canvas.tag_bind(self.tag, "<ButtonPress-1>", self.on_drag)
        canvas.tag_bind(self.tag, "<B1-Motion>", self.on_drag)
        canvas.tag_bind(self.tag, "<Enter>", lambda e: canvas.configure(cursor="hand2"))
        canvas.tag_bind(self.tag, "<Leave>", lambda e: canvas.configure(cursor=""))
        trace(variable, self.redraw)

    def place(self, x, cy):
        self.x, self.cy = x, cy
        self.canvas.coords(self.track_item, x, cy)
        self.canvas.coords(self.fill_item, x, cy)
        self.redraw()

    def on_drag(self, event):
        span = self.width - self.knob
        frac = min(1.0, max(0.0, (event.x - self.x - self.knob / 2) / span)) if span > 0 else 0.0
        self.variable.set(round(self.from_ + frac * (self.to - self.from_)))

    def redraw(self):
        frac = (self.variable.get() - self.from_) / (self.to - self.from_)
        kx = self.x + self.knob / 2 + frac * (self.width - self.knob)
        self.canvas.coords(self.knob_item, kx, self.cy)
        fill_w = int(kx - self.x)
        if fill_w > 0:
            self.fill_photo = ImageTk.PhotoImage(self.fill_src.crop((0, 0, fill_w, self.track_h)))
            self.canvas.itemconfigure(self.fill_item, image=self.fill_photo)
        else:
            self.canvas.itemconfigure(self.fill_item, image="")

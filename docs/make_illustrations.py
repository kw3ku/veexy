"""Draws the five how-to illustrations as simple SVG files. Usage: make_guide.py <output dir>"""
import sys, os

OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)

W, H = 720, 320
INK, MUTED, LINE, PAPER, CARD = "#1F2430", "#7A8394", "#D5D9E0", "#F4F6FA", "#FFFFFF"
BLUE, RED, GREEN, AMBER = "#3B6BF5", "#E5534B", "#3FA45B", "#E9A23B"
FONT = "-apple-system, 'Segoe UI', Helvetica, Arial, sans-serif"


def svg(body):
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" font-family="{FONT}">
<rect width="{W}" height="{H}" rx="16" fill="{PAPER}"/>
{body}
</svg>
'''


def text(x, y, s, size=15, fill=INK, weight="400", anchor="start"):
    return f'<text x="{x}" y="{y}" font-size="{size}" fill="{fill}" font-weight="{weight}" text-anchor="{anchor}">{s}</text>'


def card(x, y, w, h, r=12, fill=CARD, stroke=LINE, dash=""):
    d = f' stroke-dasharray="{dash}"' if dash else ""
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{fill}" stroke="{stroke}" stroke-width="1.5"{d}/>'


def tile(x, y, w, h, color, play=True, r=8):
    """A video thumbnail: a coloured rounded rectangle with a play triangle."""
    out = f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{color}"/>'
    if play:
        cx, cy, s = x + w / 2, y + h / 2, min(w, h) * 0.22
        out += f'<path d="M{cx - s * 0.7} {cy - s} L{cx + s} {cy} L{cx - s * 0.7} {cy + s} z" fill="#FFFFFF" fill-opacity="0.92"/>'
    return out


def arrow(x1, y1, x2, y2, curve=0):
    import math
    if curve:
        mx, my = (x1 + x2) / 2 + curve, (y1 + y2) / 2
        fx, fy = mx, my
    else:
        fx, fy = x1, y1
    ang = math.atan2(y2 - fy, x2 - fx)
    # stop the line a little short so the head stays sharp
    ex, ey = x2 - 8 * math.cos(ang), y2 - 8 * math.sin(ang)
    d = f"M{x1} {y1} Q{mx} {my} {ex:.1f} {ey:.1f}" if curve else f"M{x1} {y1} L{ex:.1f} {ey:.1f}"
    pts = []
    for da, r in [(0, 0), (2.6, 13), (-2.6, 13)]:
        pts.append(f"{x2 + r * math.cos(ang + da):.1f},{y2 + r * math.sin(ang + da):.1f}")
    return (f'<path d="{d}" fill="none" stroke="{BLUE}" stroke-width="3" stroke-linecap="round"/>'
            f'<polygon points="{" ".join(pts)}" fill="{BLUE}"/>')


def button(x, y, w, h, label, primary=False):
    fill, ink, stroke = (BLUE, "#FFFFFF", BLUE) if primary else (CARD, INK, LINE)
    return (f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{h / 2}" fill="{fill}" stroke="{stroke}" stroke-width="1.5"/>'
            + text(x + w / 2, y + h / 2 + 5, label, 14, ink, "600", "middle"))


def scissors(x, y, color=INK):
    return (f'<g stroke="{color}" stroke-width="2" fill="none" stroke-linecap="round">'
            f'<circle cx="{x}" cy="{y + 9}" r="4"/><circle cx="{x + 12}" cy="{y + 9}" r="4"/>'
            f'<path d="M{x + 2.5} {y + 5.5} L{x + 11} {y - 8} M{x + 9.5} {y + 5.5} L{x + 1} {y - 8}"/></g>')


def note(x, y, color=BLUE):
    return (f'<g fill="{color}"><ellipse cx="{x}" cy="{y + 22}" rx="8" ry="6"/>'
            f'<rect x="{x + 6}" y="{y - 10}" width="3" height="32"/>'
            f'<path d="M{x + 6} {y - 10} q16 2 18 18 q-6 -8 -18 -8 z"/></g>')


def write(name, body):
    open(os.path.join(OUT, name), "w").write(svg(body))


# 1. Add your videos ----------------------------------------------------------
b = ""
for i, c in enumerate([RED, GREEN, BLUE]):
    b += tile(60, 62 + i * 70, 104, 58, c)
b += text(112, 292, "your video files", 13, MUTED, "400", "middle")
b += arrow(190, 160, 300, 160)
b += card(330, 40, 330, 240)
b += text(352, 74, "Clips", 17, INK, "700")
b += button(520, 54, 122, 30, "+ Add videos…")
b += card(352, 100, 286, 158, 10, "#FAFBFD", BLUE, "7 6")
b += text(495, 172, "Drop videos here", 16, BLUE, "600", "middle")
b += text(495, 196, "or click Add videos…", 13, MUTED, "400", "middle")
write("step-1-add.svg", b)

# 2. Order and trim -----------------------------------------------------------
b = card(100, 40, 300, 240)
b += text(122, 74, "Clips", 17, INK, "700")
for i, c in enumerate([RED, GREEN, BLUE]):
    y = 96 + i * 58
    b += f'<rect x="116" y="{y}" width="268" height="48" rx="8" fill="{"#EEF2FE" if i == 1 else "#FAFBFD"}"/>'
    b += text(132, y + 30, str(i + 1), 14, MUTED, "600", "middle")
    b += tile(148, y + 7, 56, 34, c, True, 5)
    b += f'<rect x="216" y="{y + 14}" width="{[86, 64, 78][i]}" height="8" rx="4" fill="{LINE}"/>'
    b += f'<rect x="216" y="{y + 28}" width="46" height="6" rx="3" fill="#E6E9EF"/>'
    b += scissors(346, y + 20, BLUE if i == 1 else MUTED)
b += arrow(84, 206, 84, 122, -36)
b += text(50, 236, "drag to", 13, BLUE, "600", "middle")
b += text(50, 253, "reorder", 13, BLUE, "600", "middle")
# trim panel
b += arrow(372, 178, 440, 160)
b += card(452, 60, 236, 200)
b += text(472, 92, "Trim", 17, INK, "700")
b += f'<rect x="472" y="118" width="196" height="46" rx="8" fill="#E6E9EF"/>'
b += f'<rect x="518" y="118" width="104" height="46" rx="4" fill="{GREEN}"/>'
for x, lab in [(518, "Start"), (622, "End")]:
    b += f'<rect x="{x - 3}" y="110" width="6" height="62" rx="3" fill="{INK}"/>'
    b += text(x, 192, lab, 13, INK, "600", "middle")
b += text(570, 228, "keep only this part", 13, MUTED, "400", "middle")
write("step-2-order-trim.svg", b)

# 3. Transition, shape, music -------------------------------------------------
b = ""
titles = ["Transition", "Shape", "Music"]
for i, t in enumerate(titles):
    x = 40 + i * 220
    b += card(x, 50, 200, 220)
    b += text(x + 100, 86, t, 17, INK, "700", "middle")
# transition: two tiles blending
x = 40
b += tile(x + 30, 118, 86, 62, RED, False)
b += f'<rect x="{x + 84}" y="118" width="86" height="62" rx="8" fill="{GREEN}" fill-opacity="0.82"/>'
b += text(x + 100, 212, "cut, crossfade,", 13, MUTED, "400", "middle")
b += text(x + 100, 230, "fade or slide", 13, MUTED, "400", "middle")
# shape: wide, tall, square outlines
x = 260
for dx, w, h in [(22, 70, 40), (104, 34, 60), (150, 40, 40)]:
    b += f'<rect x="{x + dx}" y="{150 - h / 2}" width="{w}" height="{h}" rx="5" fill="#EEF2FE" stroke="{BLUE}" stroke-width="2"/>'
b += text(x + 100, 212, "wide, tall or square;", 13, MUTED, "400", "middle")
b += text(x + 100, 230, "fit or fill", 13, MUTED, "400", "middle")
# music: note and volume slider
x = 480
b += note(x + 46, 132)
b += f'<rect x="{x + 84}" y="146" width="90" height="6" rx="3" fill="{LINE}"/>'
b += f'<rect x="{x + 84}" y="146" width="58" height="6" rx="3" fill="{BLUE}"/>'
b += f'<circle cx="{x + 142}" cy="149" r="9" fill="{CARD}" stroke="{BLUE}" stroke-width="2"/>'
b += text(x + 100, 212, "one song under", 13, MUTED, "400", "middle")
b += text(x + 100, 230, "the whole video", 13, MUTED, "400", "middle")
write("step-3-style.svg", b)

# 4. Preview ------------------------------------------------------------------
b = card(120, 30, 480, 262)
b += f'<rect x="140" y="48" width="440" height="150" rx="10" fill="#14161C"/>'
b += f'<circle cx="360" cy="123" r="30" fill="#FFFFFF" fill-opacity="0.16"/>'
b += f'<path d="M350 106 L380 123 L350 140 z" fill="#FFFFFF"/>'
x = 140
for c, w in [(RED, 150), (GREEN, 120), (BLUE, 170)]:
    b += tile(x, 214, w - 4, 40, c, False, 6)
    x += w
b += f'<rect x="326" y="206" width="4" height="56" rx="2" fill="{INK}"/>'
b += text(360, 281, "press Space to play  ·  click the strip to jump", 13, MUTED, "400", "middle")
write("step-4-preview.svg", b)

# 5. Join ---------------------------------------------------------------------
b = ""
for i, c in enumerate([RED, GREEN, BLUE]):
    b += tile(50 + i * 62, 124, 54, 40, c, False, 6)
b += text(139, 192, "your clips", 13, MUTED, "400", "middle")
b += arrow(250, 144, 292, 144)
b += button(306, 124, 132, 40, "Join videos", True)
b += arrow(452, 144, 494, 144)
b += card(506, 92, 174, 104)
x = 520
for c, w in [(RED, 50), (GREEN, 44), (BLUE, 52)]:
    b += f'<rect x="{x}" y="108" width="{w}" height="46" fill="{c}"/>'
    x += w
b += f'<rect x="520" y="108" width="146" height="46" rx="6" fill="none" stroke="{CARD}" stroke-width="3"/>'
b += text(593, 180, "joined.mp4", 14, INK, "600", "middle")
b += text(593, 222, "one video, ready to post", 13, MUTED, "400", "middle")
write("step-5-join.svg", b)
print("wrote", sorted(os.listdir(OUT)))

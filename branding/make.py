# Draws Handy's icon, its dark and tinted variants, the wordmark and the GitHub social
# preview from one glyph: a terminal prompt in a speech bubble.
#   python3 -m venv /tmp/v && /tmp/v/bin/pip install cairosvg && /tmp/v/bin/python branding/make.py
import os
import cairosvg

TOP, BOT, CREAM = "#3B4A63", "#5E7E85", "#F4EFE6"  # the app's slate gradient and cream
HERE = os.path.dirname(os.path.abspath(__file__))
ICONSET = os.path.join(HERE, "..", "Handy", "Assets.xcassets", "AppIcon.appiconset")

BUBBLE = ("M322 200 H702 A110 110 0 0 1 812 310 V510 A110 110 0 0 1 702 620 H452 L334 720 "
          "Q322 734 322 704 V620 A110 110 0 0 1 212 510 V310 A110 110 0 0 1 322 200 Z")
GRAD = (f'<linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{TOP}"/>'
        f'<stop offset="1" stop-color="{BOT}"/></linearGradient>')


def glyph(bubble, caret, under, dy=50):
    return (f'<g transform="translate(0 {dy})"><path fill="{bubble}" d="{BUBBLE}"/>'
            f'<path d="M360 322 l116 88 l-116 88" stroke="{caret}" stroke-width="58" fill="none" '
            f'stroke-linecap="round" stroke-linejoin="round"/>'
            f'<rect x="536" y="470" width="148" height="56" rx="28" fill="{under}"/></g>')


def svg(body, w=1024, h=1024):
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}"><defs>{GRAD}</defs>{body}</svg>'


def png(s, path, w=1024, h=1024):
    cairosvg.svg2png(bytestring=s.encode(), write_to=path, output_width=w, output_height=h)


icon = svg(f'<rect width="1024" height="1024" fill="url(#g)"/>{glyph(CREAM, TOP, BOT)}')
# Dark: iOS draws its own dark backdrop behind a transparent icon
dark = svg(glyph(CREAM, TOP, BOT))
# Tinted: iOS tints a grayscale icon
tinted = svg(f'<rect width="1024" height="1024" fill="#000"/>{glyph("#FFF", "#000", "#666")}')
mark = svg(glyph(CREAM, TOP, BOT, dy=-150), 1024, 624).replace('viewBox="0 0 1024 624"', 'viewBox="200 190 624 624"')

open(os.path.join(HERE, "icon.svg"), "w").write(icon)
open(os.path.join(HERE, "mark.svg"), "w").write(svg(glyph(TOP, CREAM, BOT, dy=0)).replace('viewBox="0 0 1024 1024"', 'viewBox="200 190 624 600"'))
png(icon, os.path.join(ICONSET, "icon.png"))
png(dark, os.path.join(ICONSET, "icon-dark.png"))
png(tinted, os.path.join(ICONSET, "icon-tinted.png"))
png(icon, os.path.join(HERE, "icon.png"), 512, 512)

# Wordmark and social preview: the icon beside "handy" in a monospace face
FONT = "font-family='JetBrains Mono, SF Mono, Menlo, DejaVu Sans Mono, monospace' font-weight='700'"
icon_small = (f'<g transform="translate(%d %d) scale(%f)"><rect width="1024" height="1024" rx="230" fill="url(#g)"/>'
              f'{glyph(CREAM, TOP, BOT)}</g>')
for name, ink in (("wordmark.svg", TOP), ("wordmark-dark.svg", CREAM)):
    open(os.path.join(HERE, name), "w").write(svg(
        icon_small % (0, 0, 0.25) + f"<text x='300' y='190' font-size='200' {FONT} fill='{ink}'>handy</text>",
        1000, 256))
social = svg(f'<rect width="1280" height="640" fill="{CREAM}"/>' + icon_small % (150, 170, 0.29) +
             f"<text x='480' y='330' font-size='150' {FONT} fill='{TOP}'>handy</text>"
             f"<text x='486' y='405' font-size='36' font-family='DejaVu Sans, sans-serif' fill='{BOT}'>"
             "Your coding agents, in your pocket</text>", 1280, 640)
open(os.path.join(HERE, "social.svg"), "w").write(social)
png(social, os.path.join(HERE, "social.png"), 1280, 640)

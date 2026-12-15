"""Frame the reviewed simulator captures. See store/README.md before changing device sizes."""
from pathlib import Path
import sys

from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps, ImageStat

raw, font_path, output = map(Path, sys.argv[1:])
icon = Image.open(Path(__file__).resolve().parents[2] / 'branding/icon.png').convert('RGB')


def font(size, weight=620):
    face = ImageFont.truetype(font_path, size)
    face.set_variation_by_axes([32, weight])  # Inter optical size and weight
    return face


def rounded(size, radius):
    mask = Image.new('L', (size[0] * 2, size[1] * 2))
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, mask.width - 1, mask.height - 1), radius * 2, fill=255)
    return mask.resize(size, Image.Resampling.LANCZOS)


def place(canvas, source, y, width, radius):
    x = (canvas.width - width) // 2
    image = source.resize((width, round(source.height * width / source.width)), Image.Resampling.LANCZOS)
    if y + image.height > canvas.height:
        raise ValueError('Capture would be clipped')
    mask = rounded(image.size, radius)
    shadow = Image.new('L', canvas.size)
    shadow.paste(mask, (x, y + 23))
    shadow = shadow.filter(ImageFilter.GaussianBlur(36)).point(lambda v: v * .18)
    canvas.paste('#17253B', (0, 0, *canvas.size), shadow)
    canvas.paste(image, (x, y), mask)


def slide(device, index, name, label, title, dark=False):
    pad = device == 'ipad'
    w, h = (2064, 2752) if pad else (1320, 2868)
    ink, accent = ('#FCF8F1', '#C2D8DA') if dark else ('#293951', '#486970')
    colors = ('#303F57', '#537477') if dark else ('#F7F3EE', '#D5E2E2')
    canvas = ImageOps.colorize(Image.linear_gradient('L').resize((w, h)), *colors)
    draw = ImageDraw.Draw(canvas)

    def capture(screen):
        with Image.open(raw / f'captures-{device}' / f'{screen}.png') as image:
            if image.size != (w, h):
                raise ValueError(f'Check the crops for {device}: {image.size}')
            return image.convert('RGB')

    if index == 1:
        size = 104 if pad else 96
        face = font(65 if pad else 59)
        x = round((w - draw.textlength('Handy', font=face) - size - 24) / 2)
        canvas.paste(icon.resize((size, size), Image.Resampling.LANCZOS), (x, 86), rounded((size, size), size * .23))
        draw.text((x + size + 24, 86 + size / 2), 'Handy', font=face, anchor='lm', fill=ink)
    else:
        draw.text((w / 2, 129), label, font=font(51 if pad else 46, 535), fill=accent, anchor='mm')
    lines = [title.replace('\n', ' ')] if pad else title.splitlines()
    size = 119 if pad else 113
    face = font(size)
    while max(draw.textlength(line, font=face) for line in lines) > w * .9:
        size -= 1
        face = font(size)
    mid = 291 if pad else (330 if index == 1 else 309)
    for i, line in enumerate(lines):
        draw.text((w / 2, mid + (i - (len(lines) - 1) / 2) * size * 1.03), line, font=face, fill=ink, anchor='mm')

    if name == 'island':
        # Crops from SpringBoard and the corresponding request in the session list.
        for caption, shot, box, y, width, radius in [
            ('Compact', 'compact', (374, 43, 921, 151), 830, 835, 83),
            ('Press and hold', 'expanded', (43, 43, 1277, 314), 1470, 1190, 131),
            ('In Handy', 'list', (60, 1857, 1260, 2075), 2220, 1180, 80),
        ]:
            draw.text((w / 2, y - 105), caption, font=font(50, 520), fill=accent, anchor='mm')
            detail = capture(shot).crop(box)
            if shot != 'list' and ImageStat.Stat(detail.convert('L')).mean[0] > 65:
                raise ValueError(f'Check the {shot} Island capture before publishing')
            place(canvas, detail, y, width, radius)
    elif name == 'lock':
        # End before unrelated system notifications on the simulator.
        box = (186, 110, 1878, 2411) if pad else (0, 0, 1320, 2210)
        lock = capture(name)
        card = (610, 2110, 1475, 2390) if pad else (135, 1760, 1220, 2177)
        if ImageStat.Stat(lock.crop(card).convert('L')).mean[0] > 70:
            raise ValueError(f'Check for a missing {device} Live Activity')
        place(canvas, lock.crop(box), 445 if pad else 585, 1620 if pad else 1200, 65 if pad else 95)
    else:
        place(canvas, capture(name), 436 if pad else 500, 1664 if pad else 1048, 56 if pad else 110)
    folder = output / ('APP_IPAD_PRO_3GEN_129' if pad else 'APP_IPHONE_67')
    folder.mkdir(parents=True, exist_ok=True)
    canvas.save(folder / f'{index:02}-{name}.jpg', quality=96, subsampling=0, optimize=True)


for device in ('iphone', 'ipad'):
    slides = [
        ('split' if device == 'ipad' else 'list', '', 'Your coding agents,\nat a glance.'),
        ('lock', 'Live Activities', 'Follow progress\non your Lock Screen.', True),
        ('chat', 'Live chat', 'Pick up where\nyou left off.'),
        ('asks', 'Quick replies', 'Answer with\na tap.', True),
        ('new', 'New sessions', 'Start in\nany repo.'),
        ('usage', 'Usage', 'Know when\nlimits reset.'),
        ('machineinfo', 'Machine details', 'Check the load\non each machine.', True),
    ]
    if device == 'iphone':
        slides.insert(3, ('island', 'Dynamic Island', 'See what\nneeds you.'))
    for n, args in enumerate(slides, 1):
        slide(device, n, *args)

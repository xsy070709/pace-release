"""Generate native icons from the team-approved repository PACE-icon.png.

Requires Python 3 and Pillow. Preserves the original artwork, with a padded
adaptive canvas so Android launcher masks cannot crop the clock mark.
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
RES = ROOT / "native/android/app/src/main/res"
SOURCE = ROOT / "PACE-icon.png"
SIZES = (16, 20, 24, 32, 40, 48, 64, 128, 256)
DENSITIES = (("mdpi", 48), ("hdpi", 72), ("xhdpi", 96),
             ("xxhdpi", 144), ("xxxhdpi", 192))
LANCZOS = Image.Resampling.LANCZOS


def adaptive(art: Image.Image, size: int = 432) -> Image.Image:
    # Scale the whole original to 80% before extending its gradient to the
    # outer Android adaptive layer. The artwork mark stays in the 66dp safe zone.
    inner = round(size * .8)
    margin = (size - inner) // 2
    center = art.resize((inner, inner), LANCZOS)
    canvas = Image.new("RGB", (size, size))
    canvas.paste(center, (margin, margin))
    for left, right, edge in ((0, margin, 0), (margin + inner, size, inner - 1)):
        canvas.paste(center.crop((edge, 0, edge + 1, inner)).resize(
            (right - left, inner)), (left, margin))
    for top, bottom, edge in ((0, margin, margin),
                              (margin + inner, size, margin + inner - 1)):
        canvas.paste(canvas.crop((0, edge, size, edge + 1)).resize(
            (size, bottom - top)), (0, top))
    return canvas


def monochrome(canvas: Image.Image) -> Image.Image:
    # The source's white and mint logo both have a high green channel;
    # the deep-blue background does not. Preserve antialiasing at its edges.
    alpha = canvas.getchannel("G").point(lambda g: max(0, min(255, round((g - 36) * 255 / 170))))
    white = Image.new("RGBA", canvas.size, "white")
    white.putalpha(alpha)
    return white


def write(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8", newline="\n")


def main() -> None:
    art = Image.open(SOURCE).convert("RGB")
    if art.width != art.height:
        raise ValueError("PACE-icon.png must be square")
    for density, size in DENSITIES:
        art.resize((size, size), LANCZOS).save(
            RES / f"mipmap-{density}/ic_launcher.png", optimize=True)
    art.resize((256, 256), LANCZOS).save(
        ROOT / "native/windows/runner/resources/app_icon.ico",
        sizes=[(i, i) for i in SIZES])
    layer = RES / "drawable-nodpi"
    layer.mkdir(exist_ok=True)
    canvas = adaptive(art)
    canvas.save(layer / "pace_launcher_art.png", optimize=True)
    monochrome(canvas).save(layer / "pace_launcher_mono.png", optimize=True)
    for level in (26, 33):
        mono = ('    <monochrome android:drawable="@drawable/pace_launcher_mono" />\n'
                if level >= 33 else "")
        write(RES / f"mipmap-anydpi-v{level}/ic_launcher.xml",
              '<?xml version="1.0" encoding="utf-8"?>\n'
              '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
              '    <background android:drawable="@drawable/pace_launcher_art" />\n'
              '    <foreground android:drawable="@android:color/transparent" />\n'
              + mono + '</adaptive-icon>\n')


if __name__ == "__main__":
    main()

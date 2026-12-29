import re
from pathlib import Path
import unittest
import struct

ROOT = Path(__file__).resolve().parents[1]
RES = ROOT / "native/android/app/src/main/res"


def luminance(rgb):
    channels = [int(rgb[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    linear = [c / 12.92 if c <= .04045 else ((c + .055) / 1.055) ** 2.4 for c in channels]
    return sum(c * w for c, w in zip(linear, (.2126, .7152, .0722)))


def contrast(a, b):
    low, high = sorted((luminance(a), luminance(b)))
    return (high + .05) / (low + .05)


class WidgetBrandAssetsTest(unittest.TestCase):
    def test_widget_palette_has_contrast_and_matches_native_platforms(self):
        android = (ROOT / "native/android/app/src/main/kotlin/com/pace/pace/AgendaGridViews.kt").read_text(encoding="utf-8")
        windows = (ROOT / "native/windows/runner/desktop_widgets.cpp").read_text(encoding="utf-8")
        rows = re.findall(r'Theme\((?:"#[0-9A-F]{6}"(?:, )?)+\)', android)
        windows_theme = windows.split("GridColors GridTheme() const {")[1].split("static void Solid")[0]
        rgb_rows = re.findall(r'return \{(RGB\([^}]+)\};', windows_theme)
        self.assertEqual(len(rows), 4)
        self.assertEqual(len(rgb_rows), 4)
        by_name = {}
        for row, name in zip(rows, ("warm", "green", "dark", "cool")):
            ink, muted, accent, tint, line, today, event, band, event_ink, now = re.findall(r'#([0-9A-F]{6})', row)
            card = (RES / f"drawable/pace_widget_card_{name}.xml").read_text(encoding="utf-8")
            paper = re.search(r'solid android:color="#([0-9A-F]{6})"', card).group(1)
            for fg, bg in ((ink, paper), (muted, paper), (accent, tint),
                           (event_ink, event), (event_ink, band)):
                self.assertGreaterEqual(contrast(fg, bg), 4.5, (name, fg, bg))
            for fg in (event, band, now):
                self.assertGreaterEqual(contrast(fg, paper), 3, (name, fg, paper))
                self.assertGreaterEqual(contrast(fg, today), 3, (name, fg, today))
            by_name[name] = [paper, ink, muted, accent, tint, today, line, event, band, event_ink, now]
        for row, name in zip(rgb_rows, ("dark", "warm", "green", "cool")):
            actual = ["".join(f"{int(c):02X}" for c in triplet)
                      for triplet in re.findall(r"RGB\((\d+), (\d+), (\d+)\)", row)]
            self.assertEqual(actual[:11], by_name[name])

    def test_icon_formats_sizes_and_adaptive_themed_resources(self):
        for density, size in (("mdpi", 48), ("hdpi", 72), ("xhdpi", 96), ("xxhdpi", 144), ("xxxhdpi", 192)):
            data = (RES / f"mipmap-{density}/ic_launcher.png").read_bytes()
            self.assertEqual(data[:8], b'\x89PNG\r\n\x1a\n')
            self.assertEqual(struct.unpack(">II", data[16:24]), (size, size))
        for level in (26, 33):
            xml = (RES / f"mipmap-anydpi-v{level}/ic_launcher.xml").read_text(encoding="utf-8")
            self.assertIn("@drawable/pace_launcher_art", xml)
            if level == 33:
                self.assertIn("@drawable/pace_launcher_mono", xml)
        for name in ("art", "mono"):
            data = (RES / f"drawable-nodpi/pace_launcher_{name}.png").read_bytes()
            self.assertEqual(struct.unpack(">II", data[16:24]), (432, 432))
        ico = (ROOT / "native/windows/runner/resources/app_icon.ico").read_bytes()
        self.assertEqual(ico[:4], b'\0\0\1\0')
        count = struct.unpack_from("<H", ico, 4)[0]
        sizes = {ico[6 + i * 16] or 256 for i in range(count)}
        self.assertTrue({16, 32, 48, 256}.issubset(sizes))


if __name__ == "__main__":
    unittest.main()

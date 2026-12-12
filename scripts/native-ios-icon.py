#!/usr/bin/env python3
"""Render the iPhone app icon from apps/ios/AppIcon.svg into the loose PNGs the app bundles.

The IPA is built on Linux, where asset catalogs can't be compiled, so the icon ships as
the classic CFBundleIconFiles set named in project.yml. Needs ImageMagick with librsvg.
Run it after changing the SVG and commit the PNGs.
"""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'apps/ios/AppIcon.svg'
OUT = ROOT / 'apps/ios/ZayMusic/AppIcon'
# Points and scales iOS looks up for CFBundleIconFiles; the SVG is the master.
SIZES = {'AppIcon60x60@2x': 120, 'AppIcon60x60@3x': 180, 'AppIcon76x76@2x': 152}

OUT.mkdir(parents=True, exist_ok=True)
for name, pixels in SIZES.items():
    # Icons must be opaque: flatten onto black and drop the alpha channel.
    subprocess.run(['magick', '-density', str(72 * pixels / 1024 * 4), SOURCE, '-resize', f'{pixels}x{pixels}',
                    '-background', 'black', '-flatten', '-alpha', 'off', '-strip', f'PNG24:{OUT / name}.png'], check=True)
    print(OUT / f'{name}.png')

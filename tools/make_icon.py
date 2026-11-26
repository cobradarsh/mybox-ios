"""Draws MyBox's app icon (1024 px): an amber open box with a play triangle, on near-black."""
import os, sys
from PIL import Image, ImageDraw, ImageFilter

S = 1024
out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "App", "Assets.xcassets", "AppIcon.appiconset", "AppIcon-1024.png")

img = Image.new("RGB", (S, S), (10, 10, 12))
# soft radial glow
glow = Image.new("L", (S, S), 0)
ImageDraw.Draw(glow).ellipse((150, 120, 874, 844), fill=120)
glow = glow.filter(ImageFilter.GaussianBlur(160))
img.paste(Image.new("RGB", (S, S), (90, 52, 8)), (0, 0), glow)

d = ImageDraw.Draw(img)
amber, deep, light = (255, 161, 41), (196, 108, 10), (255, 205, 120)
# box: front face, two side flaps, open lid
cx, top, w, h = 512, 430, 560, 360
left, right, bottom = cx - w // 2, cx + w // 2, top + h
d.polygon([(left, top), (right, top), (right - 30, bottom), (left + 30, bottom)], fill=amber)
d.polygon([(left, top), (left - 70, top - 120), (cx - 40, top - 150), (cx, top)], fill=deep)
d.polygon([(right, top), (right + 70, top - 120), (cx + 40, top - 150), (cx, top)], fill=light)
# play triangle on the front
t = 120
pc = (cx + 10, top + h // 2 + 5)
d.polygon([(pc[0] - t * 0.55, pc[1] - t * 0.75), (pc[0] - t * 0.55, pc[1] + t * 0.75), (pc[0] + t * 0.8, pc[1])], fill=(14, 12, 10))
os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
img.save(out)
print("wrote", os.path.abspath(out))

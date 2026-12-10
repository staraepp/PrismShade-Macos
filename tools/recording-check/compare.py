#!/usr/bin/env python3
"""Compares the stages of a recording with what the game drew.

   compare.py image <a> <b> <width>x<height> [--out <side.png>] [--label <text>]
   compare.py depth <a.f32> <b.f32> <width>x<height> [--near <near plane>]
   compare.py delta <a_in> <a_out> <b_in> <b_out> <width>x<height> [--out <side.png>] [--label <text>]

Images are raw RGBA rows from the top in 8 bits a channel (.rgba8, as PS_FX_INPUT_DUMP and
prismshade-render probe write them) or anything Pillow reads. Depth files are 32-bit floats,
Roblox's reversed-Z values. "image" prints the mean, 99th percentile and largest difference in
levels of 255, PSNR, and the share of pixels more than 2 and 8 levels apart. "depth" compares
where each side has depth and how far apart the values are, and with --near the distances they
stand for. "delta" compares the change effects made to their input on side a with the change on
side b, which separates a different input from a different effect.
"""

import argparse
import json
import sys

import numpy as np
from PIL import Image


def size_of(text):
   width, height = (int(value) for value in text.lower().split("x"))

   return width, height


def load_image(path, size):
   width, height = size

   if path.endswith(".rgba8"):
      return np.fromfile(path, dtype=np.uint8).reshape(height, width, 4)[..., :3].astype(np.float64)

   return np.asarray(Image.open(path).convert("RGB"), dtype=np.float64)


def load_depth(path, size):
   width, height = size

   return np.fromfile(path, dtype=np.float32).reshape(height, width).astype(np.float64)


def image_stats(a, b):
   difference = np.abs(a - b)
   per_pixel = difference.max(axis=2)
   mse = (difference ** 2).mean()

   return {
      "mean": round(float(difference.mean()), 4),
      "p99": round(float(np.percentile(per_pixel, 99)), 2),
      "max": round(float(per_pixel.max()), 2),
      "psnr": 99.0 if mse == 0 else round(float(10 * np.log10(255 ** 2 / mse)), 2),
      "over2": round(float((per_pixel > 2).mean()), 5),
      "over8": round(float((per_pixel > 8).mean()), 5),
   }


def side_by_side(images, out, scale=4.0):
   tiles = [np.clip(image, 0, 255).astype(np.uint8) for image in images]
   tiles.append(np.clip(np.abs(images[0] - images[1]) * scale, 0, 255).astype(np.uint8))
   Image.fromarray(np.concatenate(tiles, axis=1)).save(out)


def command_image(arguments):
   size = size_of(arguments.size)
   a = load_image(arguments.a, size)
   b = load_image(arguments.b, size)
   stats = image_stats(a, b)
   stats["label"] = arguments.label

   if arguments.out:
      side_by_side([a, b], arguments.out)

   print(json.dumps(stats))


def command_depth(arguments):
   size = size_of(arguments.size)
   a = load_depth(arguments.a, size)
   b = load_depth(arguments.b, size)
   valid_a = a > 0
   valid_b = b > 0
   both = valid_a & valid_b
   stats = {
      "validA": round(float(valid_a.mean()), 5),
      "validB": round(float(valid_b.mean()), 5),
      "validDisagree": round(float((valid_a != valid_b).mean()), 5),
   }

   if both.any():
      relative = np.abs(a[both] - b[both]) / np.maximum(np.abs(a[both]), 1e-30)
      stats["relativeMean"] = float(f"{relative.mean():.3g}")
      stats["relativeP99"] = float(f"{np.percentile(relative, 99):.3g}")
      stats["relativeMax"] = float(f"{relative.max():.3g}")

      if arguments.near:
         # Reversed Z with an infinite far plane: distance = near / depth.
         distance_a = arguments.near / a[both]
         distance_b = arguments.near / b[both]
         gap = np.abs(distance_a - distance_b)
         stats["distanceMeanGap"] = float(f"{gap.mean():.3g}")
         stats["distanceP99Gap"] = float(f"{np.percentile(gap, 99):.3g}")

   print(json.dumps(stats))


def command_delta(arguments):
   size = size_of(arguments.size)
   a_in, a_out, b_in, b_out = (load_image(path, size) for path in (arguments.a_in, arguments.a_out, arguments.b_in, arguments.b_out))
   change_a = a_out - a_in
   change_b = b_out - b_in
   gap = np.abs(change_a - change_b)
   strength_a = float(np.abs(change_a).mean())
   strength_b = float(np.abs(change_b).mean())
   flat_a = change_a.ravel()
   flat_b = change_b.ravel()
   spread = flat_a.std() * flat_b.std()
   correlation = float(((flat_a - flat_a.mean()) * (flat_b - flat_b.mean())).mean() / spread) if spread > 0 else 1.0
   stats = {
      "label": arguments.label,
      "changeA": round(strength_a, 4),
      "changeB": round(strength_b, 4),
      "changeRatio": round(strength_b / strength_a, 4) if strength_a > 0 else None,
      "changeCorrelation": round(correlation, 4),
      "changeGapMean": round(float(gap.mean()), 4),
      "changeGapP99": round(float(np.percentile(gap.max(axis=2), 99)), 2),
      "outputs": image_stats(a_out, b_out),
   }

   if arguments.out:
      shown = [np.clip(change_a * 4 + 128, 0, 255), np.clip(change_b * 4 + 128, 0, 255)]
      tiles = [image.astype(np.uint8) for image in shown]
      tiles.append(np.clip(gap * 4, 0, 255).astype(np.uint8))
      Image.fromarray(np.concatenate(tiles, axis=1)).save(arguments.out)

   print(json.dumps(stats))


def main():
   parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
   commands = parser.add_subparsers(dest="command", required=True)

   image = commands.add_parser("image")
   image.add_argument("a")
   image.add_argument("b")
   image.add_argument("size")
   image.add_argument("--out")
   image.add_argument("--label", default="")
   image.set_defaults(run=command_image)

   depth = commands.add_parser("depth")
   depth.add_argument("a")
   depth.add_argument("b")
   depth.add_argument("size")
   depth.add_argument("--near", type=float)
   depth.set_defaults(run=command_depth)

   delta = commands.add_parser("delta")
   delta.add_argument("a_in")
   delta.add_argument("a_out")
   delta.add_argument("b_in")
   delta.add_argument("b_out")
   delta.add_argument("size")
   delta.add_argument("--out")
   delta.add_argument("--label", default="")
   delta.set_defaults(run=command_delta)

   arguments = parser.parse_args()
   arguments.run(arguments)


if __name__ == "__main__":
   sys.exit(main())

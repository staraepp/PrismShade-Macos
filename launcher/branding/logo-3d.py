# Builds the 3D PrismShade logo and exports it as glTF binary for the
# launcher's Home banner.
#
#    /Applications/Blender.app/Contents/MacOS/Blender -b --factory-startup \
#       --python launcher/branding/logo-3d.py -- launcher/src/assets/3d/logo.glb
#
# The shapes follow app-icon.svg: the blue rounded square, the glass tile turned
# 13 degrees with its white rim, and the small core. Blender's front view looks
# along +Y, so pieces nearer the viewer sit at more negative Y.
#
# The model has no animation. The launcher turns and slides it as one piece
# (src/components/logoMotion.ts), so its layers never pass through each other.

import math
import sys

import bpy
from mathutils import Matrix

# The glass tile is 470 units wide on the icon's 1024-unit canvas.
UNIT = 2.0 / 470.0
CORNER_SEGMENTS = 14
MARK_TURN = math.radians(13)

BASE_DEPTH = 0.28
TILE_DEPTH = 0.18
RIM_DEPTH = 0.24
CORE_DEPTH = 0.2


def srgb_to_linear(value):
   return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4


def colour(hex_value, alpha=1.0):
   channels = [int(hex_value[index:index + 2], 16) / 255 for index in (1, 3, 5)]
   return (*[srgb_to_linear(channel) for channel in channels], alpha)


def rounded_rectangle(width, height, radius):
   half_width = width / 2
   half_height = height / 2
   corners = [
      (half_width - radius, half_height - radius, 0),
      (-half_width + radius, half_height - radius, 90),
      (-half_width + radius, -half_height + radius, 180),
      (half_width - radius, -half_height + radius, 270),
   ]
   points = []

   for centre_x, centre_y, start in corners:
      for step in range(CORNER_SEGMENTS + 1):
         angle = math.radians(start + 90 * step / CORNER_SEGMENTS)
         points.append((centre_x + radius * math.cos(angle), centre_y + radius * math.sin(angle)))

   return points


# A filled, extruded and bevelled outline. Several outlines make holes. The
# bevel grows each outline outwards, so outlines are passed already shrunk.
def slab(name, outlines, depth, bevel):
   curve = bpy.data.curves.new(name, "CURVE")
   curve.dimensions = "2D"
   curve.fill_mode = "BOTH"
   curve.extrude = max(depth / 2 - bevel, 0.0)
   curve.bevel_depth = bevel
   curve.bevel_resolution = 5

   for outline in outlines:
      spline = curve.splines.new("POLY")
      spline.points.add(len(outline) - 1)

      for point, (x, y) in zip(spline.points, outline):
         point.co = (x, y, 0.0, 1.0)

      spline.use_cyclic_u = True
      spline.use_smooth = True

   holder = bpy.data.objects.new(name + "Curve", curve)
   bpy.context.scene.collection.objects.link(holder)
   depsgraph = bpy.context.evaluated_depsgraph_get()
   mesh = bpy.data.meshes.new_from_object(holder.evaluated_get(depsgraph))
   bpy.data.objects.remove(holder)
   bpy.data.curves.remove(curve)

   # Face the viewer (-Y) instead of +Z.
   mesh.transform(Matrix.Rotation(math.radians(90), 4, "X"))
   mesh.name = name
   return mesh


def rounded_slab(name, width, radius, depth, bevel):
   return slab(name, [rounded_rectangle(width - 2 * bevel, width - 2 * bevel, radius - bevel)], depth, bevel)


def frame(name, outer_width, outer_radius, inner_width, inner_radius, depth, bevel):
   outer = rounded_rectangle(outer_width - 2 * bevel, outer_width - 2 * bevel, outer_radius - bevel)
   inner = rounded_rectangle(inner_width + 2 * bevel, inner_width + 2 * bevel, inner_radius + bevel)
   return slab(name, [outer, inner], depth, bevel)


def principled(name, base, roughness, metallic=0.0, transmission=0.0, ior=1.45, coat=0.0, emission=None, strength=0.0):
   material = bpy.data.materials.new(name)
   shader = material.node_tree.nodes["Principled BSDF"]
   shader.inputs["Base Color"].default_value = base
   shader.inputs["Roughness"].default_value = roughness
   shader.inputs["Metallic"].default_value = metallic
   shader.inputs["IOR"].default_value = ior
   shader.inputs["Transmission Weight"].default_value = transmission
   shader.inputs["Coat Weight"].default_value = coat
   shader.inputs["Coat Roughness"].default_value = 0.06

   if emission is not None:
      shader.inputs["Emission Color"].default_value = emission
      shader.inputs["Emission Strength"].default_value = strength

   return material


# The icon's diagonal gradient, stored as vertex colours so glTF keeps it.
def paint_diagonal(mesh, stops):
   attribute = mesh.color_attributes.new("Color", "FLOAT_COLOR", "POINT")
   extent = max(abs(vertex.co.x) + abs(vertex.co.z) for vertex in mesh.vertices) or 1.0

   for vertex in mesh.vertices:
      # 0 at the top left, 1 at the bottom right, as seen from the front.
      position = min(max((vertex.co.x - vertex.co.z) / (2 * extent) + 0.5, 0.0), 1.0)

      for (start, first), (end, second) in zip(stops, stops[1:]):
         if start <= position <= end:
            blend = (position - start) / (end - start)
            attribute.data[vertex.index].color = tuple(a + (b - a) * blend for a, b in zip(first, second))
            break

   return attribute


def use_vertex_colours(material):
   nodes = material.node_tree.nodes
   source = nodes.new("ShaderNodeVertexColor")
   source.layer_name = "Color"
   material.node_tree.links.new(source.outputs["Color"], nodes["Principled BSDF"].inputs["Base Color"])


def add_object(name, data, parent=None, location=(0.0, 0.0, 0.0)):
   item = bpy.data.objects.new(name, data)
   bpy.context.scene.collection.objects.link(item)
   item.parent = parent
   item.location = location
   item.rotation_mode = "XYZ"
   return item


def build():
   base_mesh = rounded_slab("Base", 824 * UNIT, 186 * UNIT, BASE_DEPTH, 0.07)
   paint_diagonal(base_mesh, [(0.0, colour("#4a6cc8")), (0.55, colour("#253f8f")), (1.0, colour("#141f55"))])
   base_material = principled("Base", colour("#253f8f"), 0.32, coat=1.0)
   use_vertex_colours(base_material)
   base_mesh.materials.append(base_material)

   tile_mesh = rounded_slab("Tile", 470 * UNIT, 104 * UNIT, TILE_DEPTH, 0.05)
   tile_mesh.materials.append(principled("Glass", colour("#e6edff"), 0.16, transmission=0.96, ior=1.45))

   rim_mesh = frame("Rim", 494 * UNIT, 116 * UNIT, 446 * UNIT, 92 * UNIT, RIM_DEPTH, 0.035)
   rim_mesh.materials.append(principled("Rim", colour("#f4f7ff"), 0.2, coat=1.0))

   core_mesh = rounded_slab("Core", 120 * UNIT, 34 * UNIT, CORE_DEPTH, 0.028)
   core_mesh.materials.append(
      principled("Core", colour("#e3eaff"), 0.28, coat=1.0, emission=colour("#a9c1ff"), strength=1.6)
   )

   # The tile and the core lean 13 degrees, clockwise as seen from the front.
   lean = Matrix.Rotation(MARK_TURN, 4, "Y")

   for mesh in (tile_mesh, rim_mesh, core_mesh):
      mesh.transform(lean)

   logo = add_object("Logo", None)
   add_object("Base", base_mesh, logo, (0.0, BASE_DEPTH / 2, 0.0))
   mark_holder = add_object("MarkHolder", None, logo, (0.0, -0.17, 0.0))
   mark = add_object("Mark", None, mark_holder)
   add_object("Tile", tile_mesh, mark)
   add_object("Rim", rim_mesh, mark)
   core_holder = add_object("CoreHolder", None, mark, (0.0, -(RIM_DEPTH / 2 + CORE_DEPTH / 2 + 0.03), 0.0))
   add_object("Core", core_mesh, core_holder)


def main():
   output = sys.argv[sys.argv.index("--") + 1]

   bpy.ops.wm.read_factory_settings(use_empty=True)
   build()

   bpy.ops.export_scene.gltf(
      filepath=output,
      export_format="GLB",
      export_yup=True,
      export_apply=True,
      export_animations=False,
      export_vertex_color="MATERIAL",
      export_extras=False,
   )


main()

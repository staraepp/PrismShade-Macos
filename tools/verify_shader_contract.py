#!/usr/bin/env python3

import argparse
import re
import sys
from pathlib import Path


def struct_body(source: str, pattern: str, label: str) -> str:
   match = re.search(pattern, source, re.DOTALL)

   if match is None:
      raise ValueError(f"{label} struct not found")

   return match.group(1)


def remove_comments(source: str) -> str:
   without_blocks = re.sub(r"/\*.*?\*/", "", source, flags=re.DOTALL)

   return re.sub(r"//.*", "", without_blocks)


def load_metal_source(path: Path, loaded: set[Path] | None = None) -> str:
   resolved = path.resolve()
   visited = loaded if loaded is not None else set()

   if resolved in visited:
      raise ValueError(f"recursive Metal include: {resolved}")

   visited.add(resolved)
   source = resolved.read_text(encoding="utf-8")

   def expand_include(match: re.Match[str]) -> str:
      include_path = resolved.parent / match.group(1)

      return load_metal_source(include_path, visited)

   expanded = re.sub(r'^\s*#include\s+"([^"]+)"\s*$', expand_include, source,
                     flags=re.MULTILINE)
   visited.remove(resolved)

   return expanded


def parse_c_fields(source: str) -> list[tuple[str, int]]:
   body = struct_body(source, r"typedef\s+struct\s*\{(.*?)\}\s*PSParams\s*;", "CPU PSParams")
   fields: list[tuple[str, int]] = []

   for declaration in remove_comments(body).split(";"):
      declaration = declaration.strip()

      if not declaration:
         continue

      match = re.fullmatch(r"float\s+([A-Za-z_]\w*)(?:\[(\d+)\])?", declaration)

      if match is None:
         raise ValueError(f"unsupported CPU declaration: {declaration}")

      width = int(match.group(2) or "1")
      fields.append((match.group(1), width))

   return fields


def parse_metal_fields(source: str) -> list[tuple[str, int]]:
   body = struct_body(source, r"struct\s+PSParams\s*\{(.*?)\}\s*;", "Metal PSParams")
   fields: list[tuple[str, int]] = []

   for declaration in remove_comments(body).split(";"):
      declaration = declaration.strip()

      if not declaration:
         continue

      match = re.fullmatch(r"float(\d*)\s+(.+)", declaration)

      if match is None:
         raise ValueError(f"unsupported Metal declaration: {declaration}")

      width = int(match.group(1) or "1")

      for name in match.group(2).split(","):
         normalized = name.strip()

         if re.fullmatch(r"[A-Za-z_]\w*", normalized) is None:
            raise ValueError(f"unsupported Metal field: {normalized}")

         fields.append((normalized, width))

   return fields


def compare_layouts(cpu_fields: list[tuple[str, int]], metal_fields: list[tuple[str, int]]) -> list[str]:
   errors: list[str] = []
   cpu_slots = sum(width for _, width in cpu_fields)
   metal_slots = sum(width for _, width in metal_fields)

   if cpu_slots != metal_slots:
      errors.append(f"slot count differs: CPU={cpu_slots} Metal={metal_slots}")

   longest = max(len(cpu_fields), len(metal_fields))

   for index in range(longest):
      cpu = cpu_fields[index] if index < len(cpu_fields) else None
      metal = metal_fields[index] if index < len(metal_fields) else None

      if cpu != metal:
         errors.append(f"field {index} differs: CPU={cpu} Metal={metal}")

   return errors


def parse_shader_entry_points(source: str) -> set[str]:
   return set(re.findall(r"\b(?:vertex|fragment)\s+[\w<>]+\s+(prismshade_\w+)\s*\(", source))


def parse_pipeline_entry_points(source: str) -> set[str]:
   return set(re.findall(r"@\"(prismshade_\w+)\"", source))


def verify_composite_bindings(metal_source: str, render_source: str) -> list[str]:
   errors: list[str] = []
   definitions = {
      name: int(value)
      for name, value in re.findall(
         r"^#define\s+(PS_COMPOSITE_TEXTURE_[A-Z_]+)\s+(\d+)\s*$",
         metal_source,
         flags=re.MULTILINE,
      )
   }
   count = definitions.pop("PS_COMPOSITE_TEXTURE_COUNT", None)

   if count is None:
      return ["composite texture count is missing"]

   ordered_values = sorted(definitions.values())

   if ordered_values != list(range(count)):
      errors.append(f"composite texture slots are not contiguous: {ordered_values}")

   signature_match = re.search(
      r"fragment\s+float4\s+prismshade_fragment\s*\((.*?)\)\s*\{",
      metal_source,
      flags=re.DOTALL,
   )

   if signature_match is None:
      return errors + ["composite fragment signature is missing"]

   shader_bindings = set(re.findall(r"texture\((PS_COMPOSITE_TEXTURE_[A-Z_]+)\)",
                                    signature_match.group(1)))
   expected_bindings = set(definitions)

   if shader_bindings != expected_bindings:
      missing = sorted(expected_bindings - shader_bindings)
      extra = sorted(shader_bindings - expected_bindings)
      errors.append(f"composite shader binding mismatch: missing={missing} extra={extra}")

   cpu_bindings = set(re.findall(
      r"composite_sources\[(PS_COMPOSITE_TEXTURE_[A-Z_]+)\]\s*=", render_source
   ))
   cpu_bindings.discard("PS_COMPOSITE_TEXTURE_COUNT")

   if cpu_bindings != expected_bindings:
      missing = sorted(expected_bindings - cpu_bindings)
      extra = sorted(cpu_bindings - expected_bindings)
      errors.append(f"composite CPU binding mismatch: missing={missing} extra={extra}")

   count_usage = "composite_sources, PS_COMPOSITE_TEXTURE_COUNT" in render_source

   if not count_usage:
      errors.append("composite encoder does not use PS_COMPOSITE_TEXTURE_COUNT")

   return errors


def main() -> int:
   parser = argparse.ArgumentParser()
   parser.add_argument("--cpu", required=True, type=Path)
   parser.add_argument("--metal", required=True, type=Path)
   parser.add_argument("--pipelines", required=True, type=Path)
   parser.add_argument("--renderpass", required=True, type=Path)
   arguments = parser.parse_args()

   cpu_source = arguments.cpu.read_text(encoding="utf-8")
   try:
      metal_source = load_metal_source(arguments.metal)
   except (OSError, ValueError) as error:
      print(f"shader contract error: {error}", file=sys.stderr)

      return 1
   pipeline_source = arguments.pipelines.read_text(encoding="utf-8")
   render_source = arguments.renderpass.read_text(encoding="utf-8")

   try:
      cpu_fields = parse_c_fields(cpu_source)
      metal_fields = parse_metal_fields(metal_source)
   except ValueError as error:
      print(f"shader contract error: {error}", file=sys.stderr)

      return 1

   errors = compare_layouts(cpu_fields, metal_fields)
   errors.extend(verify_composite_bindings(metal_source, render_source))
   shader_entries = parse_shader_entry_points(metal_source)
   pipeline_entries = parse_pipeline_entry_points(pipeline_source)

   missing_shaders = sorted(pipeline_entries - shader_entries)
   unregistered_shaders = sorted(shader_entries - pipeline_entries)

   if missing_shaders:
      errors.append(f"pipeline entry points missing from Metal: {', '.join(missing_shaders)}")

   if unregistered_shaders:
      errors.append(f"Metal entry points missing from pipeline registry: {', '.join(unregistered_shaders)}")

   if errors:
      for error in errors:
         print(f"shader contract error: {error}", file=sys.stderr)

      return 1

   print(f"Shader contract verified: {sum(width for _, width in cpu_fields)} slots, "
         f"{len(shader_entries)} entry points")

   return 0


if __name__ == "__main__":
   raise SystemExit(main())

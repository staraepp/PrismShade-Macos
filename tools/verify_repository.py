#!/usr/bin/env python3

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path


IMPLEMENTATION_SUFFIXES = {".cpp", ".mm"}
ACTIVE_DOCUMENTS = {
   "AGENTS.md",
   "README.md",
   "build/loaders/README.md",
   "build/loaders/dyld-insert/SIGNING-NOTES.md",
   "docs/ARCHITECTURE.md",
   "docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md",
   "docs/OPERATIONS.md",
   "docs/PLAYBOOK.md",
   "engine/README.md",
}
FORBIDDEN_TRACKED_OUTPUTS = {
   "PrismShade.dylib",
   "compile_commands.json",
   "engine/shader/shade.air",
   "engine/shader/shade.metallib",
   "engine/shader/shade_source.h",
   "engine/shader/shade_library.h",
}
STALE_ACTIVE_REFERENCES = {
   "engine/params/PSParams.mm": "split parameter units replaced PSParams.mm",
   "engine/shader/shade_source.h": "the runtime embeds the generated metallib",
   "build/obj/": "CMake owns objects under out/<profile>",
   "codesign -f -s - PrismShade.dylib": "artifacts live under out/<profile>/artifacts",
   "engine/injection/": "runtime startup lives in engine/runtime behind engine/loaders entries",
   "build/resign.sh": "client preparation belongs to the selected loader under build/loaders",
}
ATTRIBUTION_LEAD = "Created and maintained by the people at"
ATTRIBUTION_ADDRESS = "discord.gg/prismshade"
ATTRIBUTION_TEXT_FILES = (
   "ui/core/PSAttribution.h",
   "launcher/src/attribution.ts",
   "games/src/attribution.ts",
   "README.md",
)
ATTRIBUTION_USE_SITES = {
   "ui/PSOverlay.mm": "ps_attribution_draw",
   "launcher/src/components/Sidebar.tsx": "<Attribution",
   "games/src/components/Sidebar.tsx": "<Attribution",
}
AUDIT_REQUIRED_TEXT = {
   "Status: production-foundation revamp implemented and live-validated",
   "The production foundation is complete:",
   "The remaining structural acceptance backlog",
}


def repository_files(root: Path) -> list[str]:
   result = subprocess.run(
      ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
      cwd=root,
      check=True,
      capture_output=True,
   )

   return [entry.decode("utf-8") for entry in result.stdout.split(b"\0") if entry]


def local_markdown_links(source: str) -> list[str]:
   links = re.findall(r"(?<!!)\[[^\]]+\]\(([^)]+)\)", source)
   local: list[str] = []

   for link in links:
      target = link.strip().split("#", 1)[0]
      is_external = re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target) is not None

      if target and not is_external:
         local.append(target)

   return local


def verify_markdown_links(root: Path, files: list[str]) -> list[str]:
   errors: list[str] = []

   for relative in files:
      if not relative.endswith(".md"):
         continue

      path = root / relative
      source = path.read_text(encoding="utf-8")

      for target in local_markdown_links(source):
         resolved = (path.parent / target).resolve()

         if not resolved.exists():
            errors.append(f"{relative}: broken Markdown link: {target}")

   return errors


def verify_cmake_sources(root: Path, files: list[str]) -> list[str]:
   cmake = (root / "CMakeLists.txt").read_text(encoding="utf-8")
   implementations = {
      relative
      for relative in files
      if Path(relative).suffix in IMPLEMENTATION_SUFFIXES
      and relative.startswith(("engine/", "ui/"))
   }
   missing = sorted(relative for relative in implementations if relative not in cmake)

   return [f"CMake target omits implementation unit: {relative}" for relative in missing]


def verify_shader_root(root: Path, files: list[str]) -> list[str]:
   shader_root = (root / "engine/shader/shade.metal").read_text(encoding="utf-8")
   included = set(re.findall(r'^#include\s+"([^"]+\.metal)"', shader_root, re.MULTILINE))
   modules = {
      Path(relative).name
      for relative in files
      if relative.startswith("engine/shader/PS") and relative.endswith(".metal")
   }
   missing = sorted(modules - included)
   unknown = sorted(included - modules)
   errors = [f"shade.metal omits shader module: {name}" for name in missing]
   errors.extend(f"shade.metal includes untracked shader module: {name}" for name in unknown)

   return errors


def verify_panel_controls_are_read(root: Path, files: list[str]) -> list[str]:
   """Every parameter an overlay control binds is read somewhere outside the
   parameter and UI code, so no control moves a value nothing renders with."""
   index = (root / "engine/params/PSParamIndex.h").read_text(encoding="utf-8")
   fields = dict(re.findall(r"#define\s+(PS_SLOT_\w+)\s+PS_PARAM_SLOT\((\w+)\)", index))
   control_binding = re.compile(r'\b\w+\(\s*"[^"]*"\s*,\s*(?:(PS_SLOT_\w+)|PS_PARAM_SLOT\((\w+)\))')
   bound: dict[str, tuple[str, str | None]] = {}

   for relative in files:
      if relative.startswith("ui/") and Path(relative).suffix in {".cpp", ".mm", ".h"}:
         source = (root / relative).read_text(encoding="utf-8")

         for slot, field in control_binding.findall(source):
            name = slot or field
            bound.setdefault(name, (relative, fields.get(slot) if slot else field))

   readers = [
      (root / relative).read_text(encoding="utf-8")
      for relative in files
      if relative.startswith(("engine/", "tools/"))
      and Path(relative).suffix in {".cpp", ".mm", ".h", ".metal"}
      and not relative.startswith("engine/params/")
      and relative != "engine/shader/PSShaderContract.metal"
   ]
   errors: list[str] = []

   for name, (relative, field) in sorted(bound.items()):
      names = {name, field} - {None}
      read_by = re.compile(r"\b(?:" + "|".join(sorted(names)) + r")\b")

      if not any(read_by.search(source) for source in readers):
         errors.append(f"{relative}: control binds {name}, which nothing outside the parameters reads")

   return errors


def verify_active_documents(root: Path) -> list[str]:
   errors: list[str] = []

   for relative in sorted(ACTIVE_DOCUMENTS):
      source = (root / relative).read_text(encoding="utf-8")

      is_audit = relative == "docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md"

      if is_audit:
         continue

      for stale, reason in STALE_ACTIVE_REFERENCES.items():
         if stale in source:
            errors.append(f"{relative}: stale reference {stale!r}: {reason}")

   audit = (root / "docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md").read_text(encoding="utf-8")

   for required in AUDIT_REQUIRED_TEXT:
      if required not in audit:
         errors.append(f"docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md: missing status text: {required}")

   return errors


def verify_loaders(root: Path, files: list[str]) -> list[str]:
   cmake = (root / "CMakeLists.txt").read_text(encoding="utf-8")
   declared = re.search(r'set\(PRISMSHADE_KNOWN_LOADERS\s+"([^"]*)"\)', cmake)

   if declared is None:
      return ["CMakeLists.txt: missing PRISMSHADE_KNOWN_LOADERS"]

   build_loaders = set(declared.group(1).split(";"))
   delivery_loaders = {
      relative.split("/")[2]
      for relative in files
      if re.fullmatch(r"build/loaders/[^/]+/loader\.sh", relative)
   }
   errors = [
      f"loader {name} has a runtime entry in CMake but no build/loaders/{name}/loader.sh"
      for name in sorted(build_loaders - delivery_loaders)
   ]
   errors.extend(
      f"loader {name} has build/loaders/{name}/loader.sh but no runtime entry in CMake"
      for name in sorted(delivery_loaders - build_loaders)
   )

   for name in sorted(build_loaders):
      has_entry_branch = f'PS_LOADER STREQUAL "{name}"' in cmake

      if not has_entry_branch:
         errors.append(f"CMakeLists.txt: loader {name} has no PS_LOADER entry-source branch")

   return errors


def verify_archive_banners(root: Path, files: list[str]) -> list[str]:
   errors: list[str] = []

   for relative in files:
      if not relative.startswith("docs/archive/") or relative == "docs/archive/README.md":
         continue

      source = (root / relative).read_text(encoding="utf-8")

      if "Historical document" not in source[:400]:
         errors.append(f"{relative}: missing historical-document banner")

   return errors


def verify_text_endings(root: Path, files: list[str]) -> list[str]:
   errors: list[str] = []

   for relative in files:
      # Vendored sources stay byte-identical to their upstream revision, so
      # first-party formatting rules do not apply to them.
      if relative.startswith("third_party/"):
         continue

      path = root / relative

      try:
         data = path.read_bytes()
         data.decode("utf-8")
      except UnicodeDecodeError:
         continue

      if not data.endswith(b"\n"):
         errors.append(f"{relative}: missing final newline")
      elif data.endswith(b"\n\n"):
         errors.append(f"{relative}: extra empty line at end of file")

   return errors


def verify_script_modes(root: Path, files: list[str]) -> list[str]:
   errors: list[str] = []

   for relative in files:
      is_script_path = relative.startswith("build/") or relative.startswith("tools/")

      if not is_script_path:
         continue

      path = root / relative
      first_line = path.read_text(encoding="utf-8").splitlines()[0]
      is_script = first_line.startswith("#!")
      is_executable = (path.stat().st_mode & 0o111) != 0

      # NTFS does not expose Unix executable bits. Git's mode is the delivery contract.
      if os.name == "nt" and is_script:
         result = subprocess.run(
            ["git", "ls-files", "--stage", "--", relative],
            cwd=root, check=True, capture_output=True, text=True,
         )
         is_executable = result.stdout.startswith("100755 ")

      if is_script and not is_executable:
         errors.append(f"{relative}: script is not executable")

   return errors


def verify_attribution(root: Path, files: list[str]) -> list[str]:
   errors: list[str] = []
   tracked = set(files)

   for relative in ATTRIBUTION_TEXT_FILES:
      if relative not in tracked:
         errors.append(f"{relative}: missing, it carries the attribution line")
         continue

      text = (root / relative).read_text(encoding="utf-8")

      if ATTRIBUTION_LEAD not in text:
         errors.append(f"{relative}: attribution wording is missing: {ATTRIBUTION_LEAD}")

      if ATTRIBUTION_ADDRESS not in text:
         errors.append(f"{relative}: attribution address is missing: {ATTRIBUTION_ADDRESS}")

   for relative, marker in ATTRIBUTION_USE_SITES.items():
      if relative not in tracked:
         errors.append(f"{relative}: missing, it shows the attribution line")
         continue

      if marker not in (root / relative).read_text(encoding="utf-8"):
         errors.append(f"{relative}: no longer shows the attribution line ({marker})")

   return errors


def main() -> int:
   parser = argparse.ArgumentParser()
   parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
   arguments = parser.parse_args()
   root = arguments.root.resolve()
   files = repository_files(root)
   errors: list[str] = []

   tracked_outputs = sorted(FORBIDDEN_TRACKED_OUTPUTS.intersection(files))
   errors.extend(f"generated output is tracked: {relative}" for relative in tracked_outputs)
   errors.extend(verify_markdown_links(root, files))
   errors.extend(verify_cmake_sources(root, files))
   errors.extend(verify_shader_root(root, files))
   errors.extend(verify_panel_controls_are_read(root, files))
   errors.extend(verify_active_documents(root))
   errors.extend(verify_loaders(root, files))
   errors.extend(verify_archive_banners(root, files))
   errors.extend(verify_text_endings(root, files))
   errors.extend(verify_script_modes(root, files))
   errors.extend(verify_attribution(root, files))

   if errors:
      for error in errors:
         print(f"repository consistency error: {error}", file=sys.stderr)

      return 1

   markdown_count = sum(relative.endswith(".md") for relative in files)
   implementation_count = sum(
      Path(relative).suffix in IMPLEMENTATION_SUFFIXES
      and relative.startswith(("engine/", "ui/"))
      for relative in files
   )
   print(
      f"Repository consistency verified: {len(files)} repository files, "
      f"{markdown_count} Markdown documents, {implementation_count} implementation units"
   )

   return 0


if __name__ == "__main__":
   raise SystemExit(main())

cmake_minimum_required(VERSION 3.28)

# The oldest macOS the runtime supports, the launcher's minimumSystemVersion.
# Left unset, the runtime would require the macOS of the Mac that built it.
# `tools/psdev launcher stage` refuses a runtime built for a newer one.
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0")

project(PrismShade VERSION 0.4.0 LANGUAGES CXX OBJCXX)

include(CTest)

option(PRISMSHADE_STRICT_WARNINGS "Enable the full first-party warning policy" OFF)
option(PRISMSHADE_PROBE_BUILD "Enable invasive diagnostic probes" OFF)
option(PRISMSHADE_THREAD_SANITIZER "Build every target with Thread Sanitizer, for host checks only" OFF)
option(PRISMSHADE_ADDRESS_SANITIZER
   "Build every target with Address and Undefined Behavior Sanitizers, for host checks only" OFF)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
# Host checks run on the Mac that builds them, so they build for its architecture.
# The runtime the launcher ships is built with the universal preset, so Apple
# silicon and Intel Macs both load it.
set(PRISMSHADE_ARCHITECTURES "${CMAKE_HOST_SYSTEM_PROCESSOR}"
   CACHE STRING "Architectures to build: arm64, x86_64 or arm64;x86_64")
set(CMAKE_OSX_ARCHITECTURES "${PRISMSHADE_ARCHITECTURES}")
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# The sanitizer runtimes must not reach Roblox: these profiles are for the host
# checks and the ReShade FX runtime check.
if(PRISMSHADE_THREAD_SANITIZER AND PRISMSHADE_ADDRESS_SANITIZER)
   message(FATAL_ERROR "Thread Sanitizer and Address Sanitizer cannot be combined; choose one profile.")
endif()

if(PRISMSHADE_THREAD_SANITIZER)
   add_compile_options(-fsanitize=thread -fno-omit-frame-pointer)
   add_link_options(-fsanitize=thread)
endif()

# Undefined behavior stops the process, as a memory error does, so a report
# cannot scroll past in a passing run.
if(PRISMSHADE_ADDRESS_SANITIZER)
   add_compile_options(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer)
   add_link_options(-fsanitize=address,undefined)
endif()

set(PS_BUILD_PROFILE "development" CACHE STRING "PrismShade build profile label")
set(PS_LOADER "dyld-insert" CACHE STRING "Runtime loader that delivers the dylib into the client")
set(PRISMSHADE_KNOWN_LOADERS "dyld-insert;game")
set_property(CACHE PS_LOADER PROPERTY STRINGS ${PRISMSHADE_KNOWN_LOADERS})

# Each loader names the in-process entry that starts the runtime. Loaders that
# map the dylib before or during client startup share the constructor entry.
if(PS_LOADER STREQUAL "dyld-insert" OR PS_LOADER STREQUAL "game")
   set(PRISMSHADE_LOADER_ENTRY_SOURCES engine/loaders/PSConstructorEntry.mm)
else()
   message(FATAL_ERROR "Unknown PS_LOADER '${PS_LOADER}'. Known loaders: ${PRISMSHADE_KNOWN_LOADERS}")
endif()

execute_process(
   COMMAND git rev-parse --short=12 HEAD
   WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
   RESULT_VARIABLE PS_GIT_REVISION_RESULT
   OUTPUT_VARIABLE PS_BUILD_REVISION
   OUTPUT_STRIP_TRAILING_WHITESPACE
   ERROR_QUIET
)

if(NOT PS_GIT_REVISION_RESULT EQUAL 0)
   set(PS_BUILD_REVISION "unknown")
endif()

execute_process(
   COMMAND git diff --quiet --ignore-submodules HEAD --
   WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
   RESULT_VARIABLE PS_GIT_DIRTY_RESULT
   ERROR_QUIET
)

if(PS_GIT_DIRTY_RESULT EQUAL 1)
   string(APPEND PS_BUILD_REVISION "-dirty")
endif()

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")

include(MetalShaders)
include(Warnings)

find_package(Python3 REQUIRED COMPONENTS Interpreter)

set(PRISMSHADE_GENERATED_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/generated")
set(PRISMSHADE_ARTIFACT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/artifacts")
file(MAKE_DIRECTORY "${PRISMSHADE_GENERATED_DIRECTORY}")
configure_file(
   "${CMAKE_CURRENT_SOURCE_DIR}/cmake/PSBuildInfo.h.in"
   "${PRISMSHADE_GENERATED_DIRECTORY}/PSBuildInfo.h"
   @ONLY
)
file(GLOB PRISMSHADE_SHADER_MODULES CONFIGURE_DEPENDS
   "${CMAKE_CURRENT_SOURCE_DIR}/engine/shader/*.metal"
   "${CMAKE_CURRENT_SOURCE_DIR}/engine/shader/*.h"
)
list(REMOVE_ITEM PRISMSHADE_SHADER_MODULES
   "${CMAKE_CURRENT_SOURCE_DIR}/engine/shader/shade.metal"
)

set(PS_NEURAL_WEIGHTS_HEADER "${PRISMSHADE_GENERATED_DIRECTORY}/PSNeuralWeights.h")
add_custom_command(
   OUTPUT "${PS_NEURAL_WEIGHTS_HEADER}"
   COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/generate_weights.py"
           "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/model/model.bin"
           "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/model/model.json"
           "${PS_NEURAL_WEIGHTS_HEADER}"
   DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/generate_weights.py"
           "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/model/model.bin"
           "${CMAKE_CURRENT_SOURCE_DIR}/engine/neural/model/model.json"
   VERBATIM)
add_custom_target(prismshade_neural_weights DEPENDS "${PS_NEURAL_WEIGHTS_HEADER}")

prismshade_compile_library(
   TARGET prismshade_shaders
   SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/engine/shader/shade.metal"
   GENERATED_DIRECTORY "${PRISMSHADE_GENERATED_DIRECTORY}"
   ARTIFACT_DIRECTORY "${PRISMSHADE_ARTIFACT_DIRECTORY}"
   DEPENDS ${PRISMSHADE_SHADER_MODULES}
)

# Bundled overlay fonts, compiled in as byte arrays so the runtime needs no
# files beside the library.
set(PRISMSHADE_EMBEDDED_FONT_SOURCES)

foreach(font_entry
      "pixeloperator/PixelOperator.ttf:ps_font_pixel_operator"
      "pixeloperator/PixelOperatorMono.ttf:ps_font_pixel_operator_mono"
      "roboto/Roboto-Regular.ttf:ps_font_roboto_regular"
      "roboto/Roboto-Medium.ttf:ps_font_roboto_medium"
      "materialicons/MaterialIconsOutlined-Regular.otf:ps_font_material_icons")
   string(REPLACE ":" ";" font_fields "${font_entry}")
   list(GET font_fields 0 font_file)
   list(GET font_fields 1 font_symbol)

   set(font_input "${CMAKE_CURRENT_SOURCE_DIR}/third_party/${font_file}")
   set(font_output "${PRISMSHADE_GENERATED_DIRECTORY}/${font_symbol}.cpp")

   add_custom_command(
      OUTPUT "${font_output}"
      COMMAND "${CMAKE_COMMAND}" -DINPUT=${font_input} -DSYMBOL=${font_symbol}
              -DOUTPUT=${font_output} -DHEADER=PSEmbeddedFonts.h
              -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/EmbedFile.cmake"
      DEPENDS "${font_input}" "${CMAKE_CURRENT_SOURCE_DIR}/cmake/EmbedFile.cmake"
      VERBATIM
   )

   list(APPEND PRISMSHADE_EMBEDDED_FONT_SOURCES "${font_output}")
endforeach()

add_library(prismshade_imgui STATIC
   third_party/imgui/imgui.cpp
   third_party/imgui/imgui_draw.cpp
   third_party/imgui/imgui_tables.cpp
   third_party/imgui/imgui_widgets.cpp
)

target_include_directories(prismshade_imgui PUBLIC third_party/imgui)
target_compile_options(prismshade_imgui PRIVATE -fno-objc-arc)
target_compile_options(prismshade_imgui PRIVATE -fvisibility=hidden)

# ReShade FX front end, SPIRV-Cross and stb decoders, vendored. Revisions and
# the few local changes are recorded in third_party/README.md.
add_library(prismshade_reshadefx STATIC
   third_party/reshadefx/effect_codegen_spirv.cpp
   third_party/reshadefx/effect_expression.cpp
   third_party/reshadefx/effect_lexer.cpp
   third_party/reshadefx/effect_parser_exp.cpp
   third_party/reshadefx/effect_parser_stmt.cpp
   third_party/reshadefx/effect_preprocessor.cpp
   third_party/reshadefx/effect_symbol_table.cpp
)

target_include_directories(prismshade_reshadefx SYSTEM PUBLIC third_party/reshadefx)
target_include_directories(prismshade_reshadefx SYSTEM PRIVATE
   third_party/reshadefx/compat
   third_party/spirv-headers
)
target_compile_options(prismshade_reshadefx PRIVATE -w -fvisibility=hidden)

add_library(prismshade_spirv_cross STATIC
   third_party/spirv-cross/spirv_cfg.cpp
   third_party/spirv-cross/spirv_cross.cpp
   third_party/spirv-cross/spirv_cross_parsed_ir.cpp
   third_party/spirv-cross/spirv_glsl.cpp
   third_party/spirv-cross/spirv_msl.cpp
   third_party/spirv-cross/spirv_parser.cpp
)

target_include_directories(prismshade_spirv_cross SYSTEM PUBLIC third_party/spirv-cross)
target_compile_options(prismshade_spirv_cross PRIVATE -w -fvisibility=hidden)

add_library(prismshade_stb STATIC third_party/stb/stb_image_impl.cpp)
target_include_directories(prismshade_stb SYSTEM PUBLIC third_party/stb)
# Malformed JPEG coefficients overflow signed ints in stb_image's inverse DCT.
# -fwrapv makes that overflow wrap by definition rather than be undefined; the
# decoders run on effect textures from any download.
target_compile_options(prismshade_stb PRIVATE -w -fvisibility=hidden -fwrapv)

# The ReShade FX core is a separate library because the host tests and the
# corpus checker run it without the injected runtime. It holds everything but
# scheduling and frame integration, which live in PSFXRuntime.mm.
add_library(prismshade_fx STATIC
   engine/reshade/PSFXBlocklist.cpp
   engine/reshade/PSFXBuild.mm
   engine/reshade/PSFXCompiler.cpp
   engine/reshade/PSFXFrameSizes.cpp
   engine/reshade/PSFXImage.cpp
   engine/reshade/PSFXIni.cpp
   engine/reshade/PSFXKeys.cpp
   engine/reshade/PSFXLookRequest.cpp
   engine/reshade/PSFXPreset.cpp
   engine/reshade/PSFXSafety.cpp
   engine/reshade/PSFXTechniqueOrder.cpp
   engine/reshade/PSFXUniforms.cpp
)

target_include_directories(prismshade_fx PUBLIC engine/reshade)
target_link_libraries(prismshade_fx PUBLIC
   prismshade_reshadefx
   prismshade_spirv_cross
   prismshade_stb
   "-framework Foundation"
   "-framework Metal"
)
target_compile_options(prismshade_fx PRIVATE
   -fvisibility=hidden
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)
prismshade_apply_warnings(prismshade_fx)

# The recording folder format, shared by the recorder in the game, prismshade-render and
# the launcher's tests.
add_library(prismshade_clip STATIC
   engine/recording/PSClipFormat.mm
   engine/recording/PSClipSound.cpp
)

target_include_directories(prismshade_clip PUBLIC engine/recording)
target_link_libraries(prismshade_clip PUBLIC "-framework Foundation")
target_compile_options(prismshade_clip PRIVATE
   -fvisibility=hidden
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)
prismshade_apply_warnings(prismshade_clip)

set_target_properties(prismshade_reshadefx prismshade_spirv_cross prismshade_stb prismshade_fx prismshade_clip
   PROPERTIES
   CXX_VISIBILITY_PRESET hidden
   VISIBILITY_INLINES_HIDDEN ON
)

add_library(PrismShade SHARED
   engine/config/PSConfig.mm
   engine/config/PSConfigValue.cpp
   engine/diagnostics/PSDiagnostics.mm
   engine/diagnostics/PSFrameCapture.mm
   engine/diagnostics/PSFXInputDump.mm
   engine/diagnostics/PSFXInputDumpFiles.cpp
   engine/effects/color/PSColorMath.cpp
   engine/effects/color/PSGradeResolver.cpp
   engine/effects/ao/PSAOEffect.mm
   engine/effects/dof/PSDoFEffect.mm
   engine/effects/dof/PSDoFFocusEffect.mm
   engine/effects/exposure/PSAutoExposureEffect.mm
   engine/effects/gi/PSGIEffect.mm
   engine/gameprofile/PSDepthConvention.cpp
   engine/gameprofile/PSGameProfile.cpp
   engine/gameprofile/PSGpuWatchdogLogic.cpp
   engine/geometry/PSGeometryCamera.cpp
   engine/geometry/PSGeometryCapture.mm
   engine/geometry/PSGeometryMath.cpp
   engine/geometry/PSGeometryScene.mm
   engine/hooking/PSFrameGenLayer.mm
   engine/hooking/PSGpuWatchdog.mm
   engine/hooking/PSHooking.mm
   engine/hooks/scheduler/PSSchedulerSignature.cpp
   engine/lut/PSLut.mm
   engine/lut/PSLutCube.cpp
   engine/lut/PSLutGrid.cpp
   engine/lut/PSLutImage.cpp
   engine/neural/PSNeuralEffect.mm
   engine/params/PSParamDefaults.mm
   engine/params/PSParamEnvironment.mm
   engine/params/PSParamStore.mm
   engine/framegen/PSFrameGenStage.mm
   engine/framegen/PSFrameGenStageMath.cpp
   engine/recording/PSRecorder.mm
   engine/render/PSPipelineBuilder.mm
   engine/render/PSFrameGen.mm
   engine/render/PSSteady.mm
   engine/render/PSFullscreenPass.mm
   engine/render/PSRenderPipelineSet.mm
   engine/render/PSRayReflections.mm
   engine/render/PSRayScene.mm
   engine/render/PSRenderTarget.mm
   engine/renderpass/PSDepthResolveProbe.mm
   engine/renderpass/PSFrameGenPresent.mm
   engine/renderpass/PSProbeTexel.mm
   engine/renderpass/PSRenderPass.mm
   engine/reshade/PSFXRuntime.mm
   engine/runtime/PSRuntime.mm
   engine/scenedetect/PSSceneDetect.mm
   engine/scenedetect/PSSceneSignature.cpp
   third_party/imgui/backends/imgui_impl_metal.mm
   ui/PSIcon.mm
   ui/PSInput.mm
   ui/core/PSAttribution.cpp
   ui/core/PSFinder.mm
   ui/core/PSFontCheck.cpp
   ui/core/PSOverlayBackground.mm
   ui/core/PSHeldInput.cpp
   ui/core/PSInputCapture.cpp
   ui/core/PSShortcuts.cpp
   ui/core/PSOverlayFonts.mm
   ui/core/PSOverlayPrefs.mm
   ui/core/PSMaterialColor.cpp
   ui/core/PSMaterialTheme.cpp
   ui/core/PSOverlayShell.cpp
   ui/core/PSOverlayTheme.cpp
   ui/core/PSOverlayWalkthrough.cpp
   ui/core/PSWalkthrough.cpp
   ui/core/PSOverlayThemeFiles.cpp
   ui/core/PSRecordingOptions.cpp
   ui/pages/PSAboutPage.cpp
   ui/pages/PSHomePage.mm
   ui/pages/PSLegacyPage.mm
   ui/pages/PSLogPage.cpp
   ui/pages/PSPresetsPage.mm
   ui/pages/PSRecordingControls.mm
   ui/pages/PSSettingsPage.cpp
   ui/pages/PSSimpleEffectList.cpp
   ui/pages/PSSimplePage.mm
   ui/panels/PSAOPanel.cpp
   ui/panels/PSAutoExposurePanel.cpp
   ui/panels/PSColorPanel.cpp
   ui/panels/PSDebandPanel.cpp
   ui/panels/PSDoFPanel.cpp
   ui/panels/PSFlarePanel.cpp
   ui/panels/PSGodRayPanel.cpp
   ui/panels/PSGIPanel.cpp
   ui/panels/PSLutPanel.mm
   ui/panels/PSNeuralPanel.cpp
   ui/panels/PSPanelRegistry.mm
   ui/panels/PSRimLightPanel.cpp
   ui/panels/PSSharpenPanel.cpp
   ui/panels/PSSRPanel.cpp
   ui/widgets/PSMaterialWidgets.cpp
   ui/widgets/PSReShadeWidgets.cpp
   ui/widgets/PSParamWidgets.cpp
   ui/PSOverlay.mm
   ui/PSUI.mm
   ${PRISMSHADE_LOADER_ENTRY_SOURCES}
   "${PRISMSHADE_SHADER_HEADER}"
   ${PRISMSHADE_EMBEDDED_FONT_SOURCES}
)

add_dependencies(PrismShade prismshade_shaders prismshade_neural_weights)

target_include_directories(PrismShade PRIVATE
   "${PRISMSHADE_GENERATED_DIRECTORY}"
   engine
   engine/api
   engine/config
   engine/diagnostics
   engine/effects/color
   engine/effects/ao
   engine/effects/dof
   engine/effects/exposure
   engine/effects/gi
   engine/geometry
   engine/hooking
   engine/gameprofile
   engine/hooks/scheduler
   engine/lut
   engine/neural
   engine/params
   engine/framegen
   engine/render
   engine/renderpass
   engine/runtime
   engine/scenedetect
   engine/shader
   third_party/imgui
   ui
   ui/core
   ui/pages
   ui/panels
   ui/widgets
)

target_compile_definitions(PrismShade PRIVATE
   $<$<BOOL:${PRISMSHADE_PROBE_BUILD}>:PRISMSHADE_PROBE_BUILD=1>
)

target_compile_options(PrismShade PRIVATE
   -fvisibility=hidden
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

# Tuned for the oldest Apple silicon Roblox runs on: an M2 target lets the
# compiler use ARMv8.6 instructions (BF16, I8MM) that fault on an M1. Only the
# arm64 slice takes it, and a build without that slice has no use for the flag.
if("arm64" IN_LIST PRISMSHADE_ARCHITECTURES)
   target_compile_options(PrismShade PRIVATE
      $<$<CONFIG:Release,RelWithDebInfo>:-Xarch_arm64;-mcpu=apple-m1>
   )
endif()

set_source_files_properties(
   third_party/imgui/backends/imgui_impl_metal.mm
   PROPERTIES COMPILE_OPTIONS "-w"
)

prismshade_apply_warnings(PrismShade)

target_link_libraries(PrismShade PRIVATE
   prismshade_clip
   prismshade_fx
   prismshade_imgui
   "-framework AVFoundation"
   "-framework CoreMedia"
   "-framework CoreVideo"
   "-framework VideoToolbox"
   "-framework Foundation"
   "-framework Cocoa"
   "-framework QuartzCore"
   "-framework Metal"
   "-weak_framework MetalFX"
   "-framework CoreGraphics"
   "-framework ImageIO"
   "-framework UniformTypeIdentifiers"
)

set_target_properties(PrismShade PROPERTIES
   PREFIX ""
   SUFFIX ".dylib"
   LIBRARY_OUTPUT_DIRECTORY "${PRISMSHADE_ARTIFACT_DIRECTORY}"
   INSTALL_NAME_DIR "@rpath"
   INTERPROCEDURAL_OPTIMIZATION_RELEASE ON
   INTERPROCEDURAL_OPTIMIZATION_RELWITHDEBINFO ON
   CXX_VISIBILITY_PRESET hidden
   VISIBILITY_INLINES_HIDDEN ON
)

set_target_properties(prismshade_imgui PROPERTIES
   CXX_VISIBILITY_PRESET hidden
   VISIBILITY_INLINES_HIDDEN ON
)

# Renders frames captured in the game with the same ReShade FX runtime, outside
# Roblox, for the launcher's clip editor.
add_executable(prismshade-render
   tools/render/PSRenderHost.mm
   tools/render/PSRenderFrame.mm
   tools/render/PSRenderExport.mm
   tools/render/PSRenderPoster.mm
   tools/render/PSRenderProbe.mm
   tools/render/PSRenderServe.mm
   tools/render/PSClipFrames.mm
   tools/render/PSClipReader.mm
   tools/render/PSExportPlan.cpp
   tools/render/PSExportWriter.mm
   tools/render/PSLookSettings.mm
   engine/reshade/PSFXRuntime.mm
   engine/render/PSSteady.mm
   engine/diagnostics/PSDiagnostics.mm
   engine/gameprofile/PSGameProfile.cpp
   ui/pages/PSSimpleEffectList.cpp
)

target_include_directories(prismshade-render PRIVATE engine/diagnostics engine/gameprofile engine/render ui/pages)

target_compile_options(prismshade-render PRIVATE
   -fvisibility=hidden
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade-render)

target_link_libraries(prismshade-render PRIVATE
   prismshade_fx
   prismshade_clip
   "-framework AVFoundation"
   "-framework CoreGraphics"
   "-framework CoreMedia"
   "-framework CoreVideo"
   "-framework Foundation"
   "-framework ImageIO"
   "-framework Metal"
   "-framework MetalPerformanceShaders"
   "-framework UniformTypeIdentifiers"
   "-framework VideoToolbox"
)

set_target_properties(prismshade-render PROPERTIES
   RUNTIME_OUTPUT_DIRECTORY "${PRISMSHADE_ARTIFACT_DIRECTORY}"
)

if(BUILD_TESTING)
   add_subdirectory(tests)
endif()

add_executable(prismshade_contract_tests
   unit/PSContractTests.mm
   ../engine/config/PSConfigValue.cpp
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/effects/color/PSColorMath.cpp
   ../engine/effects/color/PSGradeResolver.cpp
   ../engine/geometry/PSGeometryMath.cpp
   ../engine/lut/PSLutCube.cpp
   ../engine/lut/PSLutGrid.cpp
   ../engine/lut/PSLutImage.cpp
   ../engine/hooks/scheduler/PSSchedulerSignature.cpp
   ../engine/params/PSParamDefaults.mm
   ../engine/params/PSParamStore.mm
   ../engine/renderpass/PSProbeTexel.mm
   ../engine/scenedetect/PSSceneSignature.cpp
   ../ui/core/PSInputCapture.cpp
)

target_include_directories(prismshade_contract_tests PRIVATE
   ../engine
   ../engine/api
   ../engine/config
   ../engine/diagnostics
   ../engine/effects/color
   ../engine/geometry
   ../engine/lut
   ../engine/neural
   ../engine/hooks/scheduler
   ../engine/params
   ../engine/renderpass
   ../engine/scenedetect
   ../ui/core
)

target_compile_options(prismshade_contract_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

target_compile_definitions(prismshade_contract_tests PRIVATE
   PS_TEST_FIXTURE_DIRECTORY="${CMAKE_CURRENT_SOURCE_DIR}/fixtures"
)

prismshade_apply_warnings(prismshade_contract_tests)

target_link_libraries(prismshade_contract_tests PRIVATE "-framework Foundation")

add_test(NAME prismshade_contracts COMMAND prismshade_contract_tests)

# Saves and loads real config files. CFFIXED_USER_HOME moves NSHomeDirectory into
# the build tree; the tests refuse to run without it.
add_executable(prismshade_config_tests
   unit/PSConfigTests.mm
   ../engine/config/PSConfig.mm
   ../engine/config/PSConfigValue.cpp
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/gameprofile/PSGameProfile.cpp
   ../engine/params/PSParamDefaults.mm
   ../engine/params/PSParamStore.mm
)

target_include_directories(prismshade_config_tests PRIVATE
   ../engine
   ../engine/api
   ../engine/config
   ../engine/diagnostics
   ../engine/gameprofile
   ../engine/lut
   ../engine/params
)

target_compile_options(prismshade_config_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_config_tests)

target_link_libraries(prismshade_config_tests PRIVATE "-framework Foundation")

add_test(NAME prismshade_config COMMAND prismshade_config_tests)

set_tests_properties(prismshade_config PROPERTIES
   ENVIRONMENT "CFFIXED_USER_HOME=${CMAKE_CURRENT_BINARY_DIR}/config-home"
)

# Runs each scenario in a child process of its own, since a session journal can only
# begin once per process and the exit cases need a real exit.
add_executable(prismshade_diagnostics_tests
   unit/PSDiagnosticsTests.mm
   ../engine/diagnostics/PSDiagnostics.mm
)

target_include_directories(prismshade_diagnostics_tests PRIVATE
   ../engine/diagnostics
)

target_compile_options(prismshade_diagnostics_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

# The cases the launcher's log scrubber is held to as well.
target_compile_definitions(prismshade_diagnostics_tests PRIVATE
   PS_FIXTURES_DIRECTORY="${CMAKE_CURRENT_SOURCE_DIR}/fixtures"
)

prismshade_apply_warnings(prismshade_diagnostics_tests)

target_link_libraries(prismshade_diagnostics_tests PRIVATE "-framework Foundation")

add_test(NAME prismshade_diagnostics COMMAND prismshade_diagnostics_tests)

# Runs the depth-resolve probe on the machine's own GPU: the Max filter must return the
# written depth and the Min filter the cleared one, for the format Roblox uses.
add_executable(prismshade_depth_resolve_probe_tests
   unit/PSDepthResolveProbeTests.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/renderpass/PSDepthResolveProbe.mm
)

target_include_directories(prismshade_depth_resolve_probe_tests PRIVATE
   ../engine/diagnostics
   ../engine/renderpass
)

target_compile_options(prismshade_depth_resolve_probe_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_depth_resolve_probe_tests)

target_link_libraries(prismshade_depth_resolve_probe_tests PRIVATE
   "-framework Foundation"
   "-framework Metal"
)

add_test(NAME prismshade_depth_resolve_probe COMMAND prismshade_depth_resolve_probe_tests)

# Records a synthetic scene of known draws on the machine's own GPU through the geometry
# recorder's hooks, and checks the snapshot reports those counts and leaves out the encoders
# made inside an own-work bracket.
add_executable(prismshade_geometry_capture_tests
   unit/PSGeometryCaptureTests.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/geometry/PSGeometryCamera.cpp
   ../engine/geometry/PSGeometryCapture.mm
   ../engine/geometry/PSGeometryMath.cpp
   ../engine/geometry/PSGeometryScene.mm
)

target_include_directories(prismshade_geometry_capture_tests PRIVATE
   ../engine/diagnostics
   ../engine/geometry
   ../engine/render
)

target_compile_options(prismshade_geometry_capture_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_geometry_capture_tests)

target_link_libraries(prismshade_geometry_capture_tests PRIVATE
   "-framework Foundation"
   "-framework Metal"
)

add_test(NAME prismshade_geometry_capture COMMAND prismshade_geometry_capture_tests)

# The scene collector on the machine's own GPU: a Roblox-shaped synthetic scene whose accepted
# and refused draws are known, through the same hooks the game's encoders go through.
add_executable(prismshade_geometry_scene_tests
   unit/PSGeometrySceneTests.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/geometry/PSGeometryCamera.cpp
   ../engine/geometry/PSGeometryCapture.mm
   ../engine/geometry/PSGeometryMath.cpp
   ../engine/geometry/PSGeometryScene.mm
   ../engine/gameprofile/PSGameProfile.cpp
   ../engine/scenedetect/PSSceneDetect.mm
   ../engine/scenedetect/PSSceneSignature.cpp
)

target_include_directories(prismshade_geometry_scene_tests PRIVATE
   ../engine/gameprofile
   ../engine/diagnostics
   ../engine/geometry
   ../engine/render
   ../engine/scenedetect
)

target_compile_options(prismshade_geometry_scene_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_geometry_scene_tests)

target_link_libraries(prismshade_geometry_scene_tests PRIVATE
   "-framework Foundation"
   "-framework Metal"
)

add_test(NAME prismshade_geometry_scene COMMAND prismshade_geometry_scene_tests)

# The ray traced scene on the machine's own GPU: structures built from pooled buffers, a
# fragment shader casting rays into them, and the cache's budget, refusals and eviction.
add_executable(prismshade_ray_scene_check
   render/PSRaySceneCheck.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/geometry/PSGeometryCamera.cpp
   ../engine/render/PSRayScene.mm
   ../engine/reshade/PSFXSafety.cpp
)

target_include_directories(prismshade_ray_scene_check PRIVATE
   ../engine/diagnostics
   ../engine/geometry
   ../engine/render
   ../engine/reshade
)

target_compile_options(prismshade_ray_scene_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_ray_scene_check)

target_link_libraries(prismshade_ray_scene_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
)

add_test(NAME prismshade_ray_scene COMMAND prismshade_ray_scene_check)

# The ray traced reflections through the real kernels on the machine's own GPU: a floor and a
# pillar with the depth and march metadata the game would give them, hybrid against full, a world
# the depth disagrees with, and parts set aside and brought back.
add_executable(prismshade_ray_reflections_check
   render/PSRayReflectionsCheck.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/geometry/PSGeometryCamera.cpp
   ../engine/params/PSParamDefaults.mm
   ../engine/render/PSFullscreenPass.mm
   ../engine/render/PSPipelineBuilder.mm
   ../engine/render/PSRayReflections.mm
   ../engine/render/PSRayScene.mm
   ../engine/render/PSRenderPipelineSet.mm
   ../engine/render/PSRenderTarget.mm
   ../engine/reshade/PSFXSafety.cpp
)

add_dependencies(prismshade_ray_reflections_check prismshade_shaders)

target_include_directories(prismshade_ray_reflections_check PRIVATE
   "${PRISMSHADE_GENERATED_DIRECTORY}"
   ../engine
   ../engine/api
   ../engine/diagnostics
   ../engine/geometry
   ../engine/params
   ../engine/render
   ../engine/reshade
   ../engine/shader
)

target_compile_options(prismshade_ray_reflections_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_ray_reflections_check)

target_link_libraries(prismshade_ray_reflections_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
   "-framework QuartzCore"
)

add_test(NAME prismshade_ray_reflections COMMAND prismshade_ray_reflections_check)

# The trained neural lighting pass through its real Metal kernels: a synthetic color/depth frame,
# the embedded checkpoint, temporal history, and disabled/invalid-camera fail-open controls.
add_executable(prismshade_neural_check
   render/PSNeuralCheck.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/neural/PSNeuralEffect.mm
   ../engine/params/PSParamDefaults.mm
   ../engine/render/PSFullscreenPass.mm
   ../engine/render/PSPipelineBuilder.mm
   ../engine/render/PSRenderPipelineSet.mm
   ../engine/render/PSRenderTarget.mm
)
add_dependencies(prismshade_neural_check prismshade_shaders prismshade_neural_weights)
target_include_directories(prismshade_neural_check PRIVATE
   "${PRISMSHADE_GENERATED_DIRECTORY}"
   ../engine
   ../engine/api
   ../engine/diagnostics
   ../engine/neural
   ../engine/params
   ../engine/render
   ../engine/shader
)
target_compile_definitions(prismshade_neural_check PRIVATE
   PS_NEURAL_FIXTURE_DIRECTORY="${CMAKE_CURRENT_SOURCE_DIR}/fixtures/neural"
)
target_compile_options(prismshade_neural_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)
prismshade_apply_warnings(prismshade_neural_check)
target_link_libraries(prismshade_neural_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
   "-framework QuartzCore"
)
add_test(NAME prismshade_neural COMMAND prismshade_neural_check)

# Frame generation on the machine's GPU against a traced scene's halfway frame. Passes with
# a note on a Mac without macOS 26 or MetalFX frame interpolation.
add_executable(prismshade_frame_gen_check
   render/PSFrameGenCheck.mm
   ../engine/render/PSFrameGen.mm
)

target_include_directories(prismshade_frame_gen_check PRIVATE
   ../engine/render
)

target_compile_options(prismshade_frame_gen_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_frame_gen_check)

target_link_libraries(prismshade_frame_gen_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
   "-weak_framework MetalFX"
)

add_test(NAME prismshade_frame_gen COMMAND prismshade_frame_gen_check)

# Steady effects on the machine's GPU: a dithered darkening smoothed in the image without
# leaking across a depth edge, and over time without a trail when the camera moves.
add_executable(prismshade_steady_check
   render/PSSteadyCheck.mm
   ../engine/render/PSSteady.mm
)

target_include_directories(prismshade_steady_check PRIVATE
   ../engine/render
)

target_compile_options(prismshade_steady_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_steady_check)

target_link_libraries(prismshade_steady_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
)

add_test(NAME prismshade_steady COMMAND prismshade_steady_check)

# CPU only: the camera recovered from a game's view-projection matrix, and the transforms
# the ray traced scene is built from.
add_executable(prismshade_geometry_camera_tests
   unit/PSGeometryCameraTests.cpp
   ../engine/geometry/PSGeometryCamera.cpp
)

target_include_directories(prismshade_geometry_camera_tests PRIVATE
   ../engine/geometry
   ../engine/render
)

prismshade_apply_warnings(prismshade_geometry_camera_tests)

add_test(NAME prismshade_geometry_camera COMMAND prismshade_geometry_camera_tests)

add_executable(prismshade_game_profile_tests
   unit/PSGameProfileTests.cpp
   ../engine/gameprofile/PSGameProfile.cpp
)

target_include_directories(prismshade_game_profile_tests PRIVATE
   ../engine/gameprofile
)

prismshade_apply_warnings(prismshade_game_profile_tests)

add_test(NAME prismshade_game_profile COMMAND prismshade_game_profile_tests)

add_executable(prismshade_depth_convention_tests
   unit/PSDepthConventionTests.cpp
   ../engine/gameprofile/PSDepthConvention.cpp
)

target_include_directories(prismshade_depth_convention_tests PRIVATE
   ../engine/gameprofile
)

prismshade_apply_warnings(prismshade_depth_convention_tests)

add_test(NAME prismshade_depth_convention COMMAND prismshade_depth_convention_tests)

add_executable(prismshade_fx_input_dump_tests
   unit/PSFXInputDumpTests.cpp
   ../engine/diagnostics/PSFXInputDumpFiles.cpp
)

target_include_directories(prismshade_fx_input_dump_tests PRIVATE
   ../engine/diagnostics
)

prismshade_apply_warnings(prismshade_fx_input_dump_tests)

add_test(NAME prismshade_fx_input_dump COMMAND prismshade_fx_input_dump_tests)

add_executable(prismshade_gpu_watchdog_tests
   unit/PSGpuWatchdogTests.cpp
   ../engine/gameprofile/PSGpuWatchdogLogic.cpp
)

target_include_directories(prismshade_gpu_watchdog_tests PRIVATE
   ../engine/gameprofile
)

prismshade_apply_warnings(prismshade_gpu_watchdog_tests)

add_test(NAME prismshade_gpu_watchdog COMMAND prismshade_gpu_watchdog_tests)

add_executable(prismshade_lut_tests
   unit/PSLutTests.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/lut/PSLut.mm
   ../engine/lut/PSLutCube.cpp
   ../engine/lut/PSLutGrid.cpp
   ../engine/lut/PSLutImage.cpp
   ../engine/params/PSParamDefaults.mm
   ../engine/params/PSParamStore.mm
)

target_include_directories(prismshade_lut_tests PRIVATE
   ../engine
   ../engine/api
   ../engine/diagnostics
   ../engine/lut
   ../engine/params
   ../engine/render
)

target_compile_options(prismshade_lut_tests PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_lut_tests)

target_link_libraries(prismshade_lut_tests PRIVATE
   "-framework CoreGraphics"
   "-framework Foundation"
   "-framework ImageIO"
   "-framework Metal"
   "-framework QuartzCore"
)

add_test(NAME prismshade_lut COMMAND prismshade_lut_tests)

set_tests_properties(prismshade_lut PROPERTIES
   ENVIRONMENT "CFFIXED_USER_HOME=${CMAKE_CURRENT_BINARY_DIR}/lut-home"
)

# Renders synthetic scenes through the built-in depth effects on the GPU, so it
# is a host tool rather than a ctest, like the ReShade FX runtime check.
add_executable(prismshade_effect_check
   render/PSEffectCheck.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/effects/ao/PSAOEffect.mm
   ../engine/effects/color/PSColorMath.cpp
   ../engine/effects/color/PSGradeResolver.cpp
   ../engine/effects/dof/PSDoFEffect.mm
   ../engine/effects/dof/PSDoFFocusEffect.mm
   ../engine/effects/exposure/PSAutoExposureEffect.mm
   ../engine/effects/gi/PSGIEffect.mm
   ../engine/params/PSParamDefaults.mm
   ../engine/render/PSFullscreenPass.mm
   ../engine/render/PSPipelineBuilder.mm
   ../engine/render/PSRenderPipelineSet.mm
   ../engine/render/PSRenderTarget.mm
)

add_dependencies(prismshade_effect_check prismshade_shaders)

target_include_directories(prismshade_effect_check PRIVATE
   "${PRISMSHADE_GENERATED_DIRECTORY}"
   ../engine
   ../engine/api
   ../engine/diagnostics
   ../engine/effects/ao
   ../engine/effects/color
   ../engine/effects/dof
   ../engine/effects/exposure
   ../engine/effects/gi
   ../engine/params
   ../engine/render
   ../engine/renderpass
   ../engine/shader
)

target_compile_options(prismshade_effect_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_effect_check)

target_link_libraries(prismshade_effect_check PRIVATE
   "-framework Foundation"
   "-framework Metal"
   "-framework QuartzCore"
)

find_package(Python3 REQUIRED COMPONENTS Interpreter)

add_test(
   NAME prismshade_shader_contract
   COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tools/verify_shader_contract.py"
      --cpu "${CMAKE_SOURCE_DIR}/engine/params/PSParams.h"
      --metal "${CMAKE_SOURCE_DIR}/engine/shader/shade.metal"
      --pipelines "${CMAKE_SOURCE_DIR}/engine/render/PSRenderPipelineSet.mm"
      --renderpass "${CMAKE_SOURCE_DIR}/engine/renderpass/PSRenderPass.mm"
)

add_test(
   NAME prismshade_repository_consistency
   COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/tools/verify_repository.py"
      --root "${CMAKE_SOURCE_DIR}"
)

add_executable(prismshade_overlay_preview preview/PSOverlayPreview.mm)

target_compile_options(prismshade_overlay_preview PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_overlay_preview)

target_link_libraries(prismshade_overlay_preview PRIVATE
   "-framework Cocoa"
   "-framework ImageIO"
   "-framework Metal"
   "-framework QuartzCore"
   "-framework UniformTypeIdentifiers"
)

add_executable(prismshade_fx_check fx/PSFXCheck.mm)

target_compile_options(prismshade_fx_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_fx_check)

target_link_libraries(prismshade_fx_check PRIVATE
   prismshade_fx
)

# Corrupts real effects, presets and textures and feeds them to the compiler,
# uniform store and texture loader. Meaningful under the asan profile; it needs
# the devs' local corpus, so it is not a ctest.
add_executable(prismshade_fx_fuzz fx/PSFXFuzz.cpp)

prismshade_apply_warnings(prismshade_fx_fuzz)

target_link_libraries(prismshade_fx_fuzz PRIVATE
   prismshade_fx
)

# Corrupts real fonts and feeds them to the overlay's font check, stb_truetype and an
# ImGui atlas. Meaningful under the asan profile; its inputs are the Mac's own fonts, so
# it is not a ctest.
add_executable(prismshade_font_fuzz
   fonts/PSFontFuzz.cpp
   ../ui/core/PSFontCheck.cpp
)

target_include_directories(prismshade_font_fuzz PRIVATE ../ui/core)

prismshade_apply_warnings(prismshade_font_fuzz)

target_link_libraries(prismshade_font_fuzz PRIVATE
   prismshade_imgui
)

# Compares the pixels small effects produce with ReShade's semantics. It
# renders on the GPU, so it is a host tool rather than a ctest.
add_executable(prismshade_fx_semantics_check fx/PSFXSemanticsCheck.mm)

target_compile_options(prismshade_fx_semantics_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_fx_semantics_check)

target_link_libraries(prismshade_fx_semantics_check PRIVATE
   prismshade_fx
)

add_executable(prismshade_fx_runaway_probe fx/PSFXRunawayProbe.mm)

target_compile_options(prismshade_fx_runaway_probe PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

target_link_libraries(prismshade_fx_runaway_probe PRIVATE
   prismshade_fx
)

# The runtime is part of the injected library; the check builds it with the
# one diagnostics unit it needs so it runs on the host.
add_executable(prismshade_fx_runtime_check
   fx/PSFXRuntimeCheck.mm
   ../engine/reshade/PSFXRuntime.mm
   ../engine/render/PSSteady.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/gameprofile/PSGameProfile.cpp
)

target_include_directories(prismshade_fx_runtime_check PRIVATE ../engine/diagnostics ../engine/gameprofile ../engine/render)

target_compile_options(prismshade_fx_runtime_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_fx_runtime_check)

target_link_libraries(prismshade_fx_runtime_check PRIVATE
   prismshade_fx
)

# Renders a fixed image and depth through the effects runtime for offline comparison. A host
# tool like the checks above, since it needs a Metal device.
add_executable(prismshade_fx_reference_render
   fx/PSFXReferenceRender.mm
   ../engine/reshade/PSFXRuntime.mm
   ../engine/render/PSSteady.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/gameprofile/PSGameProfile.cpp
)

target_include_directories(prismshade_fx_reference_render PRIVATE ../engine/diagnostics ../engine/gameprofile ../engine/render)

target_compile_options(prismshade_fx_reference_render PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_fx_reference_render)

target_link_libraries(prismshade_fx_reference_render PRIVATE
   prismshade_fx
)

# CPU only: presets, INI, uniforms and compiler guards. No Metal device.
add_executable(prismshade_fx_unit_tests unit/PSFXUnitTests.cpp)

prismshade_apply_warnings(prismshade_fx_unit_tests)

target_link_libraries(prismshade_fx_unit_tests PRIVATE
   prismshade_fx
)

add_test(NAME prismshade_fx_units COMMAND prismshade_fx_unit_tests)

# Records synthetic frames through the game's recorder on the GPU and decodes the clip.
# A host tool like the effect checks, since it needs a Metal device and a video encoder.
add_executable(prismshade_recorder_check
   render/PSRecorderCheck.mm
   ../engine/diagnostics/PSDiagnostics.mm
   ../engine/recording/PSRecorder.mm
)

target_include_directories(prismshade_recorder_check PRIVATE
   "${PRISMSHADE_GENERATED_DIRECTORY}"
   ../engine/diagnostics
   ../engine/render
)

target_compile_options(prismshade_recorder_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

prismshade_apply_warnings(prismshade_recorder_check)

target_link_libraries(prismshade_recorder_check PRIVATE
   prismshade_clip
   "-framework AVFoundation"
   "-framework CoreMedia"
   "-framework CoreVideo"
   "-framework Metal"
   "-framework VideoToolbox"
)

# Exports a synthetic recording with prismshade-render and decodes the videos, and stops
# the export writer itself while it finishes. A host tool like the recorder check, since
# it needs a Metal device and the video encoders.
add_executable(prismshade_export_check
   render/PSExportCheck.mm
   ../tools/render/PSExportWriter.mm
)

target_include_directories(prismshade_export_check PRIVATE ../tools/render)

target_compile_options(prismshade_export_check PRIVATE
   $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

target_compile_definitions(prismshade_export_check PRIVATE
   PS_RENDER_TOOL_PATH="$<TARGET_FILE:prismshade-render>"
)

add_dependencies(prismshade_export_check prismshade-render)

prismshade_apply_warnings(prismshade_export_check)

target_link_libraries(prismshade_export_check PRIVATE
   prismshade_clip
   "-framework AVFoundation"
   "-framework CoreGraphics"
   "-framework CoreMedia"
   "-framework CoreVideo"
   "-framework ImageIO"
   "-framework VideoToolbox"
)

# CPU only: the recording folder format, as the game writes it and the editor reads it.
add_executable(prismshade_clip_unit_tests unit/PSClipTests.cpp)

prismshade_apply_warnings(prismshade_clip_unit_tests)

target_link_libraries(prismshade_clip_unit_tests PRIVATE
   prismshade_clip
)

add_test(NAME prismshade_clip_units COMMAND prismshade_clip_unit_tests)

# CPU only: what an export renders and writes, worked out before anything is decoded.
add_executable(prismshade_export_unit_tests
   unit/PSExportPlanTests.cpp
   ../tools/render/PSExportPlan.cpp
)

target_include_directories(prismshade_export_unit_tests PRIVATE ../tools/render)

prismshade_apply_warnings(prismshade_export_unit_tests)

target_link_libraries(prismshade_export_unit_tests PRIVATE
   prismshade_clip
   prismshade_fx
)

add_test(NAME prismshade_export_units COMMAND prismshade_export_unit_tests)

# Overlay logic without ImGui or Metal.
add_executable(prismshade_ui_unit_tests
   unit/PSUIUnitTests.cpp
   ../ui/core/PSHeldInput.cpp
   ../ui/core/PSRecordingOptions.cpp
   ../ui/core/PSShortcuts.cpp
   ../ui/core/PSWalkthrough.cpp
   ../ui/pages/PSSimpleEffectList.cpp
)

target_include_directories(prismshade_ui_unit_tests PRIVATE ../ui/core ../ui/pages ../ui/widgets)

prismshade_apply_warnings(prismshade_ui_unit_tests)

target_link_libraries(prismshade_ui_unit_tests PRIVATE
   prismshade_clip
)

add_test(NAME prismshade_ui_units COMMAND prismshade_ui_unit_tests)

# The Material 3 colour maths: HCT, tonal palettes and the baseline scheme.
add_executable(prismshade_material_color_tests
   unit/PSMaterialColorTests.cpp
   ../ui/core/PSMaterialColor.cpp
)

target_include_directories(prismshade_material_color_tests PRIVATE ../ui/core)

prismshade_apply_warnings(prismshade_material_color_tests)

add_test(NAME prismshade_material_color COMMAND prismshade_material_color_tests)

# Overlay layout through ImGui with no renderer: whether windows settle in size.
add_executable(prismshade_ui_layout_tests
   unit/PSUILayoutTests.cpp
   ../ui/core/PSAttribution.cpp
   ../ui/core/PSMaterialColor.cpp
   ../ui/core/PSMaterialTheme.cpp
   ../ui/core/PSOverlayShell.cpp
   ../ui/core/PSOverlayTheme.cpp
   ../ui/core/PSOverlayWalkthrough.cpp
   ../ui/core/PSWalkthrough.cpp
   ../ui/widgets/PSMaterialWidgets.cpp
   ../ui/widgets/PSReShadeWidgets.cpp
)

target_include_directories(prismshade_ui_layout_tests PRIVATE ../ui/core ../ui/pages ../ui/widgets)

prismshade_apply_warnings(prismshade_ui_layout_tests)

target_link_libraries(prismshade_ui_layout_tests PRIVATE
   prismshade_imgui
)

add_test(NAME prismshade_ui_layout COMMAND prismshade_ui_layout_tests)

# The overlay's check of font files and the stb_truetype changes it relies on.
add_executable(prismshade_font_check_tests
   unit/PSFontCheckTests.cpp
   ../ui/core/PSFontCheck.cpp
)

target_include_directories(prismshade_font_check_tests PRIVATE ../ui/core ../third_party/imgui)

target_compile_definitions(prismshade_font_check_tests PRIVATE
   PS_SOURCE_DIRECTORY="${PROJECT_SOURCE_DIR}"
)

prismshade_apply_warnings(prismshade_font_check_tests)

add_test(NAME prismshade_font_check COMMAND prismshade_font_check_tests)

# Persistent mode (ADR 0058): the load command tool and the dyld-insert loader's persist,
# unpersist and persistent-status commands, against toy programs and a fake Roblox bundle. They
# build with the Xcode compiler and sign ad hoc, and never touch a real client.
add_test(
   NAME prismshade_loadcmd
   COMMAND bash ${PROJECT_SOURCE_DIR}/tests/loaders/loadcmd_check.sh
      ${PROJECT_SOURCE_DIR}/build/loaders/dyld-insert/loadcmd.pl
)

add_test(
   NAME prismshade_persistent_loader
   COMMAND bash ${PROJECT_SOURCE_DIR}/tests/loaders/persistent_loader_check.sh
      ${PROJECT_SOURCE_DIR}/build/loaders/dyld-insert/loader.sh
)

function(prismshade_compile_library)
   cmake_parse_arguments(SHADER "" "TARGET;SOURCE;GENERATED_DIRECTORY;ARTIFACT_DIRECTORY" "DEPENDS" ${ARGN})

   foreach(required TARGET SOURCE GENERATED_DIRECTORY ARTIFACT_DIRECTORY)
      if(NOT SHADER_${required})
         message(FATAL_ERROR "prismshade_compile_library requires ${required}")
      endif()
   endforeach()

   find_program(XCRUN_EXECUTABLE xcrun REQUIRED)
   find_program(XXD_EXECUTABLE xxd REQUIRED)

   set(shader_air "${SHADER_ARTIFACT_DIRECTORY}/PrismShade.air")
   set(shader_library "${SHADER_ARTIFACT_DIRECTORY}/PrismShade.metallib")
   set(shader_header "${SHADER_GENERATED_DIRECTORY}/shade_library.h")
   get_filename_component(shader_include_directory "${SHADER_SOURCE}" DIRECTORY)

   add_custom_command(
      OUTPUT "${shader_air}"
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${SHADER_ARTIFACT_DIRECTORY}"
      COMMAND "${XCRUN_EXECUTABLE}" -sdk macosx metal -mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}
              -I "${shader_include_directory}" -c "${SHADER_SOURCE}" -o "${shader_air}"
      DEPENDS "${SHADER_SOURCE}" ${SHADER_DEPENDS}
      VERBATIM
   )

   add_custom_command(
      OUTPUT "${shader_library}"
      COMMAND "${XCRUN_EXECUTABLE}" -sdk macosx metallib "${shader_air}" -o "${shader_library}"
      DEPENDS "${shader_air}"
      VERBATIM
   )

   add_custom_command(
      OUTPUT "${shader_header}"
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${SHADER_GENERATED_DIRECTORY}"
      COMMAND "${XXD_EXECUTABLE}" -i -n kPSShaderLibrary "${shader_library}" "${shader_header}"
      DEPENDS "${shader_library}"
      VERBATIM
   )

   add_custom_target(${SHADER_TARGET} ALL DEPENDS "${shader_header}" "${shader_library}")

   set(PRISMSHADE_SHADER_HEADER "${shader_header}" PARENT_SCOPE)
   set(PRISMSHADE_SHADER_LIBRARY "${shader_library}" PARENT_SCOPE)
endfunction()

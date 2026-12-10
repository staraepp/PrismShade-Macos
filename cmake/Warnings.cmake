function(prismshade_apply_warnings target)
   target_compile_options(${target} PRIVATE -Wall -Wextra)

   if(PRISMSHADE_STRICT_WARNINGS)
      target_compile_options(${target} PRIVATE
         -Wpedantic
         -Wconversion
         -Wshadow
         -Werror
         $<$<COMPILE_LANGUAGE:OBJCXX>:-Wno-c11-extensions>
      )
   endif()
endfunction()

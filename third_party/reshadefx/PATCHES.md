# Local changes to the vendored ReShade FX front end

Upstream: `https://github.com/crosire/reshade`, revision `7bf9de8b33bc`, `source/effect_*`.
Only the preprocessor, lexer, parser, symbol table and the SPIR-V code generator are
vendored. The D3D, DXIL, GLSL and HLSL generators are not.

## effect_preprocessor.cpp

Two edits in include resolution, each marked `PrismShade:` in the source, applied the same
way to `#include` and to `__has_include`:

1. Backslashes in an include name become forward slashes. Effects written on Windows spell
   paths as `".\MartysMods\mmx_global.fxh"`; on macOS the backslash is part of a file name,
   so every iMMERSE, METEOR, CobraFX, BaBa and smolbbsoop effect failed to find its headers.
2. An include that is still not found, and names a folder, is retried by its file name in
   the include paths, with a warning naming the file used. This covers packs that assume
   their files sit one folder below the shared headers (`"../ReShade.fxh"`). An include
   that ReShade would resolve is resolved identically.

## Hardening against malformed effects

Fuzzing the compiler with mutated corpus effects and hand-written pathological files found
inputs that crash the process or hit undefined behavior. Every edit is marked `PrismShade:`.
Effects that compile correctly compile to the same code.

- `effect_parser_stmt.cpp`: a file that ends inside a `switch` case is a syntax error.
  Before, the case block stayed open and `emit_switch` read past an empty instruction list.
- `effect_codegen_spirv.cpp`: `emit_switch` returns instead of reading an empty instruction
  list; its asserts are compiled out of release builds.
- `effect_parser.hpp`, `effect_parser_stmt.cpp`, `effect_parser_exp.cpp`: statement and
  expression nesting is limited to 4096 and 1024 levels and fails with an error beyond that.
  Tens of thousands of nested blocks or parentheses overflowed even a 64 MiB stack. An
  expression level costs several stack frames, hence its lower limit.
- `effect_preprocessor.cpp`: `#if` arithmetic wraps as two's complement, shift counts are
  taken modulo 32, `x / -1` and `x % -1` do not overflow, and division and modulo check
  their operand count before reading the divisor.
- `effect_lexer.cpp`: integer literals with more digits than fit wrap instead of
  overflowing. A float literal's exponent stops growing instead of overflowing; its value
  was never used, since the literal is read with `strtof_l` (below).
- `effect_codegen_spirv.cpp`: a global initializer that is not constant
  (`static float b = a * 2.0;`) emits code before the parser rejects it with X3011. Before
  the first function that code went through a null block and crashed the process; code
  generation now starts in block 0, where code outside any block already goes once a
  function has been left, and `define_variable` sends a function variable asked for
  outside a function there too.
- `effect_codegen_spirv.cpp`: in Performance Mode, each element of a scalar uniform array
  (`uniform float w[3] = { ... }`) becomes its own specialization constant. Upstream looked
  each element's literal value up as an instruction id and read past the instruction list,
  so a valid effect could crash or bind the wrong constant.
- `effect_codegen_spirv.cpp`: `semantic_to_location` reads an empty semantic, from a pass
  shader whose parameters lack semantics (reported as X3502), as an empty name with index 0
  instead of reading from before the string.
- `effect_expression.cpp`: constant folding saturates a float cast to int, and turns NaN
  into 0, as D3D's conversion and the ARM64 instruction do; shift counts are taken modulo
  32, as HLSL uses the low five bits.

Upstream `main` still had the null block, the scalar array lookup and the float cast when
these were fixed (checked 2026-09-26). The fuzzing that found them is an ASan and UBSan build
of `ms_fx_compile_on_large_stack` fed corpus effects with random truncations, deletions,
duplications, byte changes and inserted tokens; 36,000 mutated effects ran clean
afterwards. The generated Metal source of every corpus effect, in both modes, is
byte-identical before and after these edits.

## Narrow SV_Position inputs

`effect_codegen_spirv.cpp`, marked `PrismShade:`. HLSL lets a pixel shader read
`SV_Position` into fewer than four components (`in float pos : SV_POSITION` in
RSRetroArch's `NTSC_XOT.fx`), and upstream declares the `FragCoord` built-in with that
narrower type. SPIR-V requires `FragCoord` to be a `float4`, so SPIRV-Cross produced Metal
that assigned a `float4` to a `float` and failed to compile. Such an input is now declared
`float4` and its leading components are read, as HLSL reads them. Inputs declared `float4`
generate the same code as before.

## Float literals

`effect_lexer.cpp`, marked `PrismShade:`. Upstream reads a float literal with
`std::from_chars`, whose floating-point overloads Apple's C++ library provides only from
macOS 26, so the runtime could not be built for an older system. The literal is read with
`strtof_l` in the C locale instead, which also rounds correctly: the same text gives the
same float, whatever the process locale.

## Out parameters start at zero

`effect_parser_exp.cpp`, marked `PrismShade:`. A call passes each user-function argument through
a temporary, and a parameter declared only `out` is not copied in. A function that writes its
`out` parameter on some paths and not others (a ray march that sets `a = 1` only on a hit) left
the temporary undefined on the others, and SPIR-V, hence Metal, gave it whatever the register
held, often the value from a neighbouring pixel. A Direct3D build, which real ReShade 6.8.0
uses on Windows, reads it as zero. The temporary is now stored zero at the call, which makes
the two agree (ADR 0042). Effects whose `out` parameters are always written generate the same
result as before.

## Loops end after 16384 iterations

`effect_parser.hpp` and `effect_parser_stmt.cpp`, marked `PrismShade:`. Every `for`, `while`
and `do` loop gets a hidden `uint` counter, stored zero just before the loop and raised by one
in its continue block; the loop condition becomes `condition && counter < 16384`. A loop
whose count comes from data, such as qUINT MXAO's Auto sample count near the camera, would
otherwise keep the GPU busy until the game hung (ADR 0066).

- The counter is stored zero rather than given as an initializer because
  `define_variable` makes an initializer inside an entry point the variable's one-time
  initializer, which would not start an inner loop's count over.
- In a `do` loop the count goes up before it is compared, since the body has already run
  once, so every loop kind runs its body 16384 times at most.
- Raising the counter in the continue block, next to the loop's own step, keeps the loop in
  the form SPIRV-Cross writes as a plain `for`; raising it in the condition made SPIRV-Cross
  write `for (;;)` with a `break`, which the Metal compiler did not unroll, and cost up to a
  quarter of an effect's GPU time.

## compat/malloc.h

Not a patch. `effect_symbol_table.cpp` includes `<malloc.h>` for `alloca`, which Apple
declares in `<alloca.h>`. The shim sits on the library's private include path.

#pragma once

// effect_symbol_table.cpp includes <malloc.h> for alloca, which Apple
// declares in <alloca.h>. This shim sits on the private include path so the
// vendored source stays byte-identical to upstream.
#include <alloca.h>

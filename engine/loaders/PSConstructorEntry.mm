#include "PSBuildInfo.h"
#include "PSRuntime.h"

// Entry for loaders that map the dylib into the client before or during its
// startup, so dyld runs image constructors for it. The loader identity comes
// from the build so the load banner names the delivery path that was selected.
__attribute__((constructor))
static void ps_constructor_entry(void) {
   PSRuntimeStartInfo start_info = {};
   start_info.loader_name = PS_BUILD_LOADER;

   ps_runtime_start(&start_info);
}

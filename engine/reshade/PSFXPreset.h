#pragma once

#include <functional>
#include <string>
#include <vector>

#include "PSFXIni.h"

// Rebuilds a preset technique list ("Techniques" or "TechniqueSorting") from
// the techniques the runtime knows, in their current order. Entries `keep`
// accepts, such as those of effects that have not compiled yet, stay in the
// slot they held in `previous`; the known techniques fill the other slots, and
// known techniques new to the list go at the end. A save while effects are
// still loading therefore neither drops nor reorders them.
std::vector<std::string> ps_fx_merge_preset_list(const std::vector<std::string> &previous,
                                                 const std::vector<std::string> &known,
                                                 const std::function<bool(const std::string &)> &keep);

// A browser renames the second download of a file to "Name (1).fx". Returns the name without
// that suffix, and any other name as it was given.
std::string ps_fx_strip_download_suffix(const std::string &file_name);

struct PSFXRenamedFile {
   std::string preset_name;
   std::string library_name;
};

// A preset saved beside a renamed download names "Name (1).fx" in its technique lists and as
// its settings section, while the library holds "Name.fx". Each such name is rewritten to the
// library's file, in both lists and as the section. A name is left alone when the library has
// it as written, when the library lacks the plain file, or when the preset also names the plain
// file, so two different files are never merged. Returns the names it changed.
std::vector<PSFXRenamedFile> ps_fx_resolve_renamed_files(PSFXIni &preset, const std::vector<std::string> &library_files);

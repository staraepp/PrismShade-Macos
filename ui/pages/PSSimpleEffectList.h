#pragma once

#include <cstddef>
#include <string>
#include <vector>

// One technique, as the simple view's effect list needs it.
struct PSSimpleTechnique {
   size_t id = 0;
   bool enabled = false;
   // False for hidden techniques and for ones that switch themselves on,
   // which people can't turn on or off.
   bool listable = true;
};

// What the simple view knows when its effect list has nothing to show.
struct PSSimpleEmptyState {
   // The runtime has started: the game rendered a scene PrismShade recognised.
   bool started = false;
   // How long the page has been drawn without the runtime starting.
   double seconds_not_started = 0.0;
   size_t effect_count = 0;
   size_t compiling_count = 0;
   size_t failed_count = 0;
   size_t listed_count = 0;
};

// After this long with the overlay open and no scene recognised, the game is
// probably not in a place that renders one, or PrismShade did not recognise it.
constexpr double kPSSimpleSceneDoubtSeconds = 10.0;

// The line to draw where the effect list would be, saying why it is empty and
// what to do; empty when the list has entries.
std::string ps_simple_empty_notice(const PSSimpleEmptyState &state);

// The warning for a preset whose effects are not all there: the files no installed effect
// provides and the installed ones that failed to load, by name, so the file to add or the
// error to read is known without the advanced view. Empty when nothing is missing.
std::string ps_simple_preset_notice(const std::vector<std::string> &missing_files,
                                    const std::vector<std::string> &failed_files);

// A technique's GPU time a frame for the end of its row, such as "1.2 ms", or "<0.1 ms" below
// that. Empty while no time was measured: the times come only while the list shows, and stay
// zero on GPUs that cannot sample timestamps between passes.
std::string ps_simple_cost_text(double gpu_ms);

// The status line for the listed effects' GPU time a frame, naming the costliest when it takes a
// noticeable share. Empty while nothing was measured.
std::string ps_simple_total_cost_text(double total_ms, const std::string &costliest, double costliest_ms);

// The simple view lists the techniques the current preset uses: the ones on
// when it loaded and the ones turned on since. A technique turned off stays
// listed, so it can be turned back on, until another preset loads.
class PSSimpleEffectList {
public:
   // `techniques` is in render order. Returns the ids to list, in that order.
   const std::vector<size_t> &update(const std::string &preset, const std::vector<PSSimpleTechnique> &techniques);

private:
   std::string preset_;
   std::vector<size_t> used_;
   std::vector<size_t> shown_;
};

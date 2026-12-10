#pragma once

// ReShade's tabs, in ReShade's order, with PrismShade's legacy built-in
// effects after Home.
enum {
   PS_PAGE_HOME = 0,
   PS_PAGE_LEGACY = 1,
   PS_PAGE_SETTINGS = 2,
   PS_PAGE_STATISTICS = 3,
   PS_PAGE_LOG = 4,
   PS_PAGE_ABOUT = 5,
   PS_PAGE_COUNT = 6,
};

// Implemented by the overlay host. Switches pages on the next drawn frame.
void ps_overlay_request_page(int page);

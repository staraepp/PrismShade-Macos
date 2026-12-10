#pragma once

// Who makes PrismShade, shown quietly at the bottom of the overlay. The launcher and the games app
// carry the same words and address (launcher/src/attribution.ts, games/src/attribution.ts), and
// tools/verify_repository.py checks that each place still shows them.

#define PS_ATTRIBUTION_LEAD "Created and maintained by the people at"
#define PS_ATTRIBUTION_ADDRESS "discord.gg/prismshade"

// The whole line: "Created and maintained by the people at discord.gg/prismshade."
const char *ps_attribution_line(void);

// The height the overlay leaves at the bottom of its window for the line, for the width it is drawn in.
float ps_attribution_height(float width);

// Draws the line muted, centred when it fits and wrapped to the window when it does not.
void ps_attribution_draw(void);

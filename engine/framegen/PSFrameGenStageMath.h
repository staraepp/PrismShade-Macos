#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Whether frame generation should be running. It starts as soon as the game's average gap is a
// quarter longer than the display's, and it stops only when the game is within a twelfth of the
// display's rate, so a game hovering at the edge does not switch on and off. While it runs the
// game is not held to the display, so the gap it shows is what the game can really draw: the stop
// threshold sits low because a game that fell to half rate on the display's own pacing would
// otherwise stop it, speed up, and start it again. Below four averaged gaps or without a display
// period there is nothing to judge, so it is not running. A game slower than eight refreshes a
// frame is too slow to bridge.
int ps_framegen_should_run(int running_now, double mean_interval, double refresh_period);

// Whether a change the rule above wants may happen yet. The rule is judged on every present, and a
// game whose gap sits near the display's crosses it again and again, so a start has to be wanted for
// 0.4 s, a stop for 0.25 s, and a stage that has started runs for at least a second. `wanted_for` is
// how long the rule has asked for the change without a break, and `running_for` how long the stage
// has been running, ignored when it is not.
int ps_framegen_may_change(int running_now, double wanted_for, double running_for);

// How long behind the game the output runs, measured to the moment a picture is on the display. A
// picture can only be made between two real frames, so the output shows the moment one average
// gap, the lead the picture is made ahead of the display and a margin for the later frame to be
// drawn and analysed ago. The margin is half a refresh, or the time frames have lately taken from
// the game's present to being ready when that is longer, up to 0.12 s: a GPU that is behind makes
// frames ready late, and a picture asked for a moment whose frame is not ready yet can only hold
// the one before.
double ps_framegen_target_delay(double mean_interval, double refresh_period, double lead,
                                double ready_lag);

// The delay moved toward its target by at most a twentieth of a tick, so the pictures speed up or
// slow down by that much while it settles and never jump.
double ps_framegen_settle_delay(double delay, double target_delay, double tick);

// Where a moment falls in the timeline of captured frames. The times are ascending and there must
// be at least two. Sets index to the earlier frame of the pair around the moment and fraction to
// how far the moment is from it toward the later one, from zero to one. A moment before the first
// frame holds the first and one after the last holds the last. A pair further apart than
// longest_bridge is a hitch or a cut and is not blended: the earlier frame stays until the later
// one is due. Returns zero when there is no pair.
int ps_framegen_playout(const double *times, int count, double moment, double longest_bridge,
                        int *index, double *fraction);

#ifdef __cplusplus
}
#endif

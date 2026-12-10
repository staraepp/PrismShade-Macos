#pragma once

struct ImVec4;

void ps_param_widgets_set_scale(float scale);
float ps_param_widgets_scale(void);

float window_content_width(const char *window_name);
void clamp_next_window_to_viewport(float minimum_width);

float slot_value(int slot);
bool slot_flag(int slot);
void slot_label_right(const char *label);
void slot_checkbox(const char *label, int slot);
void slot_reset_on_right_click(int slot);
void slot_slider(const char *label, int slot, float low, float high, const char *format);
void slot_slider_int(const char *label, int slot, int low, int high);
void slot_combo(const char *label, int slot, const char *const *items, int count);
void slot_render_scale_combo(const char *label, int slot);
int preset_row(const char *id, const char *const *labels, int count);
bool section_header(const char *label);
bool feature_header_row(const char *label, int slot, const char *window_id,
                        bool *advanced_open, void (*reset)(void));
bool begin_advanced_window(const char *title, bool *open);
void stat_row(const char *label, const char *value, const ImVec4 *color);
void stat_row_fmt(const char *label, const ImVec4 *color, const char *format, ...);

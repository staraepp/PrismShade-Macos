#pragma once

double ps_render_grade_gpu_ms(void);
unsigned long long ps_render_grade_gpu_samples(void);

void ps_render_ae_state(float *ev, float *avg_luma);
void ps_render_dof_state(float *focus, float *measured);
void ps_render_deband_state(float *ramp_max_run, float *ramp_distinct, float *ramp_line_error);
void ps_render_godray_state(float *sun_x, float *sun_y, float *confidence,
                            float *measured_x, float *measured_y);

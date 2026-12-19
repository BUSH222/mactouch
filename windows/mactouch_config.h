// mactouch_config.h — constants of the macOS-shaped gesture recognizer (model v3).
// Ported 1:1 from analysis/recognizer.py DEFAULTS (MAPPING.md §3.3). Every number is a
// double, exactly as in the Python reference (Python floats are IEEE doubles).
#pragma once
#include <vector>

struct PointerGainKnot {
    double v_mm_s;   // finger speed (mm/s)
    double g;        // pointer gain (px per mm)
};

struct Config {
    // ── recognition ──
    // THIS CONFIG (macOS Clicking=0, and the user wants no tap-to-click). The tap paths are
    // ported for parity but stay disabled unless this is set.
    bool tap_to_click = false;
    bool two_finger_tap_right_click = true;
    bool click_two_fingers_right = true;   // MEASURED: two-finger physical click -> rdown
    // Two-finger (right) click with staggered fingers: a click pressed with ONE finger still
    // counts as right when the second finger lands within this delay of the first finger's
    // landing (macOS allows a small stagger; 0.2 s is a placeholder until measured on macOS;
    // 0 disables). While the decision is pending the left press is held back.
    double right_click_delay_ms = 200.0;

    double s_tap_mm = 0.85;        // pointer deadband / 1-finger slop
    double s_slop2_mm = 1.2;       // 2-finger tap slop (tap mode only)
    double s_scroll_mm = 1.0;      // 2-finger scroll engage (tap-on paths / pending-2)
    double v_scroll_mm_s = 5.0;    // scroll gate: per-finger EMA speed threshold
    double s_scroll_land_mm = 0.5; // scroll gate: per-finger displacement from landing
    double t_hold_ms = 350.0;      // 1-finger tap-hold-drag arming (tap mode only)
    double t_hold2_ms = 180.0;     // 2-finger tap-hold right-drag arming (tap mode only)
    double t_join_ms = 150.0;      // fingers landing within this window of the first finger
                                   // are co-owners (tap / click class only)

    // ── pointer scaling ──
    // (speed mm/s, px/mm), log-log interpolation, clamped at both ends
    std::vector<PointerGainKnot> pointer_gain_table = {
        {7.5, 3.61}, {22.5, 4.75}, {40.0, 5.61}, {65.0, 6.84}, {100.0, 8.17},
        {150.0, 11.77}, {225.0, 15.78}, {335.0, 21.31}, {500.0, 26.02},
    };

    // ── scroll scaling ──
    double scroll_gain_a = 1.228;          // px/mm = a * v^p  (v = centroid speed, mm/s)
    double scroll_gain_p = 0.378;
    double scroll_gain_min_px_per_mm = 4.0;
    double wheel_units_per_px = 40.0 / 10.06;  // Windows: 1 line = 40 units (3 lines/notch = 120);
                                               // macOS: 1 line = 10.06 px
    bool scroll_freeze_pointer = true;     // kept for parity (reference does not read it)

    // ── momentum ──
    bool momentum_enabled = true;
    double momentum_lambda = 3.90;              // 1/s
    double momentum_init_factor = 1.12;         // x last scroll delta
    double momentum_min_speed_mm_s = 80.0;      // no momentum below this centroid speed
    double momentum_stop_speed_units_s = 240.0; // stop below this (WHEEL units/s)
    double momentum_tick_ms = 16.7;             // ~60 Hz momentum ticks

    // ── misc ──
    int max_fingers_v1 = 2;  // n > 2 -> mode "other"
    // Units note: the recognizer emits WHEEL units where 120 = WHEEL_DELTA (one notch).
};

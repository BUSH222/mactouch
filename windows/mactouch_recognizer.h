// mactouch_recognizer.h — platform-free C++17 port of analysis/recognizer.py (model v3).
//
// Pure state machine over decoded 0x31 frames (mactouch_config.h constants). It emits an
// abstract Windows output stream ("ops") identical to the Python reference:
//
//   Move{dx,dy}   relative pointer counts (+dx = right, +dy = down)
//   LDown/LUp/RDown/RUp
//   VScroll{d}    WHEEL units (+ = wheel forward); HScroll{d} HWHEEL units (+ = tilt right)
//
// No Windows headers here: the same files build the offline selftest and the live engine.
#pragma once
#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <vector>

#include "mactouch_config.h"

struct Point {
    double x = 0.0, y = 0.0;
};

struct Touch {
    int id = 0;
    double x_mm = 0.0, y_mm = 0.0;
};

struct Frame {
    uint64_t t_ns = 0;
    bool click = false;
    std::vector<Touch> touches;   // only touches with state 0x80 (touching)
};

struct Op {
    enum Kind { Move, LDown, LUp, RDown, RUp, VScroll, HScroll } kind = Move;
    int dx = 0, dy = 0, d = 0;
    double t_ms = 0.0;      // relative to the first frame of the recognizer
    const char* why = "";   // short reason tag (logging only)
};

class Recognizer {
public:
    enum class Mode { Idle, Pending, Move, Scroll, Momentum, Other };

    explicit Recognizer(const Config& cfg = Config());

    // Feed one decoded frame; ops accumulate in ops().
    void feed_frame(const Frame& fr);
    // ~60 Hz momentum advance; call between frames and after the last frame.
    void tick(uint64_t t_ns);

    const std::vector<Op>& ops() const { return ops_; }
    Mode mode() const { return mode_; }
    const Config& cfg() const { return cfg_; }

    // Test/introspection accessors (not needed by the engine).
    bool has_track() const { return track_.has_value(); }
    int track() const { return track_ ? *track_ : -1; }

private:
    void emit(uint64_t t, Op::Kind kind, const char* why, int dx = 0, int dy = 0, int d = 0);
    void press(uint64_t t, bool right, const char* why);
    void release(uint64_t t, const char* why);
    void move_to(uint64_t t, const Point& p, const char* why);
    void scroll_by(uint64_t t, const Point& dc, const char* why);
    void begin(uint64_t t, int n, std::optional<Point> c);
    static std::optional<Point> centroid(const std::map<int, Point>& pos,
                                         const std::set<int>& ids);

    Config cfg_;

    Mode mode_ = Mode::Idle;
    int n_start_ = 0;                     // gesture class at start (owned finger count)
    std::set<int> owners_;                // co-owners within t_join_ms of the first finger
    std::optional<uint64_t> t_first_down_;
    std::map<int, std::pair<uint64_t, Point>> land_;  // id -> (t_land_ns, landing pos)
    std::optional<int> track_;            // driver finger id = TOPMOST finger
    std::optional<Point> anchor_;         // driver position when it became the driver
    std::optional<Point> last_move_;      // driver position at the last emission
    std::optional<Point> prev_tpos_;      // driver position in the previous frame
    std::optional<uint64_t> t_down_;
    std::optional<Point> origin_;
    double disp_ = 0.0;                   // pending-2: max owned-finger displacement (mm)
    double d1_ = 0.0;                     // pending-1: driver displacement from anchor (mm)
    bool armed_ = false;
    int held_ = 0;                        // 0 none, 1 left, 2 right
    int release_on_ = 0;                  // 0 none, 1 "click", 2 "lift"
    bool prev_click_ = false;
    bool pending_press_ = false;    // single-finger click edge waiting for a 2nd finger
    uint64_t pending_deadline_ = 0; // ... until this time (first finger landing + delay)
    std::set<int> scroll_ids_;            // fingers taking part in the current scroll
    std::optional<Point> last_c_;         // scroll centroid in the previous frame
    double acc_x_ = 0.0;
    double acc_y_ = 0.0;
    double acc_scroll_ = 0.0;
    double acc_hscroll_ = 0.0;
    double vtx_ = 0.0, vty_ = 0.0;        // smoothed driver velocity (mm/s)
    double vcx_ = 0.0, vcy_ = 0.0;        // smoothed scroll-centroid velocity (mm/s)
    double vel_pts_ = 0.0;                // momentum velocity (WHEEL units/s)
    std::map<int, double> speed_;         // per-finger EMA speed (mm/s)
    std::optional<std::map<int, Point>> prev_pos_;
    std::optional<uint64_t> mom_t_;
    std::optional<uint64_t> t0_;
    std::optional<uint64_t> prev_t_;
    std::vector<Op> ops_;
};

// Mirrors analysis/recognizer.py::run_frames: feeds frames in order, inserting momentum
// ticks (tick_ms, default cfg.momentum_tick_ms) before each frame while in momentum mode,
// and drains momentum after the last frame.
std::vector<Op> run_frames(const std::vector<Frame>& frames, const Config& cfg = Config(),
                           double tick_ms = 0.0);

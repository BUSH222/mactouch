// mactouch_recognizer.cpp — C++17 port of analysis/recognizer.py (model v3).
// Every rule below mirrors the Python reference statement for statement; the replay
// selftest (mactouch_recognizer_test.cpp) checks the totals against the Python output.
#include "mactouch_recognizer.h"

#include <cmath>

namespace {

// Python's math.hypot(x, y): CPython's vector_norm (Modules/mathmodule.c) for 2
// coordinates — scaled, compensated summation. Reproduced so the port matches the
// reference to the last bit where practical (std::hypot rounds differently).
double py_hypot2(double ax, double ay) {
    const double T27 = 134217729.0;  // ldexp(1.0, 27) + 1.0
    double coords[2] = {std::fabs(ax), std::fabs(ay)};
    double maxv = 0.0;
    bool found_nan = false;
    for (double v : coords) {
        if (std::isnan(v)) found_nan = true;
        if (v > maxv) maxv = v;
    }
    if (std::isinf(maxv)) return maxv;
    if (found_nan) return NAN;
    if (maxv == 0.0) return maxv;

    int max_e = 0;
    std::frexp(maxv, &max_e);
    double csum = 1.0, frac1 = 0.0, frac2 = 0.0, frac3 = 0.0;
    if (max_e >= -1023) {
        double scale = std::ldexp(1.0, -max_e);
        for (double c : coords) {
            double x = c * scale;
            double t = x * T27;
            double hi = t - (t - x);
            double lo = x - hi;
            double q, oldcsum;

            q = hi * hi;
            oldcsum = csum; csum += q; frac1 += (oldcsum - csum) + q;
            q = 2.0 * hi * lo;
            oldcsum = csum; csum += q; frac2 += (oldcsum - csum) + q;
            frac3 += lo * lo;
        }
        double h = std::sqrt(csum - 1.0 + (frac1 + frac2 + frac3));
        double t = h * T27;
        double hi = t - (t - h);
        double lo = h - hi;
        double q, oldcsum;
        q = -hi * hi;
        oldcsum = csum; csum += q; frac1 += (oldcsum - csum) + q;
        q = -2.0 * hi * lo;
        oldcsum = csum; csum += q; frac2 += (oldcsum - csum) + q;
        q = -lo * lo;
        oldcsum = csum; csum += q; frac3 += (oldcsum - csum) + q;
        double x = csum - 1.0 + (frac1 + frac2 + frac3);
        return (h + x / (2.0 * h)) / scale;
    }
    csum = 1.0;
    frac1 = 0.0;
    for (double c : coords) {
        double x = (c / maxv);
        x = x * x;
        double oldcsum = csum;
        csum += x;
        frac1 += (oldcsum - csum) + x;
    }
    return maxv * std::sqrt(csum - 1.0 + frac1);
}

double hypot2(double x, double y) { return py_hypot2(x, y); }

double pointer_gain(double v, const Config& cfg) {
    const auto& tab = cfg.pointer_gain_table;
    if (v <= tab.front().v_mm_s) return tab.front().g;
    if (v >= tab.back().v_mm_s) return tab.back().g;
    for (size_t i = 0; i + 1 < tab.size(); i++) {
        double v0 = tab[i].v_mm_s, g0 = tab[i].g;
        double v1 = tab[i + 1].v_mm_s, g1 = tab[i + 1].g;
        if (v0 <= v && v <= v1) {
            double w = (std::log(v) - std::log(v0)) / (std::log(v1) - std::log(v0));
            return std::exp(std::log(g0) + w * (std::log(g1) - std::log(g0)));
        }
    }
    return tab.back().g;
}

double scroll_gain(double v, const Config& cfg) {
    double vv = v < 1e-3 ? 1e-3 : v;
    double g = cfg.scroll_gain_a * std::pow(vv, cfg.scroll_gain_p);
    return g > cfg.scroll_gain_min_px_per_mm ? g : cfg.scroll_gain_min_px_per_mm;
}

double round2(double v) { return std::nearbyint(v * 100.0) / 100.0; }

}  // namespace

Recognizer::Recognizer(const Config& cfg) : cfg_(cfg) {}

// ───────────── helpers ─────────────
void Recognizer::emit(uint64_t t, Op::Kind kind, const char* why, int dx, int dy, int d) {
    Op o;
    o.kind = kind;
    o.dx = dx;
    o.dy = dy;
    o.d = d;
    o.why = why;
    o.t_ms = round2((double)((int64_t)t - (int64_t)(t0_ ? *t0_ : 0)) / 1e6);
    ops_.push_back(o);
}

void Recognizer::press(uint64_t t, bool right, const char* why) {
    held_ = right ? 2 : 1;
    emit(t, right ? Op::RDown : Op::LDown, why);
}

void Recognizer::release(uint64_t t, const char* why) {
    if (held_) {
        emit(t, held_ == 1 ? Op::LUp : Op::RUp, why);
        held_ = 0;
        release_on_ = 0;
    }
}

void Recognizer::move_to(uint64_t t, const Point& p, const char* why) {
    if (!last_move_) {
        last_move_ = p;
        return;
    }
    double speed = hypot2(vtx_, vty_);
    double g = pointer_gain(speed, cfg_);
    // pointer deltas in Windows screen convention (+dy = down); the pad frame is MT
    // up-positive, so y is negated
    acc_x_ += g * (p.x - last_move_->x);
    acc_y_ += -g * (p.y - last_move_->y);
    last_move_ = p;
    int dx = (int)acc_x_;
    int dy = (int)acc_y_;
    if (dx || dy) {
        acc_x_ -= dx;
        acc_y_ -= dy;
        emit(t, Op::Move, why, dx, dy);
    }
}

void Recognizer::scroll_by(uint64_t t, const Point& dc, const char* why) {
    double speed = hypot2(vcx_, vcy_);
    double g = scroll_gain(speed, cfg_);
    double u = cfg_.wheel_units_per_px;
    // Windows convention: finger up (dy>0) -> WHEEL negative; finger right (dx>0) -> HWHEEL negative
    acc_scroll_ += -u * g * dc.y;
    acc_hscroll_ += -u * g * dc.x;
    int d = (int)acc_scroll_;
    int h = (int)acc_hscroll_;
    if (d) {
        acc_scroll_ -= d;
        emit(t, Op::VScroll, why, 0, 0, d);
    }
    if (h) {
        acc_hscroll_ -= h;
        emit(t, Op::HScroll, why, 0, 0, h);
    }
}

std::optional<Point> Recognizer::centroid(const std::map<int, Point>& pos,
                                          const std::set<int>& ids) {
    if (ids.empty()) return std::nullopt;
    double sx = 0.0, sy = 0.0;
    int k = 0;
    for (int i : ids) {
        auto it = pos.find(i);
        if (it == pos.end()) continue;
        sx += it->second.x;
        sy += it->second.y;
        k++;
    }
    if (k == 0) return std::nullopt;
    return Point{sx / k, sy / k};
}

void Recognizer::begin(uint64_t t, int n, std::optional<Point> c) {
    mode_ = Mode::Pending;
    n_start_ = n;
    t_down_ = t;
    origin_ = (n == 1) ? anchor_ : c;
    disp_ = 0.0;
    d1_ = 0.0;
    armed_ = false;
    scroll_ids_.clear();
    last_c_.reset();
    vcx_ = 0.0;
    vcy_ = 0.0;
    vtx_ = 0.0;
    vty_ = 0.0;
}

// ───────────── momentum ─────────────
void Recognizer::tick(uint64_t t) {
    if (mode_ != Mode::Momentum) return;
    double dt = (double)((int64_t)t - (int64_t)*mom_t_) / 1e9;
    if (dt <= 0) return;
    double lam = cfg_.momentum_lambda;
    double d = lam > 0 ? vel_pts_ * (1.0 - std::exp(-lam * dt)) / lam : vel_pts_ * dt;
    vel_pts_ *= std::exp(-lam * dt);
    mom_t_ = t;
    acc_scroll_ += d;
    int k = (int)acc_scroll_;
    if (k) {
        acc_scroll_ -= k;
        emit(t, Op::VScroll, "momentum", 0, 0, k);
    }
    if (std::fabs(vel_pts_) < cfg_.momentum_stop_speed_units_s) {
        mode_ = Mode::Idle;
        vel_pts_ = 0.0;
    }
}

// ───────────── frame entry ─────────────
void Recognizer::feed_frame(const Frame& fr) {
    uint64_t t = fr.t_ns;
    if (!t0_) t0_ = t;
    tick(t);

    const Config& cfg = cfg_;
    std::map<int, Point> pos;
    std::vector<int> allt;  // touching ids in frame order
    for (const Touch& x : fr.touches) {
        pos[x.id] = Point{x.x_mm, x.y_mm};
        allt.push_back(x.id);
    }
    std::set<int> ids;
    for (const auto& kv : pos) ids.insert(kv.first);
    bool click = fr.click;
    double dt = prev_t_ ? (double)((int64_t)t - (int64_t)*prev_t_) / 1e9 : 0.0;
    prev_t_ = t;

    auto pos_get = [&pos](const std::optional<int>& id) -> std::optional<Point> {
        if (!id) return std::nullopt;
        auto it = pos.find(*id);
        if (it == pos.end()) return std::nullopt;
        return it->second;
    };

    // ── landing table and per-finger displacement from landing ──
    for (int i : ids) {
        if (land_.find(i) == land_.end()) land_[i] = {t, pos[i]};
    }
    for (auto it = land_.begin(); it != land_.end();) {
        if (!ids.count(it->first)) it = land_.erase(it);
        else ++it;
    }
    std::map<int, double> disp;
    for (int i : ids) {
        const Point& p = pos[i];
        const Point& l = land_[i].second;
        disp[i] = hypot2(p.x - l.x, p.y - l.y);
    }
    // per-finger EMA speed (0.75/0.25 per frame)
    {
        std::map<int, double> kept;
        for (const auto& kv : speed_)
            if (ids.count(kv.first)) kept[kv.first] = kv.second;
        speed_ = kept;
    }
    if (prev_pos_ && dt > 0) {
        for (int i : ids) {
            auto it = prev_pos_->find(i);
            if (it != prev_pos_->end()) {
                double v = hypot2(pos[i].x - it->second.x, pos[i].y - it->second.y) / dt;
                auto sp = speed_.find(i);
                if (sp != speed_.end()) sp->second = 0.75 * sp->second + 0.25 * v;
                else speed_[i] = v;
            } else {
                speed_[i] = 0.0;
            }
        }
    }
    prev_pos_ = pos;
    std::set<int> moved;
    for (int i : ids) {
        auto sp = speed_.find(i);
        double sv = sp != speed_.end() ? sp->second : 0.0;
        if (sv > cfg.v_scroll_mm_s && disp[i] > cfg.s_scroll_land_mm) moved.insert(i);
    }

    // ── owners (tap / click class only) ──
    if (!t_first_down_ && !allt.empty()) {
        owners_.clear();
        for (int i : ids) owners_.insert(i);
        t_first_down_ = t;
    } else if (!owners_.empty()) {
        std::set<int> joiners;
        for (int i : ids)
            if (!owners_.count(i)) joiners.insert(i);
        if (!joiners.empty() &&
            (double)((int64_t)t - (int64_t)*t_first_down_) / 1e6 <= cfg.t_join_ms) {
            owners_.insert(joiners.begin(), joiners.end());
        }
        std::set<int> kept;
        for (int i : owners_)
            if (ids.count(i)) kept.insert(i);
        owners_ = kept;
    }
    std::vector<int> owned;
    for (int i : allt)
        if (owners_.count(i)) owned.push_back(i);
    int n = (int)owned.size();
    int n_all = (int)allt.size();
    auto c_all = centroid(pos, ids);

    // ── driver = the TOPMOST finger (largest MT y); ties: the one that landed first ──
    std::optional<int> driver;
    if (!ids.empty()) {
        double best_y = 0.0;
        int64_t best_nt = 0;
        for (int i : ids) {
            double y = pos[i].y;
            int64_t nt = -(int64_t)land_[i].first;
            if (!driver || y > best_y || (y == best_y && nt > best_nt)) {
                driver = i;
                best_y = y;
                best_nt = nt;
            }
        }
    }
    if (driver != track_) {
        track_ = driver;
        vtx_ = 0.0;
        vty_ = 0.0;
        prev_tpos_.reset();
        if (driver) {
            anchor_ = pos[*driver];
            last_move_ = anchor_;
            d1_ = 0.0;
            if (mode_ == Mode::Pending && n_start_ == 1) origin_ = anchor_;
        } else {
            anchor_.reset();
            last_move_.reset();
        }
    }

    // ── click bit edges (button by TOTAL finger count: 2 fingers + press = right;
    //    a press with ONE finger is held back while that finger has just landed, to see
    //    whether a second finger lands within right_click_delay_ms of its landing) ──
    if (n_all > 0 && click && !prev_click_) {
        if (mode_ == Mode::Scroll || mode_ == Mode::Momentum) {
            mode_ = Mode::Idle;
            vel_pts_ = 0.0;
            scroll_ids_.clear();
        }
        bool right = (n_all >= 2 && cfg.click_two_fingers_right);
        double delay_ns = cfg.right_click_delay_ms * 1e6;
        if (!right && n_all == 1 && delay_ns > 0) {
            uint64_t t_land = 0;
            for (int i : allt) {
                auto it = land_.find(i);
                if (it != land_.end() && it->second.first > t_land) t_land = it->second.first;
            }
            if ((double)((int64_t)t - (int64_t)t_land) <= delay_ns) {
                pending_press_ = true;
                pending_deadline_ = t_land + (uint64_t)(delay_ns + 0.5);
            }
        }
        if (!pending_press_) press(t, right, "click-bit");
        release_on_ = 1;  // "click"
        mode_ = Mode::Move;
        last_move_ = pos_get(track_);
        armed_ = false;
    } else if (!click && prev_click_ && release_on_ == 1) {
        if (pending_press_) {
            pending_press_ = false;
            press(t, false, "click-bit");
        }
        release(t, "click-bit-up");
        if (n_all > 0) {
            mode_ = Mode::Move;
            last_move_ = pos_get(track_);
        }
    }

    // ── deferred two-finger (right) click decision ──
    if (pending_press_) {
        if (click && n_all >= 2) {
            pending_press_ = false;
            press(t, true, "click-bit");
        } else if (n_all == 0 || !click || t >= pending_deadline_) {
            pending_press_ = false;
            press(t, false, "click-bit");
        }
    }

    if (n_all == 0) {
        if (mode_ == Mode::Pending && cfg.tap_to_click && origin_) {
            if (n_start_ == 1 && d1_ < cfg.s_tap_mm) {
                emit(t, Op::LDown, "tap1");
                emit(t, Op::LUp, "tap1");
            } else if (n_start_ == 2 && disp_ < cfg.s_tap_mm && cfg.two_finger_tap_right_click) {
                emit(t, Op::RDown, "tap2");
                emit(t, Op::RUp, "tap2");
            }
        }
        if (mode_ == Mode::Scroll) {
            double v_mm = hypot2(vcx_, vcy_);
            if (cfg.momentum_enabled && v_mm >= cfg.momentum_min_speed_mm_s) {
                double g = scroll_gain(v_mm, cfg);
                double u = cfg.wheel_units_per_px;
                vel_pts_ = -u * g * vcy_ * cfg.momentum_init_factor;
                if (std::fabs(vel_pts_) >= cfg.momentum_stop_speed_units_s) {
                    mode_ = Mode::Momentum;
                    mom_t_ = t;
                } else {
                    vel_pts_ = 0.0;
                    mode_ = Mode::Idle;
                }
            } else {
                mode_ = Mode::Idle;
            }
        }
        if (held_ && release_on_ == 2) release(t, "lift");
        if (mode_ != Mode::Momentum) mode_ = Mode::Idle;
        n_start_ = 0;
        owners_.clear();
        t_first_down_.reset();
        land_.clear();
        track_.reset();
        anchor_.reset();
        last_move_.reset();
        prev_tpos_.reset();
        origin_.reset();
        disp_ = 0.0;
        d1_ = 0.0;
        armed_ = false;
        scroll_ids_.clear();
        last_c_.reset();
        vtx_ = 0.0;
        vty_ = 0.0;
        vcx_ = 0.0;
        vcy_ = 0.0;
        speed_.clear();
        prev_pos_.reset();
        pending_press_ = false;
        prev_click_ = click;
        return;
    }

    // ── n_all > 0 ──
    if (mode_ == Mode::Momentum) {
        mode_ = Mode::Idle;
        vel_pts_ = 0.0;
    }
    if (mode_ == Mode::Idle) {
        if (n > cfg.max_fingers_v1) {
            mode_ = Mode::Other;
            n_start_ = n;
        } else {
            begin(t, n, c_all);
        }
    }
    if (mode_ == Mode::Other) {
        if (n > cfg.max_fingers_v1) {
            prev_click_ = click;
            return;
        }
        begin(t, n, c_all);
    }

    // ── pending transitions ──
    if (mode_ == Mode::Pending) {
        double elapsed_ms = (double)((int64_t)t - (int64_t)*t_down_) / 1e6;
        if (cfg.tap_to_click && n_start_ == 2) {
            // tap-on two-finger class: hold to arm a right-drag, or move to scroll
            double m = 0.0;
            bool first = true;
            for (int i : owned) {
                double d = disp.count(i) ? disp.at(i) : 0.0;
                if (first || d > m) m = d;
                first = false;
            }
            disp_ = m;
            if (!armed_) {
                if (disp_ > cfg.s_scroll_mm) {
                    mode_ = Mode::Scroll;
                    scroll_ids_ = moved.empty() ? ids : moved;
                    std::set<int> inter;
                    for (int i : scroll_ids_)
                        if (ids.count(i)) inter.insert(i);
                    last_c_ = centroid(pos, inter);
                } else if (elapsed_ms >= cfg.t_hold2_ms) {
                    armed_ = true;
                }
            } else if (disp_ > cfg.s_slop2_mm) {
                press(t, true, "rightdrag-hold");
                release_on_ = 2;
                mode_ = Mode::Move;
                last_move_ = pos_get(track_);
            }
        } else {
            auto tp = pos_get(track_);
            d1_ = (tp && anchor_) ? hypot2(tp->x - anchor_->x, tp->y - anchor_->y) : 0.0;
            if (cfg.tap_to_click) {
                if (!armed_ && elapsed_ms >= cfg.t_hold_ms && d1_ < cfg.s_tap_mm) armed_ = true;
                if (armed_ && d1_ > cfg.s_tap_mm) {
                    press(t, false, "tapdrag");
                    release_on_ = 2;
                    mode_ = Mode::Move;
                    last_move_ = anchor_;
                }
            }
            if (mode_ == Mode::Pending && d1_ > cfg.s_tap_mm) {
                mode_ = Mode::Move;
                last_move_ = anchor_;
            }
        }
    }

    // ── scroll gate: >= 2 fingers moving concurrently (EMA speed > 5 mm/s and > 0.5 mm
    //    from landing each), no button / tap-drag active; no landing-time limit ──
    bool tap_guard = cfg.tap_to_click && mode_ == Mode::Pending && n_start_ == 2;
    if ((mode_ == Mode::Pending || mode_ == Mode::Move) && held_ == 0 && release_on_ == 0 &&
        !armed_ && !tap_guard && n_all >= 2 && moved.size() >= 2) {
        mode_ = Mode::Scroll;
        scroll_ids_ = moved;
        std::set<int> inter;
        for (int i : scroll_ids_)
            if (ids.count(i)) inter.insert(i);
        last_c_ = centroid(pos, inter);
        vcx_ = 0.0;
        vcy_ = 0.0;
    }

    // ── scroll exit: fewer than two scroll fingers left -> pointer restarts anchored ──
    if (mode_ == Mode::Scroll) {
        int cnt = 0;
        for (int i : scroll_ids_)
            if (ids.count(i)) cnt++;
        if (cnt < 2) {
            begin(t, 1, std::nullopt);
            origin_ = anchor_;
        }
    }

    // smoothed velocities (mm/s)
    auto tp = pos_get(track_);
    if (tp && prev_tpos_ && dt > 0) {
        double vx = (tp->x - prev_tpos_->x) / dt;
        double vy = (tp->y - prev_tpos_->y) / dt;
        if (vtx_ != 0.0 || vty_ != 0.0) {
            vtx_ = 0.75 * vtx_ + 0.25 * vx;
            vty_ = 0.75 * vty_ + 0.25 * vy;
        } else {
            vtx_ = vx;
            vty_ = vy;
        }
    }
    prev_tpos_ = tp;
    std::optional<Point> cs;
    if (mode_ == Mode::Scroll) {
        std::set<int> inter;
        for (int i : scroll_ids_)
            if (ids.count(i)) inter.insert(i);
        cs = centroid(pos, inter);
    }
    if (cs && last_c_ && dt > 0) {
        double vx = (cs->x - last_c_->x) / dt;
        double vy = (cs->y - last_c_->y) / dt;
        if (vcx_ != 0.0 || vcy_ != 0.0) {
            vcx_ = 0.75 * vcx_ + 0.25 * vx;
            vcy_ = 0.75 * vcy_ + 0.25 * vy;
        } else {
            vcx_ = vx;
            vcy_ = vy;
        }
    }

    // emit
    if (mode_ == Mode::Move) {
        if (tp) move_to(t, *tp, held_ ? "drag" : "move");
    } else if (mode_ == Mode::Scroll && cs && last_c_) {
        scroll_by(t, Point{cs->x - last_c_->x, cs->y - last_c_->y}, "scroll");
    }
    if (mode_ == Mode::Scroll) last_c_ = cs;

    prev_click_ = click;
}

std::vector<Op> run_frames(const std::vector<Frame>& frames, const Config& cfg, double tick_ms) {
    Recognizer r(cfg);
    double tick = tick_ms > 0.0 ? tick_ms : r.cfg().momentum_tick_ms;
    std::optional<uint64_t> prev_t;
    for (const Frame& fr : frames) {
        if (prev_t && r.mode() == Recognizer::Mode::Momentum) {
            double t = (double)(int64_t)*prev_t + tick * 1e6;
            while (t < (double)(int64_t)fr.t_ns) {
                r.tick((uint64_t)(int64_t)t);
                t += tick * 1e6;
            }
        }
        prev_t = fr.t_ns;
        r.feed_frame(fr);
    }
    if (prev_t && r.mode() == Recognizer::Mode::Momentum) {
        double t = (double)(int64_t)*prev_t;
        for (int k = 0; k < 2500; k++) {
            t += tick * 1e6;
            r.tick((uint64_t)(int64_t)t);
            if (r.mode() != Recognizer::Mode::Momentum) break;
        }
    }
    return r.ops();
}

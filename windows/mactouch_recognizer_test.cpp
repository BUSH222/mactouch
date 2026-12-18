// mactouch_recognizer_test.cpp — offline replay selftest for the C++ recognizer port.
//
//   mactouch_recognizer_test.exe selftest <frames.tsv> <expected.csv>
//
// Feeds every scenario of a replay frames file through the C++ Recognizer (a fresh
// recognizer per scenario, exactly like analysis/export_replay.py) and compares the
// per-scenario totals with the expected CSV produced by the Python reference:
//
//   scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum
//
// Prints the totals it computed, then a summary; exit code 0 iff every number matches.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "mactouch_recognizer.h"

namespace {

struct Totals {
    long long dx = 0, dy = 0, nmove = 0, npress = 0, nvscroll = 0, vsum = 0, nhscroll = 0, hsum = 0;
    bool operator==(const Totals& o) const {
        return dx == o.dx && dy == o.dy && nmove == o.nmove && npress == o.npress &&
               nvscroll == o.nvscroll && vsum == o.vsum && nhscroll == o.nhscroll && hsum == o.hsum;
    }
};

std::string trim(const std::string& s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r')) a++;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r')) b--;
    return s.substr(a, b - a);
}

std::vector<std::string> split(const std::string& s, char d, bool keep_empty) {
    std::vector<std::string> out;
    size_t start = 0;
    for (size_t i = 0; i <= s.size(); i++) {
        if (i == s.size() || s[i] == d) {
            std::string p = s.substr(start, i - start);
            if (keep_empty || !p.empty()) out.push_back(p);
            start = i + 1;
        }
    }
    return out;
}

bool read_lines(const char* path, std::vector<std::string>& lines, std::string& err) {
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        err = std::string("cannot open ") + path;
        return false;
    }
    std::string line;
    while (std::getline(f, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        lines.push_back(line);
    }
    return true;
}

Totals aggregate(const std::vector<Op>& ops) {
    Totals t;
    for (const Op& o : ops) {
        switch (o.kind) {
            case Op::Move:
                t.dx += o.dx;
                t.dy += o.dy;
                if (o.dx || o.dy) t.nmove++;
                break;
            case Op::LDown:
            case Op::RDown:
                t.npress++;
                break;
            case Op::VScroll:
                t.nvscroll++;
                t.vsum += o.d;
                break;
            case Op::HScroll:
                t.nhscroll++;
                t.hsum += o.d;
                break;
            default:
                break;
        }
    }
    return t;
}

bool parse_frames(const std::vector<std::string>& lines, std::vector<Frame>& frames,
                  std::string& err) {
    for (size_t ln = 0; ln < lines.size(); ln++) {
        const std::string& line = lines[ln];
        if (trim(line).empty()) continue;
        std::vector<std::string> p = split(line, '\t', true);
        if (p.size() < 4) {
            err = "line " + std::to_string(ln + 1) + ": expected 4 tab-separated fields";
            return false;
        }
        Frame fr;
        double t_ms = std::strtod(p[1].c_str(), nullptr);
        fr.t_ns = (uint64_t)llround(t_ms * 1e6);
        fr.click = (trim(p[2]) == "1");
        std::string rest = trim(p[3]);
        if (!rest.empty()) {
            for (const std::string& item : split(rest, ';', false)) {
                std::vector<std::string> f = split(trim(item), ',', false);
                if (f.size() < 3) continue;
                Touch t;
                t.id = std::atoi(f[0].c_str());
                t.x_mm = std::strtod(f[1].c_str(), nullptr);
                t.y_mm = std::strtod(f[2].c_str(), nullptr);
                fr.touches.push_back(t);
            }
        }
        frames.push_back(fr);
    }
    return true;
}

std::string tot_line(const std::string& name, const Totals& t) {
    char buf[512];
    std::snprintf(buf, sizeof(buf), "%s,%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld", name.c_str(),
                  t.dx, t.dy, t.nmove, t.npress, t.nvscroll, t.vsum, t.nhscroll, t.hsum);
    return buf;
}

int selftest(const char* frames_path, const char* expected_path) {
    std::string err;
    std::vector<std::string> flines, elines;
    if (!read_lines(frames_path, flines, err)) {
        std::fprintf(stderr, "%s\n", err.c_str());
        return 2;
    }
    if (!read_lines(expected_path, elines, err)) {
        std::fprintf(stderr, "%s\n", err.c_str());
        return 2;
    }

    // expected.csv: header + scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum
    std::map<std::string, Totals> expected;
    for (size_t i = 1; i < elines.size(); i++) {
        if (trim(elines[i]).empty()) continue;
        std::vector<std::string> q = split(trim(elines[i]), ',', false);
        if (q.size() < 9) {
            std::fprintf(stderr, "expected csv line %zu: %zu fields\n", i + 1, q.size());
            return 2;
        }
        Totals t;
        t.dx = std::atoll(q[1].c_str());
        t.dy = std::atoll(q[2].c_str());
        t.nmove = std::atoll(q[3].c_str());
        t.npress = std::atoll(q[4].c_str());
        t.nvscroll = std::atoll(q[5].c_str());
        t.vsum = std::atoll(q[6].c_str());
        t.nhscroll = std::atoll(q[7].c_str());
        t.hsum = std::atoll(q[8].c_str());
        expected[q[0]] = t;
    }

    // group frames by scenario, in file order (scenario change = new group)
    struct Group {
        std::string name;
        std::vector<Frame> frames;
    };
    std::vector<Group> groups;
    for (const std::string& line : flines) {
        if (trim(line).empty()) continue;
        std::string sc = split(line, '\t', true)[0];
        if (groups.empty() || groups.back().name != sc) groups.push_back(Group{sc, {}});
        std::vector<std::string> one{line};
        std::string e2;
        if (!parse_frames(one, groups.back().frames, e2)) {
            std::fprintf(stderr, "%s\n", e2.c_str());
            return 2;
        }
    }

    size_t total_frames = 0, mismatches = 0, missing = 0;
    std::map<std::string, Totals> computed;
    for (Group& g : groups) {
        total_frames += g.frames.size();
        Totals t = aggregate(run_frames(g.frames));
        computed[g.name] = t;
        std::string line = tot_line(g.name, t);
        std::printf("%s\n", line.c_str());
        auto it = expected.find(g.name);
        if (it == expected.end()) {
            std::printf("  (scenario not in expected csv)\n");
            missing++;
        } else if (!(it->second == t)) {
            const Totals& e = it->second;
            mismatches++;
            std::printf("  MISMATCH expected dx=%lld dy=%lld nmove=%lld npress=%lld nvscroll=%lld vsum=%lld nhscroll=%lld hsum=%lld\n",
                        e.dx, e.dy, e.nmove, e.npress, e.nvscroll, e.vsum, e.nhscroll, e.hsum);
        }
    }
    for (const auto& kv : expected) {
        if (!computed.count(kv.first)) {
            std::printf("MISSING scenario in frames file: %s\n", kv.first.c_str());
            missing++;
        }
    }

    std::printf("selftest: %zu frames, %zu scenarios, mismatches: %zu, missing: %zu -> %s\n",
                total_frames, groups.size(), mismatches, missing,
                (mismatches == 0 && missing == 0) ? "OK" : "FAILED");
    return (mismatches == 0 && missing == 0) ? 0 : 1;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc >= 4 && std::strcmp(argv[1], "selftest") == 0) {
        return selftest(argv[2], argv[3]);
    }
    std::fprintf(stderr, "usage: %s selftest <frames.tsv> <expected.csv>\n",
                 argc > 0 ? argv[0] : "mactouch_recognizer_test.exe");
    return 2;
}

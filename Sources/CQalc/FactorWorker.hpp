#pragma once

#include <atomic>
#include <chrono>
#include <functional>
#include <gmpxx.h>
#include <map>
#include <string>
#include <vector>
#include <sys/types.h>

struct QalcFactorProbe {
    // A debug request consumes the probe once. PID stays readable after reaping.
    std::string executable;
    unsigned fault;
    unsigned stage;
    std::atomic<bool> claimed{false}, expired{false}, entered{false};
    std::atomic<pid_t> pid{0};
};

namespace factor_worker {
using Clock = std::chrono::steady_clock;
constexpr unsigned maxBits = 1024;

struct Piece {
    mpz_class n;
    unsigned long exponent = 1;
    unsigned long batch = 0;
};

struct Step {
    std::map<mpz_class, unsigned long> found;
    std::vector<Piece> pending;
};

Step factor(Piece piece);
void adopt(Step &work, Step step);

enum class Outcome { complete, interrupted, unavailable, failed, busy };
Outcome run(Step &work, bool &hasCheckpoint, Clock::time_point deadline, bool preview, QalcFactorProbe *probe,
            const std::function<bool()> &stopped, void (*started)(), void (*measured)(Clock::duration));
}

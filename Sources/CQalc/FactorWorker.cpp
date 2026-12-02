#include "FactorWorker.hpp"
#include "qalc.h"
#include <flint/fmpz.h>
#include <flint/fmpz_factor.h>
#include <algorithm>
#include <arpa/inet.h>
#include <climits>
#include <cerrno>
#include <charconv>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <string_view>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>
#include <crt_externs.h>

namespace factor_worker {
using namespace std::chrono_literals;

namespace {
struct FlintInteger {
    fmpz_t raw;
    FlintInteger() { fmpz_init(raw); }
    explicit FlintInteger(mpz_srcptr n) : FlintInteger() { fmpz_set_mpz(raw, n); }
    FlintInteger(const FlintInteger &) = delete;
    ~FlintInteger() { fmpz_clear(raw); }
};

mpz_class integer(const fmpz *n) {
    mpz_class value;
    fmpz_get_mpz(value.get_mpz_t(), n);
    return value;
}
}

Step factor(Piece piece) {
    const auto bits = mpz_sizeinbase(piece.n.get_mpz_t(), 2);
    const bool trial = bits > 32 && piece.batch == 0;
    const FlintInteger n(piece.n.get_mpz_t());
    Step step;
    if (trial || (bits <= 200 && piece.batch <= 1)) {
        fmpz_factor_t factors;
        fmpz_factor_init(factors);
        bool complete = true;
        // Publish small factors before entering the sieve or an expensive prime proof.
        if (trial) complete = fmpz_factor_trial_range(factors, n.raw, 0, bits > 270 && bits <= 1024 ? 200000 : 1000);
        else fmpz_factor(factors, n.raw);
        for (slong i = 0; i < factors->num; ++i) {
            auto factor = integer(factors->p + i);
            const auto exponent = factors->exp[i] * piece.exponent;
            if (!trial && !fmpz_is_prime(factors->p + i)) {
                // FLINT's smooth factoring path can return the composite base of a perfect power.
                const unsigned long batch = factor == piece.n ? 2 : 0;
                step.pending.push_back({std::move(factor), exponent, batch});
            } else {
                step.found[factor] += exponent;
                if (trial && !complete)
                    mpz_remove(piece.n.get_mpz_t(), piece.n.get_mpz_t(), factor.get_mpz_t());
            }
        }
        fmpz_factor_clear(factors);
        if (complete) return step;
    } else if (piece.batch == 1) {
        FlintInteger root;
        if (const int power = fmpz_is_perfect_power(root.raw, n.raw)) {
            step.pending.push_back({integer(root.raw), piece.exponent * power});
            return step;
        }
        if (bits <= maxBits && fmpz_is_prime(n.raw)) {
            step.found[piece.n] += piece.exponent;
            return step;
        }
    } else {
        FlintInteger divisor;
        flint_rand_t random;
        flint_rand_init(random);
        flint_rand_set_seed(random, piece.batch, 1);
        // Raise the bound in stages and keep the next curve queued in the checkpoint.
        const ulong bound = piece.batch <= 8 ? 2000 : piece.batch <= 32 ? 11000 : 50000;
        const int split = fmpz_factor_ecm(divisor.raw, 8, bound, 10 * bound, random, n.raw);
        flint_rand_clear(random);
        if (split) {
            auto factor = integer(divisor.raw);
            if (factor > 1 && factor < piece.n) {
                step.pending.push_back({piece.n / factor, piece.exponent});
                step.pending.push_back({std::move(factor), piece.exponent});
                return step;
            }
        }
    }
    ++piece.batch;
    step.pending.push_back(std::move(piece));
    return step;
}


void adopt(Step &work, Step step) {
    work.pending.pop_back();
    for (const auto &[n, exponent] : step.found) work.found[n] += exponent;
    for (auto &piece : step.pending) work.pending.push_back(std::move(piece));
}

namespace {
// One session per calculation. Each frame is a big-endian length followed by
// space-separated ASCII fields. The session ID and increasing step number echo
// in every reply. No calculator objects or binding data cross this boundary.
constexpr uint32_t maxFrame = 4096;
constexpr uint64_t version = 1;
constexpr auto probeInterval = 5ms;
using Stop = std::function<bool()>;
std::string executable;
std::atomic<uint64_t> nextID{1};
std::atomic<int> children{0};
std::mutex admission;
std::condition_variable childAvailable;
bool occupied = false;
unsigned baseWaiters = 0;

struct Slot {
    bool acquired = false;

    Slot(bool preview, const Stop &stop, Clock::time_point deadline) {
        std::unique_lock lock(admission);
        if (!preview) {
            ++baseWaiters;
            while (occupied && !stop() && Clock::now() < deadline)
                childAvailable.wait_until(lock, std::min(deadline, Clock::now() + probeInterval));
            --baseWaiters;
        }
        if (!occupied && (!preview || baseWaiters == 0) && !stop() && Clock::now() < deadline)
            occupied = acquired = true;
    }

    ~Slot() {
        if (!acquired) return;
        {
            std::lock_guard lock(admission);
            occupied = false;
        }
        childAvailable.notify_all();
    }
};

struct FD {
    int value = -1;
    FD() = default;
    FD(const FD &) = delete;
    ~FD() { close(); }
    void close() {
        if (value >= 0) ::close(value);
        value = -1;
    }
};

bool makePipe(FD &input, FD &output) {
    int fds[2];
    if (pipe(fds) != 0) return false;
    input.value = fds[0];
    output.value = fds[1];
    // Move above stdin/stdout/stderr even when the caller closed them.
    for (auto *fd : {&input, &output}) {
        if (fd->value <= STDERR_FILENO) {
            const int copy = fcntl(fd->value, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            fd->close();
            fd->value = copy;
            if (copy < 0) return false;
        } else if (fcntl(fd->value, F_SETFD, FD_CLOEXEC) < 0) {
            return false;
        }
    }
    return true;
}

struct Child {
    FD input, output;
    pid_t pid = 0;

    bool spawn(const std::string &path) {
        FD childInput, childOutput;
        if (!makePipe(childInput, input) || !makePipe(output, childOutput) ||
            fcntl(input.value, F_SETFL, O_NONBLOCK) < 0 ||
            fcntl(output.value, F_SETFL, O_NONBLOCK) < 0 ||
            fcntl(input.value, F_SETNOSIGPIPE, 1) < 0) return false;
        posix_spawnattr_t attributes;
        if (posix_spawnattr_init(&attributes) != 0) return false;
        posix_spawn_file_actions_t actions;
        int error = posix_spawn_file_actions_init(&actions);
        if (error == 0) {
            sigset_t empty;
            sigemptyset(&empty);
            error = posix_spawnattr_setsigmask(&attributes, &empty);
            if (!error) error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK);
            if (!error) error = posix_spawn_file_actions_adddup2(&actions, childInput.value, STDIN_FILENO);
            if (!error) error = posix_spawn_file_actions_adddup2(&actions, childOutput.value, STDOUT_FILENO);
            if (!error) error = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
            char mode[] = "--worker", operation[] = "factor";
            char *const argv[] = {const_cast<char *>(path.c_str()), mode, operation, nullptr};
            if (!error) error = posix_spawn(&pid, path.c_str(), &actions, &attributes, argv, *_NSGetEnviron());
            posix_spawn_file_actions_destroy(&actions);
        }
        posix_spawnattr_destroy(&attributes);
        if (error) {
            pid = 0;
            return false;
        }
        ++children;
        return true;
    }

    bool reap(int options, int &status) {
        pid_t result;
        do { result = waitpid(pid, &status, options); } while (result < 0 && errno == EINTR);
        if (result == 0) return false;
        pid = 0;
        --children;
        return result > 0;
    }

    ~Child() {
        if (!pid) return;
        // Still our PID until waitpid consumes it, including if it already exited.
        kill(pid, SIGKILL);
        int status;
        reap(0, status);
    }
};

enum class IO { ok, eof, error };

IO transfer(int fd, void *buffer, size_t size, bool writing, const Stop &stop) {
    auto *bytes = static_cast<char *>(buffer);
    size_t offset = 0;
    while (offset < size) {
        if (stop && stop()) return IO::error;
        const ssize_t count = writing ? write(fd, bytes + offset, size - offset) : read(fd, bytes + offset, size - offset);
        if (count > 0) {
            offset += static_cast<size_t>(count);
        } else if (count == 0) {
            return offset == 0 && !writing ? IO::eof : IO::error;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            pollfd waiting{fd, static_cast<short>(writing ? POLLOUT : POLLIN), 0};
            if (poll(&waiting, 1, static_cast<int>(probeInterval.count())) < 0 && errno != EINTR) return IO::error;
        } else if (errno != EINTR) {
            return IO::error;
        }
    }
    return IO::ok;
}

IO readFrame(int fd, std::string &body, const Stop &stop = {}) {
    uint32_t length;
    const auto result = transfer(fd, &length, sizeof(length), false, stop);
    if (result != IO::ok) return result;
    length = ntohl(length);
    if (length == 0 || length > maxFrame) return IO::error;
    body.resize(length);
    return transfer(fd, body.data(), body.size(), false, stop) == IO::ok ? IO::ok : IO::error;
}

std::string framePrefix(uint32_t size) {
    const uint32_t length = htonl(size);
    return std::string(reinterpret_cast<const char *>(&length), sizeof(length));
}

bool writeFrame(int fd, const std::string &body, const Stop &stop = {}) {
    if (body.empty() || body.size() > maxFrame) return false;
    auto frame = framePrefix(static_cast<uint32_t>(body.size())) + body;
    return transfer(fd, frame.data(), frame.size(), true, stop) == IO::ok;
}

class Fields {
    std::string_view source;

    std::string_view take() {
        const auto end = source.find(' ');
        const auto field = source.substr(0, end);
        source.remove_prefix(end == source.npos ? source.size() : end + 1);
        return field;
    }

public:
    explicit Fields(std::string_view text) : source(text) {}

    template<class T>
    bool number(T &n) {
        const auto field = take();
        if (field.empty()) return false;
        const auto end = field.data() + field.size();
        const auto parsed = std::from_chars(field.data(), end, n);
        return parsed.ec == std::errc() && parsed.ptr == end;
    }

    bool magnitude(mpz_class &n) {
        const auto field = take();
        return !field.empty() && field.size() <= maxBits / 4 && field.front() != '0' &&
            field.find_first_not_of("0123456789abcdef") == field.npos &&
            n.set_str(std::string(field), 16) == 0 && n > 1;
    }

    bool piece(Piece &p) {
        return magnitude(p.n) && number(p.exponent) && p.exponent > 0 && p.exponent <= maxBits && number(p.batch);
    }

    bool matches(uint64_t id, uint64_t stage) {
        uint64_t ver, gotID, gotStage;
        return number(ver) && ver == version && number(gotID) && gotID == id && number(gotStage) && gotStage == stage;
    }

    bool empty() const { return source.empty(); }
};

std::string header(uint64_t id, uint64_t stage) {
    return std::to_string(version) + " " + std::to_string(id) + " " + std::to_string(stage);
}

std::string encode(const Piece &p) {
    return " " + p.n.get_str(16) + " " + std::to_string(p.exponent) + " " + std::to_string(p.batch);
}

std::string encode(const Step &step) {
    std::string body = " " + std::to_string(step.found.size()) + " " + std::to_string(step.pending.size());
    for (const auto &[n, exponent] : step.found) body += " " + n.get_str(16) + " " + std::to_string(exponent);
    for (const auto &piece : step.pending) body += encode(piece);
    return body;
}

bool decodeStep(Fields &fields, const Piece &input, Step &step) {
    unsigned found, pending;
    if (!fields.number(found) || !fields.number(pending) || found > maxBits || pending > maxBits || (!found && !pending))
        return false;

    // Verify exact recomposition without allowing a reply to create unbounded powers.
    mpz_class remaining = input.n;
    const auto remove = [&](const mpz_class &n, unsigned long exponent) {
        if (exponent == 0 || exponent > maxBits || exponent % input.exponent) return false;
        const auto power = exponent / input.exponent;
        if ((mpz_sizeinbase(n.get_mpz_t(), 2) - 1) * power >= mpz_sizeinbase(remaining.get_mpz_t(), 2)) return false;
        mpz_class product;
        mpz_pow_ui(product.get_mpz_t(), n.get_mpz_t(), power);
        if (!mpz_divisible_p(remaining.get_mpz_t(), product.get_mpz_t())) return false;
        mpz_divexact(remaining.get_mpz_t(), remaining.get_mpz_t(), product.get_mpz_t());
        return true;
    };

    for (unsigned index = 0; index < found; ++index) {
        mpz_class factor;
        unsigned long exponent;
        if (!fields.magnitude(factor) || !fields.number(exponent) || !remove(factor, exponent) ||
            !step.found.emplace(std::move(factor), exponent).second) return false;
    }
    for (unsigned index = 0; index < pending; ++index) {
        Piece piece;
        if (!fields.piece(piece) || piece.batch > std::max(2ul, input.batch + 1) ||
            (piece.n == input.n && piece.batch <= input.batch) || !remove(piece.n, piece.exponent)) return false;
        step.pending.push_back(std::move(piece));
    }
    return remaining == 1 && fields.empty();
}

int64_t ticks(Clock::time_point deadline) {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(deadline.time_since_epoch()).count();
}

bool setDeadline(int64_t deadline) {
    const auto nanos = ticks(Clock::now());
    if (deadline <= nanos || deadline - nanos > std::chrono::nanoseconds(30s).count()) return false;
    const auto remaining = std::chrono::ceil<std::chrono::microseconds>(std::chrono::nanoseconds(deadline - nanos)).count();
    itimerval timer{};
    timer.it_value.tv_sec = remaining / 1000000;
    timer.it_value.tv_usec = remaining % 1000000;
    // The child is also bounded if its parent dies while FLINT is in a call.
    return setitimer(ITIMER_REAL, &timer, nullptr) == 0;
}
}

Outcome run(Step &work, bool &hasCheckpoint, Clock::time_point deadline, bool preview, QalcFactorProbe *probe,
            const Stop &stop, void (*started)(), void (*measured)(Clock::duration)) {
    const auto &path = probe && !probe->executable.empty() ? probe->executable : executable;
    if (path.empty()) return Outcome::unavailable;
    const Slot slot(preview, stop, deadline);
    if (!slot.acquired) return stop() ? Outcome::interrupted : Outcome::busy;
    Child child;
    if (!child.spawn(path)) return Outcome::unavailable;
    if (probe) probe->pid = child.pid;

    const auto id = nextID++;
    const auto finishFailure = [&] { return stop() ? Outcome::interrupted : Outcome::failed; };
    for (uint64_t stage = 0; !work.pending.empty(); ++stage) {
        const auto &piece = work.pending.back();
        const unsigned fault = probe && stage == probe->stage ? probe->fault : 0;
        if (!writeFrame(child.input.value, header(id, stage) + " " + std::to_string(ticks(deadline)) + " " +
                        std::to_string(fault) + encode(piece), stop)) return finishFailure();

        started();
        const auto start = Clock::now();
        std::string body;
        if (readFrame(child.output.value, body, stop) != IO::ok) return finishFailure();
        Fields fields(body);
        if (!fields.matches(id, stage)) return Outcome::failed;
        if (fault == QALC_FACTOR_HOLD || fault == QALC_FACTOR_TRUNCATE) {
            unsigned ack;
            if (!fields.number(ack) || ack != 1 || !fields.empty()) return Outcome::failed;
            probe->entered = true;
            if (readFrame(child.output.value, body, stop) != IO::ok) return finishFailure();
            fields = Fields(body);
            if (!fields.matches(id, stage)) return Outcome::failed;
        }
        Step step;
        if (!decodeStep(fields, piece, step)) return Outcome::failed;
        if (stop()) return Outcome::interrupted;
        measured(Clock::now() - start);
        if (work.pending.size() == 1 && step.pending.empty()) {
            child.input.close();
            char extra;
            if (transfer(child.output.value, &extra, 1, false, stop) != IO::eof) return finishFailure();
            while (child.pid && !stop()) {
                int status = 0;
                if (child.reap(WNOHANG, status)) {
                    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0 || stop()) return finishFailure();
                    adopt(work, std::move(step));
                    return Outcome::complete;
                }
                if (child.pid) poll(nullptr, 0, static_cast<int>(probeInterval.count()));
            }
            return finishFailure();
        }
        adopt(work, std::move(step));
        hasCheckpoint = true;
    }
    return Outcome::complete;
}

int main() {
    struct stat input{}, output{};
    if (fstat(STDIN_FILENO, &input) != 0 || !S_ISFIFO(input.st_mode) ||
        fstat(STDOUT_FILENO, &output) != 0 || !S_ISFIFO(output.st_mode)) return 2;

    if (signal(SIGALRM, SIG_DFL) == SIG_ERR) return 2;
    alarm(30); // Bound the initial read before the request supplies its deadline.

    uint64_t id = 0, stage = 0;
    int64_t deadline = 0;
    std::string body;
    for (;;) {
        const auto received = readFrame(STDIN_FILENO, body);
        if (received == IO::eof && stage > 0) return 0;
        if (received != IO::ok) return 2;
        Fields fields(body);
        uint64_t ver, gotID, gotStage;
        int64_t requestedDeadline;
        unsigned fault;
        Piece piece;
        if (!fields.number(ver) || ver != version || !fields.number(gotID) || gotID == 0 ||
            !fields.number(gotStage) || gotStage != stage || !fields.number(requestedDeadline) ||
            !fields.number(fault) || !fields.piece(piece) || piece.batch == ULONG_MAX || !fields.empty()) return 2;
        if (stage == 0) {
            id = gotID;
            deadline = requestedDeadline;
            if (!setDeadline(deadline)) return 2;
            flint_set_num_threads(4);
        } else if (gotID != id || requestedDeadline != deadline || ticks(Clock::now()) >= deadline) {
            return 2;
        }

#ifdef DEBUG
        if (fault == QALC_FACTOR_HOLD || fault == QALC_FACTOR_TRUNCATE) {
            const auto ack = header(id, stage) + " 1";
            auto ready = framePrefix(static_cast<uint32_t>(ack.size())) + ack;
            // Publish the ack and truncated bytes together before the test can kill us.
            if (fault == QALC_FACTOR_TRUNCATE) ready += framePrefix(100) + "1 ";
            if (transfer(STDOUT_FILENO, ready.data(), ready.size(), true, {}) != IO::ok) return 2;
            for (;;) pause();
        }
        if (fault == QALC_FACTOR_OVERLONG) {
            // Padding the ID gives an otherwise valid reply that exceeds the frame cap.
            const auto reply = std::to_string(version) + " " + std::string(maxFrame, '0') +
                std::to_string(id) + " " + std::to_string(stage) + encode(factor(std::move(piece)));
            auto frame = framePrefix(static_cast<uint32_t>(reply.size())) + reply;
            if (transfer(STDOUT_FILENO, frame.data(), frame.size(), true, {}) != IO::ok) return 2;
            ++stage;
            continue;
        }
        const auto replyID = fault == QALC_FACTOR_WRONG_ID ? id + 1 : id;
        if (fault == QALC_FACTOR_WRONG_ID) fault = 0;
#else
        const auto replyID = id;
#endif
        if (fault != 0 || !writeFrame(STDOUT_FILENO, header(replyID, stage) + encode(factor(std::move(piece))))) return 2;
        ++stage;
    }
}
}

void qalc_factor_worker_configure(const char *path) { factor_worker::executable = path; }
int qalc_factor_worker_main(void) { return factor_worker::main(); }
int qalc_factor_worker_children(void) { return factor_worker::children.load(); }

QalcFactorProbe *qalc_factor_probe_create(const char *path, unsigned fault, unsigned stage) {
    return new QalcFactorProbe{path, fault, stage};
}
void qalc_factor_probe_destroy(QalcFactorProbe *probe) { delete probe; }
void qalc_factor_probe_expire(QalcFactorProbe *probe) { probe->expired = true; }
int qalc_factor_probe_entered(const QalcFactorProbe *probe) { return probe->entered.load(); }
int qalc_factor_probe_pid(const QalcFactorProbe *probe) { return probe->pid.load(); }

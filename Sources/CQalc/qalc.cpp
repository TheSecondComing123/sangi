#include "qalc.h"
#include "FactorWorker.hpp"
#include "Polynomial.hpp"
#include "LinearAlgebra.hpp"
#include <libqalculate/qalculate.h>
#include <gmpxx.h>
#include <flint/aprcl.h>
#include <flint/arb.h>
#include <flint/arb_hypgeom.h>
#include <flint/fmpz.h>
#include <flint/fmpq.h>
#include <flint/fmpz_factor.h>
#include <flint/qqbar.h>
#include <flint/ulong_extras.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <cmath>
#include <chrono>
#include <complex>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <iomanip>
#include <fcntl.h>
#include <cerrno>
#include <cstring>
#include <mutex>
#include <optional>
#include <pthread.h>
#include <map>
#include <memory>
#include <limits>
#include <locale>
#include <set>
#include <sstream>
#include <string_view>
#include <thread>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

static void registerMathFunctions(Calculator *c);
static void registerRadianPhase(Calculator *c);
static void installBoundedFunctions(Calculator *c);
static bool roundToStep(Number &number, const Number &step);

using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

static constexpr int partialWithoutCheckpoint = 1 << 29;

// A lease can pass from Engine's dispatch worker to the large-stack Calculator
// thread. Only that thread can park the lease, at a native-only wait.
static std::mutex laneMutex;
static std::condition_variable laneChanged;
static bool laneOccupied = false;
static unsigned baseWaiting = 0;

void qalc_calculator_enter(int preview) {
    std::unique_lock lock(laneMutex);
    if (!preview) ++baseWaiting;
    laneChanged.wait(lock, [preview] { return !laneOccupied && (!preview || baseWaiting == 0); });
    if (!preview) --baseWaiting;
    laneOccupied = true;
}

void qalc_calculator_leave() {
    {
        std::lock_guard lock(laneMutex);
        laneOccupied = false;
    }
    laneChanged.notify_all();
}

static bool definitionsLoaded;

static Calculator *shared() {
    static Calculator *c = [] {
        auto c = new Calculator();
        definitionsLoaded = c->loadGlobalDefinitions();
        const char *logData = std::getenv("SANGI_LOG_DATA");
        if (logData && std::strcmp(logData, "1") == 0) {
            const char *path = std::getenv("QALCULATE_DEFINITIONS_DIR");
            std::fprintf(stderr, "qalculate definitions %s: %s\n", definitionsLoaded ? "loaded" : "failed", path ? path : "(default)");
        }
        // The bar evaluates pasted expressions immediately. Keep file I/O and external processes out of it.
        for (int id : {FUNCTION_ID_COMMAND, FUNCTION_ID_LOAD, FUNCTION_ID_EXPORT, FUNCTION_ID_PLOT}) {
            if (MathFunction *f = c->getFunctionById(id)) f->setActive(false);
        }
        // Names people type that libqalculate knows by others.
        for (auto [name, alias] : {std::pair{"mean", "avg"}, {"mean", "average"}, {"factorial", "fact"}, {"binomial", "nCr"},
                                   {"binomial", "choose"}, {"perm", "nPr"}, {"fibonacci", "fib"},
                                   {"rk", "rank"}, {"frac", "fpart"}}) {
            if (MathFunction *f = c->getActiveFunction(name)) { f->addName(alias); c->nameChanged(f); }
        }
        for (auto [name, formula] : {std::pair{"catalan", R"(binomial(2*\x,\x)/(\x+1))"}, {"sangiFourthRoot", R"(root(\x,4))"},
                                     {"simplify", R"(\x)"}, {"rationalize", R"(\x)"}, {"rationalise", R"(\x)"},
                                     {"condense", R"(\x)"}, {"expand", R"(\x)"}, {"denest", R"(\x)"}}) {
            c->addFunction(new UserFunction("", name, formula, false));
        }
        c->addVariable(new KnownVariable("", "SangiSpeedOfLight", c->parse("299792458 m/s")));
        c->addVariable(new KnownVariable("", "SangiPlanckConstant", c->parse("6.62607015e-34 J*s")));
        c->addVariable(new KnownVariable("", "SangiAuthoredMinus", MathStructure(-1)));
        registerMathFunctions(c);
        registerRadianPhase(c);
        installBoundedFunctions(c);
        if (auto kelvin = c->getActiveUnit("K")) {
            for (auto [name, symbol, scale] : {std::tuple{"deltaC", "Δ°C", "1"}, {"deltaF", "Δ°F", "5/9"}}) {
                auto unit = new AliasUnit("", name, "", "", symbol, kelvin, scale, 1, "", false);
                ExpressionName display(symbol);
                display.unicode = true;
                display.abbreviation = true;
                unit->addName(display);
                c->addUnit(unit);
            }
        }
        if (Unit *knot = c->getActiveUnit("knot")) { knot->addName("kn"); c->nameChanged(knot); }
        return c;
    }();
    return c;
}

struct FactorWork;
struct PolynomialWork;
struct RealSetWork;
enum class IntegerForm { none, boolean, bezout, congruence, list, tuple };

static const char *integerFormName(IntegerForm form) {
    switch (form) {
        case IntegerForm::boolean: return "boolean";
        case IntegerForm::bezout: return "bezout";
        case IntegerForm::congruence: return "congruence";
        case IntegerForm::list: return "list";
        case IntegerForm::tuple: return "tuple";
        default: return nullptr;
    }
}

struct NormalTail {
    Number probability;
    bool upper;
};

struct AffineSystem {
    linear::AffineSolution solution;
    std::vector<std::string> names;
    bool complex = false;
};

struct CharacteristicPolynomial {
    std::string variable;
    std::vector<mpq_class> coefficients; // Ascending, as returned by FLINT.
};

enum class MatrixForm { none, rref, basis, residues, rank };

static const char *matrixFormName(MatrixForm form) {
    switch (form) {
        case MatrixForm::rref: return "rref";
        case MatrixForm::basis: return "basis";
        case MatrixForm::residues: return "residues";
        case MatrixForm::rank: return "rank";
        default: return nullptr;
    }
}

struct RootBracket {
    std::string lower, upper, errorBound;
    std::string lowerTree, upperTree;

    std::string interval() const { return "[" + lower + ", " + upper + "]"; }
};

struct RealSetValue {
    std::string variable;
    bool domain;
    polynomial::RealSet set;

    bool allReals() const {
        return domain ? set.roots.empty() : set.intervals.size() == 1 &&
            set.intervals[0].lower == -1 && set.intervals[0].upper == -1;
    }
};

struct CalculusExpansion {
    std::string variable;
    mpq_class point; // Series centre, or the first included integer of a sum.
    int order = -1; // A closed sum has no truncation.
    std::vector<mpq_class> coefficients;
    MathStructure factored;
};

struct MeasuredValue {
    std::string id;
    MathStructure nominal;
    Number uncertainty;
};

struct LineFit {
    Number slope;
    Number intercept;

    bool approximate() const { return slope.isApproximate() || intercept.isApproximate(); }
};

enum class DistributionResult { none, value, estimate };
enum class PairedScalar { none, derived, statistics, geometry };
// Two integers of this size fit in the 20,000-byte fraction display.
static constexpr unsigned distributionFractionBits = 32'000;

struct QalcValue {
    MathStructure exact;
    std::shared_ptr<const FactorWork> factors;
    std::shared_ptr<const PolynomialWork> polynomial;
    std::vector<polynomial::Condition> conditions;
    std::string solutionVariable;
    bool boolean = false;
    bool algebra = false;
    IntegerForm integerForm = IntegerForm::none;
    std::vector<std::string> bezoutOperands;
    std::optional<NormalTail> normalTail;
    std::vector<std::string> solveAlternatives;
    std::string periodParameter;
    bool solutionSet = false, complexSet = false;
    const char *solutionCoverage = nullptr;
    double integralError = -1;
    bool exactErf = false;
    MatrixForm matrixForm = MatrixForm::none;
    size_t basisDimension = 0;
    bool spectrumEstimate = false;
    std::shared_ptr<const AffineSystem> affine;
    std::optional<RootBracket> rootBracket;
    std::shared_ptr<const CharacteristicPolynomial> characteristic;
    std::string collectVariable;
    bool coefficientVector = false;
    std::shared_ptr<const RealSetValue> realSet;
    std::shared_ptr<const RealSetWork> realSetWork;
    bool antiderivative = false;
    std::shared_ptr<const CalculusExpansion> calculusExpansion;
    std::optional<MeasuredValue> measurement;
    bool authoredAngleUncertainty = false;
    DistributionResult distribution = DistributionResult::none;
    std::optional<LineFit> lineFit;
    PairedScalar pairedScalar = PairedScalar::none;
    bool certifiedSpectrum = false;
    std::shared_ptr<const MathStructure> spectrumEnclosures;
    bool derivedInteger = false;
    std::shared_ptr<const MathStructure> continuedFractionSource;
};

struct EvaluationEvidence {
    polynomial::Form preferred = polynomial::Form::automatic;
    polynomial::Form polynomialView = polynomial::Form::automatic;
    polynomial::Views polynomialViews;
    std::string collectVariable;
    int outputBase = BASE_DECIMAL;
    int radix = 0;
    QalcStatusCode status = QALC_STATUS_OK;
    const char *kind = nullptr;
    const char *coverage = nullptr;
    std::vector<std::string> solveAlternatives;
    std::string periodParameter;
    bool complexRetry = false;
    bool estimate = false, spectrumEstimate = false, certifiedSpectrum = false, spectrumEnclosure = false;
    bool measurementDecimal = false;
    bool statistics = false;
    PairedScalar pairedScalar = PairedScalar::none;
    bool conversion = false;
    bool authoredConstant = false;
    bool derivedInteger = false;
    bool authoredUncertainty = false;
    bool roundDecimal = false;
    bool roundedToZero = false;
    bool affineSystem = false, augmentedRREF = false;
    bool antiderivativePolynomial = false;
    bool sameClosedSumForms = false;
    bool coefficients = false;
    bool inequalityView = false;
    QalcFormID numberForm = QALC_FORM_EXACT;
    QalcFormID angleView = QALC_FORM_EXACT;
    bool dmsAvailable = false, dmsEquivalent = false, authoredAngleUncertainty = false;
    int mixedUnits = 0, mixedFamily = 0;
    std::string measurementID, measurementUncertainty, measurementCopy;
    QalcFormID complexView = QALC_FORM_EXACT;
    QalcFormID rewriteView = QALC_FORM_EXACT;
    unsigned rewriteOffers = 0;
    std::string condensedRequirement, expandedLogsRequirement;
    bool rectangular = false, phaseEligible = false;
    QalcFormParameter precision{};
    int significantFigures = 0;
    std::string normalTail;
    std::optional<RootBracket> rootBracket;
};

struct FlintBarrier {
    explicit FlintBarrier(int count) : count(count) {}
    const int count;
    std::mutex mutex;
    std::condition_variable changed;
    int admitted = 0, entered = 0, finished = 0;
    bool released = false;
    std::atomic<bool> expired{false};
    std::atomic<unsigned long long> matrixPowerMultiplications{0};
};

struct QalcFlintHold { std::shared_ptr<FlintBarrier> barrier; };

QalcFlintHold *qalc_flint_hold_create(int count) { return new QalcFlintHold{std::make_shared<FlintBarrier>(count)}; }
void qalc_flint_hold_destroy(QalcFlintHold *hold) { delete hold; }

void qalc_flint_hold_release(QalcFlintHold *hold) {
    auto &barrier = *hold->barrier;
    {
        std::lock_guard lock(barrier.mutex);
        barrier.released = true;
    }
    barrier.changed.notify_all();
}

void qalc_flint_hold_expire(QalcFlintHold *hold) { hold->barrier->expired = true; }

int qalc_flint_hold_wait(QalcFlintHold *hold, int finished) {
    auto &barrier = *hold->barrier;
    std::unique_lock lock(barrier.mutex);
    return barrier.changed.wait_for(lock, 10s, [&] {
        return (finished ? barrier.finished : barrier.entered) == barrier.count;
    });
}

unsigned long long qalc_flint_hold_matrix_power_multiplications(const QalcFlintHold *hold) {
    return hold->barrier->matrixPowerMultiplications.load();
}

struct QalcRequest {
    std::mutex mutex;
    bool cancelled = false;
    Calculator *active = nullptr;
    Clock::time_point deadline;
    bool preview = false;
    QalcStatusCode status = QALC_STATUS_OK;
    std::shared_ptr<FlintBarrier> hold;
    QalcFactorProbe *factorProbe = nullptr;
    const QalcValue *previous = nullptr;
    const QalcValue *formatted = nullptr;
    std::vector<polynomial::Condition> conditions;
    std::vector<polynomial::Condition> pastedGuards;
    std::string percent_start;
    std::string measuredID, measuredNominal, measuredUncertainty;
    bool approximateInput = false;
    std::vector<std::pair<std::string, const QalcValue *>> bindings;
};

QalcRequest *qalc_request_create(void) { return new QalcRequest; }
void qalc_request_preview(QalcRequest *request, int preview) { request->preview = preview; }
QalcStatusCode qalc_request_status(QalcRequest *request) { return request->status; }
void qalc_request_factor_probe(QalcRequest *request, QalcFactorProbe *probe) {
#ifdef DEBUG
    request->factorProbe = probe;
#endif
}

void qalc_request_hold(QalcRequest *request, const QalcFlintHold *hold) { request->hold = hold->barrier; }

int qalc_request_enter(QalcRequest *request) {
    std::unique_lock lock(laneMutex);
    if (!request->preview) ++baseWaiting;
    laneChanged.wait(lock, [request] {
        return qalc_request_cancelled(request) || (!laneOccupied && (!request->preview || baseWaiting == 0));
    });
    if (!request->preview) --baseWaiting;
    if (qalc_request_cancelled(request)) {
        laneChanged.notify_all();
        return 0;
    }
    laneOccupied = true;
    return 1;
}

void qalc_request_destroy(QalcRequest *request) { delete request; }
void qalc_value_destroy(QalcValue *value) { delete value; }

void qalc_request_approximate(QalcRequest *request) { request->approximateInput = true; }

void qalc_request_measure(QalcRequest *request, const char *id, const char *nominal, const char *uncertainty) {
    request->measuredID = id;
    request->measuredNominal = nominal;
    request->measuredUncertainty = uncertainty;
}

void qalc_request_add_guard(QalcRequest *request, const char *expression, const char *text, const char *symbol, const char *excluded,
                            int showExplicitly) {
    if (request->pastedGuards.size() >= 32) return;
    request->pastedGuards.push_back({expression, text, symbol, excluded, true, false, showExplicitly != 0});
}

void qalc_request_bind(QalcRequest *request, const char *name, const QalcValue *value) {
    request->bindings.emplace_back(name, value);
}

void qalc_request_resume(QalcRequest *request, const QalcValue *previous) { request->previous = previous; }

void qalc_request_format(QalcRequest *request, const QalcValue *value) { request->formatted = value; }

void qalc_request_percent_start(QalcRequest *request, const char *expression) { request->percent_start = expression; }

int qalc_request_cancelled(QalcRequest *request) {
    std::lock_guard lock(request->mutex);
    return request->cancelled;
}

void qalc_cancel(QalcRequest *request) {
    {
        std::lock_guard lock(request->mutex);
        request->cancelled = true;
        // abort() is the library's cross-thread signal. Synchronous calculate() avoids its worker wait.
        if (request->active) request->active->abort();
    }
    std::lock_guard lock(laneMutex);
    laneChanged.notify_all();
}

static bool compoundUnit(const std::string &word);

int qalc_function_arity(const char *name) {
    MathFunction *function = shared()->getActiveFunction(name);
    if (!function) return -2;
    // Reading rewrites the modular overloads before calling libqalculate.
    if (strcasecmp(name, "pow") == 0) return 3;
    if (strcasecmp(name, "inv") == 0) return 2;
    for (const char *normal : {"normcdf", "normsf", "normpdf", "norminv"})
        if (function->referenceName() == normal) return 3;
    for (const char *list : {"mean", "median", "stdev", "stdevp", "var", "varp", "min", "max", "total", "gcd", "lcm"}) {
        if (function->referenceName() == list) return -1;
    }
    return function->maxargs();
}

int qalc_is_function(const char *name) { return qalc_function_arity(name) != -2; }
int qalc_value_kind(const char *name) {
    Calculator *c = shared();
    Variable *variable = c->getActiveVariable(name);
    if (compoundUnit(name) || c->getActiveUnit(name)) return 1;
    if (variable && variable->isKnown()) return 2;
    // The name table contains metres, while the parser also recognizes centimetres.
    ParseOptions strict;
    strict.limit_implicit_multiplication = true;
    c->beginTemporaryStopMessages();
    const bool unit = c->parse(name, strict).isUnit();
    c->endTemporaryStopMessages(false);
    return unit;
}

static void quote(std::string &out, const std::string &s) {
    out += '"';
    for (unsigned char ch : s) {
        if (ch < 0x20) {
            const char *hex = "0123456789abcdef";
            out += "\\u00";
            out += hex[ch >> 4];
            out += hex[ch & 15];
        } else {
            if (ch == '"' || ch == '\\') out += '\\';
            out += static_cast<char>(ch);
        }
    }
    out += '"';
}

enum class AngleNotation { implicitRadians, implicitDegrees, radians, degrees, turns, gradians, quantity };

static bool isForwardTrig(int id) {
    return id == FUNCTION_ID_SIN || id == FUNCTION_ID_COS || id == FUNCTION_ID_TAN || id == FUNCTION_ID_CIS;
}

static Unit *angleUnit(Calculator *c, AngleNotation angle) {
    switch (angle) {
        case AngleNotation::radians: return c->getRadUnit();
        case AngleNotation::implicitDegrees: case AngleNotation::degrees: return c->getDegUnit();
        case AngleNotation::turns: {
            static Unit *unit = c->getActiveUnit("turn");
            return unit;
        }
        case AngleNotation::gradians: return c->getGraUnit();
        default: return nullptr;
    }
}

static constexpr std::array authoredAngleNotations{
    AngleNotation::radians, AngleNotation::degrees, AngleNotation::turns, AngleNotation::gradians
};

// Compound angles keep each unit opaque while Qalc simplifies the surrounding
// symbolic expression. Expose the real units at evaluation and display time.
class AngleUnitToken final : public MathFunction {
public:
    Unit *const unit;

    explicit AngleUnitToken(Unit *unit) : MathFunction(unit->referenceName(), 0), unit(unit) {}
    ExpressionItem *copy() const override { return new AngleUnitToken(unit); }
    int calculate(MathStructure &, const MathStructure &, const EvaluationOptions &) override { return 0; }
};

static bool substituteAngleUnits(Calculator *c, MathStructure &m, bool expose) {
    if (c->aborted()) return false;
    if (expose && m.isFunction()) {
        if (const auto *token = dynamic_cast<const AngleUnitToken *>(m.function())) {
            m.set(token->unit);
            return true;
        }
    } else if (!expose && m.isUnit() && !m.prefix()) {
        for (auto angle : authoredAngleNotations) {
            if (m.unit() != angleUnit(c, angle)) continue;
            static std::map<Unit *, AngleUnitToken *> tokens;
            auto &token = tokens[m.unit()];
            if (!token) token = new AngleUnitToken(m.unit());
            m.set(token, nullptr);
            return true;
        }
    }
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (substituteAngleUnits(c, m[i], expose)) { m.childUpdated(i + 1); changed = true; }
    }
    return changed;
}

// Retain symbolic calls as their own function nodes. Qalc's trig rewrites and log
// change of base then cannot discard a pole, an authored unit or the exact base.
class SymbolicCall final : public MathFunction {
public:
    const int nativeID;
    const AngleNotation angle;
    const int logBase;

    SymbolicCall(const char *name, int id, AngleNotation notation, int arguments = 1, int base = 0)
        : MathFunction(name, arguments), nativeID(id), angle(notation), logBase(base) {}

    ExpressionItem *copy() const override { return new SymbolicCall(referenceName().c_str(), nativeID, angle, maxargs(), logBase); }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        Calculator *c = shared();
        if (nativeID == FUNCTION_ID_LOGN && args.size() == 2) {
            MathStructure base(args[1]);
            auto exact = eo;
            exact.approximation = APPROXIMATION_EXACT;
            if (!base.isNumber()) base.eval(exact);
            if (base.isZero() || base.isOne()) {
                c->error(true, "Log base cannot be zero or one", nullptr);
                result.setUndefined();
                return 1;
            }
        }
        if (args.containsUnknowns()) return 0;
        MathStructure call(c->getFunctionById(nativeID), nullptr);
        for (size_t i = 0; i < args.size(); ++i) call.addChild(args[i]);
        auto options = eo;
        if (isForwardTrig(nativeID)) {
            options.parse_options.angle_unit = ANGLE_UNIT_NONE;
            if (Unit *unit = angleUnit(c, angle)) {
                call[0].multiply(MathStructure(unit));
                call.childUpdated(1);
            }
            if (angle == AngleNotation::quantity && substituteAngleUnits(c, call[0], true)) call.childUpdated(1);
        } else if (call.size() == 1 && logBase) {
            call.addChild(MathStructure(logBase));
        }
        if (nativeID == FUNCTION_ID_TAN) {
            auto exact = options;
            exact.approximation = APPROXIMATION_EXACT;
            MathStructure cosine(c->getFunctionById(FUNCTION_ID_COS), &call[0], nullptr);
            cosine.eval(exact);
            if (cosine.isZero()) {
                c->error(true, "tan is undefined at this angle", nullptr);
                result.setUndefined();
                return 1;
            }
        }
        call.eval(options);
        if (call.isFunction() && call.function()->id() == nativeID) return 0;
        result.set(call);
        return 1;
    }
};

static const SymbolicCall *symbolicCall(const MathStructure &m) {
    return m.isFunction() ? dynamic_cast<const SymbolicCall *>(m.function()) : nullptr;
}

static MathFunction *principalSquareRoot() {
    static auto *root = new SymbolicCall("sqrt", FUNCTION_ID_SQRT, AngleNotation::quantity);
    return root;
}

static MathFunction *symbolicTrig(int id, AngleNotation angle) {
    // The calculator and retained structures outlive ordinary static destruction.
    static const auto calls = [] {
        std::map<std::pair<int, AngleNotation>, MathFunction *> functions;
        for (auto [id, name] : {std::pair{FUNCTION_ID_SIN, "sin"}, {FUNCTION_ID_COS, "cos"},
                               {FUNCTION_ID_TAN, "tan"}, {FUNCTION_ID_CIS, "cis"}}) {
            for (auto angle : {AngleNotation::implicitRadians, AngleNotation::implicitDegrees, AngleNotation::radians,
                              AngleNotation::degrees, AngleNotation::turns, AngleNotation::gradians, AngleNotation::quantity})
                functions[{id, angle}] = new SymbolicCall(name, id, angle);
        }
        return functions;
    }();
    return calls.at({id, angle});
}

// The display structure as nested JSON arrays: [tag, children…] or [tag, "text"].
static void write(std::string &out, const MathStructure &m, const PrintOptions &po, bool complexRadians = false,
                  bool formalSymbols = false, bool primitiveSymbols = false) {
    auto leaf = [&](const char *tag, const std::string &text) {
        out += "[\""; out += tag; out += "\","; quote(out, text); out += ']';
    };
    auto node = [&](const char *tag, const std::string *name = nullptr, const char *angle = nullptr) {
        out += "[\""; out += tag; out += '"';
        if (name) { out += ','; quote(out, *name); }
        if (angle) { out += ','; quote(out, angle); }
        for (size_t i = 0; i < m.size(); i++) { out += ','; write(out, m[i], po, complexRadians, formalSymbols, primitiveSymbols); }
        out += ']';
    };
    const auto formal = [&](const std::string &name) {
        return formalSymbols || (primitiveSymbols && name != "x" && name != "y" && name != "z");
    };
    switch (m.type()) {
        case STRUCT_NUMBER: leaf(po.base == BASE_DECIMAL ? "n" : "x", m.number().print(po)); break;
        case STRUCT_VARIABLE: {
            const auto &name = m.variable()->preferredDisplayName(true, true).name;
            leaf(formal(name) && !m.variable()->isKnown() ? "formal-variable" : "v", name);
            break;
        }
        case STRUCT_SYMBOLIC: leaf(formal(m.symbol()) ? "formal-variable" : "v", m.symbol()); break;
        case STRUCT_UNIT: {
            const auto name = m.print(po);
            leaf("u", name == "tr" ? "turn" : name);
            break;
        }
        case STRUCT_ADDITION: node("+"); break;
        case STRUCT_MULTIPLICATION: node("*"); break;
        case STRUCT_DIVISION: node("/"); break;
        case STRUCT_POWER: node("^"); break;
        case STRUCT_NEGATE: node("-"); break;
        case STRUCT_VECTOR: node("["); break;
        case STRUCT_INVERSE: out += "[\"/\",[\"n\",\"1\"],"; write(out, m[0], po, complexRadians, formalSymbols, primitiveSymbols); out += ']'; break;
        case STRUCT_FUNCTION: {
            std::string name = m.function()->preferredDisplayName(true, true).name;
            const char *angle = nullptr;
            if (const auto *call = symbolicCall(m); call && isForwardTrig(call->nativeID)) {
                angle = call->angle == AngleNotation::implicitRadians ? nullptr
                    : call->angle == AngleNotation::implicitDegrees ? "degrees"
                    : complexRadians && call->angle == AngleNotation::radians ? "radians" : "explicit";
            }
            node("f", &name, angle);
            break;
        }
        default: leaf("x", m.print(po)); break;
    }
}

static std::string writeCoefficients(std::string &json, const MathStructure &items, const PrintOptions &options) {
    std::string text = "[";
    json = "[\"coefficients\"";
    for (size_t i = 0; i < items.size(); ++i) {
        if (i) text += ", ";
        text += items[i].print(options);
        json += ',';
        write(json, items[i], options);
    }
    json += ']';
    return text + ']';
}

// Keep the Horner chain flat at the bridge. Nesting one tree per power can
// exhaust the calculator and Swift stacks well before the polynomial cap.
static std::string writeHorner(std::string &json, const polynomial::Result &view, Calculator *c,
                               const ParseOptions &parse, const PrintOptions &print) {
    const auto start = c->parse(view.hornerStart, parse);
    std::string output(view.hornerSteps.size(), '(');
    output += start.print(print);
    json = "[\"horner\",";
    write(json, start, print);
    for (const auto &step : view.hornerSteps) {
        const auto factor = c->parse(step.factor, parse);
        output += ")" + factor.print(print);
        json += ",[\"horner-step\",";
        write(json, factor, print);
        if (!step.offset.empty()) {
            const auto offset = c->parse(step.offset, parse);
            const auto shown = offset.print(print);
            if (shown.rfind("−", 0) == 0) output += " − " + shown.substr(std::strlen("−"));
            else output += " + " + shown;
            json += ',';
            write(json, offset, print);
        }
        json += ']';
    }
    json += ']';
    return output;
}

// The first whole word the strict parser leaves unknown.
static const MathStructure *symbolic(const MathStructure &m) {
    if (m.isSymbolic()) return &m;
    for (size_t i = 0; i < m.size(); i++) if (const MathStructure *s = symbolic(m[i])) return s;
    return nullptr;
}

static const MathStructure *failedInverse(const MathStructure &m) {
    if (m.isFunction() && m.function()->id() == FUNCTION_ID_POWER_MOD && m.size() == 3
        && m[0].isInteger() && m[1].isMinusOne() && m[2].isInteger()) return &m;
    if (m.isFunction() && m.function()->referenceName() == "modinv" && m.size() == 2) return &m;
    for (size_t i = 0; i < m.size(); i++) if (const MathStructure *call = failedInverse(m[i])) return call;
    return nullptr;
}

// Unit names written as one word that libqalculate only knows as products: 1 kWh, 5 Nm, 2000 mAh.
static bool compoundUnit(const std::string &word) {
    static const std::set<std::string> names{"Wh", "kWh", "MWh", "GWh", "TWh", "mWh", "Ah", "mAh", "Nm", "VA", "kVA", "MVA"};
    return names.count(word) != 0;
}

static const MathStructure *splitUnitWord(Calculator *c, const MathStructure &strict,
                                         const MathStructure &parsed, const ParseOptions &po) {
    if (strict.isSymbolic() && !compoundUnit(strict.symbol()) && !parsed.contains(strict)) {
        MathStructure parts;
        c->parse(&parts, strict.symbol(), po);
        if (parts.containsType(STRUCT_UNIT) && !parts.containsType(STRUCT_FUNCTION)) return &strict;
    }
    for (size_t i = 0; i < strict.size(); i++) {
        if (const MathStructure *word = splitUnitWord(c, strict[i], parsed, po)) return word;
    }
    return nullptr;
}

// Same dimension exactly when the ratio has no units left; unknowns may carry their own.
static bool incompatibleUnits(const MathStructure &a, const MathStructure &b, EvaluationOptions eo) {
    if (!a.representsNumber(true) || !b.representsNumber(true) || a.containsUnknowns() || b.containsUnknowns()) return false;
    eo.approximation = APPROXIMATION_TRY_EXACT;   // exchange rates are approximate
    MathStructure ratio(a);
    ratio.divide(b);
    ratio.eval(eo);
    return ratio.containsType(STRUCT_UNIT);
}

static bool incompatibleUnitSum(const MathStructure &m, const EvaluationOptions &eo) {
    if (m.isAddition() && m.containsType(STRUCT_UNIT)) {
        for (size_t i = 1; i < m.size(); ++i) {
            if (incompatibleUnits(m[0], m[i], eo)) return true;
        }
    }
    for (size_t i = 0; i < m.size(); ++i) {
        if (incompatibleUnitSum(m[i], eo)) return true;
    }
    return false;
}

static const char *simpleDimension(Calculator *c, const MathStructure &quantity) {
    const MathStructure *unit = &quantity;
    if (quantity.isMultiplication() && quantity.size() == 2) {
        if (quantity[0].isNumber()) unit = &quantity[1];
        else if (quantity[1].isNumber()) unit = &quantity[0];
    }
    if (!unit->isUnit()) return nullptr;
    Unit *base = unit->unit()->baseUnit();
    if (Unit *g = c->getActiveUnit("g"); g && base == g->baseUnit()) return "mass";
    if (Unit *m = c->getActiveUnit("m"); m && base == m->baseUnit()) return "length";
    return nullptr;
}

// Preserve explicitly typed units when checking a partial conversion. A derived unit can
// replace a dimension completely, but it cannot introduce an unrelated leftover unit.
using UnitPowers = std::map<Unit *, long>;
static bool unitPowers(const MathStructure &m, UnitPowers &units, long power = 1, bool strict = false) {
    if (m.isUnit()) { units[m.unit()->baseUnit()] += power; return true; }
    if (m.isPower()) {
        return m[1].isInteger() && m[1].number().isGreaterThan(-1000) && m[1].number().isLessThan(1000)
            && unitPowers(m[0], units, power * m[1].number().intValue(), strict);
    }
    if (m.isDivision()) return unitPowers(m[0], units, power, strict) && unitPowers(m[1], units, -power, strict);
    if (m.isInverse()) return unitPowers(m[0], units, -power, strict);
    if (m.isMultiplication()) {
        for (size_t i = 0; i < m.size(); i++) if (!unitPowers(m[i], units, power, strict)) return false;
        return true;
    }
    return !strict || m.isOne();
}

static bool hasUnit(const MathStructure &m) { return m.containsType(STRUCT_UNIT); }

static bool unitless(MathStructure value, EvaluationOptions eo) {
    eo.approximation = APPROXIMATION_TRY_EXACT;
    eo.sync_units = true;
    value.eval(eo);
    return !hasUnit(value);
}

static bool partialConversion(const MathStructure &parsed, const MathStructure &result, const UnitPowers &requested) {
    UnitPowers source, shown;
    unitPowers(parsed, source);
    if (!unitPowers(result, shown)) return false;
    long count = 0;
    for (auto [unit, power] : requested) {
        if (!power || shown[unit] / power < 1) return false;
        long copies = shown[unit] / power;
        count = count == 0 ? copies : std::min(count, copies);
    }
    for (auto [unit, power] : requested) shown[unit] -= power * count;
    for (auto [unit, power] : shown) {
        long original = source[unit];
        if (power && (original == 0 || (power > 0) != (original > 0) || std::abs(power) > std::abs(original))) return false;
    }
    return count > 0;
}

static std::string markedBase(const std::string &digits, int base) {
    if (base < 2 || base > 36) return digits;
    const char *subscript[] = {"₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉"};
    std::string marked = digits;
    for (char d : std::to_string(base)) marked += subscript[d - '0'];
    return marked;
}

static bool isCall(const MathStructure &expression, int id) {
    return expression.isFunction() && expression.function()->id() == id;
}

static bool useBoundedShift(MathStructure &expression, MathFunction *shift) {
    bool changed = false;
    if (isCall(expression, FUNCTION_ID_SHIFT) && expression.function() != shift) {
        expression.setFunction(shift);
        changed = true;
    }
    for (size_t i = 0; i < expression.size(); ++i) {
        if (useBoundedShift(expression[i], shift)) {
            expression.childUpdated(i + 1);
            changed = true;
        }
    }
    return changed;
}

static mpz_srcptr integer(const Number &n) {
    return mpq_numref(n.internalRational());
}

static size_t radixPlaces(mpz_srcptr denominator, int base) {
    const unsigned group = base == 2 ? 1 : base == 8 ? 3 : 4;
    return (mpz_scan1(denominator, 0) + group - 1) / group;
}

static bool radixFractionFits(mpz_srcptr numerator, mpz_srcptr denominator, int base) {
    const auto places = radixPlaces(denominator, base);
    const unsigned group = base == 2 ? 1 : base == 8 ? 3 : 4;
    const auto padding = group * places - mpz_scan1(denominator, 0);
    const auto digits = (mpz_sizeinbase(numerator, 2) + padding + group - 1) / group;
    return std::max(places + 1, digits) + 1 + (base == 16 ? 6 : 3) + (mpz_sgn(numerator) < 0 ? 3 : 0) <= 20'000;
}

static constexpr size_t scalarDisplayLimit = 20'000;
static constexpr unsigned machineWidthLimit = 64;

// The reduced denominator must divide base^places. Remove each prime in
// the radix at once, and take the largest exponent ratio rounded up.
static std::optional<size_t> fractionalRadixPlaces(mpz_srcptr denominator, int base) {
    mpz_class remaining(denominator);
    size_t places = 0;
    for (int prime = 2; base > 1; ++prime) {
        if (base % prime != 0) continue;
        unsigned multiplicity = 0;
        do {
            base /= prime;
            ++multiplicity;
        } while (base % prime == 0);
        const mpz_class factor(prime);
        const auto exponent = mpz_remove(remaining.get_mpz_t(), remaining.get_mpz_t(), factor.get_mpz_t());
        places = std::max(places, (exponent + multiplicity - 1) / multiplicity);
    }
    return remaining == 1 ? std::optional(places) : std::nullopt;
}

static std::string radixText(const Number &value, int base, std::string &refusal) {
    const auto &rational = value.internalRational();
    const auto numerator = mpq_numref(rational);
    const auto denominator = mpq_denref(rational);
    const bool fraction = mpz_cmp_ui(denominator, 1) != 0;
    const char *prefix = base == 2 ? "0b" : base == 8 ? "0o" : base == 16 ? "0x" : nullptr;
    mpz_class magnitude;
    size_t places = 0;
    if (fraction) {
        if (!prefix && (mpz_sizeinbase(numerator, base) > scalarDisplayLimit + 1 ||
            mpz_sizeinbase(denominator, base) > scalarDisplayLimit + 1)) {
            refusal = "Radix fraction is too large to display";
            return {};
        }
        const auto finite = prefix
            ? (mpz_popcount(denominator) == 1 ? std::optional(radixPlaces(denominator, base)) : std::nullopt)
            : fractionalRadixPlaces(denominator, base);
        if (!finite) {
            refusal = "No terminating base-" + std::to_string(base) + " representation";
            return {};
        }
        places = *finite;
        const size_t overhead = 1 + (base >= 10 ? 6 : 3) + (mpz_sgn(numerator) < 0 ? 3 : 0);
        if (places + 1 + overhead > scalarDisplayLimit ||
            (prefix && !radixFractionFits(numerator, denominator, base))) {
            refusal = "Radix fraction is too large to display";
            return {};
        }
        if (prefix) {
            const unsigned group = base == 2 ? 1 : base == 8 ? 3 : 4;
            mpz_mul_2exp(magnitude.get_mpz_t(), numerator, group * places - mpz_scan1(denominator, 0));
        } else {
            mpz_ui_pow_ui(magnitude.get_mpz_t(), base, places);
            mpz_divexact(magnitude.get_mpz_t(), magnitude.get_mpz_t(), denominator);
            mpz_mul(magnitude.get_mpz_t(), magnitude.get_mpz_t(), numerator);
        }
        if (mpz_sizeinbase(magnitude.get_mpz_t(), base) + overhead > scalarDisplayLimit + 1) {
            refusal = "Radix fraction is too large to display";
            return {};
        }
        mpz_abs(magnitude.get_mpz_t(), magnitude.get_mpz_t());
    } else {
        if (mpz_sizeinbase(numerator, base) > 2'000'001) {
            refusal = "Answer has too many digits to format";
            return {};
        }
        mpz_abs(magnitude.get_mpz_t(), numerator);
    }
    std::string digits = magnitude.get_str(-base);
    if (places) {
        if (digits.size() <= places) digits.insert(0, places + 1 - digits.size(), '0');
        digits.insert(digits.size() - places, 1, '.');
    }
    std::string shown = !fraction && prefix ? prefix + digits : markedBase(digits, base);
    if (mpz_sgn(numerator) < 0) shown.insert(0, "−");
    if (fraction && shown.size() > scalarDisplayLimit) {
        refusal = "Radix fraction is too large to display";
        return {};
    }
    return shown;
}

int qalc_lock_instance(int descriptor) {
    while (true) {
        struct flock lock{};
        lock.l_type = F_WRLCK;
        lock.l_whence = SEEK_SET;
        if (fcntl(descriptor, F_SETLK, &lock) == 0) return 0;
        if (errno == EINTR) continue;
        if (errno != EACCES && errno != EAGAIN) return -1;
        if (fcntl(descriptor, F_GETLK, &lock) != 0) return -1;
        if (lock.l_type != F_UNLCK) return lock.l_pid;
    }
}

char *qalc_decimal_hex(const char *digits) {
    mpz_class value;
    if (value.set_str(digits, 10) != 0) return nullptr;
    mpz_class magnitude = abs(value);
    const auto hex = (value < 0 ? "-0x" : "0x") + magnitude.get_str(16);
    return strdup(hex.c_str());
}

static Number number(const mpz_class &n) {
    Number result;
    result.setInternal(n.get_mpz_t());
    return result;
}

static Number rationalNumber(const mpq_class &value);

struct FlintInteger {
    fmpz_t raw;
    FlintInteger() { fmpz_init(raw); }
    explicit FlintInteger(mpz_srcptr n) : FlintInteger() { fmpz_set_mpz(raw, n); }
    FlintInteger(const FlintInteger &) = delete;
    ~FlintInteger() { fmpz_clear(raw); }
};

static mpz_class integer(const fmpz *n) {
    mpz_class value;
    fmpz_get_mpz(value.get_mpz_t(), n);
    return value;
}

// Factor workers own their inputs and never touch the Calculator or request. FLINT's
// uninterruptible calls can finish after Stop, with a fixed bound on abandoned work.
static std::mutex slotMutex;
static std::condition_variable slotChanged;
static int flintJobs = 0;
static int baseSlotWaiters = 0;
static std::atomic<unsigned long long> flintStarted{0}, flintMaxNanoseconds{0};
unsigned long long qalc_flint_started() { return flintStarted.load(); }
unsigned long long qalc_flint_max_nanoseconds() { return flintMaxNanoseconds.load(); }
void qalc_flint_reset_max_nanoseconds() { flintMaxNanoseconds = 0; }

static void recordFlintDuration(Clock::duration duration) {
    const auto elapsed = static_cast<unsigned long long>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(duration).count());
    auto longest = flintMaxNanoseconds.load();
    while (elapsed > longest && !flintMaxNanoseconds.compare_exchange_weak(longest, elapsed)) {}
}

static void prepareFlint() {
    static const bool initialized = [] {
        flint_set_num_threads(4);
        flint_reset_num_workers(0);
        return true;
    }();
    (void)initialized;
}

// These boundaries are outside calculate()/eval(), so only settings, temporary
// bindings, control and message scopes can be live on the shared Calculator.
class CalculatorSession {
    Calculator *c;
    QalcRequest &request;
    std::vector<Variable *> temporary;
    const int precision;
    const Number outputBase;

    void startControl(Clock::time_point deadline) {
        const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(deadline - Clock::now()).count();
        c->startControl(static_cast<int>(std::max<long long>(1, remaining)));
        request.active = c;
        if (request.cancelled || remaining <= 0) c->abort();
    }

public:
    CalculatorSession(Calculator *c, QalcRequest &request)
        : c(c), request(request), precision(c->getPrecision()), outputBase(c->customOutputBase()) {
        {
            std::lock_guard lock(request.mutex);
            startControl(request.deadline);
        }
        for (const auto &[name, bound] : request.bindings)
            temporary.push_back(c->addVariable(new KnownVariable("", name, bound->exact), false, false));
    }

    ~CalculatorSession() {
        for (auto *variable : temporary) variable->destroy();
        c->setPrecision(precision);
        c->setCustomOutputBase(outputBase);
        std::lock_guard lock(request.mutex);
        if (request.cancelled) request.status = QALC_STATUS_STOPPED;
        else if (c->aborted() || Clock::now() >= request.deadline) request.status = QALC_STATUS_TIMEOUT;
        request.active = nullptr;
        c->stopControl();
        while (c->endTemporaryStopMessages(static_cast<int *>(nullptr)) >= 0) {}
        c->clearMessages();
    }

    bool running() const { return !c->aborted() && Clock::now() < request.deadline; }
    QalcRequest &owner() const { return request; }

    template<class Calculate>
    bool within(std::chrono::milliseconds budget, Calculate calculate) {
        const auto deadline = std::min(request.deadline, Clock::now() + budget);
        {
            std::lock_guard lock(request.mutex);
            startControl(deadline);
        }
        const bool valid = calculate(deadline) && !c->aborted() && Clock::now() < deadline;
        {
            std::lock_guard lock(request.mutex);
            startControl(request.deadline);
        }
        return valid && running();
    }

    template<class Wait>
    void outsideLane(Wait wait, bool suppressingMessages) {
        std::vector<CalculatorMessage> messages, suppressed;
        if (suppressingMessages) c->endTemporaryStopMessages(false, &suppressed);
        for (auto *message = c->message(); message; message = c->nextMessage()) messages.push_back(*message);
        const int activePrecision = c->getPrecision();
        const Number activeBase = c->customOutputBase();
        for (auto *variable : temporary) variable->setActive(false);
        c->setPrecision(precision);
        c->setCustomOutputBase(outputBase);
        {
            std::lock_guard lock(request.mutex);
            request.active = nullptr;
            c->stopControl();
        }
        qalc_calculator_leave();
        wait();
        qalc_calculator_enter(request.preview);
        {
            std::lock_guard lock(request.mutex);
            startControl(request.deadline);
        }
        for (auto *variable : temporary) variable->setActive(true);
        c->setPrecision(activePrecision);
        c->setCustomOutputBase(activeBase);
        c->addMessages(&messages);
        if (suppressingMessages) {
            c->beginTemporaryStopMessages();
            c->addMessages(&suppressed);
        }
    }
};

template<class Result>
class FlintJob {
    std::mutex mutex;
    std::condition_variable finished;
    std::optional<Result> result;

    static void releaseSlot() {
        {
            std::lock_guard lock(slotMutex);
            --flintJobs;
        }
        slotChanged.notify_all();
    }

    static bool reserveSlot(CalculatorSession *session, bool suppressingMessages, bool canWait) {
        std::unique_lock lock(slotMutex);
        auto *request = session ? &session->owner() : nullptr;
        const bool base = request && !request->preview;
        if (flintJobs < 2 && (base || baseSlotWaiters == 0)) {
            ++flintJobs;
            return true;
        }
        if (!base || !canWait || !session->running()) return false;
        ++baseSlotWaiters;
        lock.unlock();
        bool reserved = false;
        session->outsideLane([&] {
            lock.lock();
            while (flintJobs == 2 && !qalc_request_cancelled(request) && Clock::now() < request->deadline)
                slotChanged.wait_until(lock, std::min(request->deadline, Clock::now() + 5ms));
            --baseSlotWaiters;
            if (flintJobs < 2 && !qalc_request_cancelled(request) && Clock::now() < request->deadline) {
                ++flintJobs;
                reserved = true;
            }
            lock.unlock();
        }, suppressingMessages);
        if (reserved && !session->running()) {
            releaseSlot();
            return false;
        }
        return reserved;
    }

public:
    template<class Operation>
    static std::shared_ptr<FlintJob> start(Operation operation, CalculatorSession *session = nullptr,
                                           bool suppressingMessages = false, bool canWait = true) {
        if (!reserveSlot(session, suppressingMessages, canWait)) return {};
        const auto barrier = session ? session->owner().hold : nullptr;
        auto job = std::make_shared<FlintJob>();
        prepareFlint();
        try {
            std::thread([job, operation = std::move(operation), barrier] {
                bool held = false;
                if (barrier) {
                    std::unique_lock lock(barrier->mutex);
                    if (barrier->admitted < barrier->count) {
                        held = true;
                        ++barrier->admitted;
                        ++barrier->entered;
                        barrier->changed.notify_all();
                        barrier->changed.wait(lock, [&] { return barrier->released; });
                    }
                }
                flint_reset_num_workers(3);
                const auto start = Clock::now();
                auto result = operation();
                flint_cleanup();
                recordFlintDuration(Clock::now() - start);
                {
                    std::lock_guard lock(job->mutex);
                    job->result = std::move(result);
                    releaseSlot();
                }
                if (held) {
                    std::lock_guard lock(barrier->mutex);
                    ++barrier->finished;
                    barrier->changed.notify_all();
                }
                job->finished.notify_one();
            }).detach();
            ++flintStarted;
        } catch (const std::system_error &) {
            releaseSlot();
            return {};
        }
        return job;
    }

    std::optional<Result> wait(CalculatorSession &session, Clock::time_point deadline, bool suppressingMessages = false) {
        if (!session.running()) return {};
        auto &request = session.owner();
        std::unique_lock lock(mutex);
        if (!result) {
            session.outsideLane([&] {
                while (!result && !qalc_request_cancelled(&request) && Clock::now() < deadline &&
                       !(request.hold && request.hold->expired))
                    finished.wait_until(lock, std::min(deadline, Clock::now() + 5ms));
                if (request.hold && request.hold->expired) request.deadline = Clock::now();
                // Never acquire the Calculator lease while holding a job's mutex.
                lock.unlock();
            }, suppressingMessages);
            lock.lock();
        }
        return session.running() && Clock::now() < deadline ? result : std::nullopt;
    }

    // A libqalculate callback cannot park its active calculate() frame.
    std::optional<Result> waitInCallback(Calculator *c, Clock::time_point deadline) {
        std::unique_lock lock(mutex);
        while (!result && !c->aborted() && Clock::now() < deadline)
            finished.wait_until(lock, std::min(deadline, Clock::now() + 5ms));
        return !c->aborted() && Clock::now() < deadline ? result : std::nullopt;
    }
};

using polynomial::Expression;
using PolynomialForm = polynomial::Form;

struct PolynomialWork {
    std::vector<Expression> arguments;
    PolynomialForm form;
    PolynomialForm preferred;
    std::string variable;
    std::shared_ptr<FlintJob<polynomial::Result>> job;
};

struct RealSetWork {
    Expression expression;
    std::string variable;
    polynomial::Relation relation;
    std::shared_ptr<FlintJob<polynomial::RealSet>> job;
};

static MathStructure evaluated(const MathStructure &m, const EvaluationOptions &eo);
static bool simpleConstant(const MathStructure &m);
static std::string symbolName(const MathStructure &m);
static bool containsAlgebraSymbol(const MathStructure &m, const std::string &name);

static bool polynomialVariable(const std::string &name) {
    return name.size() == 1 && ((name[0] >= 'a' && name[0] <= 'z') || (name[0] >= 'A' && name[0] <= 'Z'));
}
constexpr const char *inferPolynomialVariable = "SangiInferPolynomialVariable";

struct PolynomialSyntax {
    Calculator *calculator;
    const QalcRequest *request;
    const EvaluationOptions &options;
    std::set<std::string> variables;
    unsigned nodes = 0;
    bool tooLarge = false;
    std::string limitVariable;
    bool readSeries = false;

    std::optional<Expression> constantPower(const Expression &base, const Expression &exponent) {
        if (base.operation != 'n' || exponent.operation != 'n') return {};
        const mpq_class q(base.atom), power(exponent.atom);
        if (power.get_den() != 1 || (q == 0 && power <= 0)) return {};
        if (q == 0 || q == 1) return base;
        mpz_class n = q.get_num(), d = q.get_den();
        if (q == -1)
            return Expression{'n', mpz_odd_p(mpq_numref(power.get_mpq_t())) ? "-1" : "1", {}};
        if (power < -4096 || power > 4096) { tooLarge = true; return {}; }
        const auto count = static_cast<unsigned long>(std::abs(power.get_num().get_si()));
        for (const auto *part : {&n, &d}) {
            if ((mpz_sizeinbase(part->get_mpz_t(), 2) - 1) * count >= 4096) {
                tooLarge = true;
                return {};
            }
        }
        mpz_pow_ui(n.get_mpz_t(), n.get_mpz_t(), count);
        mpz_pow_ui(d.get_mpz_t(), d.get_mpz_t(), count);
        if (mpz_sizeinbase(n.get_mpz_t(), 2) > 4096 || mpz_sizeinbase(d.get_mpz_t(), 2) > 4096) {
            tooLarge = true;
            return {};
        }
        mpq_class value = power < 0 ? mpq_class(d, n) : mpq_class(n, d);
        value.canonicalize();
        return Expression{'n', value.get_str(), {}};
    }

    std::optional<Expression> retained(const QalcValue &value, unsigned depth = 0) {
        if (value.realSet) return {};
        auto operand = read(value.exact, depth + 1);
        if (!operand || value.conditions.empty()) return operand;
        Expression result{'r', {}, {std::move(*operand)}};
        for (const auto &condition : value.conditions) {
            ParseOptions symbols;
            symbols.units_enabled = false;
            symbols.variables_enabled = false;
            auto guard = read(calculator->parse(condition.expression, symbols), depth + 1);
            if (!guard) return {};
            result.children.push_back(std::move(*guard));
        }
        return result;
    }

    std::optional<Expression> read(const MathStructure &m, unsigned depth = 0) {
        if (++nodes > 512 || depth > 48) { tooLarge = true; return {}; }
        if (readSeries && m.isFunction() && m.size() == 1) {
            const auto id = m.function()->id();
            const char *name = nullptr;
            auto argument = m[0];
            switch (id) {
                case FUNCTION_ID_EXP: name = "exp"; break;
                case FUNCTION_ID_LOG: name = "ln"; break;
                case FUNCTION_ID_SQRT: name = "sqrt"; break;
                case FUNCTION_ID_SIN: name = "sin"; break;
                case FUNCTION_ID_COS: name = "cos"; break;
                case FUNCTION_ID_TAN: name = "tan"; break;
                default: return {};
            }
            if (isForwardTrig(id)) {
                const auto radian = [this](const MathStructure &unit) {
                    return unit.isUnit() && !unit.prefix() && unit.unit() == calculator->getRadUnit();
                };
                bool radians = false;
                if (argument.isMultiplication()) {
                    for (size_t i = 0; i < argument.size(); ++i) {
                        if (!radian(argument[i])) continue;
                        argument.delChild(i + 1);
                        if (argument.size() == 1) argument.setToChild(1);
                        radians = true;
                        break;
                    }
                }
                if (!radians && options.parse_options.angle_unit == ANGLE_UNIT_DEGREES) return {};
            }
            auto operand = read(argument, depth + 1);
            if (!operand) return {};
            return Expression{'f', name, {std::move(*operand)}};
        }
        if (readSeries && m.isPower() && m.size() == 2 && m[0].isVariable() &&
            m[0].variable()->id() == VARIABLE_ID_E) {
            auto exponent = read(m[1], depth + 1);
            if (!exponent) return {};
            return Expression{'f', "exp", {std::move(*exponent)}};
        }
        if (m.isFunction() && m.function()->referenceName() == "collect" && (m.size() == 1 || m.size() == 2)) {
            auto variable = m.size() == 2 ? symbolName(m[1]) : std::string(inferPolynomialVariable);
            if (variable == inferPolynomialVariable) variable.clear();
            else if (!polynomialVariable(variable) || (m[1].isVariable() && m[1].variable()->isKnown())) return {};
            if (auto operand = read(m[0], depth + 1)) return Expression{'c', std::move(variable), {std::move(*operand)}};
            return {};
        }
        if (m.isNumber() && m.number().isRational() && !m.isApproximate()) {
            const auto &value = m.number().internalRational();
            if (mpz_sizeinbase(mpq_numref(value), 2) > 4096 || mpz_sizeinbase(mpq_denref(value), 2) > 4096) {
                tooLarge = true;
                return {};
            }
            return Expression{'n', mpq_class(value).get_str(), {}};
        }
        if (m.isVariable() && m.variable()->isKnown()) {
            if (!request) {
                if (!m.variable()->isBuiltin()) return read(static_cast<KnownVariable *>(m.variable())->get(), depth + 1);
                return {};
            }
            for (const auto &[name, bound] : request->bindings) {
                if (m.variable()->referenceName() != name) continue;
                return retained(*bound, depth);
            }
            return {};
        }
        if (m.isVariable() || m.isSymbolic()) {
            const std::string name = m.isSymbolic() ? m.symbol() : m.variable()->referenceName();
            if (!polynomialVariable(name) && (limitVariable.empty() || name != limitVariable)) return {};
            variables.insert(name);
            if (variables.size() > 4) { tooLarge = true; return {}; }
            return Expression{'v', name, {}};
        }
        if (m.isPower()) {
            if (m.size() != 2) return {};
            auto base = read(m[0], depth + 1);
            if (!base) return {};
            auto exponent = read(m[1], depth + 1);
            if (!exponent) return {};
            if (exponent->operation != 'n' && simpleConstant(m[1])) {
                auto simplified = evaluated(m[1], options);
                if (simplified.isNumber() && simplified.number().isRational() && !simplified.isApproximate()) {
                    const auto &value = simplified.number().internalRational();
                    if (mpz_sizeinbase(mpq_numref(value), 2) > 4096 || mpz_sizeinbase(mpq_denref(value), 2) > 4096) {
                        tooLarge = true;
                        return {};
                    }
                    exponent = Expression{'n', mpq_class(value).get_str(), {}};
                }
            }
            if (auto folded = constantPower(*base, *exponent)) return folded;
            if (tooLarge) return {};
            return Expression{'^', {}, {std::move(*base), std::move(*exponent)}};
        }
        if (m.isInverse() && m.size() == 1) {
            if (++nodes > 512 || depth == 48) { tooLarge = true; return {}; }
            auto base = read(m[0], depth + 1);
            if (base) return Expression{'^', {}, {std::move(*base), {'n', "-1", {}}}};
            return {};
        }
        char operation;
        switch (m.type()) {
            case STRUCT_ADDITION: operation = '+'; break;
            case STRUCT_MULTIPLICATION: operation = '*'; break;
            case STRUCT_DIVISION: operation = '/'; break;
            case STRUCT_NEGATE: operation = '-'; break;
            default: return {};
        }
        if (!m.size()) return {};
        Expression result{operation, {}, {}};
        for (size_t i = 0; i < m.size(); ++i) {
            auto child = read(m[i], depth + 1);
            if (!child) return {};
            result.children.push_back(std::move(*child));
        }
        return result;
    }
};

// Track possible monomials before scheduling. Cancellation can only shrink these
// supports. Worker-side checks also bound the actual intermediate coefficients.
static bool hasIntegerPowers(const Expression &expression) {
    if (expression.operation == '^') {
        const auto &exponent = expression.children[1];
        if (exponent.operation != 'n' || exponent.atom.find('/') != std::string::npos) return false;
    }
    return std::all_of(expression.children.begin(), expression.children.end(), hasIntegerPowers);
}

class PolynomialAdmission {
    using Monomial = std::array<unsigned, 4>;
    using Terms = std::set<Monomial>;
    struct Shape { Terms numerator, denominator; };
    struct OverBudget {};
    const std::vector<std::string> &variables;
    const unsigned degreeLimit;
    const long exponentLimit;
    const Terms one{Monomial{}};

    void insert(Terms &terms, const Monomial &powers) const {
        unsigned degree = 0;
        for (auto exponent : powers) degree += exponent;
        if (degree > degreeLimit) throw OverBudget{};
        terms.insert(powers);
        if (terms.size() > 256) throw OverBudget{};
    }

    Terms multiply(const Terms &left, const Terms &right) const {
        Terms result;
        for (const auto &a : left) {
            for (const auto &b : right) {
                Monomial powers;
                for (size_t i = 0; i < powers.size(); ++i) powers[i] = a[i] + b[i];
                insert(result, powers);
            }
        }
        return result;
    }

    void cancelMonomial(Shape &shape) const {
        if (shape.numerator.empty()) { shape.denominator = one; return; }
        if (shape.denominator == one) return;
        Monomial common;
        common.fill(128);
        for (const auto *terms : {&shape.numerator, &shape.denominator}) {
            for (const auto &term : *terms) {
                for (size_t i = 0; i < common.size(); ++i) common[i] = std::min(common[i], term[i]);
            }
        }
        if (common == Monomial{}) return;
        for (auto *terms : {&shape.numerator, &shape.denominator}) {
            Terms shifted;
            for (auto term : *terms) {
                for (size_t i = 0; i < term.size(); ++i) term[i] -= common[i];
                shifted.insert(term);
            }
            *terms = std::move(shifted);
        }
    }

    static const Expression *negated(const Expression &e) {
        if (e.operation == '-') return &e.children.front();
        if (e.operation != '*' || e.children.size() != 2) return nullptr;
        if (e.children[0].operation == 'n' && e.children[0].atom == "-1") return &e.children[1];
        if (e.children[1].operation == 'n' && e.children[1].atom == "-1") return &e.children[0];
        return nullptr;
    }

    Shape read(const Expression &e) const {
        switch (e.operation) {
            case 'n': return {one, one};
            case 'v': {
                Monomial powers{};
                powers[std::find(variables.begin(), variables.end(), e.atom) - variables.begin()] = 1;
                return {{powers}, one};
            }
            default: break;
        }
        auto first = read(e.children.front());
        if (e.operation == 'c') return first;
        if (e.operation == 'r') {
            for (size_t i = 1; i < e.children.size(); ++i) read(e.children[i]);
            return first;
        }
        if (e.operation == '^') {
            const auto &exponent = e.children[1];
            if (exponent.operation != 'n') return first;
            const mpq_class power(exponent.atom);
            if (power.get_den() != 1) return first;
            if (power < -exponentLimit || power > exponentLimit) throw OverBudget{};
            const auto signedPower = power.get_num().get_si();
            if (signedPower < 0) first.numerator.swap(first.denominator);
            Shape result{one, one};
            for (auto n = std::abs(signedPower); n;) {
                if (n & 1) {
                    result.numerator = multiply(result.numerator, first.numerator);
                    result.denominator = multiply(result.denominator, first.denominator);
                }
                n >>= 1;
                if (n) {
                    first.numerator = multiply(first.numerator, first.numerator);
                    first.denominator = multiply(first.denominator, first.denominator);
                }
            }
            return result;
        }
        std::vector<bool> cancelled(e.children.size());
        if (e.operation == '+') {
            for (size_t i = 0; i < e.children.size(); ++i) {
                if (cancelled[i]) continue;
                for (size_t j = i + 1; j < e.children.size(); ++j) {
                    if (cancelled[j]) continue;
                    const auto *a = negated(e.children[i]), *b = negated(e.children[j]);
                    if ((a && *a == e.children[j]) || (b && *b == e.children[i])) {
                        cancelled[i] = cancelled[j] = true;
                        break;
                    }
                }
            }
        }
        if (cancelled[0]) first = {{}, one};
        for (size_t i = 1; i < e.children.size(); ++i) {
            auto next = read(e.children[i]);
            if (cancelled[i]) continue;
            if (e.operation == '/') next.numerator.swap(next.denominator);
            if (e.operation == '+') {
                auto extra = multiply(first.denominator, next.numerator);
                first.numerator = multiply(first.numerator, next.denominator);
                for (const auto &term : extra) insert(first.numerator, term);
            } else first.numerator = multiply(first.numerator, next.numerator);
            first.denominator = multiply(first.denominator, next.denominator);
            cancelMonomial(first);
        }
        return first;
    }

public:
    explicit PolynomialAdmission(const std::vector<std::string> &variables, unsigned degreeLimit = 128, long exponentLimit = 128)
        : variables(variables), degreeLimit(degreeLimit), exponentLimit(exponentLimit) {}

    bool accepts(const Expression &argument) const {
        try {
            read(argument);
            return true;
        } catch (const OverBudget &) {
            return false;
        }
    }
    bool accepts(const std::vector<Expression> &arguments) const {
        return std::all_of(arguments.begin(), arguments.end(), [&](const auto &argument) { return accepts(argument); });
    }
};

static bool unknownPolynomialWord(const MathStructure &m) {
    if (m.isSymbolic() && m.symbol().size() > 1)
        return m.symbol().find_first_not_of("xyz") != std::string::npos;
    if (m.isFunction() && m.function()->referenceName() == "interpolate") return false;
    const size_t count = m.isFunction() && m.function()->referenceName() == "collect" && m.size()
        ? 1 : m.size();
    for (size_t i = 0; i < count; ++i)
        if (unknownPolynomialWord(m[i])) return true;
    return false;
}

static unsigned linearDegree(const Expression &e) {
    if (e.operation == 'n') return 0;
    if (e.operation == 'v') return 1;
    if (e.operation != '+' && e.operation != '-' && e.operation != '*') return 2;
    unsigned degree = 0;
    for (const auto &child : e.children) {
        const auto order = linearDegree(child);
        degree = e.operation == '*' ? degree + order : std::max(degree, order);
        if (degree > 1) return 2;
    }
    return degree;
}

static PolynomialForm polynomialCommand(const MathStructure &m) {
    if (m.isFunction()) {
        const auto &name = m.function()->referenceName();
        for (auto [word, mode] : {std::pair{"together", PolynomialForm::combined}, {"cancel", PolynomialForm::combined},
                                  {"apart", PolynomialForm::apart}, {"gcd", PolynomialForm::gcd},
                                  {"lcm", PolynomialForm::lcm}, {"quotient", PolynomialForm::quotient},
                                  {"remainder", PolynomialForm::remainder}, {"divrem", PolynomialForm::divrem},
                                  {"zeros", PolynomialForm::zeros}, {"collect", PolynomialForm::collected},
                                  {"coefficients", PolynomialForm::coefficients}})
            if (name == word) return mode;
    }
    return PolynomialForm::automatic;
}

static bool flintPrime(mpz_srcptr n) {
    if (mpz_cmp_ui(n, 2) < 0) return false;
    const FlintInteger value(n);
    return fmpz_is_prime(value.raw);
}

static constexpr size_t primeProofBits = 1024;
static constexpr size_t integerOperandBits = 4096;
static constexpr unsigned long combinationWorkBits = 16'000'000;

enum class Primality { composite, prime, probable };

static Primality primality(mpz_srcptr n) {
    if (mpz_sizeinbase(n, 2) <= primeProofBits)
        return flintPrime(n) ? Primality::prime : Primality::composite;
    return mpz_sgn(n) > 0 && mpz_probab_prime_p(n, 25) ? Primality::probable : Primality::composite;
}

struct FactorWork : factor_worker::Step {
    // Only the fallback may still have an in-process stage running on timeout.
    std::shared_ptr<FlintJob<factor_worker::Step>> job;
    std::string source;
    int form = 0;
    bool hasCheckpoint = false;
};

static factor_worker::Outcome factorInteger(CalculatorSession &session, FactorWork &work) {
    using namespace factor_worker;
    auto &request = session.owner();
    if (!work.job && !request.hold && !work.pending.empty() && session.running()) {
        auto *probe = request.factorProbe;
        if (probe && probe->claimed.exchange(true)) probe = nullptr;
        Outcome outcome = Outcome::unavailable;
        session.outsideLane([&] {
            outcome = run(work, work.hasCheckpoint, request.deadline, request.preview, probe, [&] {
                if (probe && probe->expired) request.deadline = Clock::now();
                return qalc_request_cancelled(&request) || Clock::now() >= request.deadline;
            }, [] { ++flintStarted; }, recordFlintDuration);
        }, false);
        if (outcome != Outcome::unavailable) return outcome;
    }

    while (!work.pending.empty() && session.running()) {
        const auto &piece = work.pending.back();
        std::optional<Step> step;
        if (mpz_sizeinbase(piece.n.get_mpz_t(), 2) <= 32) {
            step = factor(piece);
        } else {
            if (!work.job) work.job = FlintJob<Step>::start([piece] { return factor(piece); }, &session);
            if (!work.job) return Outcome::busy;
            work.hasCheckpoint = true;
            step = work.job->wait(session, request.deadline);
            if (!step) break;
            work.job.reset();
        }
        adopt(work, std::move(*step));
        work.hasCheckpoint = true;
    }
    return work.pending.empty() ? Outcome::complete : Outcome::interrupted;
}

static MathStructure factorProduct(const std::map<mpz_class, unsigned long> &powers, bool negative) {
    MathStructure result;
    for (const auto &[factor, exponent] : powers) {
        MathStructure term(number(factor));
        if (exponent > 1) term.raise(MathStructure(number(mpz_class(exponent))));
        if (result.isZero()) result = term;
        else result.multiply(term, true);
    }
    if (negative) result.negate();
    return result;
}

static MathStructure evaluated(const MathStructure &m, const EvaluationOptions &eo) {
    MathStructure result(m);
    result.eval(eo);
    return result;
}

static bool exactInteger(const MathStructure &m) {
    return m.isInteger() && m.number().isRational();
}

static bool oversizedExact(const MathStructure &m, size_t bits) {
    if (!m.isNumber() || !m.number().isRational() || m.isApproximate()) return false;
    const auto &q = m.number().internalRational();
    return mpz_sizeinbase(mpq_numref(q), 2) > bits || mpz_sizeinbase(mpq_denref(q), 2) > bits;
}

static bool simpleConstant(const MathStructure &m) {
    if (m.isNumber() || (m.isVariable() && m.variable()->isKnown())) return true;
    if (!m.isAddition() && !m.isMultiplication() && !m.isPower() && !m.isDivision() && !m.isNegate() && !m.isInverse())
        return false;
    for (size_t i = 0; i < m.size(); ++i) if (!simpleConstant(m[i])) return false;
    return true;
}

static constexpr const char *matrixSizeLimit = "Matrix size limit is 32×32";
static constexpr const char *matrixEntryLimit = "Exact matrix entries are limited to 512 bits";
static constexpr const char *datasetSizeLimit = "Dataset size limit is 4,096 values";
static constexpr const char *finiteRangeLimit = "Finite sums and products are limited to 10,000 terms";
struct RuntimeFailure {
    std::string message;
    QalcStatusCode status = QALC_STATUS_ERROR;
    const char *coverage = nullptr;
};
static thread_local RuntimeFailure runtimeFailure;
static thread_local bool usedSpectrumEstimate;
static thread_local DistributionResult usedDistribution;
static thread_local bool usedPairedScalar;

static const MathStructure *divisor(const MathStructure &);
static bool indeterminate(const MathStructure &, const EvaluationOptions &, bool);
static const char *admissionLimit(const MathStructure &, const EvaluationOptions &, bool);
static bool affine(MathStructure, const MathStructure &, const EvaluationOptions &, Number &, Number &);

static bool seriesTermDefined(const MathStructure &term, const MathStructure &index, const Number &start,
                              const EvaluationOptions &eo) {
    if (CALCULATOR->aborted()) return false;
    if (term.isFunction() &&
        !(isCall(term, FUNCTION_ID_FACTORIAL) && term.size() == 1 && term[0] == index && !start.isNegative())) return false;
    for (size_t i = 0; i < term.size(); ++i)
        if (!seriesTermDefined(term[i], index, start, eo)) return false;
    const MathStructure *denominator = divisor(term);
    if (term.isPower()) {
        const auto exponent = exactInteger(term[1]) ? MathStructure(term[1]) : evaluated(term[1], eo);
        if (exactInteger(exponent)) {
            if (!exponent.number().isPositive()) denominator = &term[0];
        } else {
            // Affine integer exponents keep rational powers defined throughout
            // the tail. A zero base additionally needs positive exponents.
            if (!simpleConstant(term[0])) return false;
            const auto base = evaluated(term[0], eo);
            Number slope, offset;
            if (!base.isNumber() || !base.number().isRational() || base.isApproximate() ||
                !affine(exponent, index, eo, slope, offset) || !slope.isInteger() || !offset.isInteger()) return false;
            if (base.isZero() && (!slope.isPositive() || !(slope * start + offset).isPositive())) return false;
        }
    }
    if (denominator) {
        if (*denominator == index) {
            if (!start.isPositive()) return false;
        } else if (denominator->isPower() && (*denominator)[0] == index) {
            if (!start.isPositive() || !exactInteger(evaluated((*denominator)[1], eo))) return false;
        } else if (denominator->isPower() && simpleConstant((*denominator)[0])) {
            // The recursive pass proved the exponent is valid; here we
            // additionally need this power to be nonzero.
            const auto base = evaluated((*denominator)[0], eo);
            if (!base.isNumber() || !base.number().isRational() || base.isZero()) return false;
        } else if (isCall(*denominator, FUNCTION_ID_FACTORIAL) && denominator->size() == 1 && (*denominator)[0] == index) {
            if (start.isNegative()) return false;
        } else if (simpleConstant(*denominator)) {
            const auto value = evaluated(*denominator, eo);
            if (!value.isNumber() || !value.number().isRational() || value.isZero()) return false;
        } else return false;
    }
    return true;
}

struct GeometricTerm {
    Number coefficient{1}, ratio{1};
};

// Read a normalized power as coefficient * ratio^index. Qalc can leave
// negative bases under an outer reciprocal even after exact evaluation.
static std::optional<GeometricTerm> geometricPower(const MathStructure &factor, const MathStructure &index,
                                                    const EvaluationOptions &eo) {
    if (!factor.isPower()) return {};
    // seriesTermDefined has already checked that each exponent of zero is positive.
    if (factor[0].isZero()) return GeometricTerm{Number(0), Number(1)};
    const auto boundedExponent = [](const Number &value) {
        return value.isInteger() && !value.isApproximate() && !value.isLessThan(-128) && !value.isGreaterThan(128);
    };
    Number slope, offset;
    if (factor[0].isNumber() && factor[0].number().isRational() && !factor[0].isZero() &&
        !oversizedExact(factor[0], 128) && affine(factor[1], index, eo, slope, offset) &&
        boundedExponent(slope) && boundedExponent(offset)) {
        GeometricTerm term{factor[0].number(), factor[0].number()};
        if (term.coefficient.raise(offset) && term.ratio.raise(slope)) return term;
    }
    if (!exactInteger(factor[1]) || !boundedExponent(factor[1].number())) return {};
    auto term = geometricPower(factor[0], index, eo);
    if (!term || oversizedExact(MathStructure(term->coefficient), 128) ||
        oversizedExact(MathStructure(term->ratio), 128)) return {};
    if (!term->coefficient.raise(factor[1].number()) || !term->ratio.raise(factor[1].number())) return {};
    return term;
}

static std::optional<GeometricTerm> geometricTerm(const MathStructure &term, const MathStructure &index,
                                                  const EvaluationOptions &eo) {
    GeometricTerm result;
    const size_t count = term.isMultiplication() ? term.size() : 1;
    for (size_t i = 0; i < count; ++i) {
        const auto &factor = term.isMultiplication() ? term[i] : term;
        if (factor.isNumber() && factor.number().isRational()) {
            if (oversizedExact(factor, 128)) return {};
            result.coefficient *= factor.number();
        } else if (const auto power = geometricPower(factor, index, eo)) {
            result.coefficient *= power->coefficient;
            result.ratio *= power->ratio;
        } else return {};
        if (oversizedExact(MathStructure(result.coefficient), 128) || oversizedExact(MathStructure(result.ratio), 128))
            return {};
    }
    return result;
}

// These identities apply to complete infinite tails, with an exact integer
// start. A bounded omitted prefix is evaluated exactly when needed.
static int infiniteSum(MathStructure &result, const MathStructure &body, const MathStructure &index,
                       const MathStructure &from, const EvaluationOptions &eo) {
    auto *c = CALCULATOR;
    const auto unsupported = [] {
        runtimeFailure = {"No supported closed form for this series", QALC_STATUS_UNSUPPORTED};
        return 0;
    };
    const auto divergent = [] {
        runtimeFailure = {"Series diverges", QALC_STATUS_DIVERGENT, "complete"};
        return 0;
    };
    if (from.isApproximate() || body.isApproximate() || !runtimeFailure.message.empty()) return unsupported();

    if (const auto *limit = admissionLimit(body, eo, true)) {
        runtimeFailure = {limit, QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    if (!seriesTermDefined(body, index, from.number(), eo) || indeterminate(body, eo, true)) return unsupported();
    auto term = evaluated(body, eo);
    if (c->aborted() || !runtimeFailure.message.empty()) return 0;
    if (term.isApproximate()) return unsupported();
    if (term.isZero()) {
        result.set(0);
        return 1;
    }
    if (term.isAddition()) {
        if (term.size() > 32 || from.number().isLessThan(-128) || from.number().isGreaterThan(128)) return unsupported();
        std::vector<GeometricTerm> terms;
        for (size_t i = 0; i < term.size(); ++i) {
            auto part = geometricTerm(term[i], index, eo);
            if (!part || c->aborted()) return unsupported();
            const auto sameRatio = std::find_if(terms.begin(), terms.end(),
                [&](const auto &existing) { return existing.ratio.equals(part->ratio); });
            if (sameRatio == terms.end()) terms.push_back(std::move(*part));
            else sameRatio->coefficient += part->coefficient;
        }
        Number total(0);
        for (const auto &part : terms) {
            if (part.coefficient.isZero()) continue;
            if (!part.ratio.isLessThan(1) || !part.ratio.isGreaterThan(-1)) return divergent();
            auto first = part.ratio;
            first.raise(from.number());
            total += part.coefficient * first / (Number(1) - part.ratio);
        }
        result.set(total);
        return 1;
    }
    Number coefficient(1), ratio(1);
    int reciprocalPower = 0;
    bool factorial = false, geometric = false;
    const size_t count = term.isMultiplication() ? term.size() : 1;
    for (size_t i = 0; i < count; ++i) {
        const auto &factor = term.isMultiplication() ? term[i] : term;
        if (factor.isNumber() && factor.number().isRational()) {
            coefficient *= factor.number();
        } else if (const auto power = geometricPower(factor, index, eo)) {
            geometric = true;
            ratio *= power->ratio;
            coefficient *= power->coefficient;
        } else if (!reciprocalPower && !factorial && factor.isPower() && exactInteger(factor[1]) &&
                   factor[1].number().isNegative()) {
            if (factor[0] == index) {
                if (factor[1].number().isLessThan(-12)) return unsupported();
                reciprocalPower = -factor[1].number().intValue();
            } else if (factor[1].isMinusOne() && isCall(factor[0], FUNCTION_ID_FACTORIAL) &&
                       factor[0].size() == 1 && factor[0][0] == index) {
                factorial = true;
            } else return unsupported();
        } else return unsupported();
    }

    if (coefficient.isZero()) {
        result.set(0);
        return 1;
    }
    if (oversizedExact(MathStructure(ratio), 128) || oversizedExact(MathStructure(coefficient), 128)) {
        runtimeFailure = {"Series coefficients exceed the calculation limit", QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    if (ratio.isZero() || (factorial && from.number().isNegative()) ||
        (reciprocalPower && !from.number().isPositive())) return unsupported();
    if (reciprocalPower) {
        if (geometric) return unsupported();
        if (reciprocalPower == 1) return divergent();
        // Euler's evaluations of zeta at the admitted positive even integers.
        static constexpr std::pair<long, long> multiples[] = {
            {1, 6}, {1, 90}, {1, 945}, {1, 9450}, {1, 93555}, {691, 638512875},
        };
        if (reciprocalPower % 2 || from.number().isGreaterThan(129)) return unsupported();
        const auto [n, d] = multiples[reciprocalPower / 2 - 1];
        result.set(c->getVariableById(VARIABLE_ID_PI));
        result.raise(Number(reciprocalPower));
        result.multiply(Number(n, d));
        for (long k = 1; k < from.number().intValue(); ++k) {
            Number omitted(k);
            omitted.raise(Number(-reciprocalPower));
            result.subtract(omitted);
        }
    } else if (factorial) {
        if (from.number().isGreaterThan(128)) return unsupported();
        result.set(c->getVariableById(VARIABLE_ID_E));
        if (!ratio.isOne()) result.raise(ratio);
        Number omitted(1);
        for (long k = 0; k < from.number().intValue(); ++k) {
            result.subtract(omitted);
            omitted *= ratio;
            omitted /= Number(k + 1);
        }
    } else {
        if (!ratio.isLessThan(1) || !ratio.isGreaterThan(-1)) return divergent();
        if (from.number().isLessThan(-128) || from.number().isGreaterThan(128)) return unsupported();
        Number first(ratio);
        first.raise(from.number());
        result.set(first / (Number(1) - ratio));
    }
    if (!coefficient.isOne()) result.multiply(coefficient);
    result.eval(eo);
    return c->aborted() ? 0 : 1;
}

struct InterpolationDataScope {
    static thread_local bool active;
    InterpolationDataScope() { active = true; }
    ~InterpolationDataScope() { active = false; }
};
thread_local bool InterpolationDataScope::active = false;

static bool blockedInterpolationCallback(const CalculatorSession *session) {
    if (session || !InterpolationDataScope::active) return false;
    runtimeFailure = {"Calculate the point data separately, then use it in interpolate", QALC_STATUS_UNSUPPORTED};
    return true;
}

enum class DivisorOperation { count, sum, totient, list };
static bool divisorFunction(const MathStructure &, DivisorOperation, MathStructure &, CalculatorSession * = nullptr);

static int noModularInverse(const mpz_class &a, const mpz_class &m) {
    runtimeFailure = {a.get_str() + " has no inverse mod " + m.get_str(), QALC_STATUS_UNDEFINED};
    return 0;
}

static constexpr unsigned long smallPrimeIndex = 100'000;
static constexpr unsigned long primeIndexLimit = 1'000'000;
static constexpr size_t adjacentProofBits = 256;
static constexpr unsigned primeCandidateLimit = 4096;

static int primeSearchBudget() {
    runtimeFailure = {"Prime search reached its limit", QALC_STATUS_PRIME_SEARCH_BUDGET};
    return 0;
}

static int adjacentPrime(MathStructure &result, const Number &input, bool next, CalculatorSession *session = nullptr) {
    if (!input.isRational() || input.isApproximate()) {
        runtimeFailure = {"Prime search needs an exact real bound"};
        return 0;
    }
    const auto &q = input.internalRational();
    mpz_class candidate;
    if (next) mpz_fdiv_q(candidate.get_mpz_t(), mpq_numref(q), mpq_denref(q));
    else mpz_cdiv_q(candidate.get_mpz_t(), mpq_numref(q), mpq_denref(q));
    if (next && candidate < 2) {
        result.set(2);
        return 1;
    }
    if (!next && candidate <= 2) {
        runtimeFailure = {"No prime below this value", QALC_STATUS_UNDEFINED};
        return 0;
    }
    if (mpz_sizeinbase(candidate.get_mpz_t(), 2) > integerOperandBits) return primeSearchBudget();
    candidate += next ? 1 : -1;
    if (candidate == 2) {
        result.set(2);
        return 1;
    }
    if (mpz_even_p(candidate.get_mpz_t())) candidate += next ? 1 : -1;
    const int step = next ? 2 : -2;
    unsigned checked = 0;
    // The deterministic word-sized checks are cheap enough for a calculator callback.
    for (; checked < primeCandidateLimit && mpz_fits_ulong_p(candidate.get_mpz_t()); ++checked) {
        if (shared()->aborted()) return 0;
        if (flintPrime(candidate.get_mpz_t())) {
            result.set(number(candidate));
            return 1;
        }
        candidate += step;
    }
    if (checked == primeCandidateLimit || mpz_sizeinbase(candidate.get_mpz_t(), 2) > integerOperandBits)
        return primeSearchBudget();
    if (!session) {
        runtimeFailure = {"Calculate the large prime search separately", QALC_STATUS_UNSUPPORTED};
        return 0;
    }
    enum class SearchStatus { proved, probable, budget };
    struct SearchResult {
        SearchStatus status;
        mpz_class value = 0;
    };
    const auto cancelled = std::make_shared<std::atomic<bool>>(false);
    const auto job = FlintJob<SearchResult>::start([start = std::move(candidate), checked, step, cancelled]() -> SearchResult {
        const auto deadline = Clock::now() + 1s;
        mpz_class candidate = start;
        for (auto i = checked; i < primeCandidateLimit; ++i, candidate += step) {
            if (*cancelled || Clock::now() >= deadline || mpz_sizeinbase(candidate.get_mpz_t(), 2) > integerOperandBits)
                break;
            if (mpz_fits_ulong_p(candidate.get_mpz_t())) {
                if (flintPrime(candidate.get_mpz_t())) return {SearchStatus::proved, candidate};
                continue;
            }
            const FlintInteger value(candidate.get_mpz_t());
            if (!fmpz_is_probabprime(value.raw)) continue;
            if (mpz_sizeinbase(candidate.get_mpz_t(), 2) > adjacentProofBits) return {SearchStatus::probable};
            // Use the APR-CL result that can report an inconclusive proof. Its
            // boolean wrapper throws on that outcome.
            aprcl_config config;
            aprcl_config_jacobi_init(config, value.raw);
            const auto proof = _aprcl_is_prime_jacobi(value.raw, config);
            aprcl_config_jacobi_clear(config);
            if (*cancelled || Clock::now() >= deadline) break;
            if (proof == PRIME) return {SearchStatus::proved, candidate};
            if (proof != COMPOSITE) return {SearchStatus::probable};
        }
        return {SearchStatus::budget};
    }, session, true);
    if (!job) {
        runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
        return 0;
    }
    const auto search = job->wait(*session, session->owner().deadline, true);
    *cancelled = true;
    if (!search) return 0;
    if (search->status == SearchStatus::budget) return primeSearchBudget();
    if (search->status == SearchStatus::probable) {
        runtimeFailure = {"Closest candidate is a probable prime", QALC_STATUS_PROBABLE_PRIME};
        return 0;
    }
    result.set(number(search->value));
    return 1;
}

static int indexedPrime(MathStructure &result, const Number &index, CalculatorSession *session = nullptr) {
    if (!index.isInteger() || index.isApproximate() || !index.isPositive()) {
        runtimeFailure = {"nthprime needs a positive whole number"};
        return 0;
    }
    if (index.isGreaterThan(primeIndexLimit)) {
        runtimeFailure = {"nthprime index is limited to 1,000,000", QALC_STATUS_PRIME_SEARCH_BUDGET};
        return 0;
    }
    const auto n = index.uintValue();
    if (n <= smallPrimeIndex) {
        result.set(Number(static_cast<long>(n_nth_prime(n))));
        return 1;
    }
    if (!session) {
        runtimeFailure = {"Calculate the large prime search separately", QALC_STATUS_UNSUPPORTED};
        return 0;
    }
    const auto job = FlintJob<unsigned long>::start([n] { return n_nth_prime(n); }, session, true);
    if (!job) {
        runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
        return 0;
    }
    const auto prime = job->wait(*session, session->owner().deadline, true);
    if (!prime) return 0;
    result.set(Number(static_cast<long>(*prime)));
    return 1;
}

// Bound both the number of factors and the largest factor before GMP allocates
// an exact binomial. Negative upper arguments use C(n,k) = (-1)^k C(k-n-1,k).
static bool combinationExceedsBudget(mpz_class n, const mpz_class &k) {
    if (k < 0) return false;
    if (n < 0) n = k - n - 1;
    if (k > n) return false;
    const mpz_class complement = n - k;
    return std::min(k, complement) > combinationWorkBits / mpz_sizeinbase(n.get_mpz_t(), 2);
}

static bool validBaseDigits(const std::string &text, int base) {
    std::string_view digits(text);
    if (digits.substr(0, 3) == "−") digits.remove_prefix(3);
    else if (!digits.empty() && (digits.front() == '-' || digits.front() == '+')) digits.remove_prefix(1);
    const auto prefix = digits.substr(0, 2);
    if ((base == 2 && (prefix == "0b" || prefix == "0B")) ||
        (base == 8 && (prefix == "0o" || prefix == "0O")) ||
        (base == 16 && (prefix == "0x" || prefix == "0X"))) digits.remove_prefix(2);
    bool point = false, digit = false;
    for (const unsigned char c : digits) {
        if (c == '.' && !point) { point = true; continue; }
        if (digit && (c == '+' || c == '-' || c == '*' || c == '/' || c == '^')) {
            point = digit = false; // legacy unquoted arithmetic
            continue;
        }
        const int value = c >= '0' && c <= '9' ? c - '0' : c >= 'A' && c <= 'Z' ? c - 'A' + 10 :
            c >= 'a' && c <= 'z' ? c - 'a' + 10 : 36;
        if (value >= base) return false;
        digit = true;
    }
    return digit;
}

static bool exceedsRange(const MathStructure &from, const MathStructure &to) {
    return exactInteger(from) && exactInteger(to) &&
        mpz_class(integer(to.number())) - mpz_class(integer(from.number())) >= 10'000;
}

static bool finiteRangeCall(const MathStructure &m) {
    return m.size() >= 3 && (isCall(m, FUNCTION_ID_SUM) || isCall(m, FUNCTION_ID_PRODUCT));
}

static bool indeterminate(const MathStructure &, const EvaluationOptions &, bool);
static bool normalizeCalls(Calculator *, MathStructure &, const EvaluationOptions &);
static bool exactFibonacci(MathStructure &, MathFunction *, const EvaluationOptions &, bool &);
static MathStructure integralEndpoint(const MathStructure &, const EvaluationOptions &);
static RuntimeFailure integralDomain(const MathStructure &, const MathStructure &, const MathStructure &,
                                     const MathStructure &, const EvaluationOptions &, unsigned *endpointSingularities = nullptr);
static bool integralIntroducesCondition(const MathStructure &, const MathStructure &, const MathStructure &,
                                        const EvaluationOptions &);
static std::optional<MathStructure> inferredIntegralVariable(const MathStructure &);
static int checkedAntiderivative(MathStructure &, const MathStructure &, const MathStructure &, const EvaluationOptions &);
static int checkedLimit(MathStructure &, const MathStructure &, const EvaluationOptions &);

static const char *admissionLimit(const MathStructure &m, const EvaluationOptions &eo, bool inputs = true) {
    if (m.isMatrix()) {
        if (m.rows() > 32 || m.columns() > 32) return matrixSizeLimit;
        for (size_t row = 0; row < m.rows(); ++row) {
            for (size_t column = 0; column < m.columns(); ++column) {
                const auto &entry = m[row][column];
                if (inputs && simpleConstant(entry) && oversizedExact(evaluated(entry, eo), 512))
                    return matrixEntryLimit;
            }
        }
    } else if ((m.isVector() || m.isFunction()) && m.size() > 4096) {
        return datasetSizeLimit;
    }
    if (m.isFunction()) {
        const int id = m.function()->id();
        const size_t dimensions = id == FUNCTION_ID_MATRIX ? 2 : id == FUNCTION_ID_IDENTITY ? 1 : 0;
        for (size_t i = 0; i < std::min(dimensions, m.size()); ++i) {
            if (!simpleConstant(m[i])) continue;
            const auto n = evaluated(m[i], eo);
            if (exactInteger(n) && n.number().isGreaterThan(32)) return matrixSizeLimit;
        }
        if ((id == FUNCTION_ID_SUM || id == FUNCTION_ID_PRODUCT) && m.size() >= 3 &&
            simpleConstant(m[1]) && simpleConstant(m[2])) {
            const auto from = evaluated(m[1], eo), to = evaluated(m[2], eo);
            if (exceedsRange(from, to)) return finiteRangeLimit;
        }
    }
    for (size_t i = finiteRangeCall(m) ? 1 : 0; i < m.size(); ++i) {
        if (auto limit = admissionLimit(m[i], eo, inputs)) return limit;
    }
    return nullptr;
}

static bool exceedsVectorRange(const MathStructure &from, const MathStructure &to, const MathStructure &step) {
    if (!from.isNumber() || !to.isNumber() || !step.isNumber() || step.isZero()) return false;
    Number span = to.number();
    if (!span.subtract(from.number()) || !span.divide(step.number())) return false;
    return span.isGreaterThanOrEqualTo(4096);
}

// libqalculate has already validated function arguments at this boundary. Check
// values computed by nested calls as well as the literal shapes checked at parse time.
static const char *boundFunctionArguments(int id, MathStructure &args, const EvaluationOptions &eo) {
    if (id == FUNCTION_ID_SHIFT) {
        const auto &count = args[1].number();
        if (count.isPositive() && (count.isGreaterThan(2'000'000) ||
            mpz_sizeinbase(integer(args[0].number()), 2) + count.uintValue() > 2'000'001))
            return "Shift result is limited to 2,000,001 bits";
        if (!args[2].number().getBoolean() && count.isLessThan(-2'000'000))
            return "Truncating right shift is limited to 2,000,000 bits";
        return nullptr;
    }
    if (id >= FUNCTION_ID_TOTAL && id <= FUNCTION_ID_MODE) {
        for (size_t i = 0; i < args.size(); ++i)
            if (args[i].isVector() && args[i].size() > 4096) return datasetSizeLimit;
        return nullptr;
    }
    if (id == FUNCTION_ID_SUM || id == FUNCTION_ID_PRODUCT)
        return exceedsRange(args[1], args[2]) ? finiteRangeLimit : nullptr;
    if (id == FUNCTION_ID_MATRIX) {
        if (args[0].number().isGreaterThan(32) || args[1].number().isGreaterThan(32))
            return matrixSizeLimit;
        for (size_t i = 0; i < args[2].size(); ++i) {
            auto entry = evaluated(args[2][i], eo);
            if (oversizedExact(entry, 512)) return matrixEntryLimit;
            if (entry.isNumber()) {
                args[2][i] = entry;
                args[2].childUpdated(i + 1);
                args.childUpdated(3);
            }
        }
        return nullptr;
    }
    if (id == FUNCTION_ID_COLON) {
        const bool unitStep = args[2].isUndefined();
        return exceedsVectorRange(args[0], unitStep ? args[1] : args[2], unitStep ? MathStructure(1) : args[1])
            ? datasetSizeLimit : nullptr;
    }
    if (id == FUNCTION_ID_GENERATE_VECTOR) {
        if (!args[3].isNumber()) return nullptr;
        const auto &step = args[3].number();
        const bool byStep = args[5].number().isPositive() ||
            (args[5].number().isNegative() && (!step.isInteger() || step.isNegative() || step.isOne()));
        const bool oversized = byStep ? exceedsVectorRange(args[1], args[2], args[3]) : step.isGreaterThan(4096);
        return oversized ? datasetSizeLimit : nullptr;
    }
    auto &matrix = args[0];
    if (!matrix.isMatrix()) return nullptr;
    if (matrix.rows() > 32 || matrix.columns() > 32) return matrixSizeLimit;
    for (size_t row = 0; row < matrix.rows(); ++row) {
        for (size_t column = 0; column < matrix.columns(); ++column) {
            auto entry = evaluated(matrix[row][column], eo);
            if (oversizedExact(entry, 512)) return matrixEntryLimit;
            if (entry.isNumber()) {
                matrix[row][column] = entry;
                matrix[row].childUpdated(column + 1);
                matrix.childUpdated(row + 1);
            }
        }
    }
    args.childUpdated(1);
    return nullptr;
}

static std::optional<linear::Operation> matrixOperation(const MathFunction *function) {
    using Op = linear::Operation;
    switch (function->id()) {
        case FUNCTION_ID_DETERMINANT: return Op::determinant;
        case FUNCTION_ID_INVERSE: return Op::inverse;
        case FUNCTION_ID_RREF: return Op::rref;
        case FUNCTION_ID_MATRIX_RANK: return Op::rank;
        default: break;
    }
    const auto &name = function->referenceName();
    if (name == "nullspace") return Op::nullspace;
    if (name == "modinv") return Op::modularInverse;
    if (name == "eig") return Op::characteristic;
    if (name == "charpoly") return Op::characteristicPolynomial;
    if (name == "trace") return Op::trace;
    if (name == "conjtranspose") return Op::conjugateTranspose;
    return {};
}

static bool matrixArity(linear::Operation operation, size_t count) {
    using Op = linear::Operation;
    if (operation == Op::characteristicPolynomial) return count == 1 || count == 2;
    return count == (operation == Op::modularInverse ? 2 : 1);
}

static int calculateMatrix(linear::Operation operation, MathStructure &result, const MathStructure &arguments,
                           const EvaluationOptions &eo, CalculatorSession *session = nullptr,
                           size_t *basisDimension = nullptr, std::string *note = nullptr, bool *estimate = nullptr,
                           std::shared_ptr<const CharacteristicPolynomial> *characteristic = nullptr,
                           bool *certifiedSpectrum = nullptr,
                           std::shared_ptr<const MathStructure> *spectrumEnclosures = nullptr);
static bool calculateModularMatrixPower(MathStructure &result, const MathStructure &base,
                                        const MathStructure &exponent, const MathStructure &modulus,
                                        const EvaluationOptions &eo, CalculatorSession *session);

static bool vectorOperand(const MathStructure &value) {
    if (!value.isVector() || !value.size() || value.size() > 4096) return false;
    for (size_t i = 0; i < value.size(); ++i)
        if (value[i].isVector()) return false;
    return true;
}

static bool symbolicIntegerSource(const MathStructure &source, const QalcRequest &request,
                                  std::vector<MathStructure> &binders) {
    if (std::find(binders.begin(), binders.end(), source) != binders.end()) return false;
    if (source.isSymbolic() || (source.isNumber() && source.number().isComplex())) return true;
    if (source.isVariable()) {
        if (!source.variable()->isKnown()) return true;
        const auto &name = source.variable()->referenceName();
        for (const auto &[alias, retained] : request.bindings)
            if (alias == name) return retained->derivedInteger || (!retained->exact.isNumber() || !retained->exact.number().isRational());
        return true;
    }
    if (source.isFunction()) {
        const int id = source.function()->id();
        if ((id >= FUNCTION_ID_SIN && id <= FUNCTION_ID_ATAN2) ||
            (id >= FUNCTION_ID_ZETA && id <= FUNCTION_ID_POLYLOG) ||
            (id >= FUNCTION_ID_LOGINT && id <= FUNCTION_ID_INCOMPLETE_BETA)) return true;
        const auto &name = source.function()->referenceName();
        if (name == "log10" || name == "log2" || name == "sec" || name == "csc" || name == "cot" ||
            name == "asec" || name == "acsc" || name == "acot" || name == "sech" || name == "csch" || name == "coth") return true;
        switch (id) {
            case FUNCTION_ID_CIS: case FUNCTION_ID_EXP: case FUNCTION_ID_LOG: case FUNCTION_ID_LOGN:
            case FUNCTION_ID_LAMBERT_W: case FUNCTION_ID_ERFINV: return true;
            case FUNCTION_ID_BIN: case FUNCTION_ID_OCT: case FUNCTION_ID_HEX: case FUNCTION_ID_BASE:
                return false; // Their digit operands are text, not math symbols.
            case FUNCTION_ID_DEGREE: case FUNCTION_ID_L_DEGREE:
                return false; // A degree is a count, not a simplified expression.
            case FUNCTION_ID_COEFF: case FUNCTION_ID_L_COEFF: case FUNCTION_ID_T_COEFF:
            case FUNCTION_ID_SUM: case FUNCTION_ID_PRODUCT: {
                size_t binder = 1;
                if (isCall(source, FUNCTION_ID_COEFF)) binder = 2;
                if (isCall(source, FUNCTION_ID_SUM) || isCall(source, FUNCTION_ID_PRODUCT)) binder = 3;
                binders.push_back(source.size() > binder ? source[binder] : MathStructure(shared()->getVariableById(VARIABLE_ID_X)));
                const bool symbolicOperand = source.size() && symbolicIntegerSource(source[0], request, binders);
                binders.pop_back();
                if (symbolicOperand) return true;
                for (size_t i = 1; i < source.size(); ++i)
                    if (i != binder && symbolicIntegerSource(source[i], request, binders)) return true;
                return false;
            }
            default: break;
        }
    }
    for (size_t i = 0; i < source.size(); ++i)
        if (symbolicIntegerSource(source[i], request, binders)) return true;
    return false;
}

static bool authoredUncertainty(const MathStructure &parsed);

// Bound intermediate denominator growth as well as the size of any one observation.
static constexpr unsigned pairedArithmeticBits = 8192;

static bool boundedPaired(const Number &value) {
    if (value.isRational() &&
        (mpz_sizeinbase(mpq_numref(value.internalRational()), 2) > pairedArithmeticBits ||
         mpz_sizeinbase(mpq_denref(value.internalRational()), 2) > pairedArithmeticBits)) {
        runtimeFailure = {"Paired calculations are limited to 8,192-bit fractions", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    return true;
}

static bool boundedPaired(const MathStructure &value) { return !value.isNumber() || boundedPaired(value.number()); }

static bool boundedPairedExpression(const MathStructure &value, unsigned &nodes) {
    if (++nodes > 128) {
        runtimeFailure = {"Paired calculations need simpler data values", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    if (!boundedPaired(value)) return false;
    for (size_t i = 0; i < value.size(); ++i)
        if (!boundedPairedExpression(value[i], nodes)) return false;
    return true;
}

enum class DatasetCheck { legacy, bounded, points };

static bool uncertainObservation(const MathStructure &value) {
    if (value.isNumber()) return value.number().isInterval() && value.number().precision(1) < 8;
    for (size_t i = 0; i < value.size(); ++i)
        if (uncertainObservation(value[i])) return true;
    return false;
}

static bool datasetCount(const MathStructure &data, size_t minimum, const std::string &name) {
    if (data.size() > 4096) {
        runtimeFailure = {datasetSizeLimit, QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    if (data.size() < minimum) {
        runtimeFailure = {name + (minimum == 2 ? " needs at least 2 values" : " needs at least 1 value")};
        return false;
    }
    return true;
}

// Preserve the vector's shape while resolving entries. A computed vector-valued
// entry is not another set of observations.
static bool realDataset(const MathStructure &input, MathStructure &data, size_t minimum,
                        const std::string &name, const EvaluationOptions &eo, const char *shape,
                        DatasetCheck check = DatasetCheck::legacy) {
    if (check == DatasetCheck::points && authoredUncertainty(input)) {
        runtimeFailure = {name + " needs point values without uncertainty"};
        return false;
    }
    if (isCall(input, FUNCTION_ID_VECTOR)) {
        data.clearVector();
        for (size_t i = 0; i < input.size(); ++i) data.addChild(input[i]);
    } else {
        data = input.isVector() ? input : evaluated(input, eo);
    }
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (data.isMatrix() && data.columns() == 1 && data.rows() > 1 && !data.transposeMatrix()) return false;
    if (data.isMatrix() && data.rows() == 1) {
        MathStructure row(data[0]);
        data = std::move(row);
    }
    if (!data.isVector()) {
        if (!data.isFunction() || eo.approximation != APPROXIMATION_EXACT)
            runtimeFailure = {name + shape};
        return false;
    }
    if (!datasetCount(data, minimum, name)) return false;
    for (size_t i = 0; i < data.size(); ++i) {
        if (data[i].isVector()) {
            runtimeFailure = {name + shape};
            return false;
        }
        unsigned nodes = 0;
        if (check != DatasetCheck::legacy && !boundedPairedExpression(data[i], nodes)) return false;
        auto value = evaluated(data[i], eo);
        if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
        if (!value.representsReal(true) || value.containsInfinity(false, true, true)) {
            // Let exact evaluation defer a real approximation to the numeric pass.
            if (eo.approximation != APPROXIMATION_EXACT || value.isNumber() || value.isVector())
                runtimeFailure = {name + " needs finite real values"};
            return false;
        }
        if (check == DatasetCheck::points && uncertainObservation(value)) {
            runtimeFailure = {name + " needs point values without uncertainty"};
            return false;
        }
        nodes = 0;
        if (check != DatasetCheck::legacy && !boundedPairedExpression(value, nodes)) return false;
        data.setChild(value, i + 1);
    }
    return true;
}

static bool finiteAggregate(const MathStructure &data, const std::string &name, const EvaluationOptions &eo) {
    if (!data.containsInfinity(false, true, true)) return true;
    const auto values = evaluated(data, eo);
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (!values.containsInfinity(false, true, true)) return true;
    runtimeFailure = {name + " needs finite values"};
    return false;
}

static MathStructure coordinateUnit(const MathStructure &value);

static bool compatibleAggregate(const MathStructure &data, const EvaluationOptions &eo) {
    if (!hasUnit(data)) return true;
    const bool matrix = data.isMatrix();
    for (size_t column = 0; column < (matrix ? data.columns() : 1); ++column) {
        std::optional<MathStructure> basis;
        for (size_t row = 0; row < data.size(); ++row) {
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
            const auto &entry = matrix ? data[row][column] : data[row];
            if (entry.isVector()) continue;
            auto value = evaluated(entry, eo);
            auto unit = coordinateUnit(value);
            if (unit.isOne() && value.isZero()) unit = coordinateUnit(entry);
            if (unit.isOne() && (value.isZero() || !value.representsNumber())) continue;
            if (!basis) basis = unit;
            else if (!unit.equals(*basis) && incompatibleUnits(unit, *basis, eo)) {
                runtimeFailure = {"Can't add quantities with different units"};
                return false;
            }
        }
    }
    return true;
}

static bool equalDatasets(const MathStructure &args, MathStructure &left, MathStructure &right, size_t minimum,
                          const std::string &name, const EvaluationOptions &eo, DatasetCheck check = DatasetCheck::legacy) {
    if (!realDataset(args[0], left, minimum, name, eo, " needs two lists of values", check) ||
        !realDataset(args[1], right, minimum, name, eo, " needs two lists of values", check)) return false;
    if (left.size() == right.size()) return true;
    runtimeFailure = {name + " needs lists of the same length"};
    return false;
}

class StatisticsAggregate final : public UserFunction {
    const size_t minimum;
    const bool paired;

    void copyNames(const MathFunction &source) {
        clearNames();
        for (size_t i = 1; i <= source.countNames(); ++i) addName(source.getName(i));
    }

    explicit StatisticsAggregate(const StatisticsAggregate *source)
        : UserFunction(source), minimum(source->minimum), paired(source->paired) {
        copyNames(*source);
    }

public:
    StatisticsAggregate(const UserFunction *source, size_t minimum)
        : UserFunction(source), minimum(minimum), paired(false) {
        copyNames(*source);
    }

    explicit StatisticsAggregate(bool sample)
        : UserFunction("", sample ? "cov" : "pcov",
                       sample ? R"(total((\x-\1).*(\y-\2))/(dimension(\x)-1))"
                              : R"(total((\x-\1).*(\y-\2))/dimension(\x))", false),
          minimum(sample ? 2 : 1), paired(true) {
        setArgumentDefinition(1, new VectorArgument("", false));
        setArgumentDefinition(2, new VectorArgument("", false));
        addSubfunction(R"(mean(\x))");
        addSubfunction(R"(mean(\y))");
        if (sample) addName("covar");
    }

    ExpressionItem *copy() const override { return new StatisticsAggregate(this); }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        if (!paired) {
            if (!datasetCount(args[0], minimum, referenceName()) ||
                !finiteAggregate(args[0], referenceName(), eo) || !compatibleAggregate(args[0], eo)) return 0;
            return UserFunction::calculate(result, args, eo);
        }
        MathStructure left, right;
        const auto &name = referenceName();
        if (!equalDatasets(args, left, right, minimum, name, eo) ||
            !compatibleAggregate(left, eo) || !compatibleAggregate(right, eo)) return 0;
        MathStructure checked;
        checked.clearVector();
        checked.addChild(left);
        checked.addChild(right);
        return UserFunction::calculate(result, checked, eo);
    }

    static void install(Calculator *c) {
        for (auto [name, minimum, alias] : {
                std::tuple{"mean", 1, ""}, {"median", 1, ""}, {"stdev", 2, ""},
                {"stdevp", 1, "pstdev"}, {"var", 2, "variance"}, {"varp", 1, "pvar"}}) {
            auto *original = c->getActiveFunction(name);
            if (!original || original->subtype() != SUBTYPE_USER_FUNCTION) continue;
            auto *guarded = new StatisticsAggregate(static_cast<UserFunction *>(original), minimum);
            if (*alias) guarded->addName(alias);
            original->setActive(false);
            c->addFunction(guarded, false, false);
        }
        if (auto *original = c->getActiveFunction("cov")) original->setActive(false);
        c->addFunction(new StatisticsAggregate(true));
        c->addFunction(new StatisticsAggregate(false));
    }
};

// Extract the dimensional factor even from an explicitly unitful zero.
static MathStructure coordinateUnit(const MathStructure &value) {
    if (value.isUnit() || (value.isPower() && value[0].isUnit())) return value;
    if (value.isAddition() && value.size()) return coordinateUnit(value[0]);
    if (value.isDivision() && value.size() == 2) {
        auto numerator = coordinateUnit(value[0]);
        numerator.divide(coordinateUnit(value[1]), true);
        return numerator;
    }
    MathStructure units(1);
    if (value.isMultiplication()) {
        for (size_t i = 0; i < value.size(); ++i) {
            auto part = coordinateUnit(value[i]);
            if (!part.isOne()) units.multiply(part, true);
        }
    }
    return units;
}

static bool affineCoordinate(const MathStructure &value) {
    if (value.isUnit()) return value.unit()->hasNonlinearRelationToBase();
    for (size_t i = 0; i < value.size(); ++i)
        if (affineCoordinate(value[i])) return true;
    return false;
}

// A plain zero is neutral. An explicit zero in metres still has a dimension.
static bool coordinateMagnitude(MathStructure &value, MathStructure &basis,
                                const std::string &name, const EvaluationOptions &eo) {
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    const auto units = coordinateUnit(value);
    const bool dimensional = hasUnit(units);
    if (!dimensional && value.isZero()) return true;
    if (affineCoordinate(units)) {
        runtimeFailure = {name + " needs linear units"};
        return false;
    }
    if (basis.isUndefined()) basis = units;
    if (dimensional || !basis.isOne()) {
        // Check the unit ratio separately. A zero magnitude cannot cancel a dimension.
        if (!units.equals(basis)) {
            auto ratio = units;
            ratio.divide(basis, true);
            if (hasUnit(evaluated(ratio, eo))) {
                runtimeFailure = {name + " needs compatible units"};
                return false;
            }
        }
        value.divide(basis, true);
        value.eval(eo);
    }
    if (hasUnit(coordinateUnit(value))) {
        runtimeFailure = {name + " needs compatible units"};
        return false;
    }
    return boundedPaired(value);
}

static bool normalizePairedDataset(MathStructure &data, MathStructure &basis, const std::string &name,
                                   const EvaluationOptions &eo, bool units) {
    if (units) basis.setUndefined();
    else basis.set(1);
    for (size_t i = 0; i < data.size(); ++i) {
        auto entry = data[i];
        if (!coordinateMagnitude(entry, basis, name, eo)) return false;
        data.setChild(entry, i + 1);
    }
    return true;
}

static bool pairedNumbers(MathStructure &data, const std::string &name, const EvaluationOptions &eo) {
    for (size_t i = 0; i < data.size(); ++i) {
        auto entry = data[i];
        if (!entry.isNumber() && eo.approximation != APPROXIMATION_EXACT) {
            auto numeric = eo;
            numeric.approximation = APPROXIMATION_APPROXIMATE;
            entry.eval(numeric);
        }
        if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
        if (!entry.isNumber()) {
            if (eo.approximation != APPROXIMATION_EXACT) runtimeFailure = {name + " needs finite real values"};
            return false;
        }
        if (entry.number().isInfinite() || !entry.number().isReal()) {
            runtimeFailure = {name + " needs finite real values"};
            return false;
        }
        data.setChild(entry, i + 1);
    }
    return true;
}

static bool pairedFailure(const std::string &name) {
    if (!CALCULATOR->aborted() && runtimeFailure.message.empty())
        runtimeFailure = {name + " could not resolve the data", QALC_STATUS_UNSUPPORTED};
    return false;
}

// Center relative to the first observation, keeping small differences even when
// all inputs have a large offset. The two passes accumulate O(n) terms.
static bool centerDataset(const MathStructure &data, std::vector<Number> &centered, Number &mean) {
    const auto &origin = data[0].number();
    for (size_t i = 0; i < data.size(); ++i) {
        if (CALCULATOR->aborted()) return false;
        auto delta = data[i].number();
        if (!delta.subtract(origin) || !boundedPaired(delta) || !mean.add(delta) || !boundedPaired(mean)) return false;
        centered.push_back(std::move(delta));
    }
    if (!mean.divide(static_cast<long>(data.size()))) return false;
    for (auto &delta : centered) {
        if (CALCULATOR->aborted() || !delta.subtract(mean) || !boundedPaired(delta)) return false;
    }
    return mean.add(origin) && boundedPaired(mean);
}

static bool addPairedProduct(Number &total, Number left, const Number &right) {
    return left.multiply(right) && boundedPaired(left) && total.add(left) && boundedPaired(total);
}

static bool pairedMoments(const MathStructure &left, const MathStructure &right, Number &meanX, Number &meanY,
                          Number &xx, Number &xy, Number *yy) {
    std::vector<Number> x, y;
    x.reserve(left.size());
    y.reserve(left.size());
    if (!centerDataset(left, x, meanX) || !centerDataset(right, y, meanY)) return false;
    for (size_t i = 0; i < x.size(); ++i) {
        if (CALCULATOR->aborted() || !addPairedProduct(xx, x[i], x[i]) ||
            !addPairedProduct(xy, x[i], y[i]) || (yy && !addPairedProduct(*yy, y[i], y[i]))) return false;
    }
    return true;
}

static bool hasVariation(const Number &sumOfSquares, const std::string &name, const char *message) {
    if (sumOfSquares.isPositive()) return true;
    if (sumOfSquares.isZero()) runtimeFailure = {message, QALC_STATUS_UNDEFINED};
    else return pairedFailure(name);
    return false;
}

static bool exactConstantDataset(const MathStructure &data) {
    if (data[0].isApproximate()) return false;
    for (size_t i = 1; i < data.size(); ++i)
        if (CALCULATOR->aborted() || data[i].isApproximate() || !data[i].equals(data[0])) return false;
    return true;
}

static constexpr const char *constantPredictor = "Linear regression needs varying x values";
static constexpr const char *constantCorrelation = "Correlation needs two lists with varying values";

static bool lineFit(const MathStructure &args, LineFit &fit, bool &constantResponse, const EvaluationOptions &eo) {
    MathStructure left, right, xUnits, yUnits;
    const std::string name = "linreg";
    if (!equalDatasets(args, left, right, 2, name, eo, DatasetCheck::points) ||
        !normalizePairedDataset(left, xUnits, name, eo, false) ||
        !normalizePairedDataset(right, yUnits, name, eo, false)) return false;
    if (exactConstantDataset(left)) {
        runtimeFailure = {constantPredictor, QALC_STATUS_UNDEFINED};
        return false;
    }
    constantResponse |= exactConstantDataset(right);
    if (!pairedNumbers(left, name, eo) || !pairedNumbers(right, name, eo)) return false;
    Number meanX, meanY, xx, xy;
    if (!pairedMoments(left, right, meanX, meanY, xx, xy, nullptr)) return pairedFailure(name);
    if (!hasVariation(xx, name, constantPredictor)) return false;
    if (constantResponse) {
        fit = {Number(0), right[0].number()};
        return true;
    }
    if (!xy.divide(xx) || !boundedPaired(xy) || !meanX.multiply(xy) || !boundedPaired(meanX) ||
        !meanY.subtract(meanX) || !boundedPaired(meanY)) return pairedFailure(name);
    fit = {std::move(xy), std::move(meanY)};
    return true;
}

class PairedFunction final : public MathFunction {
    enum Operation { correlation, fit, weightedMean, distance, hypot };
    const Operation operation;

    PairedFunction(const char *name, Operation operation)
        : MathFunction(name, 2), operation(operation) {
        if (operation != hypot) {
            setArgumentDefinition(1, new VectorArgument("", false));
            setArgumentDefinition(2, new VectorArgument("", false));
        }
    }
    explicit PairedFunction(const PairedFunction *source) : MathFunction(source), operation(source->operation) {}

    int geometry(MathStructure &result, const MathStructure &left, const MathStructure &right,
                 const EvaluationOptions &eo) const {
        MathStructure basis, sum(0);
        basis.setUndefined();
        for (size_t i = 0; i < left.size(); ++i) {
            auto a = left[i], b = right[i];
            if (!coordinateMagnitude(a, basis, referenceName(), eo) ||
                !coordinateMagnitude(b, basis, referenceName(), eo)) return 0;
            auto delta = std::move(a);
            delta.subtract(b, true);
            delta.eval(eo);
            if (!boundedPaired(delta)) return 0;
            delta.raise(2);
            sum.add(delta, true);
            sum.eval(eo);
            unsigned nodes = 0;
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty() || !boundedPairedExpression(sum, nodes)) return 0;
        }
        sum.raise(Number(1, 2, 0));
        sum.eval(eo);
        if (!basis.isUndefined() && !basis.isOne()) sum.multiply(basis, true);
        result = std::move(sum);
        return 1;
    }

public:
    ExpressionItem *copy() const override { return new PairedFunction(this); }

    static void install(Calculator *c) {
        for (auto [name, operation, alias] : {
                std::tuple{"corr", correlation, "correl"}, {"linreg", fit, ""},
                {"weightedmean", weightedMean, ""}, {"distance", distance, "dist"}, {"hypot", hypot, ""}}) {
            const char *upstream = operation == correlation ? "pearson" : name;
            if (auto *original = c->getActiveFunction(upstream)) original->setActive(false);
            auto *function = new PairedFunction(name, operation);
            if (*alias) function->addName(alias);
            if (operation == correlation) {
                function->addName("pearson");
                function->addName("cor");
            }
            c->addFunction(function);
        }
    }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        const auto calculated = calculatePaired(result, args, eo);
        usedPairedScalar |= calculated > 0;
        return calculated;
    }

private:
    int calculatePaired(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) {
        const auto &name = referenceName();
        if (operation == fit) {
            runtimeFailure = {"Use linreg on its own line", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        MathStructure left, right;
        if (operation == hypot) {
            left.clearVector();
            right.clearVector();
            for (size_t i = 0; i < 2; ++i) {
                const auto leg = evaluated(args[i], eo);
                if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
                if (!leg.representsReal(true) || leg.containsInfinity(false, true, true)) {
                    if (eo.approximation != APPROXIMATION_EXACT || leg.isNumber() || leg.isVector())
                        runtimeFailure = {"hypot needs two finite real legs"};
                    return 0;
                }
                unsigned nodes = 0;
                if (!boundedPairedExpression(leg, nodes)) return 0;
                left.addChild(leg);
                right.addChild(MathStructure(0));
            }
        } else if (!equalDatasets(args, left, right, operation == correlation ? 2 : 1, name, eo,
                                  operation == correlation ? DatasetCheck::points : DatasetCheck::bounded)) return 0;
        if (operation == hypot || operation == distance) return geometry(result, left, right, eo);

        MathStructure xUnits, yUnits;
        if (!normalizePairedDataset(left, xUnits, name, eo, true) ||
            !normalizePairedDataset(right, yUnits, name, eo, operation == correlation)) return 0;
        if (operation == correlation && (exactConstantDataset(left) || exactConstantDataset(right))) {
            runtimeFailure = {constantCorrelation, QALC_STATUS_UNDEFINED};
            return 0;
        }
        if (!pairedNumbers(left, name, eo) || !pairedNumbers(right, name, eo)) return 0;
        if (operation == weightedMean) {
            Number sum, total;
            for (size_t i = 0; i < left.size(); ++i) {
                if (CALCULATOR->aborted()) return 0;
                const auto &weight = right[i].number();
                if (!weight.isNonNegative()) {
                    runtimeFailure = {"weightedmean needs nonnegative weights"};
                    return 0;
                }
                if (!total.add(weight) || !boundedPaired(total) || !addPairedProduct(sum, left[i].number(), weight))
                    return pairedFailure(name);
            }
            if (!total.isPositive()) {
                runtimeFailure = {"weightedmean needs a positive total weight"};
                return 0;
            }
            if (!sum.divide(total) || !boundedPaired(sum)) return pairedFailure(name);
            result.set(sum);
            if (!xUnits.isUndefined() && !xUnits.isOne()) result.multiply(xUnits, true);
            return 1;
        }

        Number meanX, meanY, xx, xy, yy;
        if (!pairedMoments(left, right, meanX, meanY, xx, xy, &yy)) return pairedFailure(name);
        if (!hasVariation(xx, name, constantCorrelation) || !hasVariation(yy, name, constantCorrelation)) return 0;
        if (!xx.multiply(yy) || !boundedPaired(xx)) return pairedFailure(name);
        if (xx.isApproximate() || xy.isApproximate()) {
            if (!xx.sqrt() || !xy.divide(xx)) return pairedFailure(name);
            result.set(xy);
            return 1;
        }
        const bool negative = xy.isNegative();
        if (!xy.square() || !boundedPaired(xy) ||
            !xy.divide(xx) || !boundedPaired(xy)) return pairedFailure(name);
        MathStructure squared(xy);
        squared.raise(Number(1, 2, 0));
        if (negative) squared.negate();
        result = std::move(squared);
        return 1;
    }
};

static bool percentileCutoff(Number &result, const MathStructure &input, int maximum, const std::string &name,
                             const EvaluationOptions &eo) {
    const auto cutoff = evaluated(input, eo);
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (cutoff.isNumber() && cutoff.number().isReal() && !cutoff.containsInterval(true, false, false, 1) &&
        cutoff.number().isGreaterThanOrEqualTo(0) &&
        cutoff.number().isLessThanOrEqualTo(maximum)) {
        result = cutoff.number();
        return true;
    }
    if (eo.approximation != APPROXIMATION_EXACT || cutoff.isNumber() || cutoff.isVector())
        runtimeFailure = {name + (maximum == 100 ? " needs a percentile from 0 to 100" : " needs a probability from 0 to 1")};
    return false;
}

// The upstream percentile fast path takes the median at 50% even when an
// explicitly selected method gives a different rank.
static int percentileMidpoint(MathStructure &result, MathStructure data, int method, EvaluationOptions eo) {
    eo.approximation = APPROXIMATION_EXACT;
    for (size_t i = 0; i < data.size(); ++i) {
        if (CALCULATOR->aborted()) return 0;
        data[i].eval(eo);
        data.childUpdated(i + 1);
    }
    if (!data.sortVector() || CALCULATOR->aborted()) return 0;
    Number rank(static_cast<long>(data.size()), 2);
    if (method == 1) rank.ceil();
    if (method == 3) rank.round();
    if (method == 4) rank.floor();
    const auto index = std::max(1U, rank.uintValue()) - 1;
    result = data[index];
    if (method == 4 && data.size() > 1 && data.size() % 2 != 0) {
        result.add(data[index + 1], true);
        result.multiply(Number(1, 2), true);
    }
    return 1;
}

static MathStructure matrixRow(const MathStructure &row) {
    MathStructure result;
    result.clearVector();
    result.addChild(row);
    return result;
}

template<class Builtin>
class BoundedFunction final : public Builtin {
public:
    explicit BoundedFunction(const Builtin *source) : Builtin(source) {
        // libqalculate 5.13's ExpressionItem::set copies the first name repeatedly.
        this->clearNames();
        for (size_t i = 1; i <= source->countNames(); ++i) this->addName(source->getName(i));
        if constexpr (std::is_same_v<Builtin, DeterminantFunction> || std::is_same_v<Builtin, InverseFunction> ||
                      std::is_same_v<Builtin, RRefFunction> || std::is_same_v<Builtin, MatrixRankFunction> ||
                      std::is_same_v<Builtin, TransposeFunction> || std::is_same_v<Builtin, IdentityMatrixFunction> ||
                      std::is_same_v<Builtin, DotProductFunction> ||
                      std::is_same_v<Builtin, NormFunction> || std::is_same_v<Builtin, MagnitudeFunction>) {
            // Check the original shape before libqalculate's argument coercion or vector broadcasting.
            this->setArgumentDefinition(1, new Argument());
            if constexpr (std::is_same_v<Builtin, DotProductFunction>) this->setArgumentDefinition(2, new Argument());
        }
        if constexpr (std::is_same_v<Builtin, NextPrimeFunction> || std::is_same_v<Builtin, PrevPrimeFunction>) {
            auto *argument = new NumberArgument("");
            argument->setComplexAllowed(false);
            this->setArgumentDefinition(1, argument);
        }
        if constexpr (std::is_same_v<Builtin, PowerModFunction>)
            this->setArgumentDefinition(3, new IntegerArgument(""));
        if constexpr (std::is_same_v<Builtin, PercentileFunction>) {
            this->setArgumentDefinition(2, new Argument());
            this->setArgumentDefinition(3, new Argument());
        }
        if constexpr (std::is_same_v<Builtin, FactorialFunction>)
            this->getArgumentDefinition(1)->setAlerts(false);
        if constexpr (std::is_same_v<Builtin, SumFunction> || std::is_same_v<Builtin, ProductFunction>) {
            this->setCondition("");
            this->setArgumentDefinition(2, new Argument("", false, false));
            this->setArgumentDefinition(3, new Argument("", false, false));
        }
        if constexpr (std::is_same_v<Builtin, LimitFunction>)
            this->setArgumentDefinition(2, new Argument("", false, false));
    }
    ExpressionItem *copy() const override { return new BoundedFunction(this); }

    int calculate(MathStructure &result, const MathStructure &arguments, const EvaluationOptions &eo) override {
        if (!runtimeFailure.message.empty()) return 0;
        if constexpr (std::is_same_v<Builtin, LimitFunction>) return checkedLimit(result, arguments, eo);
        if constexpr (std::is_same_v<Builtin, SumFunction> || std::is_same_v<Builtin, ProductFunction>) {
            constexpr bool product = std::is_same_v<Builtin, ProductFunction>;
            auto exact = eo;
            exact.approximation = APPROXIMATION_EXACT;
            const auto from = evaluated(arguments[1], exact), to = evaluated(arguments[2], exact);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            const auto index = arguments[3].isUndefined() ? MathStructure(CALCULATOR->getVariableById(VARIABLE_ID_X))
                                                         : arguments[3];
            if constexpr (!product) {
                if (exactInteger(from) && to.isNumber() && to.number().isPlusInfinity())
                    return infiniteSum(result, arguments[0], index, from, exact);
            }
            if (from.isInfinity() || to.isInfinity()) {
                runtimeFailure = {product ? "Infinite products aren't supported" : "Unsupported infinite sum bounds",
                                  QALC_STATUS_UNSUPPORTED};
                return 0;
            }
            if (!exactInteger(from) || !exactInteger(to)) {
                if (from.containsUnknowns() || to.containsUnknowns() || symbolic(from) || symbolic(to))
                    runtimeFailure = {product ? "Finite products need numeric bounds" : "Finite sums need numeric bounds",
                                      QALC_STATUS_SYMBOLIC_BOUND};
                else runtimeFailure = {product ? "Product bounds must be whole numbers" : "Sum bounds must be whole numbers"};
                return 0;
            }
            if (exceedsRange(from, to)) {
                runtimeFailure = {finiteRangeLimit, QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            if (from.number().isGreaterThan(to.number())) {
                result.set(product ? 1 : 0);
                return 1;
            }
            result.set(product ? 1 : 0);
            for (Number i = from.number(); i.isLessThanOrEqualTo(to.number()); i += 1) {
                if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
                auto term = arguments[0];
                term.replace(index, MathStructure(i));
                if (const auto *limit = admissionLimit(term, exact)) {
                    runtimeFailure = {limit, QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
                if (indeterminate(term, exact, true)) {
                    runtimeFailure = {"Undefined", QALC_STATUS_UNDEFINED};
                    return 0;
                }
                normalizeCalls(CALCULATOR, term, eo);
                auto *fib = CALCULATOR->getActiveFunction("fibonacci");
                bool oversized = false;
                if (term.containsFunction(fib)) exactFibonacci(term, fib, exact, oversized);
                if (oversized) {
                    runtimeFailure = {"Fibonacci index is too large", QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
                term.eval(eo);
                if (!runtimeFailure.message.empty()) return 0;
                if (term.isUndefined() || term.isInfinity()) {
                    runtimeFailure = {"Undefined", QALC_STATUS_UNDEFINED};
                    return 0;
                }
                if (product) result.calculateMultiply(term, eo);
                else result.calculateAdd(term, eo);
                if (oversizedExact(result, 2'000'000)) {
                    runtimeFailure = {"Finite range result exceeds the size limit", QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
            }
            return 1;
        }
        if constexpr (std::is_same_v<Builtin, IntegrateFunction>) {
            if (arguments[2].isUndefined()) {
                if (arguments[1].isSymbolic() || (arguments[1].isVariable() && !arguments[1].variable()->isKnown()))
                    return checkedAntiderivative(result, arguments[0], arguments[1], eo);
                if (arguments[1].isUndefined()) {
                    const auto variable = arguments[3].isUndefined() ? inferredIntegralVariable(arguments[0])
                                                                    : std::optional(arguments[3]);
                    if (!variable) {
                        runtimeFailure = {"Choose the variable of integration", QALC_STATUS_UNSUPPORTED};
                        return 0;
                    }
                    return checkedAntiderivative(result, arguments[0], *variable, eo);
                }
            }
            if (!arguments[1].isUndefined() && !arguments[2].isUndefined()) {
                const auto variable = arguments[3].isUndefined() ? inferredIntegralVariable(arguments[0])
                                                                : std::optional(arguments[3]);
                if (!variable) {
                    runtimeFailure = {"Choose the variable of integration", QALC_STATUS_UNSUPPORTED};
                    return 0;
                }
                auto exact = eo;
                exact.approximation = APPROXIMATION_EXACT;
                const auto lo = integralEndpoint(arguments[1], exact), hi = integralEndpoint(arguments[2], exact);
                if (!lo.isNumber() || !hi.isNumber() || lo.number().hasImaginaryPart() || hi.number().hasImaginaryPart()) {
                    runtimeFailure = {"Integral bounds need real numbers", QALC_STATUS_UNSUPPORTED};
                    return 0;
                }
                const auto failure = integralDomain(arguments[0], *variable, lo, hi, exact);
                if (!failure.message.empty()) {
                    runtimeFailure = failure;
                    return 0;
                }
                if (!arguments[0].contains(*variable) && !lo.isInfinity() && !hi.isInfinity()) {
                    if (indeterminate(arguments[0], exact, true)) {
                        runtimeFailure = {"Undefined", QALC_STATUS_UNDEFINED};
                        return 0;
                    }
                    auto length = arguments[2];
                    length.calculateSubtract(arguments[1], exact);
                    result = arguments[0];
                    result.calculateMultiply(length, exact);
                    return 1;
                }
                MathStructure checked(arguments);
                checked[3].set(*variable);
                checked.childUpdated(4);
                const int calculated = Builtin::calculate(result, checked, eo);
                if (calculated > 0 && integralIntroducesCondition(arguments[0], *variable, result, exact)) {
                    runtimeFailure = {"Couldn't verify the integral for every parameter value", QALC_STATUS_UNSUPPORTED};
                    return 0;
                }
                return calculated;
            }
        }
        if constexpr (std::is_same_v<Builtin, NextPrimeFunction> || std::is_same_v<Builtin, PrevPrimeFunction>)
            return adjacentPrime(result, arguments[0].number(), std::is_same_v<Builtin, NextPrimeFunction>);
        if constexpr (std::is_same_v<Builtin, NthPrimeFunction>)
            return indexedPrime(result, arguments[0].number());
        if constexpr (std::is_same_v<Builtin, IsPrimeFunction>) {
            const auto n = integer(arguments[0].number());
            if (mpz_sizeinbase(n, 2) > 64) {
                runtimeFailure = {"Use isprime as a whole-line command for integers over 64 bits", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            result.set(flintPrime(n) ? 1 : 0);
            return 1;
        }
        if constexpr (std::is_same_v<Builtin, DivisorsFunction>)
            return divisorFunction(arguments[0], DivisorOperation::list, result);
        if constexpr (std::is_same_v<Builtin, TotientFunction>)
            return divisorFunction(arguments[0], DivisorOperation::totient, result);
        if constexpr (std::is_same_v<Builtin, PowerModFunction>) {
            const mpz_class m(integer(arguments[2].number()));
            if (m <= 0) {
                runtimeFailure = {"Modulus must be positive"};
                return 0;
            }
            for (size_t i = 0; i < 3; ++i) {
                if (oversizedExact(arguments[i], integerOperandBits)) {
                    runtimeFailure = {"Modular operands are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
            }
            mpz_class a(integer(arguments[0].number())), e(integer(arguments[1].number())), residue;
            if (e < 0) {
                if (!mpz_invert(residue.get_mpz_t(), a.get_mpz_t(), m.get_mpz_t())) return noModularInverse(a, m);
                a = std::move(residue);
                e = -e;
            }
            mpz_powm(residue.get_mpz_t(), a.get_mpz_t(), e.get_mpz_t(), m.get_mpz_t());
            result.set(number(residue));
            return 1;
        }
        if constexpr (std::is_same_v<Builtin, BinomialFunction>) {
            if (exactInteger(arguments[0]) && exactInteger(arguments[1]) &&
                combinationExceedsBudget(mpz_class(integer(arguments[0].number())), mpz_class(integer(arguments[1].number())))) {
                runtimeFailure = {"Binomial coefficient exceeds the size limit", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
        }
        if constexpr (std::is_same_v<Builtin, FactorialFunction> || std::is_same_v<Builtin, DoubleFactorialFunction>) {
            if (arguments[0].number().isGreaterThan(250'000)) {
                runtimeFailure = {"Factorial is limited to 250,000", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
        }
        if constexpr (std::is_same_v<Builtin, BitCmpFunction>) {
            if (arguments[2].number().getBoolean()) return Builtin::calculate(result, arguments, eo);
            const auto operand = integer(arguments[0].number());
            mpz_class complement;
            mpz_com(complement.get_mpz_t(), operand);
            unsigned long width = arguments[1].number().uintValue();
            const bool negative = mpz_sgn(operand) < 0;
            const auto magnitude = negative ? complement.get_mpz_t() : operand;
            const auto bits = mpz_sgn(magnitude) == 0 ? 0 : mpz_sizeinbase(magnitude, 2);
            const auto needed = bits + negative;
            if (!width) {
                width = 8;
                while (width < needed && width <= 2'000'000) width *= 2;
            } else if (needed > width) {
                runtimeFailure = {"bitcmp needs an integer that fits the bit width"};
                return 0;
            }
            if (width > 2'000'000) {
                runtimeFailure = {"Bit width is limited to 2,000,000 bits", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            mpz_fdiv_r_2exp(complement.get_mpz_t(), complement.get_mpz_t(), width);
            result.set(number(complement));
            return 1;
        }
        if constexpr (std::is_same_v<Builtin, DeterminantFunction> || std::is_same_v<Builtin, InverseFunction> ||
                      std::is_same_v<Builtin, RRefFunction> || std::is_same_v<Builtin, MatrixRankFunction>) {
            return calculateMatrix(*matrixOperation(this), result, arguments, eo);
        }
        if constexpr (std::is_same_v<Builtin, TransposeFunction>) {
            const auto value = evaluated(arguments[0], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            const bool matrix = value.isMatrix();
            if (!matrix && !vectorOperand(value)) {
                runtimeFailure = {"Transpose needs a rectangular matrix or a vector"};
                return 0;
            }
            if (value.rows() > 32 || value.columns() > 32) {
                runtimeFailure = {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            result.clearVector();
            for (size_t column = 0; column < value.columns(); ++column) {
                MathStructure row;
                row.clearVector();
                for (size_t i = 0; i < value.rows(); ++i) {
                    const auto &entry = matrix ? value[i][column] : value[column];
                    if (oversizedExact(entry, 512)) {
                        runtimeFailure = {matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
                        return 0;
                    }
                    row.addChild(entry);
                }
                result.addChild(row);
            }
            return 1;
        }
        if constexpr (std::is_same_v<Builtin, DotProductFunction> || std::is_same_v<Builtin, NormFunction> ||
                      std::is_same_v<Builtin, MagnitudeFunction>) {
            auto checked = arguments;
            checked[0] = evaluated(arguments[0], eo);
            if constexpr (!std::is_same_v<Builtin, DotProductFunction>) {
                if (checked[0].representsScalar()) checked[0] = matrixRow(checked[0]);
            }
            const bool first = vectorOperand(checked[0]);
            if constexpr (std::is_same_v<Builtin, DotProductFunction>) {
                checked[1] = evaluated(arguments[1], eo);
                if (!first || !vectorOperand(checked[1]) || checked[0].size() != checked[1].size()) {
                    if (runtimeFailure.message.empty()) runtimeFailure = {"Dot product needs two vectors of the same length"};
                    return 0;
                }
                checked.childUpdated(2);
            } else if (!first) {
                if (runtimeFailure.message.empty()) runtimeFailure = {"Norm needs a vector"};
                return 0;
            }
            checked.childUpdated(1);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            if constexpr (!std::is_same_v<Builtin, DotProductFunction>) {
                if (hasUnit(checked[0])) {
                    const MathStructure *reference = nullptr;
                    for (size_t i = 0; i < checked[0].size(); ++i) {
                        const auto &coordinate = checked[0][i];
                        if (coordinate.isZero()) continue;
                        if (!reference) reference = &coordinate;
                        else if (incompatibleUnits(*reference, coordinate, eo)) {
                            runtimeFailure = {"Norm needs coordinates with compatible units"};
                            return 0;
                        }
                    }
                }
            }
            return Builtin::calculate(result, checked, eo);
        }
        MathStructure checked(arguments);
        if constexpr (std::is_same_v<Builtin, IdentityMatrixFunction>) {
            // Check dimensions before the upstream argument set coerces them.
            const auto dimension = evaluated(arguments[0], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            const bool matrix = dimension.isMatrix() && dimension.rows() && dimension.rows() == dimension.columns();
            if (!matrix && (!exactInteger(dimension) || !dimension.number().isPositive())) {
                runtimeFailure = {"Identity needs a positive whole-number size or a square matrix"};
                return 0;
            }
            if (matrix ? dimension.rows() > 32 : dimension.number().isGreaterThan(32)) {
                runtimeFailure = {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            checked.setChild(dimension, 1);
            return Builtin::calculate(result, checked, eo);
        }
        if constexpr (std::is_same_v<Builtin, PercentileFunction>) {
            Number cutoff;
            if (!datasetCount(arguments[0], 1, "percentile") || !finiteAggregate(arguments[0], "percentile", eo) ||
                !percentileCutoff(cutoff, arguments[1], 100, "percentile", eo)) return 0;
            const auto method = evaluated(arguments[2], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            if (!exactInteger(method) || method.number().isLessThan(1) || method.number().isGreaterThan(9)) {
                if (eo.approximation != APPROXIMATION_EXACT || method.isNumber() || method.isVector())
                    runtimeFailure = {"percentile needs a whole-number method from 1 to 9"};
                return 0;
            }
            const auto variant = method.number().intValue();
            if (cutoff == 50 && (variant == 1 || variant == 3 || variant == 4))
                return percentileMidpoint(result, arguments[0], variant, eo);
            checked.setChild(MathStructure(cutoff), 2);
            checked.setChild(method, 3);
            return Builtin::calculate(result, checked, eo);
        }
        if constexpr (std::is_same_v<Builtin, BaseFunction>) {
            if (arguments[0].isSymbolic() && arguments[2].isSymbolic() &&
                arguments[2].symbol() == "0" && !arguments[3].number().getBoolean()) {
                const auto radix = evaluated(arguments[1], eo);
                if (exactInteger(radix) && !radix.number().isLessThan(2) && !radix.number().isGreaterThan(36)) {
                    if (!validBaseDigits(arguments[0].symbol(), radix.number().intValue())) {
                        runtimeFailure = {"Digits don’t fit the requested base"};
                        return 0;
                    }
                    checked[1] = radix;
                    checked.childUpdated(2);
                }
            }
            return Builtin::calculate(result, checked, eo);
        }
        if (const char *limit = boundFunctionArguments(this->id(), checked, eo)) {
            runtimeFailure = {limit, QALC_STATUS_SIZE_LIMIT};
            return 0;
        }
        if constexpr (std::is_same_v<Builtin, MatrixFunction>) {
            if (checked[0].number().isOne()) {
                const auto columns = checked[1].number().uintValue();
                MathStructure row;
                row.clearVector();
                for (size_t i = 0; i < columns; ++i)
                    row.addChild(i < checked[2].size() ? checked[2][i] : MathStructure(0));
                if (checked[2].size() > columns)
                    CALCULATOR->error(false, "Too many elements for the matrix dimensions", nullptr);
                result = matrixRow(row);
                return 1;
            }
        }
        return Builtin::calculate(result, checked, eo);
    }

    static void install(Calculator *c, int id) {
        auto *original = static_cast<Builtin *>(c->getFunctionById(id));
        auto *guarded = new BoundedFunction(original);
        original->setActive(false);
        c->addFunction(guarded, false, false);
    }
};

static void installBoundedFunctions(Calculator *c) {
    BoundedFunction<NextPrimeFunction>::install(c, FUNCTION_ID_NEXT_PRIME);
    BoundedFunction<PrevPrimeFunction>::install(c, FUNCTION_ID_PREV_PRIME);
    BoundedFunction<NthPrimeFunction>::install(c, FUNCTION_ID_NTH_PRIME);
    BoundedFunction<IsPrimeFunction>::install(c, FUNCTION_ID_IS_PRIME);
    BoundedFunction<DivisorsFunction>::install(c, FUNCTION_ID_DIVISORS);
    BoundedFunction<TotientFunction>::install(c, FUNCTION_ID_TOTIENT);
    BoundedFunction<PowerModFunction>::install(c, FUNCTION_ID_POWER_MOD);
    BoundedFunction<BinomialFunction>::install(c, FUNCTION_ID_BINOMIAL);
    BoundedFunction<FactorialFunction>::install(c, FUNCTION_ID_FACTORIAL);
    BoundedFunction<DoubleFactorialFunction>::install(c, FUNCTION_ID_DOUBLE_FACTORIAL);
    BoundedFunction<BaseFunction>::install(c, FUNCTION_ID_BASE);
    BoundedFunction<BitCmpFunction>::install(c, FUNCTION_ID_BIT_CMP);
    BoundedFunction<ShiftFunction>::install(c, FUNCTION_ID_SHIFT);
    BoundedFunction<SumFunction>::install(c, FUNCTION_ID_SUM);
    BoundedFunction<ProductFunction>::install(c, FUNCTION_ID_PRODUCT);
    BoundedFunction<IntegrateFunction>::install(c, FUNCTION_ID_INTEGRATE);
    BoundedFunction<LimitFunction>::install(c, FUNCTION_ID_LIMIT);
    BoundedFunction<IdentityMatrixFunction>::install(c, FUNCTION_ID_IDENTITY);
    BoundedFunction<MatrixFunction>::install(c, FUNCTION_ID_MATRIX);
    BoundedFunction<GenerateVectorFunction>::install(c, FUNCTION_ID_GENERATE_VECTOR);
    BoundedFunction<ColonFunction>::install(c, FUNCTION_ID_COLON);
    BoundedFunction<TotalFunction>::install(c, FUNCTION_ID_TOTAL);
    BoundedFunction<PercentileFunction>::install(c, FUNCTION_ID_PERCENTILE);
    BoundedFunction<MinFunction>::install(c, FUNCTION_ID_MIN);
    BoundedFunction<MaxFunction>::install(c, FUNCTION_ID_MAX);
    BoundedFunction<ModeFunction>::install(c, FUNCTION_ID_MODE);
    BoundedFunction<DeterminantFunction>::install(c, FUNCTION_ID_DETERMINANT);
    BoundedFunction<InverseFunction>::install(c, FUNCTION_ID_INVERSE);
    BoundedFunction<RRefFunction>::install(c, FUNCTION_ID_RREF);
    BoundedFunction<MatrixRankFunction>::install(c, FUNCTION_ID_MATRIX_RANK);
    BoundedFunction<TransposeFunction>::install(c, FUNCTION_ID_TRANSPOSE);
    BoundedFunction<DotProductFunction>::install(c, FUNCTION_ID_DOT_PRODUCT);
    BoundedFunction<NormFunction>::install(c, FUNCTION_ID_NORM);
    BoundedFunction<MagnitudeFunction>::install(c, FUNCTION_ID_MAGNITUDE);
}

static bool numericEigenvalues(const MathStructure &polynomial, const MathStructure &x, size_t degree,
                               const EvaluationOptions &eo, MathStructure &result) {
    using Complex = std::complex<double>;
    std::vector<Complex> coefficients(degree + 1);
    for (size_t i = 0; i <= degree; ++i) {
        MathStructure term;
        polynomial.coefficient(x, Number(static_cast<long>(i)), term);
        term.eval(eo);
        if (!term.isNumber()) return false;
        coefficients[i] = {term.number().realPart().floatValue(), term.number().imaginaryPart().floatValue()};
        if (!std::isfinite(std::abs(coefficients[i]))) return false;
    }
    if (coefficients.back() == Complex{}) return false;
    const auto leading = coefficients.back();
    double scale = 0;
    for (size_t i = 0; i < degree; ++i) {
        coefficients[i] /= leading;
        scale = std::max(scale, std::pow(std::abs(coefficients[i]), 1.0 / (degree - i)));
    }
    if (!std::isfinite(scale) || scale == 0) return false;
    for (size_t i = 0; i < degree; ++i) {
        for (size_t power = i; power < degree; ++power) coefficients[i] /= scale;
    }
    coefficients.back() = 1;

    std::vector<Complex> roots;
    for (size_t i = 0; i < degree; ++i) roots.push_back(std::polar(1.5, 2 * std::acos(-1.0) * (i + 0.25) / degree));
    // Aberth iteration finds all roots together and repels iterations converging to the same root.
    for (int iteration = 0; iteration < 1200 && !shared()->aborted(); ++iteration) {
        double max_step = 0;
        for (size_t i = 0; i < degree; ++i) {
            const auto z = roots[i];
            Complex value = 1, derivative = 0, repulsion = 0;
            for (size_t j = degree; j-- > 0;) {
                derivative = derivative * z + value;
                value = value * z + coefficients[j];
            }
            if (value == Complex{}) continue;
            for (size_t j = 0; j < degree; ++j) if (i != j) repulsion += 1.0 / (z - roots[j]);
            const auto step = value / (derivative - value * repulsion);
            if (!std::isfinite(std::abs(step))) return false;
            roots[i] -= step;
            max_step = std::max(max_step, std::abs(step));
        }
        if (max_step > 1e-12) continue;
        result.clearVector();
        for (auto root : roots) {
            Number value, imaginary;
            value.setFloat(root.real() * scale);
            if (std::abs(root.imag()) > 1e-12) {
                imaginary.setFloat(root.imag() * scale);
                value.setImaginaryPart(imaginary);
            }
            value.setApproximate();
            result.addChild(MathStructure(value));
        }
        return true;
    }
    return false;
}

static MathStructure solveEigenPolynomial(Calculator *c, const MathStructure &polynomial,
                                          const MathStructure &x, const EvaluationOptions &eo) {
    MathStructure equation(polynomial);
    equation.transform(COMPARISON_EQUALS, MathStructure(0));
    MathStructure solve(c->getFunctionById(FUNCTION_ID_SOLVE), &equation, &x, nullptr);
    return evaluated(solve, eo);
}

// Square-free decomposition over the rationals keeps multiplicity out of the numeric solver.
static bool repeatedEigenvalues(Calculator *c, const MathStructure &polynomial,
                                const MathStructure &x, size_t degree, const EvaluationOptions &eo,
                                MathStructure &result) {
    if (!polynomial.isRationalPolynomial()) return false;
    auto exact = eo;
    exact.approximation = APPROXIMATION_EXACT;
    MathStructure derivative(polynomial), repeated, layer;
    if (!derivative.differentiate(x, exact)) return false;
    derivative.eval(exact);
    if (!MathStructure::gcd(polynomial, derivative, repeated, exact) || !repeated.degree(x).isPositive()
        || !MathStructure::polynomialQuotient(polynomial, repeated, x, layer, exact)) return false;
    MathStructure roots;
    roots.clearVector();
    for (size_t multiplicity = 1; layer.degree(x).isPositive() && multiplicity <= degree && !c->aborted(); ++multiplicity) {
        MathStructure next, factor, remaining;
        if (!MathStructure::gcd(layer, repeated, next, exact) ||
            !MathStructure::polynomialQuotient(layer, next, x, factor, exact) ||
            !MathStructure::polynomialQuotient(repeated, next, x, remaining, exact)) return false;
        const auto size = factor.degree(x).intValue();
        if (size > 0) {
            const auto solved = solveEigenPolynomial(c, factor, x, exact);
            const bool complete = !solved.isApproximate() && !solved.contains(x) &&
                (solved.isVector() ? solved.size() == static_cast<size_t>(size) : size == 1 && solved.representsNumber());
            MathStructure approximations;
            if (!complete && !numericEigenvalues(factor, x, size, eo, approximations)) return false;
            for (long i = 0; i < size; ++i) {
                const auto root = complete ? (solved.isVector() ? solved[i] : solved)
                    : approximations[i];
                for (size_t copy = 0; copy < multiplicity; ++copy) roots.addChild(root);
            }
        }
        layer = next;
        repeated = remaining;
    }
    if (roots.size() != degree) return false;
    result = roots;
    return true;
}

static bool divisorFunction(const MathStructure &input, DivisorOperation operation, MathStructure &result,
                            CalculatorSession *session) {
    if (!exactInteger(input)) return false;
    const mpz_class n = abs(mpz_class(integer(input.number())));
    if (n == 0) {
        if (operation != DivisorOperation::totient) return false;
        result.set(0);
        return true;
    }
    const auto bits = mpz_sizeinbase(n.get_mpz_t(), 2);
    if (bits > 65) {
        runtimeFailure = {"Divisor operations are limited to 65-bit integers", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    auto calculate = [n, operation]() -> std::vector<mpz_class> {
        const FlintInteger input(n.get_mpz_t());
        FlintInteger value;
        if (operation == DivisorOperation::totient) {
            fmpz_euler_phi(value.raw, input.raw);
            return {integer(value.raw)};
        }
        if (operation != DivisorOperation::list) {
            fmpz_divisor_sigma(value.raw, operation == DivisorOperation::sum ? 1 : 0, input.raw);
            return {integer(value.raw)};
        }
        fmpz_factor_t factors;
        fmpz_factor_init(factors);
        fmpz_factor(factors, input.raw);
        const size_t cap = std::min<size_t>(4096, 20'000 / (mpz_sizeinbase(n.get_mpz_t(), 10) + 2));
        size_t count = 1;
        for (slong i = 0; i < factors->num && count <= cap; ++i) count *= factors->exp[i] + 1;
        std::vector<mpz_class> divisors;
        if (count <= cap) {
            divisors.reserve(count);
            divisors.emplace_back(1);
            for (slong i = 0; i < factors->num; ++i) {
                const size_t previous = divisors.size();
                const auto prime = integer(factors->p + i);
                mpz_class power = 1;
                for (ulong e = 0; e < factors->exp[i]; ++e) {
                    power *= prime;
                    for (size_t j = 0; j < previous; ++j) divisors.push_back(power * divisors[j]);
                }
            }
            std::sort(divisors.begin(), divisors.end());
        }
        fmpz_factor_clear(factors);
        return divisors;
    };
    std::optional<std::vector<mpz_class>> values;
    if (bits <= 32) {
        values = calculate();
    } else {
        if (blockedInterpolationCallback(session)) return false;
        const auto job = FlintJob<std::vector<mpz_class>>::start(calculate, session, false, session != nullptr);
        if (!job && session) session->owner().status = QALC_STATUS_BUSY;
        if (!job && !session) runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
        values = !job ? std::nullopt : session ? job->wait(*session, session->owner().deadline)
            : job->waitInCallback(shared(), Clock::now() + 30s);
        if (!values) return false;
    }
    if (values->empty()) {
        runtimeFailure = {"Divisor list exceeds the display limit", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    if (operation == DivisorOperation::list) {
        result.clearVector();
        for (const auto &value : *values) result.addChild(MathStructure(number(value)));
    } else {
        result.set(number(values->front()));
    }
    return true;
}

static std::string divisorError(const MathStructure &argument, const std::string &name) {
    if (!exactInteger(argument)) return name + " needs a whole number";
    if (argument.isZero()) return name + "(0) is undefined";
    if (mpz_sizeinbase(integer(argument.number()), 2) > 65) return "Integer too large to factor for " + name;
    return "Couldn't factor this integer for " + name + " within the time limit";
}

class NormalProbability final : public MathFunction {
    const bool survival;

public:
    explicit NormalProbability(bool survival)
        // Preserve authored arity so the legacy single vector tuple can still unpack.
        : MathFunction(survival ? "normsf" : "normcdf", 1, -1), survival(survival) {}
    NormalProbability(const NormalProbability *source) : MathFunction(source), survival(source->survival) {}
    ExpressionItem *copy() const override { return new NormalProbability(this); }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        return probability(result, args, eo, nullptr);
    }

    int probability(MathStructure &result, const MathStructure &args, EvaluationOptions eo, NormalTail *tail) const {
        if (args.size() == 0 || args.size() > 3) {
            runtimeFailure = {referenceName() + " needs a value, with an optional mean and scale"};
            return 0;
        }
        auto *c = shared();
        struct Precision {
            Calculator *calculator;
            int previous;
            ~Precision() { calculator->setPrecision(previous); }
        } precision{c, c->getPrecision()};
        c->setPrecision(std::max(precision.previous, 50));
        const auto &first = args[0];
        const bool unpack = !survival && args.size() == 1 && first.isVector() && first.size() == 3;
        const auto scale = unpack ? evaluated(first[2], eo)
            : args.size() > 2 ? evaluated(args[2], eo) : MathStructure(1);
        if (scale.isNumber() && (!scale.number().isReal() || scale.isInfinity() || !scale.number().isPositive())) {
            runtimeFailure = {referenceName() + " needs σ > 0"};
            return 0;
        }
        const auto mean = unpack ? evaluated(first[1], eo)
            : args.size() > 1 ? evaluated(args[1], eo) : MathStructure(0);
        const auto point = evaluated(unpack ? first[0] : first, eo);
        if (c->aborted() || !runtimeFailure.message.empty() || !scale.isNumber() || !mean.isNumber()) return 0;
        if (!mean.number().isReal() || mean.isInfinity()) {
            runtimeFailure = {referenceName() + " needs a finite real mean"};
            return 0;
        }
        if (!point.isVector()) return probabilityAt(result, point, mean.number(), scale.number(), eo, tail);
        if (point.size() > 4096) {
            runtimeFailure = {referenceName() + " accepts up to 4,096 values", QALC_STATUS_SIZE_LIMIT};
            return 0;
        }
        result.clearVector();
        for (size_t i = 0; i < point.size(); ++i) {
            MathStructure value;
            if (c->aborted() || !probabilityAt(value, point[i], mean.number(), scale.number(), eo, nullptr)) return 0;
            result.addChild(value);
        }
        return 1;
    }

private:
    int probabilityAt(MathStructure &result, const MathStructure &point, const Number &mean, const Number &scale,
                      const EvaluationOptions &eo, NormalTail *tail) const {
        if (!point.isNumber()) return 0;
        if (!point.isInfinity() && !point.number().isReal()) {
            runtimeFailure = {referenceName() + " needs a real value"};
            return 0;
        }
        if (point.isInfinity()) {
            result.set(point.number().isPositive() != survival ? 1 : 0);
            return 1;
        }
        Number z(point.number());
        if (!z.subtract(mean)) return 0;
        if (z.isZero()) {
            Number half(1, 2);
            half.setApproximate(z.isApproximate());
            result.set(half);
            return 1;
        }
        if (eo.approximation == APPROXIMATION_EXACT || !z.divide(scale)) return 0;
        const bool upper = z.isPositive();
        const bool sided = upper || z.isNegative();
        if (!sided) {
            // erfc is monotone, including for a standard score interval spanning zero.
            if (!survival) z.negate();
        } else z.abs();
        Number rootTwo(2);
        if (!rootTwo.sqrt() || !z.divide(rootTwo) || !z.erfc() || !z.divide(2)) {
            runtimeFailure = {referenceName() + " exceeds the normal tail calculation range", QALC_STATUS_SIZE_LIMIT};
            return 0;
        }
        if (tail && sided && z.isPositive() && z.isLessThan(Number(1, 2)))
            *tail = NormalTail{z, upper};
        if (sided && upper != survival) {
            z.negate();
            if (!z.add(1)) return 0;
        }
        z.setApproximate(true);
        result.set(z);
        return 1;
    }
};

class Distribution final : public MathFunction {
    enum Operation { density, inverse, binomialMass, binomialCumulative, poissonMass, poissonCumulative };
    const Operation operation;
    static constexpr long countLimit = 10'000;
    static constexpr slong precision = 192;

    struct Ball {
        arb_t value;
        Ball() { arb_init(value); }
        Ball(const Ball &) = delete;
        ~Ball() { arb_clear(value); }

        explicit Ball(const Number &n) : Ball() {
            if (n.isRational()) {
                fmpq_t rational;
                fmpq_init(rational);
                fmpq_set_mpq(rational, n.internalRational());
                arb_set_fmpq(value, rational, precision);
                fmpq_clear(rational);
            } else {
                arb_set_interval_mpfr(value, n.internalLowerFloat(), n.internalUpperFloat(), precision);
            }
        }
    };

    Distribution(const char *name, Operation operation, int minimum, int maximum)
        : MathFunction(name, minimum, maximum), operation(operation) {}
    explicit Distribution(const Distribution *source) : MathFunction(source), operation(source->operation) {}

    int fail(const char *message, QalcStatusCode code = QALC_STATUS_ERROR) const {
        runtimeFailure = {referenceName() + message, code};
        return 0;
    }

    int store(MathStructure &result, const Ball &ball, bool probability = false) const {
        if (shared()->aborted()) return 0;
        if (!arb_is_finite(ball.value) || (probability && !arb_is_positive(ball.value)))
            return fail(" exceeds the calculation range", QALC_STATUS_SIZE_LIMIT);
        if (!arb_is_exact(ball.value) && arb_rel_accuracy_bits(ball.value) < 20)
            return fail(" needs more precise inputs");
        mpfr_t lo, hi;
        mpfr_inits2(precision, lo, hi, (mpfr_ptr) nullptr);
        arb_get_interval_mpfr(lo, hi, ball.value);
        if (probability && mpfr_cmp_ui(hi, 1) > 0) mpfr_set_ui(hi, 1, MPFR_RNDN);
        const bool finite = mpfr_number_p(lo) && mpfr_number_p(hi) && (!probability || mpfr_sgn(lo) > 0);
        Number lower, upper, value;
        if (finite) {
            lower.setInternal(lo);
            upper.setInternal(hi);
        }
        mpfr_clears(lo, hi, (mpfr_ptr) nullptr);
        if (!finite || !value.setInterval(lower, upper) || !value.isReal() || (probability && !value.isPositive()))
            return fail(" exceeds the calculation range", QALC_STATUS_SIZE_LIMIT);
        value.setApproximate(true);
        result.set(value);
        return 1;
    }

    int normal(MathStructure &result, const std::array<MathStructure, 3> &checked,
               const std::array<MathStructure, 3> &authored, const EvaluationOptions &eo) const {
        const auto &[point, mean, scale] = checked;
        if (operation == density) {
            if (point.isInfinity()) {
                result.set(0);
                return 1;
            }
            Number score(point.number());
            if (!score.subtract(mean.number()) || !score.divide(scale.number()) || !score.abs() ||
                !score.isLessThanOrEqualTo(4000))
                return fail(" exceeds the normal density calculation range", QALC_STATUS_SIZE_LIMIT);
            auto *function = shared()->getActiveFunction("normdist");
            MathStructure pdf(function, &authored[0], &authored[1], &authored[2], &m_zero, nullptr);
            result = evaluated(pdf, eo);
            if (result.isNumber() && result.number().isInterval() && result.number().precision(1) < 6)
                return fail(" needs inputs that determine one density");
            return !result.containsFunction(function);
        }
        const auto &p = point.number();
        if (p.isZero() || p.isOne()) {
            if (p.isApproximate()) return fail(" needs an exact endpoint probability");
            Number infinity;
            if (p.isZero()) infinity.setMinusInfinity();
            else infinity.setPlusInfinity();
            result.set(infinity);
            return 1;
        }
        if (p.equals(Number(1, 2))) {
            result = authored[1];
            if (p.isApproximate()) result.setApproximate();
            return 1;
        }
        if (eo.approximation == APPROXIMATION_EXACT) return 0;
        Number argument(p);
        const bool central = p.isGreaterThanOrEqualTo(Number(1, 4)) && p.isLessThanOrEqualTo(Number(3, 4));
        const bool upperTail = !central && p.isGreaterThan(Number(1, 2));
        // Take differences before rounding the rational to working precision.
        // Near the median use erf⁻¹(2p−1), and near an endpoint use the smaller tail.
        if (upperTail) {
            argument.negate();
            if (!argument.add(1)) return 0;
        }
        if (!argument.multiply(2) || (central && !argument.subtract(1))) return 0;
        Ball quantile(argument), root, shift(mean.number()), spread(scale.number());
        if (central) arb_hypgeom_erfinv(quantile.value, quantile.value, precision);
        else arb_hypgeom_erfcinv(quantile.value, quantile.value, precision);
        arb_sqrt_ui(root.value, 2, precision);
        if (!central && !upperTail) arb_neg(root.value, root.value);
        arb_mul(quantile.value, quantile.value, root.value, precision);
        arb_mul(quantile.value, quantile.value, spread.value, precision);
        arb_add(quantile.value, quantile.value, shift.value, precision);
        return store(result, quantile);
    }

    int exactBinomial(MathStructure &result, unsigned long k, unsigned long n, const Number &p,
                      bool cumulative) const {
        const auto &fraction = p.internalRational();
        const mpz_class numerator(mpq_numref(fraction)), denominator(mpq_denref(fraction));
        if (mpz_sizeinbase(denominator.get_mpz_t(), 2) - 1 > distributionFractionBits / n)
            return fail(" exceeds the exact fraction size limit", QALC_STATUS_SIZE_LIMIT);
        mpz_class a = numerator, b = denominator - numerator, total;
        const bool complement = cumulative && k > (n - 1) / 2;
        if (complement) {
            std::swap(a, b);
            k = n - k - 1;
        }
        mpz_pow_ui(total.get_mpz_t(), denominator.get_mpz_t(), n);
        if (mpz_sizeinbase(total.get_mpz_t(), 2) > distributionFractionBits)
            return fail(" exceeds the exact fraction size limit", QALC_STATUS_SIZE_LIMIT);
        mpz_class term;
        if (cumulative) {
            // All terms share d^n. Each recurrence step divides exactly in ℤ.
            mpz_pow_ui(term.get_mpz_t(), b.get_mpz_t(), n);
            mpz_class sum = term;
            for (unsigned long j = 0; j < k; ++j) {
                if (shared()->aborted()) return 0;
                term *= a;
                term *= n - j;
                mpz_divexact(term.get_mpz_t(), term.get_mpz_t(), b.get_mpz_t());
                mpz_divexact_ui(term.get_mpz_t(), term.get_mpz_t(), j + 1);
                sum += term;
            }
            term = complement ? total - sum : sum;
        } else {
            mpz_class success, failure;
            mpz_bin_uiui(term.get_mpz_t(), n, k);
            mpz_pow_ui(success.get_mpz_t(), a.get_mpz_t(), k);
            mpz_pow_ui(failure.get_mpz_t(), b.get_mpz_t(), n - k);
            term *= success * failure;
        }
        mpq_class fractionResult(term, total);
        fractionResult.canonicalize();
        result.set(rationalNumber(fractionResult));
        return !shared()->aborted();
    }

    int binomial(MathStructure &result, const Number &count, const Number &trials, const Number &p,
                 const EvaluationOptions &eo) const {
        const bool cumulative = operation == binomialCumulative;
        if (count.isNegative()) { result.set(0); return 1; }
        if (count.isGreaterThan(trials) || (cumulative && count.equals(trials))) {
            result.set(cumulative ? 1 : 0);
            return 1;
        }
        if (trials.isZero() || p.isZero() || p.isOne()) {
            result.set(trials.isZero() || (p.isOne() ? count.equals(trials) : cumulative || count.isZero()) ? 1 : 0);
            if (!trials.isZero() && p.isApproximate()) result.setApproximate();
            return 1;
        }
        if (trials.isGreaterThan(countLimit)) return fail(" accepts up to 10,000 trials", QALC_STATUS_SIZE_LIMIT);
        const auto k = count.uintValue(), n = trials.uintValue();
        if (p.isRational() && !p.isApproximate()) return exactBinomial(result, k, n, p, cumulative);
        if (eo.approximation == APPROXIMATION_EXACT) return 0;
        Number failure(p);
        failure.negate();
        if (!failure.add(1)) return 0;
        Ball chance(p), probability, a, b, q(failure);
        if (cumulative) {
            // P(X ≤ k) = I_(1−p)(n−k, k+1).
            const bool complement = p.isLessThan(Number(k + 1, n + 1));
            arb_set_ui(a.value, complement ? k + 1 : n - k);
            arb_set_ui(b.value, complement ? n - k : k + 1);
            arb_hypgeom_beta_lower(probability.value, a.value, b.value, complement ? chance.value : q.value, 1, precision);
            if (complement) {
                arb_neg(probability.value, probability.value);
                arb_add_ui(probability.value, probability.value, 1, precision);
            }
        } else {
            FlintInteger choose;
            fmpz_bin_uiui(choose.raw, n, k);
            arb_pow_ui(a.value, chance.value, k, precision);
            arb_pow_ui(b.value, q.value, n - k, precision);
            arb_mul(probability.value, a.value, b.value, precision);
            arb_mul_fmpz(probability.value, probability.value, choose.raw, precision);
        }
        return store(result, probability, true);
    }

    int poisson(MathStructure &result, const Number &count, const Number &rate, const EvaluationOptions &eo) const {
        const bool cumulative = operation == poissonCumulative;
        if (count.isNegative()) { result.set(0); return 1; }
        if (rate.isZero()) {
            result.set(cumulative || count.isZero() ? 1 : 0);
            if (rate.isApproximate()) result.setApproximate();
            return 1;
        }
        if (count.isGreaterThanOrEqualTo(countLimit)) return fail(" accepts counts below 10,000", QALC_STATUS_SIZE_LIMIT);
        if (!rate.isLessThanOrEqualTo(10'000'000)) return fail(" accepts rates up to 10,000,000", QALC_STATUS_SIZE_LIMIT);
        const auto k = count.uintValue();
        const auto factorialBitsPerTerm = mpz_sizeinbase(integer(count), 2);
        if (rate.isRational() && !rate.isApproximate() &&
            distributionFractionBits / (k + 1) > factorialBitsPerTerm &&
            !oversizedExact(MathStructure(rate), distributionFractionBits / (k + 1) - factorialBitsPerTerm)) {
            const auto &fraction = rate.internalRational();
            const mpz_class a(mpq_numref(fraction)), b(mpq_denref(fraction));
            mpz_class numerator = 1, denominator = 1;
            if (cumulative) {
                // Horner's rule for k! b^k times the truncated exponential at a/b.
                for (unsigned long j = k; j > 0; --j) {
                    if (shared()->aborted()) return 0;
                    denominator *= b * j;
                    numerator = numerator * a + denominator;
                }
            } else {
                mpz_pow_ui(numerator.get_mpz_t(), a.get_mpz_t(), k);
                mpz_pow_ui(denominator.get_mpz_t(), b.get_mpz_t(), k);
                mpz_class factorial;
                mpz_fac_ui(factorial.get_mpz_t(), k);
                denominator *= factorial;
            }
            mpq_class weight(numerator, denominator);
            weight.canonicalize();
            MathStructure exponent(rate);
            exponent.negate();
            result.set(shared()->getVariableById(VARIABLE_ID_E));
            result.raise(exponent);
            result.multiply(MathStructure(rationalNumber(weight)));
            result.eval(eo);
            return !shared()->aborted();
        }
        if (eo.approximation == APPROXIMATION_EXACT) return 0;
        Ball lambda(rate), shape, probability;
        arb_set_ui(shape.value, k + 1);
        if (cumulative) {
            arb_hypgeom_gamma_upper(probability.value, shape.value, lambda.value, 1, precision);
        } else {
            // The log formula avoids underflowing exp(−λ) before multiplying by λ^k.
            Ball logFactorial;
            arb_lgamma(logFactorial.value, shape.value, precision);
            arb_log(probability.value, lambda.value, precision);
            arb_mul_ui(probability.value, probability.value, k, precision);
            arb_sub(probability.value, probability.value, lambda.value, precision);
            arb_sub(probability.value, probability.value, logFactorial.value, precision);
            arb_exp(probability.value, probability.value, precision);
        }
        if (!store(result, probability, true)) return 0;
        usedDistribution = DistributionResult::estimate;
        return 1;
    }

public:
    ExpressionItem *copy() const override { return new Distribution(this); }

    static void install(Calculator *c) {
        c->addFunction(new Distribution("normpdf", density, 1, -1));
        auto *quantile = new Distribution("norminv", inverse, 1, -1);
        quantile->addName("invnorm");
        c->addFunction(quantile);
        c->addFunction(new Distribution("binompmf", binomialMass, 3, 3));
        c->addFunction(new Distribution("binomcdf", binomialCumulative, 3, 3));
        c->addFunction(new Distribution("poissonpmf", poissonMass, 2, 2));
        c->addFunction(new Distribution("poissoncdf", poissonCumulative, 2, 2));
    }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        return checkedCalculation(result, args, eo, false);
    }

    void checkDomain(const MathStructure &args, EvaluationOptions eo) const {
        eo.approximation = APPROXIMATION_TRY_EXACT;
        MathStructure unused;
        checkedCalculation(unused, args, eo, true);
    }

private:
    int checkedCalculation(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo,
                           bool checkOnly) const {
        const bool gaussian = operation == density || operation == inverse;
        const bool binom = operation == binomialMass || operation == binomialCumulative;
        if (args.size() < (gaussian ? 1 : binom ? 3 : 2) || args.size() > (gaussian || binom ? 3 : 2))
            return fail(gaussian ? " takes a value, optional mean and scale" :
                        binom ? " takes a cutoff, trial count and probability" : " takes a cutoff and rate");
        std::array<MathStructure, 3> values{MathStructure(0), MathStructure(0), MathStructure(1)};
        auto authored = values;
        for (size_t i = 0; i < args.size(); ++i) {
            values[i] = evaluated(args[i], eo);
            if (shared()->aborted() || !runtimeFailure.message.empty()) return 0;
            authored[i] = values[i];
            if (!values[i].isNumber() && values[i].representsReal() &&
                !values[i].containsUnknowns() && !hasUnit(values[i])) {
                auto numeric = eo;
                numeric.approximation = APPROXIMATION_APPROXIMATE;
                values[i] = evaluated(values[i], numeric);
                if (shared()->aborted() || !runtimeFailure.message.empty()) return 0;
            }
            const auto &value = values[i];
            if (!value.isNumber() && eo.approximation == APPROXIMATION_EXACT && !value.isVector() &&
                !hasUnit(value) && !value.containsUnknowns()) return 0;
            if (!value.isNumber() || (!value.number().isReal() && !(i == 0 && operation == density && value.isInfinity()))) {
                if (gaussian && i == 2) return fail(" needs σ > 0");
                if (gaussian && i == 1) return fail(" needs a finite real mean");
                if ((operation == inverse && i == 0) || (binom && i == 2))
                    return fail(" needs p between 0 and 1");
                if (!gaussian && !binom && i == 1) return fail(" needs a finite nonnegative rate");
                return fail(" needs real numbers");
            }
            if (oversizedExact(value, distributionFractionBits)) return fail(" exceeds the input size limit", QALC_STATUS_SIZE_LIMIT);
        }
        int calculated;
        if (gaussian) {
            if (!values[2].number().isPositive()) return fail(" needs σ > 0");
            const auto &point = values[0].number();
            if (operation == inverse && (!point.isNonNegative() || !point.isLessThanOrEqualTo(1)))
                return fail(" needs p between 0 and 1");
            if (checkOnly) return 1;
            calculated = normal(result, values, authored, eo);
        } else {
            Number count(values[0].number());
            const bool cumulative = operation == binomialCumulative || operation == poissonCumulative;
            if (cumulative) {
                if (!count.floor() || !count.isInteger()) return fail(" needs a single count cutoff");
            } else if (!count.isInteger() || count.isApproximate()) return fail(" needs a whole number of outcomes");
            const auto &parameter = values[1].number();
            if (binom) {
                if (!parameter.isInteger() || parameter.isApproximate() || !parameter.isNonNegative())
                    return fail(" needs a nonnegative whole number of trials");
                const auto &p = values[2].number();
                if (!p.isNonNegative() || !p.isLessThanOrEqualTo(1)) return fail(" needs p between 0 and 1");
            } else if (!parameter.isNonNegative()) return fail(" needs a nonnegative rate");
            if (checkOnly) return 1;
            calculated = binom ? binomial(result, count, values[1].number(), values[2].number(), eo)
                : poisson(result, count, values[1].number(), eo);
        }
        if (calculated && usedDistribution == DistributionResult::none) usedDistribution = DistributionResult::value;
        return calculated;
    }
};

class QuantileFunction final : public MathFunction {
public:
    QuantileFunction() : MathFunction("quantile", 2) {
        setArgumentDefinition(1, new VectorArgument("", false));
    }
    explicit QuantileFunction(const QuantileFunction *source) : MathFunction(source) {}
    ExpressionItem *copy() const override { return new QuantileFunction(this); }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        MathStructure data;
        Number cutoff;
        if (!realDataset(args[0], data, 1, "quantile", eo, " needs a list of values") ||
            !percentileCutoff(cutoff, args[1], 1, "quantile", eo)) return 0;
        if (!cutoff.multiply(100)) return 0;
        MathStructure checked;
        checked.clearVector();
        checked.addChild(data);
        checked.addChild(MathStructure(cutoff));
        checked.addChild(MathStructure(7));
        return CALCULATOR->getActiveFunction("percentile")->calculate(result, checked, eo);
    }
};

class MathCommand final : public MathFunction {
    enum Operation { egcd, crt, clz, ctz, nullspace, eigenvalues, modularInverse, divisorSum, divisorCount,
                     squareRoot, squareTest, permutation, nearest, crossProduct, algebra, affineSystem, numericalSolve, realDomain,
                     matrixInvariant, interpolation, integerDivision, integerRoot, modularMatrixPower, decodeTwos, taylor };
    Operation operation;

    MathCommand(const char *name, Operation op, int count, int maximum = 0)
        : MathFunction(name, count, maximum), operation(op) {}

public:
    MathCommand(const MathCommand *source) : MathFunction(source), operation(source->operation) {}

    ExpressionItem *copy() const override { return new MathCommand(this); }

    static void install(Calculator *c) {
        c->addFunction(new MathCommand("egcd", egcd, 2));
        c->addFunction(new MathCommand("dsum", divisorSum, 1));
        c->addFunction(new MathCommand("dcount", divisorCount, 1));
        auto *congruences = new MathCommand("crt", crt, 1, 2);
        congruences->setDefaultValue(2, "\"SangiOmittedModuli\"");
        c->addFunction(congruences);
        c->addFunction(new MathCommand("isqrt", squareRoot, 1));
        c->addFunction(new MathCommand("issquare", squareTest, 1));
        c->addFunction(new MathCommand("idivrem", integerDivision, 2));
        c->addFunction(new MathCommand("iroot", integerRoot, 2));
        c->addFunction(new MathCommand("fromtwos", decodeTwos, 2));
        auto *perm = new MathCommand("perm", permutation, 2);
        if (auto *original = c->getActiveFunction("perm")) {
            perm->clearNames();
            for (size_t i = 1; i <= original->countNames(); ++i) perm->addName(original->getName(i));
            original->setActive(false);
        }
        c->addFunction(perm);
        for (auto [name, op] : {std::pair{"clz", clz}, {"ctz", ctz}}) {
            auto f = new MathCommand(name, op, 1, 2);
            f->setDefaultValue(2, "64");
            c->addFunction(f);
        }
        auto *kernel = new MathCommand("nullspace", nullspace, 1);
        kernel->addName("null");
        kernel->addName("kernel");
        c->addFunction(kernel);
        auto *spectrum = new MathCommand("eig", eigenvalues, 1);
        spectrum->addName("eigvals");
        spectrum->addName("eigenvalues");
        c->addFunction(spectrum);
        auto *charpoly = new MathCommand("charpoly", matrixInvariant, 1, 2);
        charpoly->setDefaultValue(2, "\"λ\"");
        c->addFunction(charpoly);
        c->addFunction(new MathCommand("trace", matrixInvariant, 1));
        c->addFunction(new MathCommand("conjtranspose", matrixInvariant, 1));
        if (auto *original = c->getActiveFunction("cross")) original->setActive(false);
        c->addFunction(new MathCommand("cross", crossProduct, 2));
        c->addFunction(new MathCommand("modinv", modularInverse, 2));
        c->addFunction(new MathCommand("sangiMatrixPowerMod", modularMatrixPower, 3));
        c->addFunction(new MathCommand("sangiRoundNearest", nearest, 2));
        c->addFunction(new MathCommand("linsolve", affineSystem, 2));
        c->addFunction(new MathCommand("sangiAffine", affineSystem, 3));
        c->addFunction(new MathCommand("nsolve", numericalSolve, 4));
        c->addFunction(new MathCommand("domain", realDomain, 2));
        auto *series = new MathCommand("taylor", taylor, 4);
        series->addName("series");
        c->addFunction(series);
        c->addFunction(new MathCommand("maclaurin", taylor, 3));
        auto *interpolate = new MathCommand("interpolate", interpolation, 1, 2);
        interpolate->setDefaultValue(2, "\"x\"");
        c->addFunction(interpolate);
        for (const char *name : {"together", "cancel", "apart", "zeros"})
            c->addFunction(new MathCommand(name, algebra, 1));
        for (const char *name : {"quotient", "remainder", "divrem"})
            c->addFunction(new MathCommand(name, algebra, 2));
        for (const char *name : {"coefficients", "collect"}) {
            auto *command = new MathCommand(name, algebra, 1, 2);
            command->setDefaultValue(2, std::string("\"") + inferPolynomialVariable + "\"");
            c->addFunction(command);
        }
    }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        if (operation == algebra) return 0;
        if (operation == taylor) {
            runtimeFailure = {"Use Taylor as a whole-line command", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        if (!runtimeFailure.message.empty()) return 0;
        if (operation == modularMatrixPower)
            return calculateModularMatrixPower(result, args[0], args[1], args[2], eo, nullptr);
        if (operation == affineSystem) {
            runtimeFailure = {"Use linear solve as a whole-line command", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        if (operation == numericalSolve) {
            runtimeFailure = {"Use nsolve as a whole-line command", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        if (operation == realDomain) {
            runtimeFailure = {"Use domain as a whole-line command", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        if (operation == interpolation) {
            runtimeFailure = {"Use interpolate in a polynomial expression", QALC_STATUS_UNSUPPORTED};
            return 0;
        }
        if (operation == nullspace || operation == eigenvalues || operation == matrixInvariant)
            return calculateMatrix(*matrixOperation(this), result, args, eo);
        auto a = evaluated(args[0], eo);
        if (operation == decodeTwos) {
            const auto width = evaluated(args[1], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            if (!exactInteger(width) || width.isApproximate() || !width.number().isPositive() ||
                width.number().isGreaterThan(machineWidthLimit)) {
                runtimeFailure = {"fromtwos needs a bit width from 1 to 64"};
                return 0;
            }
            const auto bits = width.number().uintValue();
            if (!exactInteger(a) || a.isApproximate() || a.number().isNegative() ||
                mpz_sizeinbase(integer(a.number()), 2) > bits) {
                runtimeFailure = {"fromtwos needs a nonnegative whole number that fits the bit width"};
                return 0;
            }
            mpz_class decoded(integer(a.number()));
            if (mpz_tstbit(decoded.get_mpz_t(), bits - 1)) decoded -= mpz_class(1) << bits;
            result.set(number(decoded));
            return 1;
        }
        if (operation == crossProduct) {
            const auto b = evaluated(args[1], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            if (!vectorOperand(a) || !vectorOperand(b) || a.size() != 3 || b.size() != 3) {
                runtimeFailure = {"Cross product needs two 3-component vectors"};
                return 0;
            }
            result.clearVector();
            for (size_t i = 0; i < 3; ++i) {
                const auto j = (i + 1) % 3, k = (i + 2) % 3;
                MathStructure term(a[j]), opposite(a[k]);
                term.multiply(b[k]);
                opposite.multiply(b[j]);
                term.subtract(opposite);
                result.addChild(term);
            }
            return 1;
        }
        if (operation == nearest) {
            auto step = evaluated(args[1], eo);
            if (!a.isNumber() && a.representsReal() && !a.containsUnknowns()) return 0;
            if (a.isNumber() && a.number().isReal() && !a.isInfinity() && step.isNumber() && !step.isApproximate()) {
                Number rounded(a.number());
                if (roundToStep(rounded, step.number())) {
                    rounded.setApproximate(a.isApproximate());
                    result.set(rounded);
                    return 1;
                }
            }
            shared()->error(true, "Round to nearest needs a finite real number and a positive step", nullptr);
            return 0;
        }
        if (operation == divisorSum || operation == divisorCount) {
            return divisorFunction(a, operation == divisorSum ? DivisorOperation::sum : DivisorOperation::count, result);
        }
        if (operation == integerDivision || operation == integerRoot) {
            const bool root = operation == integerRoot;
            const auto b = evaluated(args[1], eo);
            if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
            if (!exactInteger(a) || a.isApproximate() || !exactInteger(b) || b.isApproximate()) {
                runtimeFailure = {root ? "iroot needs whole numbers" : "idivrem needs whole numbers"};
                return 0;
            }
            if (oversizedExact(a, integerOperandBits) || oversizedExact(b, integerOperandBits)) {
                runtimeFailure = {root ? "iroot operands are limited to 4,096 bits" : "idivrem operands are limited to 4,096 bits",
                                  QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            const auto n = integer(a.number()), k = integer(b.number());
            if (!root) {
                if (mpz_sgn(k) == 0) {
                    runtimeFailure = {"Division by zero", QALC_STATUS_UNDEFINED};
                    return 0;
                }
                mpz_class quotient, remainder;
                mpz_tdiv_qr(quotient.get_mpz_t(), remainder.get_mpz_t(), n, k);
                result.clearVector();
                result.addChild(MathStructure(number(quotient)));
                result.addChild(MathStructure(number(remainder)));
                return 1;
            }
            if (mpz_sgn(k) <= 0) {
                runtimeFailure = {"Root index must be positive"};
                return 0;
            }
            const bool negative = mpz_sgn(n) < 0;
            if (negative && mpz_even_p(k)) {
                runtimeFailure = {"An even root needs a nonnegative whole number"};
                return 0;
            }
            if (mpz_cmpabs_ui(n, 1) <= 0 || mpz_cmp_ui(k, 1) == 0) {
                result = a;
                return 1;
            }
            if (mpz_cmp_ui(k, mpz_sizeinbase(n, 2)) >= 0) {
                result.set(negative ? -2 : 1);
                return 1;
            }
            mpz_class magnitude, floor;
            mpz_abs(magnitude.get_mpz_t(), n);
            const bool perfect = mpz_root(floor.get_mpz_t(), magnitude.get_mpz_t(), mpz_get_ui(k));
            if (negative) floor = -floor - (perfect ? 0 : 1);
            result.set(number(floor));
            return 1;
        }
        if (operation == squareRoot || operation == squareTest) {
            if (!exactInteger(a) || a.isApproximate() || (operation == squareRoot && a.number().isNegative())) {
                if (a.containsUnknowns()) return 0;
                runtimeFailure = {operation == squareRoot ? "isqrt needs a nonnegative whole number" : "issquare needs a whole number"};
                return 0;
            }
            if (oversizedExact(a, integerOperandBits)) {
                runtimeFailure = {"Integer square operations are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            const auto n = integer(a.number());
            if (operation == squareTest) result.set(mpz_sgn(n) >= 0 && mpz_perfect_square_p(n) ? 1 : 0);
            else {
                mpz_class root;
                mpz_sqrt(root.get_mpz_t(), n);
                result.set(number(root));
            }
            return 1;
        }
        if (operation == crt) {
            const bool paired = args.size() < 2 ||
                (args[1].isSymbolic() && args[1].symbol() == "SangiOmittedModuli");
            std::vector<std::pair<mpz_class, mpz_class>> pairs;
            auto append = [&](const MathStructure &r, const MathStructure &m) {
                if (!exactInteger(r) || r.isApproximate() || !exactInteger(m) || m.isApproximate() ||
                    !m.number().isPositive()) {
                    runtimeFailure = {"CRT needs whole residues and positive whole moduli"};
                    return false;
                }
                if (oversizedExact(r, integerOperandBits) || oversizedExact(m, integerOperandBits)) {
                    runtimeFailure = {"CRT operands are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                    return false;
                }
                pairs.emplace_back(integer(r.number()), integer(m.number()));
                return true;
            };
            if (!paired) {
                const auto moduli = evaluated(args[1], eo);
                if (!a.isVector() || a.isMatrix() || !moduli.isVector() || moduli.isMatrix() ||
                    a.size() != moduli.size()) {
                    runtimeFailure = {"Give two vectors with the same number of residues and moduli"};
                    return 0;
                }
                for (size_t i = 0; i < a.size(); ++i)
                    if (!append(a[i], moduli[i])) return 0;
            } else if (a.isMatrix() && a.columns() == 2) {
                // Keep established pair-row precedence for a 2×2 matrix.
                for (size_t i = 0; i < a.rows(); ++i)
                    if (!append(a[i][0], a[i][1])) return 0;
            } else if (a.isMatrix() && a.rows() == 2) {
                for (size_t i = 0; i < a.columns(); ++i)
                    if (!append(a[0][i], a[1][i])) return 0;
            } else if (a.isVector() && !a.isMatrix() && a.size() == 2) {
                if (!append(a[0], a[1])) return 0;
            }
            if (pairs.empty()) {
                runtimeFailure = {"Give congruence pairs or two vectors of residues and moduli"};
                return 0;
            }

            mpz_class residue = 0, modulus = 1;
            for (size_t i = 0; i < pairs.size(); ++i) {
                if (CALCULATOR->aborted()) return 0;
                const auto &[r, p] = pairs[i];
                const mpz_class diff = r - residue;
                mpz_class gcd, coefficient;
                mpz_gcdext(gcd.get_mpz_t(), coefficient.get_mpz_t(), nullptr, modulus.get_mpz_t(), p.get_mpz_t());
                if (diff % gcd != 0) {
                    std::string message = "No solution";
                    // Pairwise agreement modulo the gcd is necessary and
                    // sufficient. Report two authored congruences as proof.
                    for (size_t j = 0; j < i; ++j) {
                        const auto &[previous, q] = pairs[j];
                        mpz_gcd(gcd.get_mpz_t(), p.get_mpz_t(), q.get_mpz_t());
                        if ((r - previous) % gcd == 0) continue;
                        message += " · " + previous.get_str() + " mod " + q.get_str() +
                                   " conflicts with " + r.get_str() + " mod " + p.get_str();
                        break;
                    }
                    runtimeFailure = {std::move(message), QALC_STATUS_UNDEFINED, "proved-empty"};
                    return 0;
                }
                const mpz_class combined = modulus * (p / gcd);
                if (mpz_sizeinbase(combined.get_mpz_t(), 2) > integerOperandBits) {
                    runtimeFailure = {"Combined modulus exceeds 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
                residue += modulus * coefficient * (diff / gcd);
                modulus = combined;
                mpz_mod(residue.get_mpz_t(), residue.get_mpz_t(), modulus.get_mpz_t());
            }
            result.clearVector();
            result.addChild(MathStructure(number(residue)));
            result.addChild(MathStructure(number(modulus)));
            return 1;
        }
        if (operation == modularInverse && a.isVector()) {
            MathStructure checked(args);
            checked[0] = a;
            checked.childUpdated(1);
            return calculateMatrix(linear::Operation::modularInverse, result, checked, eo);
        }
        const auto b = evaluated(args[1], eo);
        if (operation == permutation) {
            if (exactInteger(a) && exactInteger(b) && a.number().isNonNegative() && b.number().isNonNegative()) {
                const mpz_class n(integer(a.number())), k(integer(b.number()));
                if (k > n) {
                    result.set(0);
                    return 1;
                }
                if (k > 250'000 || k > combinationWorkBits / mpz_sizeinbase(n.get_mpz_t(), 2)) {
                    runtimeFailure = {"Permutation count exceeds the size limit", QALC_STATUS_SIZE_LIMIT};
                    return 0;
                }
                mpz_class combinations, factorial;
                mpz_bin_ui(combinations.get_mpz_t(), n.get_mpz_t(), k.get_ui());
                mpz_fac_ui(factorial.get_mpz_t(), k.get_ui());
                result.set(number(combinations * factorial));
                return 1;
            }
            if (!a.isNumber() || !b.isNumber() || !a.number().isNonNegative() || !b.number().isNonNegative()) return 0;
            if (b.number().isGreaterThan(250'000)) {
                runtimeFailure = {"Permutation count exceeds the size limit", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            auto k = b;
            k.number().add(1);
            MathStructure binomial(shared()->getFunctionById(FUNCTION_ID_BINOMIAL), &a, &b, nullptr);
            binomial.multiply(MathStructure(shared()->getFunctionById(FUNCTION_ID_GAMMA), &k, nullptr));
            result = binomial;
            return 1;
        }
        if (!exactInteger(b)) return 0;
        const mpz_class right(integer(b.number()));
        if (operation == modularInverse) {
            if (right <= 0) {
                runtimeFailure = {"Modulus must be positive"};
                return 0;
            }
            if (oversizedExact(a, integerOperandBits) || oversizedExact(b, integerOperandBits)) {
                runtimeFailure = {"Modular operands are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            if (!exactInteger(a) || a.isApproximate() || b.isApproximate()) return 0;
            mpz_class inverse;
            if (!mpz_invert(inverse.get_mpz_t(), integer(a.number()), right.get_mpz_t()))
                return noModularInverse(mpz_class(integer(a.number())), right);
            result.set(number(inverse));
            return 1;
        }
        if (!exactInteger(a)) return 0;
        const mpz_class left(integer(a.number()));
        if (operation == egcd) {
            if (oversizedExact(a, integerOperandBits) || oversizedExact(b, integerOperandBits)) {
                runtimeFailure = {"egcd operands are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            mpz_class gcd, x, y;
            mpz_gcdext(gcd.get_mpz_t(), x.get_mpz_t(), y.get_mpz_t(), left.get_mpz_t(), right.get_mpz_t());
            result.clearVector();
            for (const auto &n : {gcd, x, y}) result.addChild(MathStructure(number(n)));
            return 1;
        }
        if (right <= 0 || right > 4096) return 0;
        const auto width = right.get_ui();
        if (left >= (mpz_class(1) << width) || left < -(mpz_class(1) << (width - 1)))
            return 0;
        mpz_class bits;
        mpz_fdiv_r_2exp(bits.get_mpz_t(), left.get_mpz_t(), width);
        const auto count = bits == 0 ? width : operation == clz ? width - mpz_sizeinbase(bits.get_mpz_t(), 2)
            : mpz_scan1(bits.get_mpz_t(), 0);
        result.set(Number(static_cast<long>(count)));
        return 1;
    }
};

static Number rationalNumber(const mpq_class &value) {
    Number result;
    result.setInternal(*reinterpret_cast<const mpq_t *>(value.get_mpq_t()));
    return result;
}

static MathStructure nativeMatrix(const linear::Matrix &matrix) {
    MathStructure result;
    result.clearVector();
    for (size_t row = 0; row < matrix.rows; ++row) {
        MathStructure cells;
        cells.clearVector();
        for (size_t column = 0; column < matrix.columns; ++column)
            cells.addChild(MathStructure(rationalNumber(matrix.entries[row * matrix.columns + column])));
        result.addChild(cells);
    }
    return result;
}

static bool isExactRational(const MathStructure &m) {
    return m.isNumber() && m.number().isRational() && !m.isApproximate();
}

static bool affineName(const std::string &name) {
    return !name.empty() && name.size() <= 128 && !std::isdigit(static_cast<unsigned char>(name.front())) &&
        std::all_of(name.begin(), name.end(), [](unsigned char c) { return c >= 128 || std::isalnum(c) || c == '_'; });
}

static MathStructure polynomialExpression(const std::string &name, const std::vector<mpq_class> &coefficients) {
    MathStructure expression;
    expression.setType(STRUCT_ADDITION);
    MathStructure variable(name, true);
    // These three names have native unknowns. Session values use separate aliases.
    if (name == "x" || name == "y" || name == "z")
        variable.set(shared()->getActiveVariable(name));
    for (size_t degree = coefficients.size(); degree-- > 0;) {
        const auto &coefficient = coefficients[degree];
        if (coefficient == 0) continue;
        if (!degree) {
            expression.addChild(MathStructure(rationalNumber(coefficient)));
            continue;
        }
        auto term = variable;
        if (degree > 1) term.raise(MathStructure(static_cast<int>(degree)));
        if (coefficient == -1) term.negate();
        else if (coefficient != 1) {
            MathStructure product(rationalNumber(coefficient));
            product.multiply(term);
            term = std::move(product);
        }
        expression.addChild(term);
    }
    if (!expression.size()) return MathStructure(0);
    if (expression.size() == 1) return expression[0];
    return expression;
}

static std::optional<linear::Matrix> exactMatrix(const MathStructure &m, size_t maxColumns) {
    if (!m.isMatrix() || !m.rows() || !m.columns() || m.rows() > 32 || m.columns() > maxColumns) return {};
    linear::Matrix matrix{m.rows(), m.columns(), {}};
    matrix.entries.reserve(matrix.rows * matrix.columns);
    for (size_t row = 0; row < matrix.rows; ++row)
        for (size_t column = 0; column < matrix.columns; ++column) {
            const auto &cell = m[row][column];
            if (!isExactRational(cell)) return {};
            matrix.entries.emplace_back(cell.number().internalRational());
        }
    return matrix;
}

static MathStructure affineValue(const AffineSystem &system) {
    MathStructure value;
    if (system.solution.directions.rows) value.setUndefined();
    else {
        value.clearVector();
        for (const auto &entry : system.solution.particular) value.addChild(MathStructure(rationalNumber(entry)));
    }
    return value;
}

static bool exactQuadraticSpectrum(const std::vector<mpq_class> &coefficients, MathStructure &result) {
    const auto &b = coefficients[1];
    const mpq_class discriminant = b * b - 4 * coefficients[0];
    const mpq_class magnitude = abs(discriminant);
    if (!mpz_perfect_square_p(mpq_numref(magnitude.get_mpq_t())) ||
        !mpz_perfect_square_p(mpq_denref(magnitude.get_mpq_t()))) return false;
    mpq_class root;
    mpz_sqrt(mpq_numref(root.get_mpq_t()), mpq_numref(magnitude.get_mpq_t()));
    mpz_sqrt(mpq_denref(root.get_mpq_t()), mpq_denref(magnitude.get_mpq_t()));
    result.clearVector();
    for (int sign : {1, -1}) {
        Number value;
        if (discriminant < 0) {
            value = rationalNumber(-b / 2);
            value.setImaginaryPart(rationalNumber(sign * root / 2));
        } else value = rationalNumber((-b + sign * root) / 2);
        result.addChild(MathStructure(value));
    }
    return true;
}

static bool verifiedSpectrum(const MathStructure &roots, const std::vector<mpq_class> &coefficients) {
    if (coefficients.empty() || !roots.isVector() || roots.size() + 1 != coefficients.size()) return false;
    // Multiply the linear factors back, including each repeated root.
    std::vector<Number> product{Number(1)};
    for (size_t i = 0; i < roots.size(); ++i) {
        if (!roots[i].isNumber() || roots[i].isApproximate() || roots[i].isInfinity()) return false;
        const auto &root = roots[i].number();
        std::vector<Number> next(product.size() + 1);
        for (size_t j = 0; j < product.size(); ++j) {
            auto term = product[j];
            if (!term.multiply(root) || !next[j].subtract(term) || !next[j + 1].add(product[j])) return false;
        }
        product = std::move(next);
    }
    for (size_t i = 0; i < product.size(); ++i)
        if (product[i].isApproximate() || !product[i].equals(rationalNumber(coefficients[i]))) return false;
    return true;
}

static int calculateSpectrum(MathStructure &result, const MathStructure &matrix,
                             const std::vector<mpq_class> &coefficients, const EvaluationOptions &eo, bool *estimate,
                             bool requireExact = false) {
    Calculator *c = shared();
    const auto size = matrix.rows();
    const MathStructure x(c->getActiveVariable("x"));
    MathStructure polynomial;
    if (!coefficients.empty()) {
        for (size_t i = 0; i < coefficients.size(); ++i) {
            if (coefficients[i] == 0) continue;
            MathStructure term(rationalNumber(size % 2 ? -coefficients[i] : coefficients[i]));
            if (i) {
                MathStructure power(x);
                if (i > 1) power.raise(MathStructure(Number(static_cast<long>(i))));
                term.multiply(power);
            }
            polynomial.add(term);
        }
        polynomial.eval(eo);
    } else {
        auto characteristic = matrix;
        for (size_t i = 0; i < size; ++i) characteristic[i][i].subtract(x);
        characteristic.determinant(polynomial, eo);
    }
    if (c->aborted()) return 0;
    c->beginTemporaryStopMessages();
    size_t zeros = 0;
    if (size >= 2 && size <= 4 && !coefficients.empty())
        while (zeros < size - 2 && coefficients[zeros] == 0) ++zeros;
    const bool quadratic = size == zeros + 2 && !coefficients.empty() &&
        exactQuadraticSpectrum({coefficients.begin() + zeros, coefficients.end()}, result);
    if (quadratic)
        for (size_t i = 0; i < zeros; ++i) result.addChild(MathStructure(0));
    if (!quadratic && !repeatedEigenvalues(c, polynomial, x, size, eo, result))
        result = solveEigenPolynomial(c, polynomial, x, eo);
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return 0;
    if (size <= 4 && verifiedSpectrum(result, coefficients)) return 1;
    if (requireExact) return 0;

    auto numeric = eo;
    numeric.approximation = APPROXIMATION_APPROXIMATE;
    bool complete = result.isVector() && result.size() == size;
    if (complete) {
        for (size_t i = 0; i < size; ++i) {
            if (!exactInteger(result[i])) result[i].eval(numeric);
            if (!result[i].isNumber() || result[i].isInfinity()) {
                complete = false;
                break;
            }
        }
    }
    if (!complete && !numericEigenvalues(polynomial, x, size, eo, result)) {
        if (!c->aborted())
            runtimeFailure = {"Couldn't determine the eigenvalues of this matrix", QALC_STATUS_UNSUPPORTED};
        return 0;
    }
    for (size_t i = 0; i < result.size(); ++i) {
        if (exactInteger(result[i])) continue;
        result[i].number().setApproximate();
        result.childUpdated(i + 1);
    }
    result.setApproximate();
    usedSpectrumEstimate = true;
    if (estimate) *estimate = true;
    return 1;
}

static MathStructure symbolicSpectrum(const linear::Spectrum &spectrum) {
    MathStructure result;
    result.clearVector();
    for (const auto &factor : spectrum.symbolic) {
        const auto &coefficients = factor.coefficients;
        MathStructure roots;
        roots.clearVector();
        if (coefficients.size() == 2) {
            roots.addChild(MathStructure(rationalNumber(-coefficients[0])));
        } else if (!exactQuadraticSpectrum(coefficients, roots)) {
            const auto &b = coefficients[1];
            const mpq_class discriminant = b * b - 4 * coefficients[0];
            const bool useVieta = discriminant > 0 && abs(coefficients[0]) * (mpz_class(1) << 32) < b * b;
            const int largeSign = b > 0 ? -1 : 1;
            auto quadraticRoot = [&](int sign) {
                MathStructure radical(rationalNumber(abs(discriminant)));
                radical.raise(MathStructure(Number(1, 2)));
                if (discriminant < 0) {
                    Number imaginary;
                    imaginary.setImaginaryPart(Number(1));
                    radical.multiply(MathStructure(imaginary));
                }
                if (sign < 0) radical.negate();
                MathStructure numerator(rationalNumber(-b));
                if (b == 0) numerator = radical;
                else numerator.add(radical);
                numerator.divide(MathStructure(2));
                return numerator;
            };
            for (int sign : {1, -1}) {
                if (useVieta && sign != largeSign) {
                    // Evaluate the small root as the product of both roots
                    // divided by the large one, avoiding cancellation.
                    MathStructure small(rationalNumber(coefficients[0]));
                    small.divide(quadraticRoot(largeSign));
                    roots.addChild(small);
                } else roots.addChild(quadraticRoot(sign));
            }
        }
        for (size_t i = 0; i < roots.size(); ++i)
            for (size_t copy = 0; copy < factor.multiplicity; ++copy) result.addChild(roots[i]);
    }
    return result;
}

// Number copies use the calculator's working precision. Hold enough bits
// while constructing/decoding the immutable boxes, then restore display precision.
class SpectrumPrecision {
    Calculator *calculator;
    int previous;
public:
    SpectrumPrecision() : calculator(shared()), previous(calculator->getPrecision()) {
        calculator->setPrecision(std::max(previous, 300));
    }
    ~SpectrumPrecision() { calculator->setPrecision(previous); }
};

static bool spectrumInterval(Number &number, const linear::Spectrum::Interval &interval) {
    if (interval.lower == 0 && interval.upper == 0) return true;
    const auto precision = std::max(mpz_sizeinbase(interval.lower.get_mpz_t(), 2),
                                    mpz_sizeinbase(interval.upper.get_mpz_t(), 2));
    if (precision > 1024 || interval.exponent < -4096 || interval.exponent > 4096) return false;
    if (interval.lower == interval.upper) {
        const mpz_class shift = mpz_class(1) << std::abs(interval.exponent);
        mpq_class point = interval.exponent >= 0 ? mpq_class(interval.lower * shift)
                                                 : mpq_class(interval.lower, shift);
        point.canonicalize();
        number = rationalNumber(point);
        return true;
    }
    mpfr_t lower, upper;
    mpfr_inits2(std::max<size_t>(precision, 2), lower, upper, (mpfr_ptr) nullptr);
    mpfr_set_z_2exp(lower, interval.lower.get_mpz_t(), interval.exponent, MPFR_RNDD);
    mpfr_set_z_2exp(upper, interval.upper.get_mpz_t(), interval.exponent, MPFR_RNDU);
    Number a, b;
    a.setInternal(lower);
    b.setInternal(upper);
    const bool success = number.setInterval(a, b) && number.isFloatingPoint();
    if (success) {
        // libqalculate initializes new floats at display precision. Keep
        // FLINT's exact endpoints so conversion cannot merge close boxes.
        mpfr_set_prec(number.internalLowerFloat(), mpfr_get_prec(lower));
        mpfr_set_prec(number.internalUpperFloat(), mpfr_get_prec(upper));
        mpfr_set(number.internalLowerFloat(), lower, MPFR_RNDD);
        mpfr_set(number.internalUpperFloat(), upper, MPFR_RNDU);
    }
    mpfr_clears(lower, upper, (mpfr_ptr) nullptr);
    return success;
}

static bool enclosedSpectrum(const linear::Spectrum &spectrum, MathStructure &result) {
    result.clearVector();
    for (const auto &root : spectrum.enclosed) {
        Number real, imaginary;
        if (root.rational) real = rationalNumber(*root.rational);
        else {
            if (!spectrumInterval(real, root.real) || !spectrumInterval(imaginary, root.imaginary)) return false;
            if (!imaginary.isZero()) real.setImaginaryPart(imaginary);
        }
        for (size_t i = 0; i < root.multiplicity; ++i) result.addChild(MathStructure(real));
    }
    result.setApproximate();
    return true;
}

static int calculateMatrix(linear::Operation operation, MathStructure &result, const MathStructure &arguments,
                           const EvaluationOptions &eo, CalculatorSession *session,
                           size_t *basisDimension, std::string *note, bool *estimate,
                           std::shared_ptr<const CharacteristicPolynomial> *characteristic, bool *certifiedSpectrum,
                           std::shared_ptr<const MathStructure> *spectrumEnclosures) {
    using Op = linear::Operation;
    const bool eig = operation == Op::characteristic;
    const bool modular = operation == Op::modularInverse;
    const bool inverse = operation == Op::inverse;
    const bool determinant = operation == Op::determinant;
    const bool charpoly = operation == Op::characteristicPolynomial;
    const bool trace = operation == Op::trace;
    const bool adjoint = operation == Op::conjugateTranspose;
    std::string variable = "λ";
    if (charpoly && arguments.size() == 2) {
        if (!arguments[1].isSymbolic() || !affineName(arguments[1].symbol())) {
            runtimeFailure = {"Characteristic polynomial needs a variable name"};
            return 0;
        }
        variable = arguments[1].symbol();
    }
    auto a = evaluated(arguments[0], eo);
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
    if (eig && (a.isNumber() || (vectorOperand(a) && a.size() == 1 && a[0].isNumber()))) {
        // Keep the original single-value spelling, eig([a]).
        result = a.isVector() ? MathStructure(a[0]) : a;
        const bool approximate = result.isApproximate() || (session && session->owner().approximateInput);
        usedSpectrumEstimate |= approximate;
        if (estimate) *estimate = approximate;
        return !result.isInfinity();
    }
    if (inverse && a.representsScalar()) {
        result = a;
        result.inverse();
        return 1;
    }
    // The calculator also accepts a flat row literal for matrix commands.
    if (vectorOperand(a)) a = matrixRow(a);
    if (!a.isMatrix() || !a.rows() || !a.columns()) {
        runtimeFailure = {"Expected a rectangular matrix"};
        return 0;
    }
    if (a.rows() > 32 || a.columns() > 32) {
        runtimeFailure = {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    const auto rows = a.rows(), columns = a.columns();
    if ((eig || modular || inverse || determinant || charpoly || trace) && rows != columns) {
        runtimeFailure = {"Expected a square matrix"};
        return 0;
    }
    mpz_class modulus;
    if (modular) {
        const auto b = evaluated(arguments[1], eo);
        if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return 0;
        if (!exactInteger(b) || b.isApproximate() || !b.number().isPositive()) {
            runtimeFailure = {"Modulus must be a positive whole number"};
            return 0;
        }
        if (oversizedExact(b, integerOperandBits)) {
            runtimeFailure = {"Modular operands are limited to 4,096 bits", QALC_STATUS_SIZE_LIMIT};
            return 0;
        }
        modulus = mpz_class(integer(b.number()));
    }
    linear::Matrix input{rows, columns, {}};
    input.entries.reserve(rows * columns);
    bool rational = true, upper = true, lower = true, numeric = true, approximate = false;
    for (size_t row = 0; row < rows; ++row) {
        for (size_t column = 0; column < columns; ++column) {
            const auto &entry = a[row][column];
            if (oversizedExact(entry, 512) ||
                (entry.isNumber() && entry.number().isComplex() &&
                 (oversizedExact(MathStructure(entry.number().realPart()), 512) ||
                  oversizedExact(MathStructure(entry.number().imaginaryPart()), 512)))) {
                runtimeFailure = {matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
                return 0;
            }
            if (entry.isVector() || entry.isUndefined() || entry.isInfinity() ||
                ((charpoly || trace || adjoint) && (entry.containsType(STRUCT_UNDEFINED) || entry.containsInfinity() ||
                    entry.containsType(STRUCT_DATETIME)))) {
                runtimeFailure = {"Matrix entries must be finite scalars"};
                return 0;
            }
            if ((trace || adjoint) && incompatibleUnitSum(entry, eo)) {
                runtimeFailure = {"Can't add quantities with different units"};
                return 0;
            }
            if (trace || adjoint) continue;
            const bool exact = isExactRational(entry);
            numeric &= entry.representsNumber() && !entry.containsUnknowns();
            approximate |= entry.isApproximate();
            rational &= exact;
            if (exact) input.entries.emplace_back(entry.number().internalRational());
            if (modular && (!exact || !entry.isInteger())) {
                runtimeFailure = {"Matrix inverse modulo m needs whole-number entries"};
                return 0;
            }
            if (!entry.isZero()) {
                if (column < row) upper = false;
                if (row < column) lower = false;
            }
        }
    }
    if (trace) {
        result.setType(STRUCT_ADDITION);
        for (size_t i = 0; i < rows; ++i) result.addChild(a[i][i]);
        result.eval(eo);
        return !result.isUndefined();
    }
    if (adjoint) {
        result.clearVector();
        auto *conjugate = shared()->getActiveFunction("conj");
        for (size_t column = 0; column < columns; ++column) {
            MathStructure row;
            row.clearVector();
            for (size_t i = 0; i < rows; ++i) {
                auto entry = a[i][column];
                if (entry.isNumber() && entry.number().hasImaginaryPart()) {
                    auto number = entry.number();
                    auto imaginary = number.imaginaryPart();
                    imaginary.negate();
                    number.setImaginaryPart(imaginary);
                    entry.set(number);
                } else if (!entry.representsReal()) {
                    entry.set(conjugate, &a[i][column], nullptr);
                    entry.eval(eo);
                    if (CALCULATOR->aborted()) return 0;
                    if (!entry.representsNumber() || entry.containsUnknowns() || entry.containsInfinity()) {
                        runtimeFailure = {"Conjugate transpose needs finite real or complex entries", QALC_STATUS_UNSUPPORTED};
                        return 0;
                    }
                }
                row.addChild(entry);
            }
            result.addChild(row);
        }
        return 1;
    }
    if (eig && (upper || lower) && (numeric || !approximate && !hasUnit(a) && a.containsUnknowns())) {
        result.clearVector();
        for (size_t i = 0; i < rows; ++i) result.addChild(a[i][i]);
        approximate |= session && session->owner().approximateInput;
        usedSpectrumEstimate |= approximate;
        if (estimate) *estimate = approximate;
        return 1;
    }
    if (eig && certifiedSpectrum && rational && !usedSpectrumEstimate && !session->owner().approximateInput &&
        rows <= linear::spectrumDegreeLimit &&
        linear::characteristicBits(input, linear::spectrumBitLimit) <= linear::spectrumBitLimit) {
        const auto stopped = std::make_shared<std::atomic<bool>>(false);
        const auto deadline = session->owner().deadline;
        const auto job = FlintJob<linear::Spectrum>::start([input, stopped, deadline] {
            return linear::spectrum(input, [&] { return *stopped || Clock::now() >= deadline; });
        }, session);
        if (!job) {
            if (session->running()) runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
            return 0;
        }
        const auto calculated = job->wait(*session, deadline);
        *stopped = true;
        if (!calculated || !session->running()) return 0;
        if (!calculated->symbolic.empty()) {
            result = symbolicSpectrum(*calculated);
            for (size_t i = 0; i < result.size(); ++i) *certifiedSpectrum |= !result[i].isNumber();
            return 1;
        }
        if (rows <= 4 && calculateSpectrum(result, a, calculated->coefficients, eo, nullptr, true)) return 1;
        if (CALCULATOR->aborted()) return 0;
        if (!calculated->enclosed.empty()) {
            SpectrumPrecision precision;
            if (enclosedSpectrum(*calculated, result)) {
                *spectrumEnclosures = std::make_shared<MathStructure>(result);
                *certifiedSpectrum = true;
                return 1;
            }
        }
        if (rows <= 10 && linear::liftedBits(input) <= linear::spectrumBitLimit)
            return calculateSpectrum(result, a, calculated->coefficients, eo, estimate);
        runtimeFailure = {"Couldn't certify all eigenvalues within the calculation limit", QALC_STATUS_UNSUPPORTED, "partial"};
        return 0;
    }
    if (eig && (rows > 10 || !numeric)) {
        if (certifiedSpectrum && rational)
            runtimeFailure = {"Couldn't certify all eigenvalues within the calculation limit", QALC_STATUS_UNSUPPORTED, "partial"};
        else
            runtimeFailure = {"Eigenvalues need a numeric matrix up to 10×10 or a triangular matrix", QALC_STATUS_UNSUPPORTED};
        return 0;
    }
    if (!rational) {
        if (determinant && (rows <= 3 || numeric && rows <= 10)) {
            a.determinant(result, eo);
            return !result.isUndefined();
        }
        if (eig && numeric) {
            auto options = eo;
            options.approximation = APPROXIMATION_TRY_EXACT;
            a.eval(options);
            if (CALCULATOR->aborted()) return 0;
            return calculateSpectrum(result, a, {}, options, estimate);
        }
        if (inverse && rows <= 3) {
            MathStructure determinant;
            a.determinant(determinant, eo);
            if (determinant.isZero()) {
                runtimeFailure = {"Matrix has no inverse", QALC_STATUS_UNDEFINED};
                return 0;
            }
            if (determinant.isUndefined() || CALCULATOR->aborted()) return 0;
            result.clearVector();
            for (size_t row = 0; row < rows; ++row) {
                MathStructure entries;
                entries.clearVector();
                for (size_t column = 0; column < columns; ++column) {
                    MathStructure cofactor(1);
                    if (rows > 1) {
                        MathStructure minor;
                        minor.clearVector();
                        for (size_t r = 0; r < rows; ++r) if (r != column) {
                            MathStructure cells;
                            cells.clearVector();
                            for (size_t c = 0; c < columns; ++c) if (c != row) cells.addChild(a[r][c]);
                            minor.addChild(cells);
                        }
                        minor.determinant(cofactor, eo);
                    }
                    if ((row + column) % 2 && !cofactor.isZero()) cofactor.negate();
                    if (!cofactor.isZero() && !determinant.isOne()) cofactor.divide(determinant);
                    entries.addChild(cofactor);
                }
                result.addChild(entries);
            }
            return !CALCULATOR->aborted();
        }
        runtimeFailure = {determinant ? "Symbolic determinants are limited to 3×3"
            : charpoly ? "Characteristic polynomial needs exact rational entries"
            : "This matrix operation needs exact rational entries", QALC_STATUS_UNSUPPORTED};
        return 0;
    }
    constexpr size_t workLimit = 32'800;
    const auto workBits = charpoly ? linear::characteristicBits(input, workLimit) : linear::liftedBits(input);
    if (workBits > workLimit || eig && workBits > 4096) {
        runtimeFailure = {"Matrix coefficients grow beyond the calculation limit", QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    auto compute = [operation, input = std::move(input), modulus, noteNeeded = inverse && note] {
        auto calculated = linear::compute(operation, input, modulus);
        if (noteNeeded && calculated.status == linear::Result::Status::ok)
            calculated.scalar = linear::compute(Op::determinant, input, {}).scalar;
        return calculated;
    };
    std::optional<linear::Result> calculated;
    if (rows * columns <= 16 && workBits <= 256 && mpz_sizeinbase(modulus.get_mpz_t(), 2) <= 64) {
        calculated = compute();
    } else {
        if (blockedInterpolationCallback(session)) return 0;
        const auto job = FlintJob<linear::Result>::start(std::move(compute), session);
        if (!job) {
            if (!session || session->running())
                runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
            return 0;
        }
        calculated = session ? job->wait(*session, session->owner().deadline)
            : job->waitInCallback(shared(), Clock::now() + 30s);
        if (!calculated) return 0;
    }
    if (CALCULATOR->aborted()) return 0;
    switch (calculated->status) {
        case linear::Result::Status::ok: break;
        case linear::Result::Status::singular:
            runtimeFailure = {"Matrix is singular", QALC_STATUS_UNDEFINED};
            return 0;
        case linear::Result::Status::noInverse:
            runtimeFailure = {"Matrix has no inverse mod " + modulus.get_str(), QALC_STATUS_UNDEFINED};
            return 0;
        case linear::Result::Status::verificationFailed:
            runtimeFailure = {"Couldn't verify the inverse", QALC_STATUS_UNSUPPORTED};
            return 0;
        case linear::Result::Status::tooLarge:
            runtimeFailure = {"Answer is too large to display", QALC_STATUS_SIZE_LIMIT};
            return 0;
        case linear::Result::Status::stopped: return 0;
    }
    if (eig) {
        const bool success = calculateSpectrum(result, a, calculated->coefficients, eo, estimate);
        if (success && session && session->owner().approximateInput) {
            usedSpectrumEstimate = true;
            if (estimate) *estimate = true;
        }
        return success;
    }
    if (charpoly) {
        CharacteristicPolynomial polynomial{std::move(variable), std::move(calculated->coefficients)};
        result = polynomialExpression(polynomial.variable, polynomial.coefficients);
        if (characteristic) *characteristic = std::make_shared<CharacteristicPolynomial>(std::move(polynomial));
        return 1;
    }
    if (operation == Op::rank || determinant) result.set(rationalNumber(calculated->scalar));
    else result = nativeMatrix(calculated->matrix);
    if (basisDimension && operation == Op::nullspace) *basisDimension = columns;
    if (note && inverse) {
        PrintOptions options;
        options.use_unicode_signs = true;
        options.number_fraction_format = FRACTION_FRACTIONAL;
        *note = "determinant " + rationalNumber(calculated->scalar).print(options);
    }
    return 1;
}

static bool mayProduceMatrix(const MathStructure &m, const MathStructure *replacementTarget = nullptr) {
    if (replacementTarget && m == *replacementTarget) return true;
    const auto matrixChild = [&](size_t i) { return i < m.size() && mayProduceMatrix(m[i], replacementTarget); };
    if (m.isVariable() && m.variable()->isKnown())
        return static_cast<KnownVariable *>(m.variable())->get().isMatrix();
    if (m.isFunction()) {
        switch (m.function()->id()) {
            case FUNCTION_ID_IDENTITY: case FUNCTION_ID_MATRIX: case FUNCTION_ID_TRANSPOSE:
            case FUNCTION_ID_RREF: case FUNCTION_ID_RESHAPE: case FUNCTION_ID_VERTCAT: case FUNCTION_ID_HORZCAT:
            case FUNCTION_ID_ADJOINT: case FUNCTION_ID_COFACTOR: case FUNCTION_ID_KRONECKER_PRODUCT:
                return true;
            case FUNCTION_ID_INVERSE: return m.size() == 1 && (m[0].isVector() || matrixChild(0));
            case FUNCTION_ID_MOD: return m.size() == 2 && matrixChild(0);
            case FUNCTION_ID_IF:
                if (m.size() >= 3 && m[0].isNumber()) {
                    const auto flag = m[0].number().getBoolean();
                    if (flag == 0 || flag == 1) return matrixChild(flag ? 1 : 2);
                }
                return matrixChild(1) || matrixChild(2);
            case FUNCTION_ID_REPLACE:
                return matrixChild(0) || (m.size() >= 3 && !m[1].isVector() &&
                    matrixChild(2) && mayProduceMatrix(m[0], &m[1]));
            default: break;
        }
        const auto op = matrixOperation(m.function());
        using Op = linear::Operation;
        if (op == Op::modularInverse) return m.size() == 2 && (m[0].isVector() || matrixChild(0));
        return op == Op::rref || op == Op::conjugateTranspose || op == Op::nullspace ||
            m.function()->referenceName() == "sangiMatrixPowerMod";
    }
    if (m.isVector()) {
        for (size_t i = 0; i < m.size(); ++i)
            if (m[i].isVector()) return true;
        return false;
    }
    if (m.isPower() || m.isNegate() || m.isInverse() || m.isDivision())
        return matrixChild(0);
    if (m.isMultiplication() || m.isAddition()) {
        for (size_t i = 0; i < m.size(); ++i)
            if (matrixChild(i)) return true;
    }
    return false;
}

static bool prepareModularMatrixPowers(MathStructure &m, MathFunction *operation,
                                       const MathStructure *replacementTarget = nullptr) {
    const bool replacesByMatrix = isCall(m, FUNCTION_ID_REPLACE) && m.size() >= 3 &&
        !m[1].isVector() && mayProduceMatrix(m[2], replacementTarget);
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (prepareModularMatrixPowers(m[i], operation, i == 0 && replacesByMatrix ? &m[1] : replacementTarget)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    }
    if (!isCall(m, FUNCTION_ID_MOD) || m.size() != 2 || !m[0].isPower() ||
        m[0].size() != 2 || !mayProduceMatrix(m[0][0], replacementTarget)) return changed;
    // Keep the base and exponent separate even inside a lazy calculator
    // callback, where evaluation cannot reach the FLINT worker prepass.
    const auto base = m[0][0], exponent = m[0][1], modulus = m[1];
    m.set(operation, &base, &exponent, &modulus, nullptr);
    return true;
}

static bool calculateModularMatrixPower(MathStructure &result, const MathStructure &operand,
                                        const MathStructure &exponent, const MathStructure &modulus,
                                        const EvaluationOptions &eo, CalculatorSession *session) {
    const auto base = evaluated(operand, eo);
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (!base.isMatrix()) {
        if (!base.representsScalar() || operand.isVector()) {
            runtimeFailure = {"Expected a rectangular matrix"};
            return false;
        }
        // Keep the scalar operands as authored so libqalculate chooses the same mod path.
        auto power = operand;
        power.raise(exponent);
        if (indeterminate(power, eo, false)) {
            runtimeFailure = {"Undefined", QALC_STATUS_UNDEFINED};
            return false;
        }
        result.set(shared()->getFunctionById(FUNCTION_ID_MOD), &power, &modulus, nullptr);
        result.eval(eo);
        return !CALCULATOR->aborted() && runtimeFailure.message.empty();
    }
    const auto size = base.rows();
    if (!size || size != base.columns()) {
        runtimeFailure = {"Expected a square matrix"};
        return false;
    }
    if (size > 32) {
        runtimeFailure = {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    const auto n = evaluated(exponent, eo), m = evaluated(modulus, eo);
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (!exactInteger(n) || n.isApproximate()) {
        runtimeFailure = {"Matrix power needs a whole-number exponent"};
        return false;
    }
    if (!exactInteger(m) || m.isApproximate() || m.number().isLessThan(2)) {
        runtimeFailure = {"Matrix power needs a whole-number modulus of at least 2"};
        return false;
    }
    if (oversizedExact(n, 64)) {
        runtimeFailure = {"Matrix power exponents are limited to 64 bits", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    if (oversizedExact(m, 512)) {
        runtimeFailure = {"Matrix power moduli are limited to 512 bits", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    linear::Matrix input{size, size, {}};
    input.entries.reserve(size * size);
    size_t entryBits = 0;
    for (size_t row = 0; row < size; ++row) {
        for (size_t column = 0; column < size; ++column) {
            const auto &entry = base[row][column];
            if (!exactInteger(entry) || entry.isApproximate()) {
                runtimeFailure = {"Modular matrix power needs whole-number entries"};
                return false;
            }
            if (oversizedExact(entry, 512)) {
                runtimeFailure = {matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
                return false;
            }
            const auto &value = entry.number().internalRational();
            entryBits = std::max(entryBits, mpz_sizeinbase(mpq_numref(value), 2));
            input.entries.emplace_back(value);
        }
    }
    const mpz_class power(integer(n.number())), mod(integer(m.number()));
    const auto barrier = session ? session->owner().hold : nullptr;
    std::optional<linear::Result> calculated;
    if (size <= 4 && entryBits <= 64 && mpz_sizeinbase(mod.get_mpz_t(), 2) <= 64 &&
        mpz_sizeinbase(power.get_mpz_t(), 2) <= 16) {
        calculated = linear::powerMod(input, power, mod, [] { return CALCULATOR->aborted(); },
                                     barrier ? &barrier->matrixPowerMultiplications : nullptr);
    } else {
        if (!session) {
            runtimeFailure = {"Calculate the large modular matrix power separately", QALC_STATUS_UNSUPPORTED};
            return false;
        }
        const auto stopped = std::make_shared<std::atomic<bool>>(false);
        auto calculate = [input = std::move(input), power, mod, stopped, barrier] {
            return linear::powerMod(input, power, mod, [stopped] { return stopped->load(); },
                                    barrier ? &barrier->matrixPowerMultiplications : nullptr);
        };
        const auto job = FlintJob<linear::Result>::start(std::move(calculate), session);
        if (!job) {
            if (session->running()) runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
            return false;
        }
        calculated = job->wait(*session, session->owner().deadline);
        *stopped = true;
    }
    if (!calculated || CALCULATOR->aborted()) return false;
    using Status = linear::Result::Status;
    switch (calculated->status) {
        case Status::ok:
            result = nativeMatrix(calculated->matrix);
            return true;
        case Status::noInverse:
            runtimeFailure = {"Matrix has no inverse mod " + mod.get_str(), QALC_STATUS_UNDEFINED};
            return false;
        case Status::tooLarge:
            runtimeFailure = {"Answer is too large to display", QALC_STATUS_SIZE_LIMIT};
            return false;
        case Status::stopped: return false;
        default:
            runtimeFailure = {"Couldn't verify the inverse", QALC_STATUS_UNSUPPORTED};
            return false;
    }
}

static void registerMathFunctions(Calculator *c) {
    MathCommand::install(c);
    StatisticsAggregate::install(c);
    PairedFunction::install(c);
    c->addFunction(new QuantileFunction());
    c->addFunction(new NormalProbability(false));
    c->addFunction(new NormalProbability(true));
    Distribution::install(c);
}

static std::string symbolName(const MathStructure &m);
static const MathStructure *findAlgebraSymbol(const MathStructure &m, const std::string &name);

// Resolve matrix work before entering libqalculate's calculation frames when
// the parent eagerly consumes its arguments. Leave lazy/binding calls alone.
static bool resolveMatrixCalls(MathStructure &m, CalculatorSession &session, const EvaluationOptions &eo,
                               MatrixForm *form = nullptr) {
    if (!session.running() || !runtimeFailure.message.empty()) return false;
    auto *powerMod = m.isFunction() ? shared()->getActiveFunction("sangiMatrixPowerMod") : nullptr;
    if (powerMod && m.size() == 3 && m.function() == powerMod) {
        // Resolve the operands without ever evaluating the ordinary power.
        for (size_t i = 0; i < m.size(); ++i)
            if (resolveMatrixCalls(m[i], session, eo)) m.childUpdated(i + 1);
        if (!session.running() || !runtimeFailure.message.empty()) return false;
        MathStructure value;
        if (!calculateModularMatrixPower(value, m[0], m[1], m[2], eo, &session)) return false;
        m = std::move(value);
        if (form && m.isMatrix()) *form = MatrixForm::residues;
        return true;
    }
    if (m.isFunction()) {
        const auto id = m.function()->id();
        if (id == FUNCTION_ID_IF && (m.size() == 3 || (m.size() == 4 && (m[3].isZero() || m[3].isOne()))) &&
            simpleConstant(m[0]) && m.containsFunction(powerMod)) {
            const auto condition = evaluated(m[0], eo);
            if (!condition.isNumber()) return false;
            const auto flag = condition.number().getBoolean();
            if (flag != 0 && flag != 1) return false;
            auto branch = m[flag ? 1 : 2];
            if (!resolveMatrixCalls(branch, session, eo, form)) return false;
            m = std::move(branch);
            return true;
        }
        // Differentiate or substitute into the polynomial produced by the call.
        // Leave declarations, replacement values and derivative orders alone.
        if ((id == FUNCTION_ID_REPLACE || id == FUNCTION_ID_DIFFERENTIATE || id == FUNCTION_ID_SOLVE) && m.size() >= 2 &&
            m[0].containsFunction(shared()->getActiveFunction("charpoly"))) {
            if (!resolveMatrixCalls(m[0], session, eo)) return false;
            m.childUpdated(1);
            const auto name = symbolName(m[1]);
            if (!name.empty())
                if (const auto *symbol = findAlgebraSymbol(m[0], name)) {
                    m[1].set(*symbol);
                    m.childUpdated(2);
                }
            return true;
        }
        if (!matrixOperation(m.function()) && id != FUNCTION_ID_VECTOR && id != FUNCTION_ID_TRANSPOSE &&
            id != FUNCTION_ID_MATRIX && id != FUNCTION_ID_IDENTITY && id != FUNCTION_ID_MOD &&
            id != FUNCTION_ID_REM && id != FUNCTION_ID_ABS && id != FUNCTION_ID_ELEMENT &&
            id != FUNCTION_ID_DOT_PRODUCT && id != FUNCTION_ID_NORM && id != FUNCTION_ID_MAGNITUDE &&
            !((id == FUNCTION_ID_SQRT || id == FUNCTION_ID_TOTAL) && m.containsFunction(powerMod))) return false;
    } else if (!m.isVector() && !m.isAddition() && !m.isMultiplication() && !m.isPower() &&
               !m.isDivision() && !m.isInverse() && !m.isNegate() && !m.isComparison()) return false;
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (resolveMatrixCalls(m[i], session, eo)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    }
    if (m.isPower() && m.size() == 2) {
        const auto &operand = m[0];
        const auto &base = operand.isVariable() && operand.variable()->isKnown()
            ? static_cast<KnownVariable *>(operand.variable())->get() : operand;
        if (!base.isMatrix()) return changed;
        const auto exponent = evaluated(m[1], eo);
        if (!exactInteger(exponent) || exponent.isApproximate()) return changed;
        if (exponent.isMinusOne()) {
            MathStructure value;
            MathStructure arguments = matrixRow(base);
            if (!calculateMatrix(linear::Operation::inverse, value, arguments, eo, &session)) return changed;
            m = std::move(value);
            return true;
        }
        if (base.rows() == 1 && base.columns() == 1) {
            auto entry = base[0][0];
            entry.raise(exponent);
            entry.eval(eo);
            m = matrixRow(matrixRow(entry));
            return true;
        }
        return changed;
    }
    if (!m.isFunction() || !m.size() || !session.running() || !runtimeFailure.message.empty()) return changed;
    // libqalculate drops singleton wrappers after a callback returns. Construct
    // regular matrix values here so a row or 1×1 matrix can reach the next call.
    const auto id = m.function()->id();
    if (id == FUNCTION_ID_TRANSPOSE && m.size() == 1) {
        MathStructure value;
        if (!m.function()->calculate(value, m, eo)) return changed;
        m = std::move(value);
        return true;
    }
    if (id == FUNCTION_ID_MATRIX && m.size() == 3) {
        const auto rows = evaluated(m[0], eo);
        if (!rows.isOne()) return changed;
        const auto columns = evaluated(m[1], eo);
        const auto cells = evaluated(m[2], eo);
        if (!exactInteger(columns) || !columns.number().isPositive() || !cells.isVector()) return changed;
        MathStructure arguments(m), value;
        arguments[0] = rows;
        arguments[1] = columns;
        arguments[2] = cells;
        for (size_t i = 1; i <= 3; ++i) arguments.childUpdated(i);
        if (!m.function()->calculate(value, arguments, eo)) return changed;
        m = std::move(value);
        return true;
    }
    if (id == FUNCTION_ID_IDENTITY && m.size() == 1) {
        const auto input = evaluated(m[0], eo);
        if (input.isOne() || (input.isMatrix() && input.rows() == 1 && input.columns() == 1)) {
            MathStructure row;
            row.clearVector();
            row.addChild(MathStructure(1));
            m = matrixRow(row);
            return true;
        }
        return changed;
    }
    const auto op = matrixOperation(m.function());
    if (!op || !matrixArity(*op, m.size())) return changed;
    if (*op == linear::Operation::modularInverse && !m[0].isVector()) return changed;
    MathStructure value;
    if (!calculateMatrix(*op, value, m, eo, &session)) return changed;
    m = std::move(value);
    return true;
}

static bool resolvePrimeCalls(MathStructure &m, CalculatorSession &session, const EvaluationOptions &eo,
                              bool top = true, bool allowSearch = true) {
    if (!session.running() || !runtimeFailure.message.empty()) return false;
    if (m.isFunction()) {
        switch (m.function()->id()) {
            case FUNCTION_ID_IF: case FUNCTION_ID_FOR: case FUNCTION_ID_FOREACH: case FUNCTION_ID_SUM:
            case FUNCTION_ID_PRODUCT: case FUNCTION_ID_GENERATE_VECTOR: return false;
            // Replacement operates on the original tree, including literal bounds.
            case FUNCTION_ID_REPLACE: allowSearch = false; break;
            default: break;
        }
    }
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (resolvePrimeCalls(m[i], session, eo, false, allowSearch)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    }
    if (!m.isFunction() || m.size() != 1 || !runtimeFailure.message.empty() || !session.running()) return changed;
    const auto id = m.function()->id();
    if (id == FUNCTION_ID_NEXT_PRIME || id == FUNCTION_ID_PREV_PRIME || id == FUNCTION_ID_NTH_PRIME) {
        if (!allowSearch || (!top && !simpleConstant(m[0]))) return changed;
        auto *fib = shared()->getActiveFunction("fibonacci");
        if (top && m[0].containsFunction(fib)) {
            bool oversized = false;
            if (exactFibonacci(m[0], fib, eo, oversized)) {
                m.childUpdated(1);
                changed = true;
            }
            if (oversized) {
                runtimeFailure = {"Fibonacci index too large for exact evaluation", QALC_STATUS_SIZE_LIMIT};
                return changed;
            }
        }
        const auto operand = evaluated(m[0], eo);
        if (!operand.isNumber() || !runtimeFailure.message.empty() || !session.running()) return changed;
        MathStructure result;
        const bool found = id == FUNCTION_ID_NTH_PRIME
            ? indexedPrime(result, operand.number(), &session)
            : adjacentPrime(result, operand.number(), id == FUNCTION_ID_NEXT_PRIME, &session);
        if (!found) return changed;
        m = std::move(result);
        return true;
    }
    if (top || id != FUNCTION_ID_IS_PRIME || !simpleConstant(m[0])) return changed;
    const auto operand = evaluated(m[0], eo);
    if (!exactInteger(operand) || operand.isApproximate()) return changed;
    const mpz_class n(integer(operand.number()));
    const auto bits = mpz_sizeinbase(n.get_mpz_t(), 2);
    if (bits <= 64 || n < 2) return changed;
    if (bits > primeProofBits) {
        runtimeFailure = {"Primality proof is limited to 1,024 bits", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    const auto job = FlintJob<bool>::start([n] { return flintPrime(n.get_mpz_t()); }, &session, true);
    if (!job) {
        runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
        return false;
    }
    if (const auto proof = job->wait(session, session.owner().deadline, true)) {
        m.set(*proof ? 1 : 0);
        return true;
    }
    return false;
}

static bool modular(CalculatorSession &session, const MathStructure &call, const EvaluationOptions &eo,
                    MathStructure &result, std::string &note, bool &composite) {
    const bool remainder = isCall(call, FUNCTION_ID_REM);
    if ((!isCall(call, FUNCTION_ID_MOD) && !remainder) || call.size() != 2) return false;
    const auto &left = call[0];
    const bool fib = left.isFunction() && left.function()->referenceName() == "fibonacci" && left.size() == 1;
    const bool choose = isCall(left, FUNCTION_ID_BINOMIAL) && left.size() == 2;
    if (!fib && !choose) return false;
    const MathStructure m = evaluated(call[1], eo), n = evaluated(left[0], eo);
    if (!exactInteger(m) || m.isZero() || !exactInteger(n) || !n.number().isNonNegative()) return false;
    const mpz_class modulus(integer(m.number())), index(integer(n.number()));
    auto &request = session.owner();
    const auto deadline = request.deadline;
    const auto capped = [](const mpz_class &value) { return mpz_sizeinbase(value.get_mpz_t(), 2) <= integerOperandBits; };
    if (!capped(modulus) || !capped(index)) {
        request.status = QALC_STATUS_SIZE_LIMIT;
        return false;
    }

    mpz_class lower;
    if (choose) {
        if (modulus < 1) return false;
        const auto k = evaluated(left[1], eo);
        if (!exactInteger(k) || !k.number().isNonNegative()) return false;
        lower = mpz_class(integer(k.number()));
        if (!capped(lower)) {
            request.status = QALC_STATUS_SIZE_LIMIT;
            return false;
        }
    }
    const auto modulusBits = mpz_sizeinbase(modulus.get_mpz_t(), 2);
    const bool knownComposite = choose && ((modulus != 2 && mpz_even_p(modulus.get_mpz_t())) ||
        (modulus > 1 && modulusBits <= 64 && !flintPrime(modulus.get_mpz_t())));
    if (knownComposite && combinationExceedsBudget(index, lower)) {
        request.status = QALC_STATUS_SIZE_LIMIT;
        return false;
    }
    const auto stopped = std::make_shared<std::atomic<bool>>(false);
    struct ModularResult {
        mpz_class number = 0;
        Primality modulus = Primality::prime;
        bool limited = false;
    };
    auto compute = [=]() -> ModularResult {
        auto running = [&] { return !*stopped && Clock::now() < deadline; };
        if (fib) {
            mpz_class a = 0, b = 1;
            for (size_t bit = mpz_sizeinbase(index.get_mpz_t(), 2); bit-- > 0 && running();) {
                const mpz_class even = (a * (2 * b - a)) % modulus;
                const mpz_class odd = (a * a + b * b) % modulus;
                if (mpz_tstbit(index.get_mpz_t(), bit)) { a = odd; b = (even + odd) % modulus; }
                else { a = even; b = odd; }
            }
            return {a};
        }
        if (modulus == 1) return {0};
        const auto proof = knownComposite ? Primality::composite
            : modulusBits <= 64 ? Primality::prime : primality(modulus.get_mpz_t());
        if (lower > index) return {0, proof};
        if (proof != Primality::prime) {
            const mpz_class complement = index - lower, terms = std::min(lower, complement);
            if (combinationExceedsBudget(index, lower)) return {{}, proof, true};
            mpz_class coefficient;
            mpz_bin_ui(coefficient.get_mpz_t(), index.get_mpz_t(), terms.get_ui());
            return {coefficient % modulus, proof};
        }
        mpz_class top = index, bottom = lower, coefficient = 1;
        unsigned budget = 1'000'000;
        while (bottom > 0 && running()) {
            const mpz_class a = top % modulus, b = bottom % modulus;
            if (b > a) return {0};
            const mpz_class remaining = a - b;
            const mpz_class count = std::min(b, remaining);
            if (count > budget) return {{}, proof, true};
            const auto iterations = count.get_ui();
            budget -= iterations;
            mpz_class numerator = 1, denominator = 1;
            for (unsigned long i = 1; i <= iterations; ++i) {
                if (i % 256 == 0 && !running()) break;
                numerator = (numerator * (a - count + i)) % modulus;
                denominator = (denominator * i) % modulus;
            }
            if (!running()) return {};
            if (!mpz_invert(denominator.get_mpz_t(), denominator.get_mpz_t(), modulus.get_mpz_t())) return {{}, proof, true};
            coefficient = (coefficient * numerator * denominator) % modulus;
            top /= modulus;
            bottom /= modulus;
        }
        return {coefficient};
    };
    std::optional<ModularResult> answer;
    if (modulusBits <= 64 && (fib && mpz_sizeinbase(index.get_mpz_t(), 2) <= 64 || choose && lower <= 128)) {
        answer = compute();
    } else {
        const auto job = FlintJob<ModularResult>::start(compute, &session, true);
        if (!job) {
            request.status = QALC_STATUS_BUSY;
            return false;
        }
        answer = job->wait(session, deadline, true);
        *stopped = true;
    }
    if (!answer) return false;
    if (answer->limited) {
        request.status = QALC_STATUS_SIZE_LIMIT;
        return false;
    }
    composite = !remainder && answer->modulus == Primality::composite;
    if (answer->modulus == Primality::probable) note = "Modulus is a probable prime";
    Number value = number(answer->number);
    if (remainder) { if (value.isNegative()) value.add(number(abs(modulus))); }
    else value.mod(m.number());
    result.set(value);
    return true;
}

static bool indeterminate(const MathStructure &m, const EvaluationOptions &eo, bool checkZeroDenominator = false) {
    for (size_t i = finiteRangeCall(m) ? 1 : 0; i < m.size(); ++i)
        if (indeterminate(m[i], eo, checkZeroDenominator)) return true;
    if (checkZeroDenominator &&
        ((m.isDivision() && m.size() == 2 && evaluated(m[1], eo).isZero()) ||
         (m.isInverse() && m.size() == 1 && evaluated(m[0], eo).isZero()))) return true;
    if (checkZeroDenominator && (isCall(m, FUNCTION_ID_MOD) || isCall(m, FUNCTION_ID_REM))
        && m.size() == 2 && evaluated(m[1], eo).isZero()) return true;
    if (m.isPower() && m.size() == 2) {
        const auto exponent = evaluated(m[1], eo);
        if (!exponent.isZero() && !exponent.isInfinity() &&
            !(checkZeroDenominator && exponent.isNumber() && exponent.number().isNegative())) return false;
        const auto base = evaluated(m[0], eo);
        return (base.isZero() && (exponent.isZero() || (checkZeroDenominator && exponent.representsNegative()))) || (base.isOne() && exponent.isInfinity());
    }
    if (!m.containsInfinity(true, true)) return false;
    if (m.isAddition() || m.isMultiplication() || m.isDivision()) {
        bool positive = false, negative = false, zero = false;
        size_t infinities = 0;
        for (size_t i = 0; i < m.size(); ++i) {
            const auto term = evaluated(m[i], eo);
            positive |= term.isNumber() && term.number().isPlusInfinity();
            negative |= term.isNumber() && term.number().isMinusInfinity();
            zero |= term.isZero();
            infinities += term.isInfinity();
        }
        return (m.isAddition() && positive && negative) || (m.isMultiplication() && zero && infinities)
            || (m.isDivision() && infinities == 2);
    }
    return false;
}

enum class TemperatureScale { celsius, fahrenheit, kelvin, rankine, deltaC, deltaF };

static Unit *temperatureUnit(Calculator *c, TemperatureScale scale) {
    static const std::array units{c->getActiveUnit("celsius"), c->getActiveUnit("fahrenheit"),
        c->getActiveUnit("K"), c->getActiveUnit("rankine"), c->getActiveUnit("deltaC"), c->getActiveUnit("deltaF")};
    return units[static_cast<size_t>(scale)];
}

static std::optional<TemperatureScale> temperatureScale(Calculator *c, const MathStructure &m) {
    if (!m.isUnit()) return {};
    for (auto scale : {TemperatureScale::celsius, TemperatureScale::fahrenheit, TemperatureScale::kelvin,
                       TemperatureScale::rankine, TemperatureScale::deltaC, TemperatureScale::deltaF}) {
        if (m.unit() == temperatureUnit(c, scale) && (!m.prefix() || scale == TemperatureScale::kelvin)) return scale;
    }
    return {};
}

static bool thermalDenominator(Calculator *c, const MathStructure &m, bool denominator = false) {
    if (m.isUnit()) return denominator && temperatureScale(c, m).has_value();
    if (m.isDivision() && m.size() == 2)
        return thermalDenominator(c, m[0], denominator) || thermalDenominator(c, m[1], !denominator);
    if (m.isPower() && m.size() == 2 && m[1].representsNegative())
        return thermalDenominator(c, m[0], !denominator);
    for (size_t i = 0; i < m.size(); ++i)
        if (thermalDenominator(c, m[i], denominator)) return true;
    return false;
}

static bool difference(TemperatureScale scale) {
    return scale == TemperatureScale::deltaC || scale == TemperatureScale::deltaF;
}

static TemperatureScale differenceScale(TemperatureScale scale) {
    return scale == TemperatureScale::fahrenheit || scale == TemperatureScale::rankine
        ? TemperatureScale::deltaF : TemperatureScale::deltaC;
}

static bool fahrenheit(TemperatureScale scale) {
    return scale == TemperatureScale::fahrenheit || scale == TemperatureScale::rankine || scale == TemperatureScale::deltaF;
}

struct Temperature {
    MathStructure magnitude;
    TemperatureScale scale;
    Prefix *prefix = nullptr;

    void convert(TemperatureScale target, Prefix *targetPrefix = nullptr) {
        if (target == scale && prefix == targetPrefix) return;
        if (prefix) magnitude *= MathStructure(prefix->value());
        if (scale == TemperatureScale::fahrenheit) magnitude += MathStructure(45967, 100);
        if (scale == TemperatureScale::celsius) magnitude += MathStructure(27315, 100);
        if (fahrenheit(scale) != fahrenheit(target))
            magnitude *= fahrenheit(scale) ? MathStructure(5, 9) : MathStructure(9, 5);
        if (target == TemperatureScale::fahrenheit) magnitude -= MathStructure(45967, 100);
        if (target == TemperatureScale::celsius) magnitude -= MathStructure(27315, 100);
        if (targetPrefix) magnitude /= MathStructure(targetPrefix->value());
        scale = target;
        prefix = targetPrefix;
    }

    MathStructure quantity(Calculator *c) const {
        auto result = magnitude;
        MathStructure unit(temperatureUnit(c, scale));
        unit.setPrefix(prefix);
        result.transform(STRUCT_MULTIPLICATION, unit);
        return result;
    }
};

// Use the format-preserving parse to distinguish subtraction from adding a negative
// reading. The ordinary parse flattens some signs before the affine category is known.
class TemperatureSyntax {
    Calculator *c;
    const QalcRequest &request;

    // Work on coordinates in a common scale. Location statistics retain the
    // input's affine category; spread and variance use differences.
    std::optional<Temperature> statistic(const MathStructure &m, bool variance) {
        if (!m.isFunction() || !m.size()) return {};
        const auto &name = m.function()->referenceName();
        const bool spread = name == "stdev" || name == "stdevp";
        if (variance ? name != "var" && name != "varp" : !spread && name != "mean" && name != "median" &&
                name != "percentile" && name != "quantile" && name != "weightedmean") return {};
        auto data = m[0];
        if (!hasReading(data)) return {};
        if (const auto *value = binding(data)) data = *value;
        const bool packed = (data.isVector() || isCall(data, FUNCTION_ID_VECTOR)) && !data.isMatrix();
        const bool variadic = !packed && (spread || variance || name == "mean" || name == "median");
        if (!packed && !variadic) return {};
        if (data.isMatrix()) {
            // Legacy matrix aggregates work column by column. Check each
            // column before leaving its formatting to the aggregate.
            for (size_t column = 0; column < data.columns(); ++column) {
                std::optional<bool> deltas;
                bool untyped = false;
                for (size_t row = 0; row < data.rows(); ++row) {
                    const auto observation = read(data[row][column]);
                    if (!error.empty() || c->aborted()) return {};
                    if (!observation) untyped = true;
                    else {
                        const bool delta = difference(observation->scale);
                        if (deltas && *deltas != delta) untyped = true;
                        deltas = delta;
                    }
                    if (deltas && untyped) {
                        error = name + " needs all absolute temperatures or all temperature differences in each column";
                        return {};
                    }
                }
            }
            return {};
        }
        std::vector<Temperature> values;
        const auto &observations = packed ? data : m;
        auto scale = TemperatureScale::kelvin;
        Prefix *prefix = nullptr;
        for (size_t i = 0; i < observations.size(); ++i) {
            auto value = read(observations[i]);
            if (!value || (!values.empty() && difference(value->scale) != difference(scale))) {
                if (error.empty()) error = name + " needs all absolute temperatures or all temperature differences";
                return {};
            }
            if (values.empty()) { scale = value->scale; prefix = value->prefix; }
            else if (scale != value->scale || prefix != value->prefix) {
                scale = difference(scale) ? TemperatureScale::deltaC : TemperatureScale::kelvin;
                prefix = nullptr;
            }
            values.push_back(std::move(*value));
        }
        auto magnitude = m;
        for (size_t i = 0; i < values.size(); ++i) {
            values[i].convert(scale, prefix);
            if (packed) data.setChild(values[i].magnitude, i + 1);
            else magnitude.setChild(values[i].magnitude, i + 1);
        }
        if (packed) magnitude.setChild(data, 1);
        if ((spread || variance) && !difference(scale)) scale = differenceScale(scale);
        return Temperature{std::move(magnitude), scale, prefix};
    }

public:
    std::string error;
    TemperatureSyntax(Calculator *calculator, const QalcRequest &owner) : c(calculator), request(owner) {}

    const MathStructure *binding(const MathStructure &m) const {
        if (!m.isVariable() || !m.variable()->isKnown()) return nullptr;
        const auto found = std::find_if(request.bindings.begin(), request.bindings.end(), [&](const auto &binding) {
            return binding.first == m.variable()->referenceName();
        });
        return found == request.bindings.end() ? nullptr : &found->second->exact;
    }

    bool hasReading(const MathStructure &m) const {
        if (c->aborted()) return false;
        if (temperatureScale(c, m)) return true;
        if (const auto *value = binding(m)) return hasReading(*value);
        for (size_t i = 0; i < m.size(); ++i) if (hasReading(m[i])) return true;
        return false;
    }

    std::optional<Temperature> read(const MathStructure &m) {
        if (c->aborted() || !error.empty()) return {};
        if (const auto *value = binding(m)) return read(*value);
        if (auto value = statistic(m, false); value || !error.empty()) return value;
        if (auto scale = temperatureScale(c, m)) return Temperature{MathStructure(1), *scale, m.prefix()};
        if (m.isMultiplication() && m.size() == 2) {
            for (size_t i = 0; i < 2; ++i) {
                if (auto scale = temperatureScale(c, m[i]); scale && !hasUnit(m[1-i]) && !hasReading(m[1-i]))
                    return Temperature{m[1-i], *scale, m[i].prefix()};
            }
        }
        if ((m.isMultiplication() || m.isDivision()) && m.size() == 2) {
            const size_t numerators = m.isDivision() ? 1 : 2;
            for (size_t i = 0; i < numerators; ++i) {
                const auto &scalar = m[1-i];
                if (hasUnit(scalar) || hasReading(scalar)) continue;
                if (auto value = read(m[i])) {
                    const bool authoredMinus = scalar.isVariable() && scalar.variable()->referenceName() == "SangiAuthoredMinus";
                    if (!difference(value->scale) && !authoredMinus) {
                        error = "Can’t multiply temperatures";
                        return {};
                    }
                    if (m.isDivision()) value->magnitude /= scalar;
                    else value->magnitude *= scalar;
                    return value;
                }
            }
        }
        if (m.isFunction() && m.function()->id() == FUNCTION_ID_ABS && m.size() == 1) {
            if (auto value = read(m[0]); value && difference(value->scale)) {
                value->magnitude.transform(m.function());
                return value;
            }
        }
        if (m.isNegate() && m.size() == 1) {
            if (auto value = read(m[0])) {
                value->magnitude.negate();
                return value;
            }
        }
        if (m.isAddition() && m.size() > 1) {
            auto left = read(m[0]);
            bool sawOther = !left;
            for (size_t i = 1; i < m.size(); ++i) {
                const bool subtract = m[i].isNegate() && m[i].size() == 1;
                auto right = read(subtract ? m[i][0] : m[i]);
                if (!right) {
                    sawOther = true;
                    if (left) error = "Temperature arithmetic needs two temperatures";
                    continue;
                }
                if (sawOther || !left) { error = "Temperature arithmetic needs two temperatures"; return {}; }
                const bool leftDelta = difference(left->scale), rightDelta = difference(right->scale);
                if (!leftDelta && !rightDelta) {
                    if (!subtract) {
                        error = "Can’t add absolute temperatures. Subtract them, or add a temperature difference";
                        return {};
                    }
                    right->convert(left->scale, left->prefix);
                    left->magnitude -= right->magnitude;
                    left->scale = differenceScale(left->scale);
                    left->convert(left->scale);
                } else if (leftDelta && !rightDelta) {
                    if (subtract) {
                        error = "Can’t subtract an absolute temperature from a temperature difference";
                        return {};
                    }
                    left->convert(differenceScale(right->scale), right->prefix);
                    right->magnitude += left->magnitude;
                    left = std::move(right);
                } else {
                    right->convert(leftDelta ? left->scale : differenceScale(left->scale), left->prefix);
                    if (subtract) left->magnitude -= right->magnitude;
                    else left->magnitude += right->magnitude;
                }
            }
            return error.empty() ? left : std::nullopt;
        }
        return {};
    }

    bool prepare(MathStructure &m) {
        if (!hasReading(m)) return false;
        if (auto value = read(m)) {
            m = value->quantity(c);
            return true;
        }
        if (auto variance = statistic(m, true)) {
            MathStructure unit(temperatureUnit(c, variance->scale));
            unit.setPrefix(variance->prefix);
            unit.raise(2);
            m = std::move(variance->magnitude);
            m.transform(STRUCT_MULTIPLICATION, unit);
            return true;
        }
        if (!error.empty()) return false;
        if (m.isFunction() && (m.function()->referenceName() == "cov" || m.function()->referenceName() == "pcov")) {
            for (size_t i = 0; i < m.size(); ++i) {
                const auto *bound = binding(m[i]);
                const auto &data = bound ? *bound : m[i];
                if (!data.isVector() && !isCall(data, FUNCTION_ID_VECTOR)) continue;
                std::optional<bool> deltas;
                for (size_t j = 0; j < data.size(); ++j) {
                    if (auto observation = read(data[j])) {
                        const bool delta = difference(observation->scale);
                        if (deltas && *deltas != delta) {
                            error = m.function()->referenceName() + " needs all absolute temperatures or all temperature differences in each list";
                            return false;
                        }
                        deltas = delta;
                    }
                }
            }
        }
        // Existing compound units (such as J/°C) are linear. Guard arithmetic on
        // standalone readings without reinterpreting those unit products.
        if (m.isMultiplication() || m.isDivision() || m.isPower() || m.isInverse()) {
            for (size_t i = 0; i < m.size(); ++i) {
                if (m[i].isUnit()) continue;
                if (auto value = read(m[i])) {
                    if (m.isMultiplication() && m.size() == 2 && thermalDenominator(c, m[1-i])) continue;
                    if (!difference(value->scale) || m.isPower() || m.isInverse() ||
                        m.size() != 2 || hasUnit(m[1-i]) || hasReading(m[1-i])) {
                        error = "Can’t multiply temperatures";
                        return false;
                    }
                }
            }
        }
        bool changed = false;
        for (size_t i = 0; i < m.size(); ++i) {
            if (m[i].isUnit()) continue;
            if (prepare(m[i])) { m.childUpdated(i + 1); changed = true; }
        }
        return changed;
    }
};

static std::string preserveTemperatureSigns(const std::string &source) {
    std::string result;
    size_t start = 0;
    char quote = '\0';
    for (size_t i = 0; i < source.size(); ++i) {
        if (quote) {
            if (source[i] == '\\') ++i;
            else if (source[i] == quote) quote = '\0';
        } else if (source[i] == '\'' || source[i] == '"') quote = source[i];
        else if (source[i] == '+') {
            const auto minus = source.find_first_not_of(" (\t", i + 1);
            if (minus == std::string::npos) continue;
            const auto length = source[minus] == '-' ? 1 : source.compare(minus, 3, "−") == 0 ? 3 : 0;
            if (!length) continue;
            result.append(source, start, minus - start);
            result += "SangiAuthoredMinus*";
            start = minus + length;
            i = start - 1;
        }
    }
    if (!start) return source;
    result.append(source, start);
    return result;
}

static bool convertTemperature(Calculator *c, Temperature &temperature, std::string units,
                               const EvaluationOptions &eo, std::string &warning, std::string &error) {
    std::string rest;
    for (size_t index = 0; !units.empty() && !c->aborted(); ++index, units = rest) {
        rest.clear();
        c->separateToExpression(units, rest, eo, false);
        const auto targetUnit = c->parse(units, eo.parse_options);
        const auto target = temperatureScale(c, targetUnit);
        if (!target) {
            error = "Can't convert to incompatible units at target " + std::to_string(index);
            return false;
        }
        if (difference(temperature.scale) != difference(*target)) {
            if (!difference(temperature.scale)) {
                error = "An absolute temperature needs an absolute target";
                return false;
            }
            warning = "delta-target at " + std::to_string(index) + " " +
                (*target == TemperatureScale::fahrenheit ? "Δ°F" : "Δ°C");
            return true;
        }
        temperature.convert(*target, targetUnit.prefix());
    }
    return !c->aborted();
}

static bool sharedUnit(const MathStructure &m, const MathStructure *&unit) {
    if (m.isUnit()) {
        if (unit) return m.unit() == unit->unit() && m.prefix() == unit->prefix();
        unit = &m;
        return true;
    }
    if (m.isFunction() || m.isInverse() || (m.isPower() && !m[1].representsPositive())) return !hasUnit(m);
    for (size_t i = 0; i < m.size(); ++i)
        if (!sharedUnit(m[i], unit)) return false;
    return true;
}

static constexpr std::array angleFunctions{FUNCTION_ID_ASIN, FUNCTION_ID_ACOS, FUNCTION_ID_ATAN, FUNCTION_ID_ARG, FUNCTION_ID_ATAN2};

static bool hasAngleUnit(Calculator *c, const MathStructure &m) {
    if (m.isUnit()) return m.unit()->baseUnit() == c->getRadUnit();
    for (size_t i = 0; i < m.size(); ++i) if (hasAngleUnit(c, m[i])) return true;
    return false;
}

// An angle inside a nested function belongs to that function, not to its parent.
static bool hasArgumentUnit(const MathStructure &m) {
    if (m.isUnit()) return true;
    if (m.isFunction()) return false;
    for (size_t i = 0; i < m.size(); ++i) if (hasArgumentUnit(m[i])) return true;
    return false;
}

// Extract a standalone angle without dropping its authored unit. A compound
// dimension such as rad/s is an ordinary quantity.
static std::optional<AngleNotation> angleQuantity(Calculator *c, const MathStructure &value,
                                                   MathStructure *magnitude = nullptr) {
    const MathStructure *unit = nullptr;
    MathStructure scalar(1);
    if (value.isUnit()) unit = &value;
    else if (value.isMultiplication()) {
        for (size_t i = 0; i < value.size(); ++i) {
            if (value[i].isUnit() && !unit) unit = &value[i];
            else if (hasUnit(value[i]) || value[i].containsUnknowns()) return {};
            else if (magnitude && scalar.isOne()) scalar = value[i];
            else if (magnitude) scalar.multiply(value[i], true);
        }
    }
    if (!unit) return {};
    for (auto notation : authoredAngleNotations) {
        if (unit->unit() != angleUnit(c, notation)) continue;
        if (magnitude) {
            if (unit->prefix() && !unit->prefix()->value().isOne()) scalar *= MathStructure(unit->prefix()->value());
            *magnitude = std::move(scalar);
        }
        return notation;
    }
    return {};
}

static AngleNotation angleForm(QalcFormID form) {
    switch (form) {
        case QALC_FORM_RADIANS: return AngleNotation::radians;
        case QALC_FORM_DEGREES: return AngleNotation::degrees;
        case QALC_FORM_TURNS: return AngleNotation::turns;
        default: return AngleNotation::quantity;
    }
}

static MathStructure convertAngle(Calculator *c, MathStructure magnitude, AngleNotation source,
                                  AngleNotation target, const EvaluationOptions &eo) {
    if (source != target) {
        auto turns = [](AngleNotation unit) {
            switch (unit) {
                case AngleNotation::degrees: return 360;
                case AngleNotation::gradians: return 400;
                default: return 1;
            }
        };
        magnitude *= MathStructure(turns(target), turns(source));
        if (source == AngleNotation::radians || target == AngleNotation::radians) {
            MathStructure fullCircle(c->getVariableById(VARIABLE_ID_PI));
            fullCircle.multiply(2);
            if (source == AngleNotation::radians) magnitude /= fullCircle;
            else magnitude *= fullCircle;
        }
        magnitude.eval(eo);
    }
    magnitude.transform(STRUCT_MULTIPLICATION, angleUnit(c, target));
    return magnitude;
}

static std::optional<Number> piMultiple(const MathStructure &magnitude) {
    const auto isPi = [](const MathStructure &part) {
        return part.isVariable() && part.variable()->id() == VARIABLE_ID_PI;
    };
    if (isPi(magnitude)) return Number(1);
    if (!magnitude.isMultiplication() || magnitude.size() != 2) return {};
    for (size_t i = 0; i < 2; ++i) {
        if (isPi(magnitude[i]) && magnitude[1-i].isNumber() && magnitude[1-i].number().isRational())
            return magnitude[1-i].number();
    }
    return {};
}

// Preserve rational multiples of pi and fractional turns in their usual
// notation. Keep the angle unit outside the fraction in the structured view.
static bool exactAngleDisplay(Calculator *c, const MathStructure &value, MathStructure &display,
                               const PrintOptions &po, std::string &text) {
    MathStructure magnitude;
    const auto notation = angleQuantity(c, value, &magnitude);
    if (!notation || value.isApproximate()) return false;
    if (*notation == AngleNotation::radians) {
        const auto factor = piMultiple(magnitude);
        if (!factor) return false;
        auto coefficient = factor->numerator();
        const auto denominator = factor->denominator();
        const bool negative = coefficient.isNegative();
        if (negative) coefficient.negate();
        MathStructure pi(c->getVariableById(VARIABLE_ID_PI));
        magnitude = pi;
        if (!coefficient.isOne()) {
            magnitude = MathStructure(coefficient);
            magnitude.multiply(pi, true);
        }
        if (!denominator.isOne()) magnitude.transform(STRUCT_DIVISION, denominator);
        auto fractional = po;
        fractional.number_fraction_format = FRACTION_FRACTIONAL;
        fractional.short_multiplication = true;
        text = (negative ? "−" : "") + magnitude.print(fractional) + " rad";
        if (negative) magnitude.transform(STRUCT_NEGATE);
    } else if (*notation == AngleNotation::turns && magnitude.isNumber() && magnitude.number().isRational()) {
        if (!magnitude.isInteger()) {
            const auto denominator = magnitude.number().denominator();
            magnitude = MathStructure(magnitude.number().numerator());
            magnitude.transform(STRUCT_DIVISION, denominator);
        }
        text = magnitude.print(po) + " turn";
    } else return false;
    display = magnitude;
    display.multiply(angleUnit(c, *notation));
    return true;
}

static bool isAngleSum(Calculator *c, const MathStructure &m) {
    if (c->aborted()) return false;
    if (angleQuantity(c, m)) return true;
    if (m.isNegate() && m.size() == 1) return isAngleSum(c, m[0]);
    if (m.isMultiplication() && m.size() == 2 && m[0].isMinusOne()) return isAngleSum(c, m[1]);
    if (!m.isAddition()) return false;
    for (size_t i = 0; i < m.size(); ++i) if (!isAngleSum(c, m[i])) return false;
    return m.size() > 0;
}

static std::optional<MathStructure> convertAngleTargets(Calculator *c, const MathStructure &parsed,
                                                        const MathStructure &prepared, const QalcRequest &request,
                                                        std::string units, EvaluationOptions eo, std::string &note) {
    std::optional<AngleNotation> target;
    std::string remaining;
    for (; !units.empty() && !c->aborted(); units = remaining) {
        remaining.clear();
        c->separateToExpression(units, remaining, eo, false);
        auto *unit = c->getActiveUnit(units);
        if (!unit) return {};
        target = angleQuantity(c, MathStructure(unit));
        if (!target) return {};
    }
    if (!target || c->aborted() || prepared.containsUnknowns()) return {};
    const bool inverse = std::any_of(angleFunctions.begin(), angleFunctions.end(), [&](int id) { return isCall(parsed, id); });
    eo.keep_prefixes = true;
    eo.auto_post_conversion = POST_CONVERSION_NONE;
    MathStructure magnitude;
    const MathStructure *source = &prepared;
    if (prepared.isVariable() && !request.bindings.empty()) {
        for (const auto &[name, binding] : request.bindings) {
            if (prepared.variable()->referenceName() == name) { source = &binding->exact; break; }
        }
    }
    auto scale = angleQuantity(c, *source, &magnitude);
    auto evaluateAngleSource = [&](MathStructure value) {
        value.eval(eo);
        if (value.containsType(STRUCT_FUNCTION) && !c->aborted()) {
            auto approximate = eo;
            approximate.approximation = APPROXIMATION_TRY_EXACT;
            value.eval(approximate);
        }
        return value;
    };
    if (scale) magnitude = evaluateAngleSource(std::move(magnitude));
    else {
        auto value = evaluateAngleSource(*source);
        scale = angleQuantity(c, value, &magnitude);
        if (!scale && value.isZero() && isAngleSum(c, *source)) {
            scale = *target;
            magnitude = 0;
        } else if (!scale && !hasUnit(value) && (!value.isZero() || !hasArgumentUnit(*source))) {
            if (!value.representsReal() || value.isInfinity() || value.containsType(STRUCT_FUNCTION)) return {};
            const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
            scale = degrees ? AngleNotation::degrees : AngleNotation::radians;
            magnitude = std::move(value);
            if (!inverse) note = degrees ? "Read as degrees" : "Read as radians";
        }
    }
    if (!scale || !magnitude.representsReal() || magnitude.isInfinity() || hasUnit(magnitude)) return {};
    return convertAngle(c, std::move(magnitude), *scale, *target, eo);
}

static AngleNotation takeAngle(Calculator *c, MathStructure &argument, bool degrees) {
    for (auto angle : authoredAngleNotations) {
        auto *unit = angleUnit(c, angle);
        if (!unit) continue;
        const auto isAngle = [&](const MathStructure &term) { return term.isUnit() && !term.prefix() && term.unit() == unit; };
        if (isAngle(argument)) {
            argument.set(1);
            return angle;
        }
        if (!argument.isMultiplication()) continue;
        for (size_t i = 0; i < argument.size(); ++i) {
            if (!isAngle(argument[i])) continue;
            auto magnitude = argument;
            magnitude.delChild(i + 1);
            if (magnitude.size() == 1) magnitude.setToChild(1);
            if (!hasArgumentUnit(magnitude)) {
                argument = std::move(magnitude);
                return angle;
            }
        }
    }
    if (hasArgumentUnit(argument)) return AngleNotation::quantity;
    return degrees ? AngleNotation::implicitDegrees : AngleNotation::implicitRadians;
}

static bool applyAngleDefaults(Calculator *c, MathStructure &m, bool degrees) {
    if (c->aborted()) return false;
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (applyAngleDefaults(c, m[i], degrees)) { m.childUpdated(i + 1); changed = true; }
    }
    if (!m.isFunction() || !m.size()) return changed;
    const auto *argument = m.function()->getArgumentDefinition(1);
    if ((argument && argument->type() == ARGUMENT_TYPE_ANGLE) || isCall(m, FUNCTION_ID_CIS)) {
        auto angle = m[0];
        const auto notation = degrees ? AngleNotation::implicitDegrees : AngleNotation::implicitRadians;
        if (takeAngle(c, angle, degrees) == notation) {
            m[0].multiply(MathStructure(degrees ? c->getDegUnit() : c->getRadUnit()));
            m.childUpdated(1);
            return true;
        }
    }
    return changed;
}

static bool rewriteAngle(const MathStructure &m, unsigned depth, unsigned &remaining) {
    if (!remaining || depth > 16) return false;
    --remaining;
    if (m.isSymbolic() || (m.isNumber() && !m.isApproximate() && !m.isInfinity())) return true;
    if (m.isVariable())
        return !m.variable()->isKnown() || m.variable()->id() == VARIABLE_ID_PI ||
            m.variable()->id() == VARIABLE_ID_E;
    if (m.isPower() && (!m[1].isInteger() || m[1].isZero())) return false;
    if (!m.isPower() && !m.isAddition() && !m.isMultiplication() &&
        !m.isNegate() && !m.isDivision() && !m.isInverse()) return false;
    for (size_t i = 0; i < m.size(); ++i)
        if (!rewriteAngle(m[i], depth + 1, remaining)) return false;
    return true;
}

// Return the cos term of an identity. Equality includes the whole authored
// angle. The limited argument grammar rules out hidden function domains.
static const MathStructure *trigIdentity(Calculator *c, const MathStructure &m, bool degrees, bool tangent) {
    if (m.size() != 2 || (tangent ? !m.isMultiplication() : !m.isAddition())) return nullptr;
    auto call = [&](const MathStructure &term) -> const MathStructure * {
        if (tangent) return &term;
        return term.isPower() && term[1].equals(MathStructure(2)) ? &term[0] : nullptr;
    };
    const auto *cosine = call(m[0]), *other = call(m[1]);
    if (!cosine || !other) return nullptr;
    if (!isCall(*cosine, FUNCTION_ID_COS)) std::swap(cosine, other);
    if (!isCall(*cosine, FUNCTION_ID_COS) || !isCall(*other, tangent ? FUNCTION_ID_TAN : FUNCTION_ID_SIN) ||
        cosine->size() != 1 || other->size() != 1 || !(*cosine)[0].equals((*other)[0]) ||
        !(*cosine)[0].containsUnknowns()) return nullptr;
    auto argument = (*cosine)[0];
    if (takeAngle(c, argument, degrees) == AngleNotation::quantity) return nullptr;
    unsigned remaining = 128;
    return rewriteAngle(argument, 0, remaining) ? cosine : nullptr;
}

static bool isSimplifyCall(const MathStructure &m) {
    return m.isFunction() && m.size() == 1 && m.function()->referenceName() == "simplify";
}

static bool isRationalizeCall(const MathStructure &m) {
    return m.isFunction() && m.size() == 1 &&
        (m.function()->referenceName() == "rationalize" || m.function()->referenceName() == "rationalise");
}

static bool needsUnverifiedRewrite(const MathStructure &m) {
    if (m.isFunction() || (m.isPower() && (!m[1].isInteger() || m[1].isZero()))) return true;
    for (size_t i = 0; i < m.size(); ++i)
        if (needsUnverifiedRewrite(m[i])) return true;
    return false;
}

static bool substitutesNumericValue(const MathStructure &m) {
    return isCall(m, FUNCTION_ID_REPLACE) && m.size() >= 3 && !m[2].containsUnknowns();
}

static bool rewriteScopeBoundary(const MathStructure &m) {
    if (!m.isFunction()) return false;
    switch (m.function()->id()) {
        case FUNCTION_ID_SOLVE: case FUNCTION_ID_SOLVE_MULTIPLE: case FUNCTION_ID_DIFFERENTIATE:
        case FUNCTION_ID_INTEGRATE: case FUNCTION_ID_SUM: case FUNCTION_ID_PRODUCT: case FUNCTION_ID_LIMIT:
        case FUNCTION_ID_IF:
            return true;
        default: return false;
    }
}

struct RewriteProgress {
    bool matched = false;
    bool preserve = false;
};

static bool prepareRewrites(Calculator *c, MathStructure &m, bool degrees, bool active, RewriteProgress &progress) {
    if (c->aborted() || rewriteScopeBoundary(m)) return false;
    const bool simplify = isSimplifyCall(m), rationalize = isRationalizeCall(m);
    if (active) {
        if (trigIdentity(c, m, degrees, false)) {
            m.set(1);
            return progress.matched = true;
        }
        if (const auto *cosine = trigIdentity(c, m, degrees, true)) {
            const auto argument = (*cosine)[0];
            m.set(c->getFunctionById(FUNCTION_ID_SIN), &argument, nullptr);
            return progress.matched = true;
        }
    }
    if (simplify || rationalize) {
        m.setToChild(1);
        if (m.containsUnknowns() && needsUnverifiedRewrite(m) && !substitutesNumericValue(m) &&
            (!simplify || (!trigIdentity(c, m, degrees, false) && !trigIdentity(c, m, degrees, true))))
            progress.preserve = true;
        prepareRewrites(c, m, degrees, active || simplify, progress);
        return true;
    }
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        RewriteProgress substitution;
        auto &child = i == 0 && substitutesNumericValue(m) ? substitution : progress;
        if (prepareRewrites(c, m[i], degrees, active, child)) {
            m.childUpdated(i + 1);
            changed = true;
        }
        progress.matched |= substitution.matched;
    }
    return changed;
}

static bool prepareSymbolicCalls(Calculator *c, MathStructure &m, bool degrees, bool defaultIdentity = true) {
    if (c->aborted()) return false;
    const int id = m.isFunction() ? m.function()->id() : 0;
    // These commands analyze the native function tree themselves.
    if (id == FUNCTION_ID_SOLVE || id == FUNCTION_ID_SOLVE_MULTIPLE || id == FUNCTION_ID_LIMIT ||
        id == FUNCTION_ID_INTEGRATE || id == FUNCTION_ID_DIFFERENTIATE) return degrees && applyAngleDefaults(c, m, true);
    if (defaultIdentity) {
        if (const auto *cosine = trigIdentity(c, m, degrees, false);
            cosine && ((*cosine)[0].isSymbolic() || (*cosine)[0].isVariable())) {
            m.set(1);
            return true;
        }
    }
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (prepareSymbolicCalls(c, m[i], degrees, defaultIdentity)) { m.childUpdated(i + 1); changed = true; }
    }
    const bool squareRoot = (id == FUNCTION_ID_SQRT && m.size() == 1) ||
        (m.isPower() && m[1].isNumber() && m[1].number().equals(Number(1, 2)));
    if (squareRoot && m[0].isPower() && m[0][0].containsUnknowns() && m[0][1].isNumber() &&
        m[0][1].number().isEven()) {
        // Real-symbol simplification to |x| is unsound when a retained
        // answer later substitutes a complex value for x.
        const auto operand = m[0];
        m.set(principalSquareRoot(), &operand, nullptr);
        return true;
    }
    if (m.size() == 1 && isForwardTrig(id)) {
        auto argument = m[0];
        const auto angle = takeAngle(c, argument, degrees);
        if (m[0].containsUnknowns() && (angle != AngleNotation::quantity || hasAngleUnit(c, argument))) {
            if (angle == AngleNotation::quantity) substituteAngleUnits(c, argument, false);
            m.set(symbolicTrig(id, angle), &argument, nullptr);
            return true;
        }
        if (angle == AngleNotation::implicitDegrees) {
            m[0].multiply(MathStructure(c->getDegUnit()));
            m.childUpdated(1);
            return true;
        }
    }
    if (m.isFunction() && m.size() > 0 && m.containsUnknowns()) {
        if (id == FUNCTION_ID_LOG && m.size() == 1 && (isCall(m[0], FUNCTION_ID_EXP) ||
            (m[0].isPower() && m[0][0].isVariable() && m[0][0].variable()->id() == VARIABLE_ID_E))) {
            // Log applies the principal branch after any future substitution.
            static auto log = new SymbolicCall("ln", FUNCTION_ID_LOG, AngleNotation::quantity);
            m.setFunction(log);
            return true;
        }
        if ((id == FUNCTION_ID_LOGN && m.size() == 2) ||
            (m.size() == 1 && m.function()->referenceName() == "log2")) {
            static auto log = new SymbolicCall("log", FUNCTION_ID_LOGN, AngleNotation::quantity, 2);
            if (m.size() == 1) m.addChild(MathStructure(2));
            m.setFunction(log);
            return true;
        }
        if (m.size() == 1 && m.function()->referenceName() == "log10") {
            static auto log = new SymbolicCall("log", FUNCTION_ID_LOGN, AngleNotation::quantity, 1, 10);
            m.setFunction(log);
            return true;
        }
    }
    return changed;
}

static bool containsForwardTrig(const MathStructure &m) {
    if (m.isFunction() && isForwardTrig(m.function()->id())) return true;
    for (size_t i = 0; i < m.size(); ++i) if (containsForwardTrig(m[i])) return true;
    return false;
}

static bool containsScaledSymbolicTrig(Calculator *c, const MathStructure &m) {
    if (m.isFunction() && isForwardTrig(m.function()->id()) && m.size() == 1 && m[0].containsUnknowns()) {
        auto argument = m[0];
        const auto angle = takeAngle(c, argument, false);
        if (angle != AngleNotation::radians && angle != AngleNotation::implicitRadians) return true;
    }
    for (size_t i = 0; i < m.size(); ++i) if (containsScaledSymbolicTrig(c, m[i])) return true;
    return false;
}

static bool hasUnsupportedAngleCalculus(Calculator *c, const MathStructure &m, bool degrees, bool root = true) {
    if (m.size()) {
        if (isCall(m, FUNCTION_ID_INTEGRATE) && containsScaledSymbolicTrig(c, m[0])) return true;
        if (!root && isCall(m, FUNCTION_ID_DIFFERENTIATE) && m[0].containsUnknowns() &&
            containsForwardTrig(m[0]) && (degrees || hasAngleUnit(c, m[0]))) return true;
    }
    for (size_t i = 0; i < m.size(); ++i) if (hasUnsupportedAngleCalculus(c, m[i], degrees, false)) return true;
    return false;
}

static bool containsPreservedCall(const MathStructure &m) {
    if (symbolicCall(m)) return true;
    for (size_t i = 0; i < m.size(); ++i) if (containsPreservedCall(m[i])) return true;
    return false;
}

struct DerivativeAngle {
    MathStructure radians;
    MathStructure authored;
    AngleNotation notation;
};

static bool normalizeDerivativeAngles(Calculator *c, MathStructure &m, const EvaluationOptions &eo, bool degrees,
                                      std::vector<DerivativeAngle> &origins) {
    if (c->aborted()) return false;
    auto original = m.size() == 1 && m.isFunction() && isForwardTrig(m.function()->id())
        ? std::optional<MathStructure>(m[0]) : std::nullopt;
    for (size_t i = 0; i < m.size(); ++i) {
        if (!normalizeDerivativeAngles(c, m[i], eo, degrees, origins)) return false;
        m.childUpdated(i + 1);
    }
    if (!original) return true;
    if (m.function()->id() == FUNCTION_ID_CIS) return false;
    const auto notation = takeAngle(c, *original, degrees);
    auto radians = m[0];
    takeAngle(c, radians, degrees);
    int divisor = 0;
    switch (notation) {
        case AngleNotation::implicitDegrees: case AngleNotation::degrees: divisor = 180; break;
        case AngleNotation::gradians: divisor = 200; break;
        case AngleNotation::turns: divisor = 1; break;
        case AngleNotation::quantity: return false;
        default: break;
    }
    if (divisor) {
        radians.multiply(MathStructure(c->getVariableById(VARIABLE_ID_PI)));
        radians.multiply(Number(divisor == 1 ? 2 : 1, divisor));
    }
    radians.eval(eo);
    origins.push_back({radians, *original, notation});
    radians.multiply(MathStructure(c->getRadUnit()));
    m[0] = radians;
    m.childUpdated(1);
    return !c->aborted();
}

static bool restoreDerivativeAngles(Calculator *c, MathStructure &m, const EvaluationOptions &eo,
                                    const std::vector<DerivativeAngle> &origins, bool bareRadians) {
    if (c->aborted()) return false;
    if (m.isFunction() && m.size() == 1 && isForwardTrig(m.function()->id())) {
        auto argument = m[0];
        auto notation = takeAngle(c, argument, false);
        if (bareRadians && notation == AngleNotation::quantity &&
            argument.replace(MathStructure(c->getRadUnit()), MathStructure(1)))
            notation = AngleNotation::implicitRadians;
        argument.eval(eo);
        if (auto origin = std::find_if(origins.begin(), origins.end(), [&](const auto &item) {
            return item.radians.equals(argument);
        }); origin != origins.end()) {
            notation = origin->notation;
            argument = origin->authored;
            prepareSymbolicCalls(c, argument, notation == AngleNotation::implicitDegrees);
        } else if (notation == AngleNotation::implicitRadians || notation == AngleNotation::radians) {
            // A native derivative can synthesize a new argument in radians.
            notation = bareRadians ? AngleNotation::implicitRadians : AngleNotation::radians;
        }
        m.set(symbolicTrig(m.function()->id(), notation), &argument, nullptr);
        return true;
    }
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (restoreDerivativeAngles(c, m[i], eo, origins, bareRadians)) { m.childUpdated(i + 1); changed = true; }
    }
    return changed;
}

static void displayAngles(Calculator *c, MathStructure &m) {
    if (c->aborted()) return;
    for (size_t i = 0; i < m.size(); ++i) {
        displayAngles(c, m[i]);
        m.childUpdated(i + 1);
    }
    const auto *call = symbolicCall(m);
    if (call && isForwardTrig(call->nativeID) && call->angle != AngleNotation::implicitDegrees && m.size() == 1) {
        if (Unit *unit = angleUnit(c, call->angle)) {
            m[0].multiply(MathStructure(unit));
            m.childUpdated(1);
        }
        if (call->angle == AngleNotation::quantity && substituteAngleUnits(c, m[0], true)) m.childUpdated(1);
    }
}

// Typeset the degree chain factor as one factor instead of dividing the entire product.
static void groupAngleScale(Calculator *c, MathStructure &m) {
    if (c->aborted()) return;
    for (size_t i = 0; i < m.size(); ++i) {
        groupAngleScale(c, m[i]);
        m.childUpdated(i + 1);
    }
    if (m.isDivision() && m[1].isInteger() && m[0].isMultiplication() && m[0].size() >= 2 &&
        m[0][0].isVariable() && m[0][0].variable()->id() == VARIABLE_ID_PI && containsPreservedCall(m[0])) {
        auto numerator = m[0];
        numerator[0].transform(STRUCT_DIVISION, m[1]);
        numerator.childUpdated(1);
        m = std::move(numerator);
    }
}

static bool phaseFits(const MathStructure &value, unsigned &nodes, unsigned depth = 0);

static MathStructure phaseNorm(const MathStructure &x, const MathStructure &y, const EvaluationOptions &eo) {
    MathStructure real(x), imaginary(y);
    real.raise(2);
    imaginary.raise(2);
    real.add(imaginary);
    real.raise(Number(1, 2));
    return evaluated(real, eo);
}

static bool provesPositivePhaseNorm(const MathStructure &x, const MathStructure &y, const MathStructure &norm) {
    if (norm.isUndefined() || norm.isZero() || norm.isInfinity()) return false;
    return norm.representsPositive() ||
        (!norm.isApproximate() && !x.isApproximate() && !y.isApproximate() &&
         (x.representsNonZero() || y.representsNonZero()));
}

// atan2rad is a dimensionless principal phase, independent of the angle setting.
// Its unit-circle exponential can be evaluated exactly without calling atan2.
class RadianPhase final : public MathFunction {
    const bool direction;

public:
    explicit RadianPhase(bool direction = false)
        : MathFunction(direction ? "sangiRadianDirection" : "atan2rad", 2), direction(direction) {}

    ExpressionItem *copy() const override { return new RadianPhase(direction); }

    int calculate(MathStructure &result, const MathStructure &args, const EvaluationOptions &eo) override {
        auto options = eo;
        options.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
        // The arguments are ordinary real expressions in the caller's angle mode.
        auto y = evaluated(args[0], eo), x = evaluated(args[1], eo);
        auto *c = CALCULATOR;
        if (c->aborted() || !runtimeFailure.message.empty() || x.containsUnknowns() || y.containsUnknowns()) return 0;
        if (!x.representsReal() || !y.representsReal() || hasUnit(x) || hasUnit(y) ||
            x.isInfinity() || y.isInfinity()) {
            runtimeFailure = {"atan2rad needs two finite real numbers"};
            return 0;
        }
        if (x.isZero() && y.isZero()) {
            runtimeFailure = {"atan2rad is undefined at the origin", QALC_STATUS_UNDEFINED};
            return 0;
        }
        unsigned nodes = 0;
        if (!phaseFits(x, nodes) || !phaseFits(y, nodes)) {
            runtimeFailure = {"Phase operands exceed the size limit", QALC_STATUS_SIZE_LIMIT};
            return 0;
        }
        if (direction) {
            const auto radius = phaseNorm(x, y, options);
            if (c->aborted()) return 0;
            if (!provesPositivePhaseNorm(x, y, radius)) {
                runtimeFailure = {"Couldn't determine a nonzero magnitude", QALC_STATUS_UNSUPPORTED};
                return 0;
            }
            y.multiply(MathStructure(c->getActiveVariable("i")));
            y.add(x);
            y.divide(radius);
            result.set(y);
        } else {
            MathStructure angle(c->getFunctionById(FUNCTION_ID_ATAN2), &y, &x, nullptr);
            angle.eval(options);
            if (angle.containsFunction(c->getFunctionById(FUNCTION_ID_ATAN)) ||
                angle.containsFunction(c->getFunctionById(FUNCTION_ID_ATAN2))) return 0;
            result.set(angle);
        }
        return 1;
    }
};

static void registerRadianPhase(Calculator *c) {
    c->addFunction(new RadianPhase());
}

// This recognition pass may evaluate small arithmetic to find a rational
// multiple of pi. Leave callbacks and large expressions to the normal path.
static bool smallAngleArithmetic(const MathStructure &m, unsigned &remaining) {
    if (!remaining) return false;
    --remaining;
    if (m.isNumber()) return m.number().isRational() && !m.isApproximate() && !oversizedExact(m, 128);
    if (m.isVariable()) return m.variable()->id() == VARIABLE_ID_PI;
    // The native parser normally encodes division as multiplication by a reciprocal.
    if (m.isPower()) return m[1].isMinusOne() && smallAngleArithmetic(m[0], remaining);
    if (!m.isAddition() && !m.isMultiplication() && !m.isNegate() && !m.isDivision() && !m.isInverse())
        return false;
    for (size_t i = 0; i < m.size(); ++i)
        if (!smallAngleArithmetic(m[i], remaining)) return false;
    return true;
}

static std::optional<MathStructure> exactSpecialTrig(Calculator *c, const MathStructure &call,
                                                     EvaluationOptions eo) {
    if (!call.isFunction() || call.size() != 1) return {};
    const int id = call.function()->id();
    if (id != FUNCTION_ID_SIN && id != FUNCTION_ID_COS && id != FUNCTION_ID_TAN) return {};
    auto magnitude = call[0];
    const auto notation = takeAngle(c, magnitude, eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES);
    if (notation == AngleNotation::quantity) return {};
    const bool radians = notation == AngleNotation::radians || notation == AngleNotation::implicitRadians;
    if (radians && !magnitude.contains(MathStructure(c->getVariableById(VARIABLE_ID_PI)))) return {};
    unsigned remaining = 24;
    if (!smallAngleArithmetic(magnitude, remaining)) return {};
    eo.approximation = APPROXIMATION_EXACT;
    if (indeterminate(magnitude, eo, true)) return {};
    magnitude.eval(eo);
    if (magnitude.isApproximate() || c->aborted()) return {};

    Number multiple;
    if (radians) {
        const auto factor = piMultiple(magnitude);
        if (!factor) return {};
        multiple = *factor;
    } else {
        if (!magnitude.isNumber() || !magnitude.number().isRational()) return {};
        multiple = magnitude.number();
        if (notation == AngleNotation::turns) multiple.multiply(2);
        else multiple.divide(notation == AngleNotation::gradians ? 200 : 180);
    }
    if (!multiple.mod(Number(2))) return {};
    auto denominator = multiple.denominator();
    if (!denominator.equals(5) && !denominator.equals(8) && !denominator.equals(10)) return {};
    int d = denominator.intValue(), n = multiple.numerator().intValue();
    const bool negativeSine = n > d;
    if (negativeSine) n -= d;
    const bool obtuse = 2 * n > d;
    if (obtuse) n = d - n;
    const bool negativeCosine = negativeSine != obtuse;

    const auto root = [](MathStructure base) {
        base.raise(Number(1, 2));
        return base;
    };
    MathStructure result;
    if (d == 8) {
        // Native tangent already has the simpler sqrt(2) ± 1 form.
        if (id == FUNCTION_ID_TAN) return {};
        auto radical = root(MathStructure(2));
        if ((n == 1) != (id == FUNCTION_ID_COS)) radical.negate();
        radical.add(MathStructure(2));
        result = root(radical);
        result.divide(MathStructure(2));
    } else if (id == FUNCTION_ID_TAN) {
        auto radical = root(MathStructure(5));
        radical.multiply(Number(n == 1 ? -2 : 2, d == 5 ? 1 : 5));
        radical.add(MathStructure(d == 5 ? 5 : 1));
        result = root(radical);
    } else {
        // Reduce sine to cosine of the complementary angle.
        if (id == FUNCTION_ID_SIN) {
            if (d == 5) { n = 5 - 2 * n; d = 10; }
            else { n = (5 - n) / 2; d = 5; }
        }
        auto radical = root(MathStructure(5));
        if (d == 5) {
            radical.add(MathStructure(n == 1 ? 1 : -1));
            result = std::move(radical);
        } else {
            radical.multiply(Number(n == 1 ? 2 : -2));
            radical.add(MathStructure(10));
            result = root(radical);
        }
        result.divide(MathStructure(4));
    }
    const bool negative = id == FUNCTION_ID_SIN ? negativeSine :
        id == FUNCTION_ID_COS ? negativeCosine : negativeSine != negativeCosine;
    if (negative) result.negate();
    return result;
}

static bool normalizeCalls(Calculator *c, MathStructure &m, const EvaluationOptions &eo) {
    if (c->aborted()) return false;
    bool changed = false;
    for (size_t i = finiteRangeCall(m) ? 1 : 0; i < m.size(); ++i) {
        if (normalizeCalls(c, m[i], eo)) { m.childUpdated(i + 1); changed = true; }
    }
    if (m.isFunction() && m.size() == 1 && m[0].isVector() && !m[0].isMatrix()) {
        const auto &name = m.function()->referenceName();
        const int id = m.function()->id();
        const size_t arity = name == "egcd" ? 2 : (id == FUNCTION_ID_DIVISORS || id == FUNCTION_ID_TOTIENT) ? 1 : 0;
        if (arity != 0 && m[0].size() == arity) {
            const MathStructure packed(m[0]);
            m.delChild(1);
            for (size_t i = 0; i < arity; ++i) m.addChild(packed[i]);
            changed = true;
        }
    }
    if (auto exact = exactSpecialTrig(c, m, eo)) {
        m = std::move(*exact);
        return true;
    }
    const bool gcd = isCall(m, FUNCTION_ID_GCD);
    if ((gcd || isCall(m, FUNCTION_ID_LCM)) && m.size() >= 2) {
        std::vector<Number> values;
        for (size_t i = 0; i < m.size(); ++i) {
            const auto value = evaluated(m[i], eo);
            if (!value.isNumber() || !value.number().isRational()) return changed;
            values.push_back(value.number());
        }
        if (std::any_of(values.begin(), values.end(), [](const Number &n) { return n.isZero(); })) {
            Number result;
            if (gcd) for (const auto &value : values) {
                if (result.isZero()) result = value;
                else if (!value.isZero()) result.gcd(value);
            }
            result.abs();
            m.set(result);
            return true;
        }
    }
    if (isCall(m, FUNCTION_ID_FACTORIAL) && m.size() == 1 && !m[0].containsUnknowns()) {
        auto n = evaluated(m[0], eo);
        if (n.isNumber() && !n.isInteger()) {
            n.number().add(1);
            m.set(c->getFunctionById(FUNCTION_ID_GAMMA), &n, nullptr);
            return true;
        }
    }
    if (isCall(m, FUNCTION_ID_CIS) && m.size() == 1 &&
        eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES && !hasUnit(m[0])) {
        m[0].multiply(MathStructure(c->getDegUnit()));
        m.childUpdated(1);
        return true;
    }
    if (isCall(m, FUNCTION_ID_EXP) && m.size() == 1 && m[0].isMultiplication() && m[0].size() == 2) {
        for (size_t i = 0; i < 2; ++i) {
            const auto &phase = m[0][i], &factor = m[0][1-i];
            if (phase.isFunction() && phase.size() == 2 && phase.function() == c->getActiveFunction("atan2rad") &&
                !phase.containsUnknowns() &&
                ((factor.isNumber() && factor.number().isI()) ||
                 (factor.isVariable() && factor.variable() == c->getActiveVariable("i")))) {
                static auto *direction = new RadianPhase(true);
                MathStructure x(phase[1]), y(phase[0]);
                m.set(direction, &y, &x, nullptr);
                return true;
            }
        }
    }
    if (isCall(m, FUNCTION_ID_ATAN2) && m.size() == 2) {
        auto x = evaluated(m[1], eo), y = evaluated(m[0], eo);
        if (x.representsReal() && y.representsReal() && !(x.isZero() && y.isZero())) {
            y.multiply(MathStructure(c->getActiveVariable("i")));
            x.add(y);
            MathStructure arg(c->getFunctionById(FUNCTION_ID_ARG), &x, nullptr);
            auto radians = eo;
            if (eo.parse_options.angle_unit != ANGLE_UNIT_DEGREES)
                radians.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
            MathStructure angle = evaluated(arg, radians);
            if (angle.containsType(STRUCT_FUNCTION)) {
                radians.approximation = APPROXIMATION_APPROXIMATE;
                angle = evaluated(arg, radians);
            }
            if (angle.representsReal() && !hasUnit(angle)) {
                if (eo.parse_options.angle_unit != ANGLE_UNIT_DEGREES)
                    angle.multiply(MathStructure(c->getRadUnit()));
                m.set(angle);
                return true;
            }
        }
    }
    return changed;
}

static bool exactFibonacci(MathStructure &m, MathFunction *function, const EvaluationOptions &eo, bool &oversized) {
    if (m.isFunction() && m.function() == function && m.size() == 1) {
        const auto index = evaluated(m[0], eo);
        if (!exactInteger(index)) return false;
        const mpz_class n = abs(mpz_class(integer(index.number())));
        if (n > 1000000) { oversized = true; return false; }
        mpz_class value;
        mpz_fib_ui(value.get_mpz_t(), n.get_ui());
        if (index.number().isNegative() && n % 2 == 0) value = -value;
        m.set(number(value));
        return true;
    }
    bool changed = false;
    for (size_t i = finiteRangeCall(m) ? 1 : 0; i < m.size() && !oversized; ++i) {
        if (exactFibonacci(m[i], function, eo, oversized)) { m.childUpdated(i + 1); changed = true; }
    }
    return changed;
}

struct DomainFailure {
    std::string message;
    QalcStatusCode status = QALC_STATUS_ERROR;
};

static DomainFailure domainFailure(const MathStructure &m, Calculator *c, const EvaluationOptions &eo, const MathStructure *source) {
    if (m.isFunction() && !m.containsUnknowns()) {
        switch (m.function()->id()) {
            case FUNCTION_ID_MOD: case FUNCTION_ID_REM:
                if (m.size() == 2 && m[1].isZero()) return {"Can't take mod 0", QALC_STATUS_UNDEFINED};
                break;
            case FUNCTION_ID_ATAN2:
                return {"atan2 is undefined at the origin", m.size() == 2 && m[0].isZero() && m[1].isZero()
                    ? QALC_STATUS_UNDEFINED : QALC_STATUS_ERROR};
            case FUNCTION_ID_TAN: {
                if (source && isCall(*source, FUNCTION_ID_TAN) && source->size() == 1) {
                    auto exact = eo;
                    exact.approximation = APPROXIMATION_EXACT;
                    c->beginTemporaryStopMessages();
                    const MathStructure cosine(c->getFunctionById(FUNCTION_ID_COS), &(*source)[0], nullptr);
                    const bool pole = evaluated(cosine, exact).isZero();
                    c->endTemporaryStopMessages(false);
                    if (pole) return {"tan is undefined at this angle", QALC_STATUS_UNDEFINED};
                }
                return {"tan is undefined at this angle"};
            }
            case FUNCTION_ID_ZETA:
                return {"zeta is undefined at 1", m.size() && m[0].isOne() && (m.size() == 1 || m[1].isOne())
                    ? QALC_STATUS_UNDEFINED : QALC_STATUS_ERROR};
            case FUNCTION_ID_FACTORIAL:
                return {"Factorial is undefined here", m.size() == 1 && exactInteger(m[0]) && m[0].number().isNegative()
                    ? QALC_STATUS_UNDEFINED : QALC_STATUS_ERROR};
            case FUNCTION_ID_GAMMA:
                return {"Gamma is undefined here", m.size() == 1 && exactInteger(m[0]) && !m[0].number().isPositive()
                    ? QALC_STATUS_UNDEFINED : QALC_STATUS_ERROR};
            case FUNCTION_ID_LIMIT: return {"Couldn't find this limit"};
            case FUNCTION_ID_TOTIENT:
                if (m.size()) return {divisorError(m[0], "phi")};
                break;
        }
        const auto &name = m.function()->referenceName();
        if (name == "fibonacci") return {"Couldn't calculate this Fibonacci number"};
        if ((name == "dsum" || name == "dcount") && m.size()) return {divisorError(m[0], name == "dsum" ? "σ" : "d")};
        if (name == "crt") return {"Couldn't solve these congruences"};
        if (name == "eig") return {"Couldn't find the eigenvalues of this matrix"};
        if (name == "null") return {"Couldn't find the null space of this matrix"};
        if (name == "clz" || name == "ctz") return {name + " needs an integer that fits the bit width"};
        if (name == "egcd") return {"egcd needs two integers"};
    }
    for (size_t i = 0; i < m.size(); ++i) {
        if (auto error = domainFailure(m[i], c, eo, source == &m ? &m[i] : nullptr); !error.message.empty()) return error;
    }
    return {};
}

// Exact rational arithmetic handles ties that a fixed-precision enclosure
// cannot resolve, such as x = 1/3 at the rational endpoint 1/3.
static std::optional<mpq_class> bracketRational(const MathStructure &m, const MathStructure &variable,
                                                const mpq_class *point, unsigned &remaining, unsigned depth = 0) {
    if (!remaining || depth >= 24 || CALCULATOR->aborted()) return {};
    --remaining;
    if (point && m.equals(variable)) return *point;
    if (isExactRational(m) && !oversizedExact(m, 4096)) return mpq_class(m.number().internalRational());
    if (!m.size() || !(m.isAddition() || m.isMultiplication() || m.isDivision() || m.isPower() ||
                       m.isInverse() || m.isNegate() || isCall(m, FUNCTION_ID_ABS))) return {};
    auto first = bracketRational(m[0], variable, point, remaining, depth + 1);
    if (!first) return {};
    auto &q = *first;
    if (m.isNegate()) q = -q;
    else if (isCall(m, FUNCTION_ID_ABS)) q = abs(q);
    else if (m.isInverse()) {
        if (q == 0) return {};
        q = 1 / q;
    }
    for (size_t i = 1; i < m.size(); ++i) {
        auto other = bracketRational(m[i], variable, point, remaining, depth + 1);
        if (!other) return {};
        if (m.isAddition()) q += *other;
        else if (m.isMultiplication()) q *= *other;
        else if (m.isDivision()) {
            if (*other == 0) return {};
            q /= *other;
        } else {
            if (other->get_den() != 1 || abs(*other) > 128 || (q == 0 && *other <= 0)) return {};
            const long exponent = other->get_num().get_si();
            if (exponent < 0) q = 1 / q;
            mpz_pow_ui(mpq_numref(q.get_mpq_t()), mpq_numref(q.get_mpq_t()), std::abs(exponent));
            mpz_pow_ui(mpq_denref(q.get_mpq_t()), mpq_denref(q.get_mpq_t()), std::abs(exponent));
        }
        if (mpz_sizeinbase(mpq_numref(q.get_mpq_t()), 2) > 4096 ||
            mpz_sizeinbase(mpq_denref(q.get_mpq_t()), 2) > 4096) return {};
    }
    return first;
}

// Only outward-rounded operations on known inputs enter the enclosure. Rounded
// qalc results are not bounds, and unsupported structures stay undecidable.
class ComparisonEnclosure {
    Calculator *calculator;
    bool authored;
    const MathStructure *variable = nullptr;
    arb_srcptr interval = nullptr;
    const mpq_class *lower = nullptr, *upper = nullptr;
    bool degrees = false;
    bool forQuadrature = false;
    unsigned remaining = 128;

public:
    static constexpr slong precision = 167;  // 50 decimal digits
    struct Ball {
        arb_t value;
        Ball() { arb_init(value); }
        ~Ball() { arb_clear(value); }
    };

private:
    slong workPrecision = precision;

    static bool withinBudget(const arb_t value) {
        Ball limit, magnitude;
        arb_abs(magnitude.value, value);
        arb_set_ui(limit.value, 4096);
        return arb_le(magnitude.value, limit.value);
    }

    bool affineInVariable(const MathStructure &m) const {
        if (m.equals(*variable) || !m.contains(*variable)) return true;
        if (m.isDivision()) return !m[1].contains(*variable) && affineInVariable(m[0]);
        if (!(m.isAddition() || m.isMultiplication() || m.isNegate())) return false;
        unsigned dependent = 0;
        for (size_t i = 0; i < m.size(); ++i) {
            if (!m[i].contains(*variable)) continue;
            if ((m.isMultiplication() && ++dependent > 1) || !affineInVariable(m[i])) return false;
        }
        return true;
    }

    // Arb balls can extend slightly outside their input endpoints. Preserve a
    // proved nonnegative real branch for sqrt even when an endpoint is zero.
    bool nonnegative(const MathStructure &m) const {
        if (!lower || !upper) return false;
        if (m.equals(*variable)) return *lower >= 0;
        if (m.isPower() && m.size() == 2 && exactInteger(m[1]) && m[1].number().isEven())
            return true; // The base and the power have already passed enclosure.
        if (!affineInVariable(m)) return false;
        unsigned nodes = 128;
        const auto a = bracketRational(m, *variable, lower, nodes);
        const auto b = bracketRational(m, *variable, upper, nodes);
        return a && b && *a >= 0 && *b >= 0;
    }

    // x^x extends continuously to 1 at zero and has one interior
    // extremum, the minimum at 1/e. Avoid a dependency between x and log(x).
    bool selfPower(arb_t out) const {
        Ball a, b, minimum;
        auto at = [this](arb_t value, const mpq_class &point) {
            if (point == 0) { arb_one(value); return; }
            fmpq_t rational;
            fmpq_init(rational);
            fmpq_set_mpq(rational, point.get_mpq_t());
            arb_set_fmpq(value, rational, workPrecision);
            fmpq_clear(rational);
            arb_pow(value, value, value, workPrecision);
        };
        at(a.value, *lower);
        at(b.value, *upper);
        arb_union(out, a.value, b.value, workPrecision);
        arb_const_e(minimum.value, workPrecision);
        arb_inv(minimum.value, minimum.value, workPrecision);
        if (arb_overlaps(interval, minimum.value)) {
            arb_neg(minimum.value, minimum.value);
            arb_exp(minimum.value, minimum.value, workPrecision);
            arb_union(out, out, minimum.value, workPrecision);
        }
        return arb_is_finite(out);
    }

    bool read(const MathStructure &m, arb_t out, unsigned depth) {
        if (!remaining || depth >= 24 || calculator->aborted()) return false;
        --remaining;
        if (interval && m.equals(*variable)) {
            arb_set(out, interval);
            return true;
        }
        if (authored && m.isNumber() && m.number().isReal() && m.number().isInterval()) {
            arb_set_interval_mpfr(out, m.number().internalLowerFloat(), m.number().internalUpperFloat(), workPrecision);
            return arb_is_finite(out);
        }
        if (m.isNumber() && m.number().isRational() && m.number().isReal() && !m.isApproximate() &&
            !oversizedExact(m, 4096)) {
            fmpq_t fraction;
            fmpq_init(fraction);
            fmpq_set_mpq(fraction, m.number().internalRational());
            arb_set_fmpq(out, fraction, workPrecision);
            fmpq_clear(fraction);
            return true;
        }
        if (m.isVariable() && m.variable()->id() == VARIABLE_ID_PI) {
            arb_const_pi(out, workPrecision);
            return true;
        }
        if (m.isVariable() && m.variable()->id() == VARIABLE_ID_E) {
            arb_const_e(out, workPrecision);
            return true;
        }
        if (m.size() == 0) return false;
        const auto *preserved = variable ? symbolicCall(m) : nullptr;
        const int function = preserved ? preserved->nativeID : m.isFunction() ? m.function()->id() : 0;
        if (isForwardTrig(function) && m.size() == 1) {
            MathStructure magnitude;
            auto angle = angleQuantity(calculator, m[0], &magnitude);
            if (variable) {
                magnitude = m[0];
                angle = preserved && preserved->angle != AngleNotation::quantity ? preserved->angle
                    : takeAngle(calculator, magnitude, degrees);
                if (angle == AngleNotation::implicitDegrees) angle = AngleNotation::degrees;
                if (angle == AngleNotation::implicitRadians) angle = AngleNotation::radians;
            }
            if (angle && *angle != AngleNotation::radians && *angle != AngleNotation::degrees &&
                *angle != AngleNotation::turns && *angle != AngleNotation::gradians) return false;
            if (!read(angle ? magnitude : m[0], out, depth + 1)) return false;
            if (angle && *angle != AngleNotation::radians) {
                Ball pi;
                arb_const_pi(pi.value, workPrecision);
                arb_mul(out, out, pi.value, workPrecision);
                switch (*angle) {
                    case AngleNotation::degrees: arb_div_ui(out, out, 180, workPrecision); break;
                    case AngleNotation::turns: arb_mul_2exp_si(out, out, 1); break;
                    case AngleNotation::gradians: arb_div_ui(out, out, 200, workPrecision); break;
                    default: return false;
                }
            }
            if (!withinBudget(out)) return false;
            if (function == FUNCTION_ID_SIN) arb_sin(out, out, workPrecision);
            else if (function == FUNCTION_ID_COS) arb_cos(out, out, workPrecision);
            else if (function == FUNCTION_ID_TAN) arb_tan(out, out, workPrecision);
            else return false;
            return arb_is_finite(out);
        }
        if (forQuadrature && interval && lower && upper && *lower >= 0 && m.isPower() &&
            m[0].equals(*variable) && m[1].equals(*variable)) return selfPower(out);
        if (!read(m[0], out, depth + 1)) return false;
        if (m.isAddition() || m.isMultiplication()) {
            Ball part;
            for (size_t i = 1; i < m.size(); ++i) {
                if (!read(m[i], part.value, depth + 1)) return false;
                if (m.isAddition()) arb_add(out, out, part.value, workPrecision);
                else arb_mul(out, out, part.value, workPrecision);
            }
        } else if (function == FUNCTION_ID_INTERVAL && authored &&
                   (m.size() == 2 || (m.size() == 3 && m[2].isZero() && !m[2].isApproximate()))) {
            Ball second;
            if (!read(m[1], second.value, depth + 1)) return false;
            arb_union(out, out, second.value, workPrecision);
        } else if (m.size() == 2 && (m.isDivision() || m.isPower() || function == FUNCTION_ID_LOGN)) {
            Ball second;
            if (!read(m[1], second.value, depth + 1)) return false;
            if (m.isDivision()) arb_div(out, out, second.value, workPrecision);
            else if (m.isPower()) {
                // Avoid argument reduction and exponent work on huge inputs.
                if (!withinBudget(second.value)) return false;
                if (variable && arb_contains_zero(out) && !arb_is_positive(second.value)) return false;
                if (exactInteger(m[1]) && m[1].number().isPositive() && !m[1].number().isGreaterThan(4096))
                    arb_pow_ui(out, out, m[1].number().uintValue(), workPrecision);
                else if (variable && arb_is_exact(second.value) && arf_cmp_d(arb_midref(second.value), 0.5) == 0 &&
                    !arb_is_nonnegative(out) && nonnegative(m[0])) arb_sqrtpos(out, out, workPrecision);
                else arb_pow(out, out, second.value, workPrecision);
            } else {
                arb_log(out, out, workPrecision);
                arb_log(second.value, second.value, workPrecision);
                arb_div(out, out, second.value, workPrecision);
            }
        } else if (m.size() == 1) {
            if (m.isNegate()) arb_neg(out, out);
            else if (m.isInverse()) arb_inv(out, out, workPrecision);
            else if (function == FUNCTION_ID_SQRT) {
                if (variable && !arb_is_nonnegative(out) && nonnegative(m[0]))
                    arb_sqrtpos(out, out, workPrecision);
                else arb_sqrt(out, out, workPrecision);
            }
            else if (function == FUNCTION_ID_LOG) arb_log(out, out, workPrecision);
            else if (m.isFunction() && (m.function() == calculator->getActiveFunction("log10") ||
                                                    m.function() == calculator->getActiveFunction("log2"))) {
                const auto base = m.function() == calculator->getActiveFunction("log10") ? 10 : 2;
                arb_log_base_ui(out, out, base, workPrecision);
            }
            else if (!variable && function == FUNCTION_ID_ERF && withinBudget(out))
                arb_hypgeom_erf(out, out, workPrecision);
            else if (function == FUNCTION_ID_EXP) {
                if (!withinBudget(out)) return false;
                arb_exp(out, out, workPrecision);
            } else if (variable && function == FUNCTION_ID_ABS) arb_abs(out, out);
            else if (variable && function == FUNCTION_ID_ATAN && !degrees) arb_atan(out, out, workPrecision);
            else if (variable && function == FUNCTION_ID_ASINH) arb_asinh(out, out, workPrecision);
            else if (variable && function == FUNCTION_ID_SINH && withinBudget(out)) arb_sinh(out, out, workPrecision);
            else if (variable && function == FUNCTION_ID_COSH && withinBudget(out)) arb_cosh(out, out, workPrecision);
            else if (variable && function == FUNCTION_ID_TANH && withinBudget(out)) arb_tanh(out, out, workPrecision);
            else return false;
        } else return false;
        return arb_is_finite(out);
    }

public:
    explicit ComparisonEnclosure(Calculator *c, bool authored = true, slong bits = precision)
        : calculator(c), authored(authored), workPrecision(bits) {}
    ComparisonEnclosure(Calculator *c, const MathStructure &variable, bool degrees, arb_srcptr interval = nullptr,
                        const mpq_class *lower = nullptr, const mpq_class *upper = nullptr, bool forQuadrature = false)
        : calculator(c), authored(false), variable(&variable), interval(interval), lower(lower), upper(upper),
          degrees(degrees), forQuadrature(forQuadrature) {}

    bool bound(const MathStructure &expression, arb_t out) { return read(expression, out, 0); }

    bool encloses(const MathStructure &expression) {
        Ball ball;
        return bound(expression, ball.value);
    }

    std::optional<bool> prove(const MathStructure &lhs, const MathStructure &rhs, ComparisonType relation) {
        Ball difference, other;
        if (!bound(lhs, difference.value) || !bound(rhs, other.value)) return {};
        arb_sub(difference.value, difference.value, other.value, precision);
        const auto nonzero = !arb_contains_zero(difference.value);
        switch (relation) {
            case COMPARISON_EQUALS:
            case COMPARISON_NOT_EQUALS:
                if (nonzero || arb_is_zero(difference.value))
                    return nonzero == (relation == COMPARISON_NOT_EQUALS);
                break;
            case COMPARISON_LESS:
                if (arb_is_negative(difference.value)) return true;
                if (arb_is_nonnegative(difference.value)) return false;
                break;
            case COMPARISON_GREATER:
                if (arb_is_positive(difference.value)) return true;
                if (arb_is_nonpositive(difference.value)) return false;
                break;
            case COMPARISON_EQUALS_LESS:
                if (arb_is_nonpositive(difference.value)) return true;
                if (arb_is_positive(difference.value)) return false;
                break;
            case COMPARISON_EQUALS_GREATER:
                if (arb_is_nonnegative(difference.value)) return true;
                if (arb_is_negative(difference.value)) return false;
                break;
        }
        return {};
    }
};

struct ComparisonDecision {
    std::optional<bool> value;
    DomainFailure failure;
};

static DomainFailure comparisonOperandDomain(Calculator *c, const MathStructure &m, const EvaluationOptions &exact) {
    if (c->aborted() || rewriteScopeBoundary(m)) return {};
    for (size_t i = 0; i < m.size(); ++i) {
        auto error = comparisonOperandDomain(c, m[i], exact);
        if (!error.message.empty()) return error;
    }
    if (!m.isFunction() || m.containsUnknowns()) return {};
    const auto id = m.function()->id();
    if (id == FUNCTION_ID_TAN || id == FUNCTION_ID_ATAN2 || id == FUNCTION_ID_ZETA ||
        id == FUNCTION_ID_GAMMA || id == FUNCTION_ID_FACTORIAL) {
        const auto value = evaluated(m, exact);
        const auto failure = domainFailure(value, c, exact, &m);
        if (failure.status == QALC_STATUS_UNDEFINED) return failure;
    }
    if (dynamic_cast<const NormalProbability *>(m.function()) && m.size() == 3) {
        const auto positive = ComparisonEnclosure(c).prove(m[2], MathStructure(0), COMPARISON_GREATER);
        if (positive == false) return {m.function()->referenceName() + " needs σ > 0"};
    }
    if (auto *distribution = dynamic_cast<const Distribution *>(m.function())) {
        MathStructure args;
        args.clearVector();
        for (size_t i = 0; i < m.size(); ++i) args.addChild(m[i]);
        distribution->checkDomain(args, exact);
        if (!runtimeFailure.message.empty()) return {runtimeFailure.message, runtimeFailure.status};
    }
    return {};
}

static ComparisonDecision decideComparison(Calculator *c, const MathStructure &comparison, EvaluationOptions exact) {
    if (c->aborted()) return {};
    if (comparison.isLogicalNot() && comparison.size() == 1) {
        auto decision = decideComparison(c, comparison[0], exact);
        if (decision.value) decision.value = !*decision.value;
        return decision;
    }
    if (comparison.isLogicalAnd() || comparison.isLogicalOr() || comparison.isLogicalXor()) {
        const bool conjunction = comparison.isLogicalAnd(), disjunction = comparison.isLogicalOr();
        bool result = conjunction, uncertain = false;
        for (size_t i = 0; i < comparison.size(); ++i) {
            const auto child = decideComparison(c, comparison[i], exact);
            if (!child.failure.message.empty()) return child;
            if (!child.value) uncertain = true;
            else if (conjunction) result &= *child.value;
            else if (disjunction) result |= *child.value;
            else result ^= *child.value;
        }
        if (!uncertain || (conjunction && !result) || (disjunction && result)) return {result, {}};
        return {};
    }
    if (comparison.isNumber() && !comparison.isApproximate() && (comparison.isZero() || comparison.isOne()))
        return {comparison.isOne(), {}};
    if (!comparison.isComparison() || comparison.size() != 2) return {};
    exact.approximation = APPROXIMATION_EXACT;
    exact.test_comparisons = -1;  // Disable libqalculate's internal numeric retry.
    c->beginTemporaryStopMessages();
    for (size_t i = 0; i < 2; ++i) {
        auto failure = comparisonOperandDomain(c, comparison[i], exact);
        if (!failure.message.empty()) {
            c->endTemporaryStopMessages(false);
            return {{}, failure};
        }
    }
    const auto lhs = evaluated(comparison[0], exact);
    const auto rhs = evaluated(comparison[1], exact);
    std::vector<CalculatorMessage> diagnostics;
    c->endTemporaryStopMessages(false, &diagnostics);
    if (c->aborted() || !runtimeFailure.message.empty()) return {};
    for (const auto *operand : {&lhs, &rhs}) {
        if (operand->isUndefined()) return {{}, {"Undefined", QALC_STATUS_UNDEFINED}};
        const auto failure = domainFailure(*operand, c, exact, nullptr);
        if (failure.status == QALC_STATUS_UNDEFINED) return {{}, failure};
    }
    for (auto &diagnostic : diagnostics) {
        if (diagnostic.message().rfind("Division by zero", 0) == 0)
            return {{}, {"Undefined", QALC_STATUS_UNDEFINED}};
        if (diagnostic.type() == MESSAGE_ERROR) return {{}, {diagnostic.message()}};
    }
    if (!lhs.isApproximate() && !rhs.isApproximate() && comparison[0].equals(comparison[1]) &&
        lhs.containsType(STRUCT_FUNCTION)) {
        // Reflexivity needs a defined point value. Entire trig/exp functions
        // at a free symbol also denote the same value wherever substituted.
        const auto &operand = comparison[0];
        const auto *preserved = symbolicCall(operand);
        const int id = preserved ? preserved->nativeID : operand.isFunction() ? operand.function()->id() : 0;
        const bool entire = operand.size() == 1 && operand[0].containsUnknowns() &&
            (operand[0].isSymbolic() || operand[0].isVariable()) &&
            (id == FUNCTION_ID_SIN || id == FUNCTION_ID_COS || id == FUNCTION_ID_EXP);
        if (entire || ComparisonEnclosure(c, false).encloses(operand)) {
            const auto type = comparison.comparisonType();
            return {type == COMPARISON_EQUALS || type == COMPARISON_EQUALS_LESS ||
                    type == COMPARISON_EQUALS_GREATER, {}};
        }
    }
    if (!lhs.isApproximate() && !rhs.isApproximate() &&
        !lhs.containsType(STRUCT_FUNCTION) && !rhs.containsType(STRUCT_FUNCTION) &&
        !comparison[0].containsFunction(c->getFunctionById(FUNCTION_ID_INTERVAL)) &&
        !comparison[1].containsFunction(c->getFunctionById(FUNCTION_ID_INTERVAL))) {
        MathStructure relation(comparison);
        relation[0] = lhs;
        relation[1] = rhs;
        relation.childrenUpdated();
        c->beginTemporaryStopMessages();
        const auto result = evaluated(relation, exact);
        const auto errors = c->endTemporaryStopMessages(static_cast<int *>(nullptr));
        if (c->aborted() || !runtimeFailure.message.empty()) return {};
        if (!errors && !result.isApproximate() && (result.isZero() || result.isOne()))
            return {result.isOne(), {}};
    }
    auto proof = ComparisonEnclosure(c).prove(comparison[0], comparison[1], comparison.comparisonType());
    if (!proof && !lhs.isApproximate() && !rhs.isApproximate())
        proof = ComparisonEnclosure(c, false).prove(lhs, rhs, comparison.comparisonType());
    return {proof, {}};
}

static double sample(const MathStructure &expression, const MathStructure &variable, double x, EvaluationOptions eo) {
    Number point;
    point.setFloat(x);
    MathStructure value(expression);
    value.replace(variable, MathStructure(point));
    eo.approximation = APPROXIMATION_APPROXIMATE;
    eo.allow_complex = false;
    value.eval(eo);
    if (hasUnit(value) && value.replace(MathStructure(CALCULATOR->getRadUnit()), MathStructure(1))) value.eval(eo);
    if (!value.isNumber() || !value.number().isReal() || value.isInfinity()) return std::nan("");
    return value.number().floatValue();
}

static constexpr int rootRange = 20;

static MathStructure numericRoots(Calculator *c, const MathStructure &equation, const MathStructure &variable,
                                  const EvaluationOptions &eo, bool &sampled, int digits) {
    auto residual = [&](double x) {
        return sample(equation[0], variable, x, eo) - sample(equation[1], variable, x, eo);
    };
    MathStructure roots;
    roots.clearVector();
    auto add = [&](double x) {
        if (std::abs(x) > rootRange) return;
        const double f = std::abs(residual(x));
        const double local = std::min(std::abs(residual(x - 1e-6)), std::abs(residual(x + 1e-6)));
        if (local == 0 || (f != 0 && !(f < std::min(1e-9, local * 1e-4)))) return;
        for (size_t i = 0; i < roots.size(); ++i)
            if (std::abs(roots[i].number().floatValue() - x) < 1e-8) return;
        Number root;
        root.setFloat(x);
        root.setPrecision(digits);
        root.setApproximate();
        roots.addChild(MathStructure(root));
    };

    constexpr int steps = rootRange * 16;  // Sample every 1/8 before refining brackets.
    std::vector<double> values;
    for (int i = 0; i <= steps && !c->aborted(); ++i) values.push_back(residual(-rootRange + i / 8.0));
    if (c->aborted()) return roots;
    const auto finite = std::count_if(values.begin(), values.end(), [](double f) { return std::isfinite(f); });
    const auto zeros = std::count(values.begin(), values.end(), 0.0);
    sampled = finite > 0;
    if (!sampled || zeros == finite || zeros > 2 * rootRange) return roots;
    for (int i = 0; i <= steps && !c->aborted(); ++i) {
        const double x = -rootRange + i / 8.0;
        if (values[i] == 0) add(x);
        if (i == 0 || !std::isfinite(values[i - 1]) || !std::isfinite(values[i])) continue;
        if (values[i] != 0 && values[i - 1] != 0 && std::signbit(values[i]) != std::signbit(values[i - 1])) {
            double lo = x - 0.125, hi = x, low = values[i - 1];
            for (int j = 0; j < 48 && !c->aborted(); ++j) {
                const double mid = (lo + hi) / 2, f = residual(mid);
                if (!std::isfinite(f)) break;
                if (f == 0 || hi - lo < 1e-13) { add(mid); break; }
                if (std::signbit(f) == std::signbit(low)) { lo = mid; low = f; }
                else hi = mid;
            }
        }
        if (i == steps || values[i] == 0 || !(std::abs(values[i]) < std::abs(values[i - 1]) &&
                                             std::abs(values[i]) < std::abs(values[i + 1]))) continue;
        // Refine local minima of the residual to catch roots that touch the axis.
        double seed = x;
        for (int j = 0; j < 48 && !c->aborted(); ++j) {
            constexpr double h = 1e-5;
            const double f = residual(seed);
            if (f == 0) { add(seed); break; }
            const double step = f * (2 * h) / (residual(seed + h) - residual(seed - h));
            if (!std::isfinite(step) || std::abs(seed - step - x) > 0.125) break;
            seed -= step;
            if (std::abs(step) < 1e-12) { add(seed); break; }
        }
    }
    return roots;
}

static std::string integrationError(double error, const std::string &shown) {
    const auto e = shown.find('E');
    const auto dot = shown.find('.');
    const auto end = e == std::string::npos ? shown.size() : e;
    const auto decimals = dot == std::string::npos ? 0 : static_cast<int>(end - dot - 1);
    int scale = 0;
    if (e != std::string::npos) {
        const auto exponent = shown.substr(e + 1);
        scale = exponent.rfind("−", 0) == 0
            ? -std::atoi(exponent.c_str() + std::strlen("−")) : std::atoi(exponent.c_str());
    }
    // Account for both the evaluator's uncertainty and rounding to the last shown digit.
    error += 0.5 * std::pow(10., scale - decimals);
    if (!std::isfinite(error) || error <= 0) return {};
    const auto exponent = std::to_string(static_cast<int>(std::floor(std::log10(error))) + 1);
    std::string note = "estimated error < 10";
    const char *digits[] = {"⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹"};
    for (char digit : exponent) note += digit == '-' ? "⁻" : digits[digit - '0'];
    return note;
}

static MathStructure integrationVariable(Calculator *c, const MathStructure &call) {
    if (call.size() > 3 && (call[3].isSymbolic() ||
        (call[3].isVariable() && !call[3].variable()->isKnown()))) return call[3];
    return MathStructure(c->getActiveVariable("x"));
}

static MathStructure integralEndpoint(const MathStructure &bound, const EvaluationOptions &eo) {
    auto exact = evaluated(bound, eo);
    if (exact.isNumber() || !exact.representsReal() || exact.containsUnknowns() || symbolic(exact) || hasUnit(exact))
        return exact;
    auto numeric = eo;
    numeric.approximation = APPROXIMATION_APPROXIMATE;
    auto endpoint = evaluated(exact, numeric);
    if (endpoint.isNumber() && endpoint.isApproximate() && !endpoint.number().isInterval())
        endpoint.number().precisionToInterval();
    return endpoint;
}

static std::string plot(Calculator *c, const MathStructure &parsed, const EvaluationOptions &eo,
                        bool &out_of_range, bool &dropped) {
    if (parsed.isUndefined() || (parsed.isVector() && !parsed.size())) return {};
    const MathStructure x(c->getActiveVariable("x"));
    std::string json = "[\"plot\"";
    for (size_t i = 0; i < (parsed.isVector() ? parsed.size() : 1) && !c->aborted(); ++i) {
        auto expression = parsed.isVector() ? parsed[i] : parsed;
        normalizeCalls(c, expression, eo);
        const auto start = json.size();
        bool too_large = false;
        auto value = [&](double t) { return sample(expression, x, t, eo); };
        bool connected = false, has_curve = false;
        json += ",[";
        quote(json, std::to_string(i));
        auto append = [&](double x, double y) {
            if (std::abs(y) > 1e10) too_large = true;
            if (!std::isfinite(y) || std::abs(y) > 1e10) { connected = false; return; }
            if (!connected) json += ",null";
            else has_curve = true;
            char point[96];
            std::snprintf(point, sizeof(point), ",[%.17g,%.17g]", x, y);
            json += point;
            connected = true;
        };
        std::function<void(double, double, double, double, int)> refine;
        refine = [&](double a, double fa, double b, double fb, int depth) {
            if (c->aborted()) return;
            const double mid = (a + b) / 2, fm = value(mid);
            const double scale = std::max({1e-300, std::abs(fa), std::abs(fb), std::abs(fm)});
            const bool finite = std::isfinite(fa) && std::isfinite(fb) && std::isfinite(fm);
            const auto error = std::abs(fm - (fa + fb) / 2);
            if (depth > 0 && (!finite || error > 0.004 * scale)) {
                // Skip wholly missing spans and break paths at unresolved poles.
                if (!std::isfinite(fa) && !std::isfinite(fb) && !std::isfinite(fm)) { connected = false; return; }
                refine(a, fa, mid, fm, depth - 1);
                refine(mid, fm, b, fb, depth - 1);
            } else {
                if (!finite || error > 0.25 * scale) connected = false;
                append(b, fb);
            }
        };
        double a = -10, fa = value(a);
        append(a, fa);
        for (int k = 1; k <= 40 && !c->aborted(); ++k) {
            const double b = -10 + 0.5 * k, fb = value(b);
            refine(a, fa, b, fb, 6);
            a = b;
            fa = fb;
        }
        if (!has_curve) {
            json.resize(start);
            out_of_range |= too_large;
            dropped = true;
            continue;
        }
        json += ']';
    }
    if (json == "[\"plot\"") return {};
    json += ']';
    return json;
}

static void showImaginaryRadicals(Calculator *c, MathStructure &m) {
    for (size_t i = 0; i < m.size(); ++i) showImaginaryRadicals(c, m[i]);
    const bool square_root = isCall(m, FUNCTION_ID_SQRT) ||
        (m.isPower() && m.size() == 2 && m[1].isNumber() && m[1].number().equals(Number(1, 2)));
    if (square_root && m.size() && m[0].isNumber() && m[0].number().isNegative()) {
        Number radicand(m[0].number());
        radicand.abs();
        m[0].set(radicand);
        m.childUpdated(1);
        m.multiply(MathStructure(c->getActiveVariable("i")), true);
    }
}

static bool splitQuadratics(Calculator *c, MathStructure &polynomial, const EvaluationOptions &eo, bool complex) {
    const MathStructure x(c->getActiveVariable("x"));
    if (polynomial.isMultiplication() || polynomial.isPower()) {
        bool changed = false;
        for (size_t i = 0; i < (polynomial.isPower() ? 1 : polynomial.size()); ++i) {
            if (splitQuadratics(c, polynomial[i], eo, complex)) { polynomial.childUpdated(i + 1); changed = true; }
        }
        return changed;
    }
    if (!polynomial.degree(x).equals(2)) return false;
    MathStructure equation(polynomial);
    equation.transform(COMPARISON_EQUALS, MathStructure(0));
    const auto roots = evaluated(MathStructure(c->getFunctionById(FUNCTION_ID_SOLVE), &equation, &x, nullptr), eo);
    if (!roots.isVector() || roots.size() != 2 || roots.isApproximate()) return false;
    if (!complex && (roots[0].representsComplex() || roots[1].representsComplex())) return false;
    MathStructure factor(x);
    factor.subtract(roots[0]);
    MathStructure other(x);
    other.subtract(roots[1]);
    factor.eval(eo);
    other.eval(eo);
    if (complex) {
        showImaginaryRadicals(c, factor);
        showImaginaryRadicals(c, other);
    }
    MathStructure coefficient;
    polynomial.lcoefficient(x, coefficient);
    polynomial = factor;
    polynomial.multiply(other, true);
    if (!coefficient.isOne()) polynomial.multiply(coefficient, true);
    return true;
}

// A calculation may simplify an XOR away before printing it (for example 0 * (x xor 2)).
static bool invalidXOR(const MathStructure &parsed, const EvaluationOptions &eo) {
    for (size_t i = 0; i < parsed.size(); ++i) {
        if (invalidXOR(parsed[i], eo)) return true;
        if (parsed.type() == STRUCT_BITWISE_XOR && !parsed[i].representsInteger()) {
            MathStructure operand(parsed[i]);
            operand.eval(eo);
            if (!operand.isInteger()) return true;
        }
    }
    return false;
}

static bool invalidBitwise(const MathStructure &parsed, const EvaluationOptions &eo) {
    const auto type = parsed.type();
    const bool bitwise = type == STRUCT_BITWISE_AND || type == STRUCT_BITWISE_OR || type == STRUCT_BITWISE_NOT;
    for (size_t i = 0; i < parsed.size(); ++i) {
        if (invalidBitwise(parsed[i], eo)) return true;
        if (bitwise && !exactInteger(parsed[i]) && !exactInteger(evaluated(parsed[i], eo))) return true;
    }
    return false;
}

static PrintOptions decimalOptions(const Number &part, PrintOptions options) {
    Number magnitude(part);
    const auto places = options.max_decimals;
    if (!part.isZero() && magnitude.abs() && magnitude.isLessThanOrEqualTo(Number(1, 2, -places))) {
        options.max_decimals = std::max(0, places - 1);
        options.min_exp = EXP_PURE;
    } else if (part.isRational() && !part.isInteger()) {
        auto repeating = options;
        repeating.use_max_decimals = false;
        repeating.is_approximate = nullptr;
        const auto decimal = part.print(repeating);
        const auto point = decimal.find('.');
        const auto repeat = decimal.find("¯");
        if (point != std::string::npos && repeat != std::string::npos && point < repeat &&
            decimal.size() - point - 1 - strlen("¯") <= static_cast<size_t>(places))
            options.use_max_decimals = false;
    }
    return options;
}

static bool shortRational(const Number &number) {
    if (number.isApproximate() || !number.isRational()) return false;
    const auto rational = number.internalRational();
    return number.isInteger() || (mpz_cmpabs_ui(mpq_numref(rational), 999) <= 0 &&
                                  mpz_cmp_ui(mpq_denref(rational), 999) <= 0);
}

static bool terminatingDecimal(const Number &number) {
    if (number.isApproximate() || !number.isRational()) return false;
    mpz_class denominator(mpq_denref(number.internalRational()));
    mpz_remove(denominator.get_mpz_t(), denominator.get_mpz_t(), mpz_class(2).get_mpz_t());
    mpz_remove(denominator.get_mpz_t(), denominator.get_mpz_t(), mpz_class(5).get_mpz_t());
    return denominator == 1;
}

static MathStructure *numericMagnitude(MathStructure &value) {
    if (value.isNumber() && value.number().isReal()) return &value;
    if (!value.isMultiplication()) return nullptr;
    MathStructure *part = nullptr;
    for (size_t i = 0; i < value.size(); ++i) {
        auto &child = value[i];
        if (child.isNumber() && child.number().isReal() && !part) part = &child;
        else if (!hasUnit(child)) return nullptr;
    }
    return part;
}

// Ordered unit sizes are exact and the list length is bounded by the whitelist.
struct CompoundUnit {
    const char *name;
    unsigned inSmallest;
};
using CompoundUnits = std::vector<CompoundUnit>;

struct CompoundDisplay {
    std::string text, tree;
};

static CompoundDisplay compoundDisplay(mpq_class magnitude, const CompoundUnits &units, bool angle, const PrintOptions &po) {
    const bool negative = magnitude < 0;
    if (negative) magnitude = -magnitude;
    CompoundDisplay view{negative ? "−" : "", negative ? "[\"unit-parts\",true" : "[\"unit-parts\",false"};
    bool emitted = false;
    for (size_t i = 0; i < units.size(); ++i) {
        const auto &unit = units[i];
        const bool last = i + 1 == units.size();
        mpq_class part(magnitude);
        if (!last) {
            const mpq_class quotient = magnitude / unit.inSmallest;
            part = quotient.get_num() / quotient.get_den();
            magnitude -= part * unit.inSmallest;
        }
        // Leave the degree field visible on a sub-degree angle.
        if (part == 0 && (emitted || !last) && !(angle && i == 0)) continue;
        auto options = po;
        options.min_exp = EXP_NONE;
        options.number_fraction_format = FRACTION_DECIMAL_EXACT;
        if (!terminatingDecimal(rationalNumber(part))) options.number_fraction_format = FRACTION_FRACTIONAL;
        const auto number = rationalNumber(part).print(options);
        if (emitted) view.text += ' ';
        view.text += number;
        if (!angle) view.text += ' ';
        view.text += unit.name;
        view.tree += ",[\"*\",[\"n\",";
        quote(view.tree, number);
        view.tree += "],[\"u\",";
        quote(view.tree, unit.name);
        view.tree += "]]";
        emitted = true;
    }
    view.tree += ']';
    return view;
}

static std::optional<AngleNotation> compoundAngle(Calculator *c, const MathStructure &value,
                                                   MathStructure &magnitude) {
    if (const auto scale = angleQuantity(c, value, &magnitude)) return scale;
    const MathStructure *unit = &value;
    magnitude.set(1);
    if (value.isMultiplication() && value.size() == 2) {
        if (value[0].isUnit()) { unit = &value[0]; magnitude = value[1]; }
        else { unit = &value[1]; magnitude = value[0]; }
    }
    if (!unit->isUnit()) return {};
    const int divisor = unit->unit() == c->getActiveUnit("arcmin") ? 60
        : unit->unit() == c->getActiveUnit("arcsec") ? 3600 : 0;
    if (!divisor) return {};
    if (unit->prefix()) magnitude *= MathStructure(unit->prefix()->value());
    magnitude *= MathStructure(1, divisor);
    return AngleNotation::degrees;
}

static int mixedFamily(Calculator *c, const MathStructure &value) {
    if (value.isApproximate()) return 0;
    if (value.isAddition()) {
        if (!value.size()) return 0;
        const auto family = mixedFamily(c, value[0]);
        if (!family) return 0;
        for (size_t i = 1; i < value.size(); ++i)
            if (mixedFamily(c, value[i]) != family) return 0;
        return family;
    }
    const MathStructure *unit = &value;
    if (value.isMultiplication() && value.size() == 2) {
        if (value[0].isNumber() && value[0].number().isRational() && !oversizedExact(value[0], 256)) unit = &value[1];
        else if (value[1].isNumber() && value[1].number().isRational() && !oversizedExact(value[1], 256)) unit = &value[0];
    }
    if (!unit->isUnit()) return 0;
    auto *base = unit->unit()->baseUnit();
    for (auto [name, family] : {std::pair{"m", 1}, {"s", 3}, {"g", 4}}) {
        auto *reference = c->getActiveUnit(name);
        if (reference && base == reference->baseUnit()) return family;
    }
    return 0;
}

static std::optional<CompoundDisplay> dmsDisplay(Calculator *c, const MathStructure &value,
                                                  EvaluationOptions eo, const PrintOptions &po, bool &rounded) {
    MathStructure magnitude;
    const auto from = compoundAngle(c, value, magnitude);
    if (!from || !magnitude.representsReal() || magnitude.isInfinity()) return {};
    magnitude.eval(eo);
    auto inDegrees = convertAngle(c, magnitude, *from, AngleNotation::degrees, eo);
    if (!angleQuantity(c, inDegrees, &magnitude)) return {};
    magnitude *= 3600;
    magnitude.eval(eo);
    if (!magnitude.isNumber() && !c->aborted()) {
        eo.approximation = APPROXIMATION_APPROXIMATE;
        magnitude.eval(eo);
    }
    if (!magnitude.isNumber() || !magnitude.number().isReal() || magnitude.isInfinity() ||
        magnitude.number().isGreaterThan(Number("1e60")) || magnitude.number().isLessThan(Number("-1e60"))) return {};
    Number seconds(magnitude.number());
    if (!seconds.round(false) || !seconds.isInteger() || !seconds.isRational()) return {};
    rounded = magnitude.isApproximate() || !seconds.equals(magnitude.number());
    return compoundDisplay(mpq_class(seconds.internalRational()), {{"°", 3600}, {"′", 60}, {"″", 1}}, true, po);
}

static std::optional<CompoundDisplay> mixedQuantityDisplay(Calculator *c, const MathStructure &value,
                                                           int requested, EvaluationOptions eo, const PrintOptions &po) {
    const auto family = mixedFamily(c, value);
    if (!family || (requested && (requested == 2 ? 3 : requested) != family)) return {};
    const auto choice = requested ? requested : family;
    const CompoundUnits families[] = {
        {{"ft", 12}, {"in", 1}}, {{"h", 60}, {"min", 1}},
        {{"h", 3600}, {"min", 60}, {"s", 1}}, {{"lb", 16}, {"oz", 1}},
    };
    eo.approximation = APPROXIMATION_EXACT;
    eo.auto_post_conversion = POST_CONVERSION_NONE;
    for (size_t i = 0; i < std::size(families) && !c->aborted(); ++i) {
        if (choice != int(i + 1)) continue;
        const auto &units = families[i];
        auto *smallest = c->getActiveUnit(units.back().name);
        if (!smallest) continue;
        // Dividing by the target unit requires the entire dimension to cancel.
        MathStructure ratio(value);
        ratio.divide(MathStructure(smallest), true);
        ratio.eval(eo);
        if (!ratio.isNumber() || !ratio.number().isRational() || ratio.isApproximate() || oversizedExact(ratio, 256)) continue;
        return compoundDisplay(mpq_class(ratio.number().internalRational()), units, false, po);
    }
    return {};
}

static bool statisticsResult(const MathStructure &parsed, const MathStructure &value) {
    if (!parsed.isFunction() || value.isVector() || hasUnit(value) || !value.representsReal() ||
        value.containsUnknowns() || value.isInfinity()) return false;
    const auto &name = parsed.function()->referenceName();
    for (const auto *statistic : {"mean", "median", "stdev", "stdevp", "var", "varp", "cov", "pcov", "percentile",
                                  "quantile", "corr", "weightedmean"}) {
        if (name == statistic) return true;
    }
    return false;
}

static bool measurementDecimal(Calculator *c, const MathStructure &parsed, MathStructure &value, bool conversion,
                               bool statistics = false) {
    if (conversion && hasUnit(value)) {
        MathStructure magnitude;
        if (const auto angle = angleQuantity(c, value, &magnitude)) {
            if (magnitude.isNumber()) {
                if (*angle == AngleNotation::turns && magnitude.number().isRational()) return false;
                return !terminatingDecimal(magnitude.number());
            }
            return *angle != AngleNotation::radians || !piMultiple(magnitude);
        }
        if (const auto *part = numericMagnitude(value)) return !terminatingDecimal(part->number());
        if (!value.isMultiplication()) return false;
        bool pi = false, angle = false;
        for (size_t i = 0; i < value.size(); ++i) {
            const auto &part = value[i];
            if (part.isNumber()) continue;
            if (part.isUnit() && part.unit()->baseUnit() == c->getRadUnit()->baseUnit()) angle = true;
            else if (hasUnit(part)) continue;
            else if (part.isVariable() && part.variable()->id() == VARIABLE_ID_PI) pi = true;
            else return true;
        }
        // Exact rational multiples of pi in angle units are useful identities.
        if (pi && !angle) return true;
        return false;
    }
    if (statistics) return !value.isNumber() || !shortRational(value.number());
    if (!parsed.isFunction() || hasUnit(value) || !value.representsReal() ||
        value.containsUnknowns() || value.isInfinity()) return false;
    const auto &name = parsed.function()->referenceName();
    for (const auto *statistic : {"normcdf", "normsf", "normdist", "normpdf", "norminv",
                                  "binomdist", "binompmf", "binomcdf", "poissondist", "poissonpmf",
                                  "poissoncdf", "chisqdist", "tdist", "fdist", "expdist", "gammadist"}) {
        if (name == statistic) return !value.isNumber() || !shortRational(value.number());
    }
    return false;
}

// Round directly from the retained number. Read the exponent after rounding so a
// carry across a display threshold selects the correct notation.
static std::string roundForDisplay(Calculator *c, Number &number, int figures, int exponentMultiple,
                                   PrintOptions &options, bool &changed) {
    PrintOptions rounding;
    rounding.number_fraction_format = FRACTION_DECIMAL;
    rounding.min_exp = EXP_PURE;
    rounding.max_decimals = figures - 1;
    rounding.decimalpoint_sign = ".";
    rounding.interval_display = INTERVAL_DISPLAY_MIDPOINT;
    const int precision = c->getPrecision();
    c->setPrecision(figures);
    const auto text = number.print(rounding);
    c->setPrecision(precision);
    if (c->aborted()) return {};
    const auto marker = text.find_first_of("Ee");
    const int exponent = marker == std::string::npos ? 0 : std::atoi(text.c_str() + marker + 1);
    Number rounded(text);
    changed = number.isApproximate() || !number.equals(rounded);
    number = rounded;
    options.number_fraction_format = FRACTION_DECIMAL_EXACT;
    options.use_max_decimals = false;
    const bool exponential = !number.isZero() && (exponentMultiple || exponent < -3 || exponent >= 6);
    options.min_exp = exponential ? EXP_PURE : EXP_NONE;
    std::string mantissa = text.substr(0, marker);
    const bool negative = !mantissa.empty() && mantissa.front() == '-';
    if (negative) mantissa.erase(0, 1);
    if (mantissa.find('.') != std::string::npos) {
        while (mantissa.back() == '0') mantissa.pop_back();
        if (mantissa.back() == '.') mantissa.pop_back();
    }
    if (exponential) {
        const int shift = exponentMultiple == 3 ? (exponent % 3 + 3) % 3 : 0;
        if (shift) {
            if (const auto point = mantissa.find('.'); point != std::string::npos) mantissa.erase(point, 1);
            const size_t point = 1 + shift;
            if (mantissa.size() < point) mantissa.resize(point, '0');
            else if (mantissa.size() > point) mantissa.insert(point, 1, '.');
        }
        mantissa += "E" + std::to_string(exponent - shift);
    } else if (exponent != 0) {
        if (const auto point = mantissa.find('.'); point != std::string::npos) mantissa.erase(point, 1);
        const int point = exponent + 1;
        if (point <= 0) mantissa = "0." + std::string(-point, '0') + mantissa;
        else if (size_t(point) >= mantissa.size()) mantissa.resize(point, '0');
        else mantissa.insert(point, 1, '.');
    }
    if (negative) mantissa.insert(0, "−");
    if (auto sign = mantissa.find("E-"); sign != std::string::npos) mantissa.replace(sign + 1, 1, "−");
    return mantissa;
}

static std::string writeLineFit(Calculator *c, const LineFit &fit, bool coefficients, const PrintOptions &po,
                                std::string &json) {
    const auto coefficient = [&](Number number) {
        if (!number.isApproximate()) return number.print(po);
        auto options = po;
        bool rounded;
        return roundForDisplay(c, number, 6, 0, options, rounded);
    };
    const auto numeric = [](const std::string &text) {
        std::string node = R"(["n",)";
        quote(node, text);
        return node + ']';
    };
    const auto slope = coefficient(fit.slope);
    const auto intercept = coefficient(fit.intercept);
    const auto *relation = fit.approximate() ? " ≈ " : " = ";
    json = fit.approximate() ? R"(["line-fit",true,)" : R"(["line-fit",false,)";
    json += numeric(slope) + ',' + numeric(intercept);
    if (coefficients) {
        json += ']';
        return "slope" + std::string(relation) + slope + ", intercept" + relation + intercept;
    }

    std::string rhs, formula;
    if (fit.slope.isZero()) {
        rhs = intercept;
        formula = numeric(intercept);
    } else {
        const bool negative = slope.rfind("−", 0) == 0;
        const auto magnitude = negative ? slope.substr(std::strlen("−")) : slope;
        rhs = negative ? "−" : "";
        formula = R"(["v","x"])";
        if (magnitude != "1") {
            rhs += magnitude.find(" ∕ ") == std::string::npos ? magnitude : "(" + magnitude + ")";
            formula = R"(["*",)" + numeric(magnitude) + ',' + formula + ']';
        }
        rhs += 'x';
        if (negative) formula = R"(["-",)" + formula + ']';
        if (!fit.intercept.isZero()) {
            const bool minus = intercept.rfind("−", 0) == 0;
            rhs += minus ? " − " + intercept.substr(std::strlen("−")) : " + " + intercept;
            formula = R"(["+",)" + formula + ',' + numeric(intercept) + ']';
        }
    }
    json += ',' + formula + ']';
    return "ŷ" + std::string(relation) + rhs;
}

static std::string normalTailText(Calculator *c, const NormalTail &tail, PrintOptions options) {
    std::string label = tail.upper ? "upper tail" : "lower tail";
    Number probability(tail.probability);
    if (probability.isInterval() && probability.precision(1) < 4) {
        mpfr_exp_t exponent;
        char digits[5];
        mpfr_get_str(digits, &exponent, 10, 3, probability.internalUpperFloat(), MPFR_RNDU);
        return label + " ≤ " + digits[0] + "." + (digits + 1) + "E" + std::to_string(exponent - 1);
    }
    bool rounded = false;
    return label + " ≈ " + roundForDisplay(c, probability, 3, 1, options, rounded);
}

static bool mixedEligible(const MathStructure &value) {
    return value.isNumber() && !value.isApproximate() && value.number().isRational() &&
        !value.number().isInteger() && (value.number().isGreaterThan(1) || value.number().isLessThan(-1));
}

// Bound strings before copying GMP integers into the display and tree.
static std::string fixedDecimal(const Number &scaled, int places) {
    if (!scaled.isInteger() || !scaled.isRational()) return {};
    const auto n = integer(scaled);
    if (mpz_sizeinbase(n, 10) + 2 > scalarDisplayLimit) return {};
    std::string text = mpz_class(n).get_str();
    const bool negative = text.front() == '-';
    if (negative) text.erase(0, 1);
    if (places) {
        if (text.size() <= size_t(places)) text.insert(0, places + 1 - text.size(), '0');
        text.insert(text.size() - places, 1, '.');
    }
    return negative ? "−" + text : text;
}

// Store a one-standard-uncertainty interval for subsequent calculations and
// keep the exact tabulated decimals separately for the catalog presentation.
static bool retainMeasurement(QalcValue &value, MeasuredValue result) {
    value.exact = result.nominal;
    auto *part = numericMagnitude(value.exact);
    if (!part || !part->number().isRational() || !part->number().isPositive() ||
        value.exact.isApproximate() || value.exact.containsUnknowns() || !result.uncertainty.isRational() ||
        !result.uncertainty.isPositive() || result.uncertainty.isApproximate() ||
        !result.uncertainty.isLessThan(part->number()) || oversizedExact(value.exact, 512) ||
        oversizedExact(MathStructure(result.uncertainty), 512)) return false;
    Number measured(part->number());
    measured.setUncertainty(result.uncertainty);
    if (!measured.isInterval()) return false;
    part->set(measured);
    if (part != &value.exact) {
        for (size_t i = 0; i < value.exact.size(); ++i)
            if (&value.exact[i] == part) { value.exact.childUpdated(i + 1); break; }
    }
    value.measurement = std::move(result);
    return true;
}

static std::string measuredNumber(Number number, int exponent, int lastPlace) {
    if (exponent < lastPlace || exponent - lastPlace > 24) return {};
    const int displayExponent = exponent < -3 || exponent >= 6 ? exponent : 0;
    Number scale(1, 1, -lastPlace);
    number.multiply(scale);
    if (lastPlace > displayExponent) {
        if (!number.round(false)) return {};
        number.multiply(Number(1, 1, lastPlace - displayExponent));
    } else if (!number.round(false)) return {};
    auto text = fixedDecimal(number, std::max(displayExponent - lastPlace, 0));
    if (!text.empty() && displayExponent)
        text += "E" + (displayExponent < 0 ? "−" + std::to_string(-displayExponent) : std::to_string(displayExponent));
    return text;
}

static void omitUnitIdentity(MathStructure &units) {
    if (units.isDivision()) {
        omitUnitIdentity(units[0]);
        units.childUpdated(1);
    } else if (units.isMultiplication() && units.size() > 1 && units[0].isOne()) {
        units.delChild(1);
        if (units.size() == 1) units = MathStructure(units[0]);
    }
}

static std::string measuredDisplay(Calculator *c, const MeasuredValue &result, EvaluationEvidence &evidence,
                                   PrintOptions options, std::string &tree) {
    auto units = result.nominal;
    auto *part = numericMagnitude(units);
    if (!part) return {};
    auto nominal = part->number(), uncertainty = result.uncertainty;
    auto exponent = [&](Number value, int figures) {
        bool changed = false;
        PrintOptions unused;
        auto text = roundForDisplay(c, value, figures, 1, unused, changed);
        const auto marker = text.find('E');
        if (marker == std::string::npos) return 0;
        const auto tail = text.substr(marker + 1);
        return tail.rfind("−", 0) == 0 ? -std::atoi(tail.c_str() + strlen("−")) : std::atoi(tail.c_str());
    };
    const int power = exponent(nominal, 16), uncertaintyPower = exponent(uncertainty, 2);
    const int lastPlace = uncertaintyPower - 1;
    const auto central = measuredNumber(nominal, power, lastPlace);
    const auto deviation = measuredNumber(uncertainty, uncertaintyPower, lastPlace);
    if (central.empty() || deviation.empty() || c->aborted()) return {};
    evidence.measurementID = result.id;
    evidence.measurementUncertainty = deviation;
    evidence.estimate = true;
    options.number_fraction_format = FRACTION_FRACTIONAL;
    options.min_exp = EXP_NONE;
    options.use_unicode_signs = false;
    auto literal = [&](const Number &number) {
        auto copy = options;
        if (!terminatingDecimal(number)) return number.print(copy);
        copy.number_fraction_format = FRACTION_DECIMAL;
        copy.min_exp = EXP_PURE;
        const auto &rational = number.internalRational();
        const auto digits = mpz_sizeinbase(mpq_numref(rational), 10) + mpz_sizeinbase(mpq_denref(rational), 2);
        const int precision = c->getPrecision();
        c->setPrecision(std::max(precision, static_cast<int>(digits)));
        auto text = number.print(copy);
        c->setPrecision(precision);
        return text;
    };
    evidence.measurementCopy = "uncertainty(" + literal(nominal) + ", " + literal(uncertainty) + ", 0)";
    std::string numeral = R"(["n",)";
    quote(numeral, central);
    numeral += ']';
    if (part == &units) {
        tree = std::move(numeral);
        return central;
    }

    // Keep the selected unit factors when removing the nominal coefficient.
    for (size_t i = 0; i < units.size(); ++i)
        if (&units[i] == part) { units.delChild(i + 1); break; }
    if (units.size() == 1) units = MathStructure(units[0]);
    auto unitText = [&](const PrintOptions &print) {
        MathStructure formatted(units);
        formatted.format(print);
        auto text = formatted.print(print);
        return text.rfind("1 ", 0) == 0 ? text.substr(2) : text;
    };
    auto source = unitText(options);
    for (size_t at = 0; (at = source.find('^', at)) != std::string::npos; at += 2) source.replace(at, 1, "**");
    evidence.measurementCopy += " * (" + source + ")";
    options.use_unicode_signs = true;
    units.format(options);
    omitUnitIdentity(units);
    tree = R"(["*",)" + numeral + ',';
    write(tree, units, options);
    tree += ']';
    return central + " " + unitText(options);
}

static bool roundToStep(Number &number, const Number &step) {
    if (!step.isPositive() || step.isInfinite()) return false;
    number.intervalToMidValue();
    return number.divide(step) && number.round(false) && number.multiply(step);
}

static Number precisionStep(const std::string &literal) {
    const auto slash = literal.find('/');
    const size_t start = !literal.empty() && literal.front() == '+' ? 1 : 0;
    Number step(literal.substr(start, slash == std::string::npos ? slash : slash - start));
    if (slash != std::string::npos && !step.divide(Number(literal.substr(slash + 1)))) return Number(0);
    return step;
}

static int exactDecimalPlaces(const Number &number) {
    if (!number.isRational()) return -1;
    mpz_class denominator(mpq_denref(number.internalRational()));
    const auto twos = mpz_remove(denominator.get_mpz_t(), denominator.get_mpz_t(), mpz_class(2).get_mpz_t());
    const auto fives = mpz_remove(denominator.get_mpz_t(), denominator.get_mpz_t(), mpz_class(5).get_mpz_t());
    const auto places = std::max(twos, fives);
    return denominator == 1 && places <= 1200 ? static_cast<int>(places) : -1;
}

static std::string mixedNumber(const Number &number, std::string &json) {
    const mpq_class rational(number.internalRational());
    mpz_class numerator = abs(rational.get_num()), denominator = rational.get_den();
    if (mpz_sizeinbase(numerator.get_mpz_t(), 10) + mpz_sizeinbase(denominator.get_mpz_t(), 10) + 6 > scalarDisplayLimit)
        return {};
    const mpz_class whole = numerator / denominator, remainder = numerator % denominator;
    const auto a = (number.isNegative() ? "−" : "") + whole.get_str();
    const auto b = remainder.get_str(), d = denominator.get_str();
    json = "[\"mixed\",[\"n\",\"" + a + "\"],[\"/\",[\"n\",\"" + b + "\"],[\"n\",\"" + d + "\"]]]";
    return a + " " + b + "⁄" + d;
}

static bool roundDecimalOperand(const std::string &source) {
    const auto open = source.find('(');
    if (open == std::string::npos) return false;
    const auto end = source.find_first_of(",)", open + 1);
    if (end == std::string::npos) return false;
    const auto operand = source.substr(open + 1, end - open - 1);
    return operand.find('.') != std::string::npos && operand.find_first_not_of("0123456789.+- \t") == std::string::npos;
}

static bool exceedsRetainedPrecision(const Number &number, int places, int figures, int fallback) {
    if (!number.isFloatingPoint() || number.isZero()) return false;
    int available = number.precision();
    if (available < 0) available = fallback;
    // Upper-bound the count of digits to the left of the point without converting
    // a possibly huge float to an integer.
    const int magnitude = static_cast<int>(std::ceil(mpfr_get_exp(number.internalUpperFloat()) * std::log10(2)));
    return figures > available || (places >= 0 && places + magnitude > available);
}

static bool authoredConstant(const MathStructure &parsed) {
    if (parsed.isVariable()) return parsed.variable()->isKnown();
    if (parsed.isFunction() || parsed.isVector()) return false;
    if (parsed.isPower()) return authoredConstant(parsed[0]);
    for (size_t i = 0; i < parsed.size(); ++i)
        if (authoredConstant(parsed[i])) return true;
    return false;
}

static bool authoredUncertainty(const MathStructure &parsed) {
    if (parsed.isNumber()) return parsed.number().isInterval();
    if (isCall(parsed, FUNCTION_ID_INTERVAL) || isCall(parsed, FUNCTION_ID_UNCERTAINTY)) return true;
    for (size_t i = 0; i < parsed.size(); ++i)
        if (authoredUncertainty(parsed[i])) return true;
    return false;
}

static std::string formattedVector(const MathStructure &m, const PrintOptions &po, std::string &json,
                                   bool decimal = true) {
    if (m.isVector()) {
        std::string text = "[";
        json += "[\"[\"";
        const bool matrix = m.size() && m[0].isVector();
        for (size_t i = 0; i < m.size(); ++i) {
            if (i) text += matrix ? "; " : "  ";
            json += ',';
            auto cell = formattedVector(m[i], po, json, decimal);
            text += matrix && m[i].isVector() ? cell.substr(1, cell.size() - 2) : cell;
        }
        json += ']';
        return text + ']';
    }
    if (!m.isNumber()) {
        MathStructure display(m);
        display.format(po);
        write(json, display, po);
        return display.print(po);
    }
    auto number = [&](const Number &n) {
        auto text = n.print(decimal ? decimalOptions(n, po) : po);
        json += "[\"n\",";
        quote(json, text);
        json += ']';
        return text;
    };
    if (!m.number().isComplex()) return number(m.number());
    const auto real = m.number().realPart();
    auto imaginary = m.number().imaginaryPart();
    const bool negative = imaginary.isNegative();
    imaginary.abs();
    std::string text;
    if (!real.isZero()) {
        json += "[\"+\",";
        text = number(real) + (negative ? " − " : " + ");
    } else if (negative) text = "−";
    if (negative) json += "[\"-\",";
    if (imaginary.isOne()) {
        json += "[\"v\",\"i\"]";
    } else {
        json += "[\"*\",";
        text += number(imaginary);
        json += ",[\"v\",\"i\"]]";
    }
    if (negative) json += ']';
    if (!real.isZero()) json += ']';
    return text + "i";
}

// Formatting uses the retained structure under the calculator session's deadline.
static bool hasComplexComponent(const MathStructure &value) {
    if (value.representsComplex()) return true;
    if (value.representsReal()) return false;
    for (size_t i = 0; i < value.size(); ++i)
        if (hasComplexComponent(value[i])) return true;
    return false;
}

static bool phaseFits(const MathStructure &value, unsigned &nodes, unsigned depth) {
    if (++nodes > 512 || depth > 48 || value.isInfinity()) return false;
    if (value.isNumber()) {
        if (value.number().includesInfinity()) return false;
        if (oversizedExact(MathStructure(value.number().realPart()), 4096) ||
            oversizedExact(MathStructure(value.number().imaginaryPart()), 4096)) return false;
    }
    for (size_t i = 0; i < value.size(); ++i)
        if (!phaseFits(value[i], nodes, depth + 1)) return false;
    return true;
}

static MathStructure complexCall(Calculator *c, int id, MathStructure &argument, const EvaluationOptions &eo) {
    MathStructure call(c->getFunctionById(id), &argument, nullptr);
    call.eval(eo);
    return call;
}

struct ComplexParts {
    MathStructure real, imaginary;
};

static bool unresolvedComponents(const MathStructure &value) {
    if (isCall(value, FUNCTION_ID_RE) || isCall(value, FUNCTION_ID_IM)) return true;
    for (size_t i = 0; i < value.size(); ++i)
        if (unresolvedComponents(value[i])) return true;
    return false;
}

static ComplexParts partsAtPhase(MathStructure magnitude, MathStructure angle, const EvaluationOptions &eo) {
    const bool negative = angle.hasNegativeSign();
    if (negative) {
        angle.negate();
        angle.eval(eo);
    }
    MathStructure cosine(symbolicTrig(FUNCTION_ID_COS, AngleNotation::radians), &angle, nullptr);
    MathStructure sine(symbolicTrig(FUNCTION_ID_SIN, AngleNotation::radians), &angle, nullptr);
    cosine.multiply(magnitude);
    sine.multiply(magnitude);
    if (negative) sine.negate();
    return {evaluated(cosine, eo), evaluated(sine, eo)};
}

static ComplexParts complexParts(Calculator *c, MathStructure value, const EvaluationOptions &eo) {
    if (value.isNumber()) return {MathStructure(value.number().realPart()), MathStructure(value.number().imaginaryPart())};
    if (value.representsReal()) return {value, MathStructure(0)};
    if (value.isAddition()) {
        ComplexParts sum{MathStructure(0), MathStructure(0)};
        for (size_t i = 0; i < value.size() && !c->aborted(); ++i) {
            auto part = complexParts(c, value[i], eo);
            sum.real.add(part.real);
            sum.imaginary.add(part.imaginary);
        }
        return {evaluated(sum.real, eo), evaluated(sum.imaginary, eo)};
    }
    if (value.isMultiplication()) {
        size_t nonreal = value.size();
        for (size_t i = 0; i < value.size(); ++i) {
            if (value[i].representsReal()) continue;
            if (nonreal != value.size()) {
                nonreal = value.size();
                break;
            }
            nonreal = i;
        }
        if (nonreal < value.size() && !c->aborted()) {
            auto part = complexParts(c, value[nonreal], eo);
            MathStructure scale(1);
            for (size_t i = 0; i < value.size(); ++i)
                if (i != nonreal) scale.multiply(value[i]);
            part.real.multiply(scale);
            part.imaginary.multiply(scale);
            return {evaluated(part.real, eo), evaluated(part.imaginary, eo)};
        }
    }
    if (value.isPower() && value[0].isVariable() && value[0].variable()->id() == VARIABLE_ID_E) {
        auto real = complexCall(c, FUNCTION_ID_RE, value[1], eo);
        auto angle = complexCall(c, FUNCTION_ID_IM, value[1], eo);
        MathStructure magnitude(value[0]);
        magnitude.raise(real);
        return partsAtPhase(magnitude, angle, eo);
    }
    ComplexParts parts{complexCall(c, FUNCTION_ID_RE, value, eo), complexCall(c, FUNCTION_ID_IM, value, eo)};
    if (!unresolvedComponents(parts.real) && !unresolvedComponents(parts.imaginary)) return parts;
    if (c->aborted()) return parts;
    if (value.isPower() && value[1].isNumber() && value[1].number().equals(Number(1, 2))) {
        // The principal square root has a nonnegative real part and the
        // same sign of the imaginary part as its nonreal operand.
        auto base = complexParts(c, value[0], eo);
        const bool below = base.imaginary.representsNegative();
        if (!unresolvedComponents(base.real) && (below || base.imaginary.representsPositive())) {
            auto magnitude = complexCall(c, FUNCTION_ID_ABS, value[0], eo);
            MathStructure plus(magnitude), minus(magnitude);
            plus.add(base.real);
            minus.subtract(base.real);
            for (auto *part : {&plus, &minus}) {
                part->divide(2);
                part->raise(Number(1, 2));
            }
            if (below) minus.negate();
            return {evaluated(plus, eo), evaluated(minus, eo)};
        }
    }
    MathStructure base(value);
    Number power(1);
    if (value.isPower() && value[1].isNumber() && value[1].number().isRational() &&
        value[1].number().isGreaterThan(-1) && value[1].number().isLessThan(1)) {
        // Scaling a principal phase by a proper fraction stays within the
        // branch cut, so the polar decomposition of the base can stay exact.
        base = value[0];
        power = value[1].number();
    }
    auto angle = complexCall(c, FUNCTION_ID_ARG, base, eo);
    MathStructure unitless;
    if (angleQuantity(c, angle, &unitless) == AngleNotation::radians) angle = unitless;
    if (piMultiple(angle) || angle.isZero()) {
        auto magnitude = complexCall(c, FUNCTION_ID_ABS, base, eo);
        if (!magnitude.isFunction() && magnitude.representsReal() && !magnitude.isApproximate()) {
            magnitude.raise(power);
            angle.multiply(power);
            return partsAtPhase(evaluated(magnitude, eo), evaluated(angle, eo), eo);
        }
    }
    return parts;
}

static std::string rectangularDisplay(ComplexParts parts, const EvaluationOptions &eo, const PrintOptions &po,
                                      std::string &tree) {
    auto &real = parts.real;
    auto &imaginary = parts.imaginary;
    if (real.isUndefined() || imaginary.isUndefined() || imaginary.isZero() ||
        unresolvedComponents(real) || unresolvedComponents(imaginary)) return {};
    const bool negative = imaginary.hasNegativeSign() || imaginary.representsNegative();
    if (negative) {
        imaginary.negate();
        imaginary.eval(eo);
    }
    real.format(po);
    imaginary.format(po);
    std::string answer;
    if (!real.isZero()) {
        tree = "[\"+\",";
        write(tree, real, po, true);
        tree += ',';
        answer = real.print(po) + (negative ? " − " : " + ");
    } else if (negative) answer = "−";
    if (negative) tree += "[\"-\",";
    if (imaginary.isOne()) {
        tree += "[\"v\",\"i\"]";
        answer += "i";
    } else {
        tree += "[\"*\",";
        const bool iFirst = imaginary.isVariable() &&
            (imaginary.variable()->id() == VARIABLE_ID_PI || imaginary.variable()->id() == VARIABLE_ID_E);
        const bool grouped = imaginary.isAddition() || imaginary.isDivision() || imaginary.isInverse() ||
            (imaginary.isNumber() && imaginary.number().isFraction());
        if (iFirst) tree += "[\"v\",\"i\"],";
        if (grouped) tree += "[\"parens\",";
        write(tree, imaginary, po, true);
        if (grouped) tree += ']';
        if (!iFirst) tree += ",[\"v\",\"i\"]";
        tree += ']';
        const auto coefficient = imaginary.print(po);
        if (iFirst) answer += "i" + coefficient;
        else answer += (grouped ? "(" + coefficient + ")" : coefficient) + "i";
    }
    if (negative) tree += ']';
    if (!real.isZero()) tree += ']';
    return answer;
}

// Atan2 proposes a quadrant and angle. Only exact work can certify a multiple of π/12.
static std::optional<int> specialPhase(Calculator *c, MathStructure value, const ComplexParts &parts,
                                       const EvaluationOptions &eo, const Number &x, const Number &y,
                                       const Number &radians) {
    if (parts.real.isZero()) return y.isNegative() ? -6 : 6;
    if (parts.imaginary.isZero()) return x.isNegative() ? 12 : 0;
    if (value.isApproximate() || parts.real.isApproximate() || parts.imaginary.isApproximate()) return {};
    const double angle = radians.floatValue(), step = std::acos(-1.0) / 12;
    const int candidate = static_cast<int>(std::round(angle / step));
    if (std::abs(angle - candidate * step) > 1e-12) return {};
    auto phase = complexCall(c, FUNCTION_ID_ARG, value, eo);
    MathStructure unitless;
    if (angleQuantity(c, phase, &unitless) == AngleNotation::radians) phase = unitless;
    if (const auto factor = piMultiple(phase); !phase.isApproximate() && factor && factor->equals(Number(candidate, 12)))
        return candidate;

    const int acute = std::min(std::abs(candidate), 12 - std::abs(candidate));
    if (acute < 1 || acute > 5) return {};
    MathStructure tangent(1);
    if (acute != 3) {
        tangent.set(3);
        tangent.raise(Number(acute == 2 ? -1 : 1, 2));
        if (acute == 1) tangent.negate();
        if (acute == 1 || acute == 5) tangent.add(2);
    }
    MathStructure positiveReal(parts.real), positiveImaginary(parts.imaginary);
    if (x.isNegative()) positiveReal.negate();
    if (y.isNegative()) positiveImaginary.negate();
    tangent.multiply(positiveReal);
    tangent.subtract(positiveImaginary);
    const auto difference = evaluated(tangent, eo);
    return difference.isZero() && !difference.isApproximate() ? std::optional(candidate) : std::nullopt;
}

static std::string roundedPhase(Calculator *c, Number angle, bool degrees, PrintOptions options) {
    Number boundary;
    boundary.pi();
    if (degrees) {
        if (!angle.multiply(180) || !angle.divide(boundary)) return {};
        boundary.set(180);
    }
    angle.intervalToMidValue();
    boundary.intervalToMidValue();
    Number lower(boundary);
    lower.negate();
    // Increase precision if rounding a value near the branch cut would put
    // the printed angle outside (−π, π] or (−180°, 180°].
    for (int places = degrees ? 2 : 4; places <= 24 && !c->aborted(); ++places) {
        const Number scale(1, 1, places);
        Number scaled(angle);
        if (!scaled.multiply(scale) || !scaled.round(false)) return {};
        if (scaled.isZero() && !angle.isZero()) {
            bool changed = false;
            return roundForDisplay(c, angle, 4, 0, options, changed);
        }
        Number rounded(scaled);
        if (!rounded.divide(scale)) return {};
        if (!rounded.isGreaterThan(lower)) {
            if (places == 24 && degrees && scaled.add(1)) return fixedDecimal(scaled, places);
            continue;
        }
        if (rounded.isGreaterThan(boundary)) continue;
        auto phase = fixedDecimal(scaled, places);
        while (!phase.empty() && phase.back() == '0') phase.pop_back();
        if (!phase.empty() && phase.back() == '.') phase.pop_back();
        return phase;
    }
    return {};
}

static std::string phaseDisplay(Calculator *c, QalcFormID form, bool degrees, const MathStructure &value,
                                const EvaluationOptions &eo, const PrintOptions &po, std::string &tree,
                                bool &rounded) {
    struct RestorePrecision {
        Calculator *calculator;
        int precision;
        ~RestorePrecision() { calculator->setPrecision(precision); }
    } precision{c, c->getPrecision()};
    c->setPrecision(std::max(precision.precision, 32));
    auto exactOptions = eo;
    exactOptions.approximation = APPROXIMATION_EXACT;
    exactOptions.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
    const auto parts = complexParts(c, value, exactOptions);
    auto numeric = exactOptions;
    numeric.approximation = APPROXIMATION_APPROXIMATE;
    auto re = evaluated(parts.real, numeric), im = evaluated(parts.imaginary, numeric);
    if (c->aborted() || !re.isNumber() || !im.isNumber() || !re.number().isReal() || !im.number().isReal() ||
        re.number().isInfinite() || im.number().isInfinite()) return {};
    Number x(re.number()), y(im.number());
    x.intervalToMidValue();
    y.intervalToMidValue();
    if (x.isZero() && y.isZero()) return {};
    Number angle(y);
    if (!angle.atan2(x)) return {};
    const auto special = specialPhase(c, value, parts, exactOptions, x, y, angle);
    if (c->aborted()) return {};
    MathStructure operand(value);
    unsigned phaseNodes = 0;
    bool exactPhase = form == QALC_FORM_POLAR && !special && !value.isApproximate() &&
        !parts.real.isApproximate() && !parts.imaginary.isApproximate() &&
        parts.real.representsReal() && parts.imaginary.representsReal() &&
        (parts.real.representsNonZero() || parts.imaginary.representsNonZero()) &&
        !unresolvedComponents(parts.real) && !unresolvedComponents(parts.imaginary) &&
        phaseFits(parts.real, phaseNodes) && phaseFits(parts.imaginary, phaseNodes);
    MathStructure magnitude;
    if (exactPhase) {
        magnitude = phaseNorm(parts.real, parts.imaginary, exactOptions);
        exactPhase = provesPositivePhaseNorm(parts.real, parts.imaginary, magnitude) &&
            !magnitude.isApproximate() && phaseFits(magnitude, phaseNodes);
    }
    if (!exactPhase) magnitude = complexCall(c, FUNCTION_ID_ABS, operand, exactOptions);
    if ((!exactPhase && !magnitude.representsReal()) || magnitude.isApproximate())
        magnitude = complexCall(c, FUNCTION_ID_ABS, operand, numeric);
    if ((!exactPhase && !magnitude.representsReal()) || magnitude.isInfinity()) return {};
    c->setPrecision(precision.precision);
    magnitude.format(po);
    std::string magnitudeText = magnitude.print(po);
    c->setPrecision(std::max(precision.precision, 32));
    if (magnitudeText.rfind("√(", 0) == 0 && magnitudeText.back() == ')' &&
        magnitudeText.find_first_not_of("0123456789", strlen("√(")) == magnitudeText.size() - 1)
        magnitudeText = "√" + magnitudeText.substr(strlen("√("), magnitudeText.size() - strlen("√(") - 1);
    if (magnitude.isAddition() || magnitude.isDivision()) magnitudeText = "(" + magnitudeText + ")";
    const auto notation = form == QALC_FORM_EXPONENTIAL ? "exponential" : degrees ? "degrees" : "radians";
    tree = "[\"complex-phase\",";
    quote(tree, notation);
    tree += ',';
    write(tree, magnitude, po);
    tree += ',';

    std::string phase;
    if (special && degrees) {
        phase = Number(*special * 15).print(po);
        write(tree, MathStructure(*special * 15), po);
    } else if (special == 0) {
        phase = "0";
        tree += "[\"n\",\"0\"]";
        if (form == QALC_FORM_EXPONENTIAL) phase += "i";
    } else if (special) {
        const Number factor(std::abs(*special), 12);
        const auto numerator = factor.numerator(), denominator = factor.denominator();
        std::string coefficient;
        if (!numerator.isOne()) coefficient = numerator.print(po);
        const std::string sign = *special < 0 ? "−" : "";
        const bool divide = !denominator.isOne();
        if (*special < 0) tree += "[\"-\",";
        if (divide) tree += "[\"/\",";
        if (!coefficient.empty()) tree += "[\"*\",[\"n\",\"" + coefficient + "\"],";
        tree += "[\"v\",\"π\"]";
        if (!coefficient.empty()) tree += ']';
        if (divide) tree += ",[\"n\",\"" + denominator.print(po) + "\"]]";
        if (*special < 0) tree += ']';
        phase = sign + coefficient + (form == QALC_FORM_EXPONENTIAL ? "iπ" : "π");
        if (divide) phase += "/" + denominator.print(po);
        if (divide && form == QALC_FORM_POLAR) phase = "(" + phase + ")";
    } else if (exactPhase) {
        auto real = parts.real, imaginary = parts.imaginary;
        real.format(po);
        imaginary.format(po);
        tree += "[\"f\",\"atan2\",";
        write(tree, imaginary, po, true);
        tree += ',';
        write(tree, real, po, true);
        tree += ']';
        phase = "atan2(" + imaginary.print(po) + ", " + real.print(po) + ")";
        if (degrees) phase = "(180 · " + phase + "/π)";
    } else {
        phase = roundedPhase(c, angle, degrees, po);
        if (phase.empty()) return {};
        tree += "[\"n\",";
        quote(tree, phase);
        tree += ']';
        if (form == QALC_FORM_EXPONENTIAL) phase += "i";
    }
    tree += ']';
    rounded = (!special && !exactPhase) || magnitude.isApproximate() || value.isApproximate();
    if (form == QALC_FORM_EXPONENTIAL)
        return (magnitude.isOne() ? "" : magnitudeText) + "e^(" + phase + ")";
    return magnitudeText + "∠" + phase + (degrees ? "°" : "");
}

static const MathStructure *roundingCall(const MathStructure &term, const MathStructure &variable) {
    if (term.isFunction() && term.size() && term[0].contains(variable)) {
        switch (term.function()->id()) {
            case FUNCTION_ID_FLOOR: case FUNCTION_ID_CEIL: case FUNCTION_ID_INT:
            case FUNCTION_ID_TRUNC: case FUNCTION_ID_ROUND: return &term;
        }
    }
    for (size_t i = 0; i < term.size(); ++i) {
        if (const auto *call = roundingCall(term[i], variable)) return call;
    }
    return nullptr;
}

static bool affine(MathStructure expression, const MathStructure &variable, const EvaluationOptions &eo,
                   Number &slope, Number &offset) {
    expression.eval(eo);
    if (!expression.isRationalPolynomial() || !expression.degree(variable).equals(1)) return false;
    MathStructure a, b;
    expression.coefficient(variable, Number(1), a);
    expression.coefficient(variable, Number(0), b);
    if (!a.isNumber() || !b.isNumber() || !a.number().isRational() || !b.number().isRational()) return false;
    slope = a.number();
    offset = b.number();
    return !slope.isZero();
}

// Isolate a single rounding call, find its preimage, then undo the affine change of variable.
static const char *roundingInterval(const MathStructure &equation, const MathStructure &call, const MathStructure &variable,
                                    EvaluationOptions eo, Number &lower, Number &upper, bool &closedLower, bool &closedUpper) {
    eo.approximation = APPROXIMATION_EXACT;
    // A rounding call with integer decimal places always yields a rational number.
    const MathStructure pi(shared()->getActiveVariable("pi"));
    if ((equation[0].equals(call) && equation[1].equals(pi)) ||
        (equation[1].equals(call) && equation[0].equals(pi))) return "No real solution";
    MathStructure placeholder("SangiRoundingValue", true), expression(equation[0]);
    expression.subtract(equation[1]);
    expression.replace(call, placeholder);
    Number multiplier, constant, slope, offset;
    if (!affine(expression, placeholder, eo, multiplier, constant) ||
        !affine(call[0], variable, eo, slope, offset)) return "Can't solve exactly";
    Number value(constant);
    value.negate();
    value.divide(multiplier);

    const int operation = call.function()->id();
    Number step(1);
    if (operation == FUNCTION_ID_ROUND && call.size() > 1 && !call[1].isUndefined()) {
        const auto places = evaluated(call[1], eo);
        if (!exactInteger(places) || places.number().isGreaterThan(1000) || places.number().isLessThan(-1000))
            return "Can't solve exactly";
        step = Number(1, 1, -places.number().intValue());
    }
    Number lattice(value);
    lattice.divide(step);
    if (!lattice.isInteger()) return "No real solution";

    lower = value;
    upper = value;
    if (operation == FUNCTION_ID_ROUND) {
        step.divide(2);
        lower.subtract(step);
        upper.add(step);
    } else {
        const bool truncation = operation == FUNCTION_ID_TRUNC || operation == FUNCTION_ID_INT;
        if (operation == FUNCTION_ID_CEIL || (truncation && !value.isPositive())) lower.subtract(1);
        if (operation == FUNCTION_ID_FLOOR || (truncation && !value.isNegative())) upper.add(1);
    }
    auto includes = [&](const Number &endpoint) {
        MathStructure test(call);
        test[0].set(endpoint);
        test.childUpdated(1);
        return evaluated(test, eo).equals(MathStructure(value));
    };
    closedLower = includes(lower);
    closedUpper = includes(upper);
    lower.subtract(offset);
    upper.subtract(offset);
    lower.divide(slope);
    upper.divide(slope);
    if (slope.isNegative()) {
        std::swap(lower, upper);
        std::swap(closedLower, closedUpper);
    }
    return nullptr;
}

// Distribute the difference before extracting coefficients. The authored operands
// are retained separately and checked before any simplification can hide a pole.
static MathStructure equationDifference(const MathStructure &equation, EvaluationOptions exact) {
    exact.approximation = APPROXIMATION_EXACT;
    exact.expand = 1;
    auto difference = equation[0];
    difference.subtract(equation[1]);
    return evaluated(difference, exact);
}

// These inverse formulas cover the complex families justifying the real-domain
// retry. Build them exactly: cos(i t) = cosh(t), and exp(iπ(2n+1)) = -1.
static std::optional<MathStructure> periodicSolutions(Calculator *c, const MathStructure &equation,
                                                       const MathStructure &variable, EvaluationOptions eo,
                                                       bool &needsComplex, std::string &parameter) {
    const auto periodicSide = [](const MathStructure &side) {
        return side.isPower() || isCall(side, FUNCTION_ID_EXP) || isCall(side, FUNCTION_ID_SIN) ||
            isCall(side, FUNCTION_ID_COS) || isCall(side, FUNCTION_ID_TAN);
    };
    const size_t side = periodicSide(equation[0]) ? 0 : 1;
    const auto &lhs = equation[side];
    if (!periodicSide(lhs)) return {};
    const auto rhs = evaluated(equation[1 - side], eo);
    if (!rhs.isNumber() || rhs.isApproximate() || !rhs.number().isReal() ||
        rhs.number().includesInfinity()) return {};
    MathStructure pi(c->getVariableById(VARIABLE_ID_PI)), e(c->getVariableById(VARIABLE_ID_E));
    const auto name = variable.isSymbolic() ? variable.symbol() :
        variable.isVariable() ? variable.variable()->referenceName() : std::string{};
    const bool usesN = name == "n" || name.find("Local_n_") != std::string::npos;
    const auto parameterName = usesN ? "k" : "n";
    MathStructure n(parameterName, true);
    MathStructure imaginary(0);
    imaginary.number().setImaginaryPart(Number(1));
    MathStructure roots;
    roots.clearVector();
    const bool sine = isCall(lhs, FUNCTION_ID_SIN), cosine = isCall(lhs, FUNCTION_ID_COS);
    const bool tangent = isCall(lhs, FUNCTION_ID_TAN);
    if ((sine || cosine || tangent) && lhs.size() == 1) {
        const auto &argument = lhs[0];
        Unit *unit = nullptr;
        if (argument.isMultiplication() && argument.size() == 2) {
            for (size_t i = 0; i < 2; ++i)
                if (argument[i].isUnit() && !argument[i].prefix() && argument[1 - i].equals(variable))
                    unit = argument[i].unit();
        }
        if (!argument.equals(variable) && unit != c->getRadUnit() && unit != c->getDegUnit()) return {};
        const bool degrees = unit == c->getDegUnit() ||
            (!unit && eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES);
        needsComplex = !tangent && (rhs.number().isGreaterThan(1) || rhs.number().isLessThan(-1));
        const auto add = [&](MathStructure root) {
            if (degrees) {
                root.multiply(180);
                root.divide(pi);
            }
            roots.addChild(evaluated(root, eo));
        };
        MathStructure period(pi);
        period.multiply(n);
        if (!rhs.isZero() && !tangent) period.multiply(2);
        if (needsComplex) {
            MathStructure magnitude(rhs);
            if (rhs.number().isNegative()) magnitude.negate();
            MathStructure height(c->getFunctionById(FUNCTION_ID_ACOSH), &magnitude, nullptr);
            height.multiply(imaginary);
            MathStructure center(pi);
            if (sine) center.multiply(MathStructure(Number(rhs.number().isNegative() ? -1 : 1, 2)));
            else if (rhs.number().isPositive()) center.set(0);
            center.add(period);
            auto root = center;
            root.add(height);
            add(root);
            center.subtract(height);
            add(center);
        } else if (rhs.isZero()) {
            if (cosine) {
                auto quarter = pi;
                quarter.divide(2);
                period.add(quarter);
            }
            add(period);
        } else if (!tangent && (rhs.isOne() || rhs.number().equals(-1))) {
            auto offset = pi;
            if (sine) offset.multiply(MathStructure(Number(rhs.number().isNegative() ? -1 : 1, 2)));
            else if (rhs.isOne()) offset.set(0);
            period.add(offset);
            add(period);
        } else {
            auto argument = rhs;
            auto radians = eo;
            radians.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
            const auto id = sine ? FUNCTION_ID_ASIN : cosine ? FUNCTION_ID_ACOS : FUNCTION_ID_ATAN;
            auto offset = evaluated(MathStructure(c->getFunctionById(id), &argument, nullptr), radians);
            if (offset.replace(MathStructure(c->getRadUnit()), MathStructure(1))) offset = evaluated(offset, radians);
            if (offset.isApproximate() || offset.containsType(STRUCT_FUNCTION) || hasUnit(offset)) return {};
            auto first = period;
            first.add(offset);
            add(first);
            if (!tangent) {
                if (sine) period.add(pi);
                period.subtract(offset);
                add(period);
            }
        }
    } else if ((lhs.isPower() || isCall(lhs, FUNCTION_ID_EXP)) && rhs.number().isNegative()) {
        const auto &exponent = lhs.isPower() ? lhs[1] : lhs[0];
        auto base = lhs.isPower() ? lhs[0] : e;
        base = evaluated(base, eo);
        if (!exponent.equals(variable) || base.isApproximate() ||
            (!base.equals(e) && (!base.isNumber() || !base.number().isReal() ||
                !base.number().isPositive() || base.isOne() || base.number().includesInfinity()))) return {};
        needsComplex = true;
        MathStructure magnitude(rhs);
        magnitude.negate();
        MathStructure root(c->getFunctionById(FUNCTION_ID_LOG), &magnitude, nullptr);
        MathStructure phase(n);
        phase.multiply(2);
        phase.add(1);
        phase.multiply(pi);
        phase.multiply(imaginary);
        root.add(phase);
        if (!base.equals(e)) root.divide(MathStructure(c->getFunctionById(FUNCTION_ID_LOG), &base, nullptr));
        roots.addChild(evaluated(root, eo));
    }
    if (!roots.size()) return {};
    parameter = parameterName;
    return roots;
}

static bool equationDefined(Calculator *c, const MathStructure &equation, const EvaluationOptions &exact) {
    if (indeterminate(equation, exact, true)) return false;
    for (size_t i = 0; i < 2; ++i) {
        if (!comparisonOperandDomain(c, equation[i], exact).message.empty()) return false;
    }
    return true;
}

static bool verifyRoot(Calculator *c, const MathStructure &equation, const MathStructure &variable,
                       const MathStructure &root, EvaluationOptions exact) {
    if (root.isComparison() || root.isLogicalAnd() || root.isLogicalOr() || root.isUndefined() ||
        root.isApproximate() || root.isInfinity() || root.contains(variable)) return false;
    auto check = equation;
    check.replace(variable, root);
    exact.assume_denominators_nonzero = false;
    if (!equationDefined(c, check, exact)) return false;
    const auto proof = decideComparison(c, check, exact);
    if (!proof.failure.message.empty() || proof.value == false) return false;
    if (proof.value) return true;
    const auto difference = equationDifference(check, exact);
    return difference.isZero() && !difference.isApproximate();
}

// A requested algebra view can disambiguate a bare unit letter such as t.
// Keep a numeric quantity in the unit interpretation, including powers and quotients.
static bool containsUnitQuantity(const MathStructure &term) {
    if (term.isMultiplication() || term.isDivision()) {
        bool units = false, coefficient = false;
        for (size_t i = 0; i < term.size(); ++i) {
            const auto &factor = term[i];
            coefficient |= factor.isNumber();
            units |= factor.isUnit() || (factor.isPower() && factor[0].isUnit());
        }
        if (units && coefficient) return true;
    }
    for (size_t i = 0; i < term.size(); ++i) {
        if (containsUnitQuantity(term[i])) return true;
    }
    return false;
}

static std::string domainExpression(const MathStructure &m) {
    PrintOptions print;
    print.use_unicode_signs = false;
    print.number_fraction_format = FRACTION_FRACTIONAL;
    print.short_multiplication = false;
    print.min_exp = EXP_NONE;
    auto display = m;
    display.format(print);
    return display.print(print);
}

namespace guarded_rewrite {
constexpr unsigned nodeLimit = 512, termLimit = 256, depthLimit = 48;
constexpr int maxPower = 8;
enum Offer : unsigned { trig = 1, topTrig = 2, power = 4, logs = 8, condensed = 16, topLog = 32,
                        denested = 64, alreadyDenested = 128 };

static bool fits(Calculator *c, const MathStructure &m, unsigned &nodes, unsigned &terms, unsigned depth = 0) {
    if (c->aborted() || !nodes || depth > depthLimit) return false;
    --nodes;
    if (!m.size()) {
        if (!terms) return false;
        --terms;
    }
    if (m.isNumber() && m.number().isRational()) {
        const auto &q = m.number().internalRational();
        if (mpz_sizeinbase(mpq_numref(q), 2) > 4096 || mpz_sizeinbase(mpq_denref(q), 2) > 4096) return false;
    }
    for (size_t i = 0; i < m.size(); ++i)
        if (!fits(c, m[i], nodes, terms, depth + 1)) return false;
    return true;
}

static bool fits(Calculator *c, const MathStructure &m) {
    unsigned nodes = nodeLimit, terms = termLimit;
    return fits(c, m, nodes, terms);
}

static bool arithmetic(const MathStructure &m) {
    return m.isAddition() || m.isMultiplication() || m.isPower() ||
        m.isNegate() || m.isDivision() || m.isInverse();
}

static MathStructure pair(StructureType type, const MathStructure &a, const MathStructure &b) {
    auto result = a;
    result.transform(type, b);
    return result;
}

static MathStructure product(const MathStructure &a, const MathStructure &b) {
    if (a.isOne()) return b;
    if (b.isOne()) return a;
    auto result = a;
    if (b.isMultiplication()) {
        for (size_t i = 0; i < b.size(); ++i) result.multiply(b[i], true);
    } else {
        result.multiply(b, true);
    }
    return result;
}

static MathStructure signedPart(const MathStructure &m, bool negative) {
    return negative ? product(MathStructure(-1), m) : m;
}

static int smallInteger(const MathStructure &m) {
    if (m.isNegate()) return -smallInteger(m[0]);
    if (m.isMultiplication() && m.size() == 2 && m[0].isMinusOne()) return -smallInteger(m[1]);
    return m.isInteger() && !m.isApproximate() && !m.number().isLessThan(-maxPower) &&
        !m.number().isGreaterThan(maxPower) ? m.number().intValue() : 0;
}

static int binomial(int n, int k) {
    int value = 1;
    for (int i = 1; i <= k; ++i) value = value * (n - i + 1) / i;
    return value;
}

static int functionID(const MathStructure &m) {
    if (const auto *call = symbolicCall(m)) return call->nativeID;
    return m.isFunction() ? m.function()->id() : 0;
}

struct Trig {
    int id;
    AngleNotation unit;
    MathStructure argument;

    MathStructure call(int function, const MathStructure &angle) const {
        return MathStructure(symbolicTrig(function, unit), &angle, nullptr);
    }
};

static std::optional<Trig> readTrig(Calculator *c, const MathStructure &m, bool degrees) {
    const int id = functionID(m);
    if ((id != FUNCTION_ID_SIN && id != FUNCTION_ID_COS) || m.size() != 1) return {};
    auto argument = m[0];
    const auto *saved = symbolicCall(m);
    const auto unit = saved ? saved->angle : takeAngle(c, argument, degrees);
    unsigned remaining = 128;
    if (unit == AngleNotation::quantity || !rewriteAngle(argument, 0, remaining)) return {};
    return Trig{id, unit, argument};
}

static MathStructure powerOf(const MathStructure &m, int n) {
    if (n == 0) return MathStructure(1);
    if (n == 1) return m;
    return pair(STRUCT_POWER, m, MathStructure(n));
}

static bool takeMinus(MathStructure &m) {
    if (m.isNegate()) {
        m.setToChild(1);
        return true;
    }
    if (!m.isMultiplication()) return false;
    for (size_t i = 0; i < m.size(); ++i) {
        if (!m[i].isMinusOne()) continue;
        m.delChild(i + 1);
        if (m.size() == 1) m.setToChild(1);
        return true;
    }
    return false;
}

// De Moivre for integer multiples, addition formulas for authored sums.
static std::optional<MathStructure> expandTrig(const Trig &trig) {
    const auto &angle = trig.argument;
    if (angle.isAddition() && angle.size() >= 2) {
        auto rest = angle;
        rest.delChild(1);
        if (rest.size() == 1) rest.setToChild(1);
        auto first = angle[0];
        bool subtract = takeMinus(rest);
        if (!subtract && takeMinus(first)) {
            std::swap(first, rest);
            subtract = true;
        }
        const auto sa = trig.call(FUNCTION_ID_SIN, first), sb = trig.call(FUNCTION_ID_SIN, rest);
        const auto ca = trig.call(FUNCTION_ID_COS, first), cb = trig.call(FUNCTION_ID_COS, rest);
        if (trig.id == FUNCTION_ID_SIN)
            return pair(STRUCT_ADDITION, product(sa, cb), signedPart(product(ca, sb), subtract));
        return pair(STRUCT_ADDITION, product(ca, cb), signedPart(product(sa, sb), !subtract));
    }
    if (!angle.isMultiplication()) return {};
    size_t index = 0;
    int multiple = 0;
    for (; index < angle.size(); ++index) {
        multiple = smallInteger(angle[index]);
        if (std::abs(multiple) >= 2) break;
    }
    if (index == angle.size()) return {};
    auto base = angle;
    base.delChild(index + 1);
    if (base.size() == 1) base.setToChild(1);
    const auto sin = trig.call(FUNCTION_ID_SIN, base), cos = trig.call(FUNCTION_ID_COS, base);
    const int n = std::abs(multiple), parity = trig.id == FUNCTION_ID_SIN ? 1 : 0;
    std::optional<MathStructure> sum;
    for (int k = parity; k <= n; k += 2) {
        int coefficient = binomial(n, k);
        if ((k / 2 + (multiple < 0 ? parity : 0)) % 2) coefficient = -coefficient;
        auto term = n == 2 && parity ? product(sin, cos) : product(powerOf(cos, n - k), powerOf(sin, k));
        term = product(MathStructure(coefficient), term);
        if (sum) sum->add(term, true);
        else sum = std::move(term);
    }
    return sum;
}

// Keep a short list of exact coefficients so like harmonics cancel without
// asking the calculator to simplify the resulting trig expression again.
class Harmonics {
    std::vector<std::pair<MathStructure, Number>> terms;
    bool exhausted = false;

public:
    void add(const MathStructure &term, Number coefficient) {
        if (exhausted) return;
        for (auto &[existing, scale] : terms) {
            if (!existing.equals(term)) continue;
            scale += coefficient;
            return;
        }
        if (terms.size() == termLimit) exhausted = true;
        else terms.emplace_back(term, std::move(coefficient));
    }

    std::optional<MathStructure> expression() const {
        if (exhausted) return {};
        std::optional<MathStructure> sum;
        for (const auto &[term, coefficient] : terms) {
            if (coefficient.isZero()) continue;
            auto scaled = product(MathStructure(coefficient), term);
            if (sum) sum->add(scaled, true);
            else sum = std::move(scaled);
        }
        return sum.value_or(MathStructure(0));
    }
};

static bool reducePower(Calculator *c, const MathStructure &m, bool degrees, Number scale, Harmonics &out) {
    if (m.isPower()) {
        const int n = smallInteger(m[1]);
        const auto trig = readTrig(c, m[0], degrees);
        if (n < 2 || !trig) return false;
        const bool sine = trig->id == FUNCTION_ID_SIN;
        const int function = sine && n % 2 ? FUNCTION_ID_SIN : FUNCTION_ID_COS;
        for (int k = n / 2; k >= 0; --k) {
            const int frequency = n - 2 * k;
            long weight = (frequency ? 2 : 1) * binomial(n, k);
            if (sine && ((n / 2 + k) % 2)) weight = -weight;
            auto coefficient = scale;
            coefficient *= Number(weight, 1L << n);
            auto term = frequency ? trig->call(function, product(MathStructure(frequency), trig->argument)) : MathStructure(1);
            out.add(term, coefficient);
        }
        return true;
    }
    if (!m.isMultiplication() || m.size() != 2) return false;
    auto a = readTrig(c, m[0], degrees), b = readTrig(c, m[1], degrees);
    if (!a || !b || a->unit != b->unit) return false;
    const bool mixed = a->id != b->id;
    if (mixed && a->id == FUNCTION_ID_COS) std::swap(a, b);
    const bool same = a->argument.equals(b->argument);
    auto sum = same ? product(MathStructure(2), a->argument) : pair(STRUCT_ADDITION, a->argument, b->argument);
    const int function = mixed ? FUNCTION_ID_SIN : FUNCTION_ID_COS;
    scale /= Number(2);
    auto sumScale = scale;
    if (!mixed && a->id == FUNCTION_ID_SIN) sumScale.negate();
    if (!same || !mixed) {
        auto difference = same ? MathStructure(1) :
            a->call(function, pair(STRUCT_ADDITION, a->argument, signedPart(b->argument, true)));
        out.add(difference, scale);
    }
    out.add(a->call(function, sum), sumScale);
    return true;
}

static bool reduceTerms(Calculator *c, const MathStructure &m, bool degrees, Number scale, Harmonics &out) {
    if (c->aborted()) return false;
    if (m.isNegate()) {
        scale.negate();
        return reduceTerms(c, m[0], degrees, scale, out);
    }
    if (m.isAddition()) {
        bool changed = false;
        for (size_t i = 0; i < m.size(); ++i) changed |= reduceTerms(c, m[i], degrees, scale, out);
        return changed;
    }
    if (m.isMultiplication() && m.size() > 1 && m[0].isNumber() && m[0].number().isRational()) {
        auto part = m;
        part.delChild(1);
        if (part.size() == 1) part.setToChild(1);
        auto coefficient = scale;
        coefficient *= m[0].number();
        if (reducePower(c, part, degrees, coefficient, out)) return true;
    }
    if (reducePower(c, m, degrees, scale, out)) return true;
    out.add(m, scale);
    return false;
}

struct Log {
    int id;
    MathStructure argument;
    std::optional<MathStructure> base;

    MathStructure call(Calculator *c, const MathStructure &value) const {
        auto result = MathStructure(c->getFunctionById(id), &value, nullptr);
        if (base) result.addChild(*base);
        return result;
    }
};

static std::optional<Log> readLog(const MathStructure &m) {
    const int id = functionID(m);
    if (id == FUNCTION_ID_LOG && m.size() == 1) return Log{id, m[0], {}};
    if (id == FUNCTION_ID_LOGN && m.size() == 2) return Log{id, m[0], m[1]};
    if (m.isFunction() && m.size() == 1) {
        const auto *saved = symbolicCall(m);
        const auto &name = m.function()->referenceName();
        const int base = saved ? saved->logBase : name == "log10" ? 10 : name == "log2" ? 2 : 0;
        if (base) return Log{FUNCTION_ID_LOGN, m[0], MathStructure(base)};
    }
    return {};
}

static bool positive(const MathStructure &m) {
    if (m.isNumber()) return !m.isApproximate() && !m.isInfinity() && m.number().isPositive();
    if (m.isVariable() && m.variable()->isKnown()) {
        const auto &name = m.variable()->referenceName();
        return name == "pi" || name == "e";
    }
    if (m.isPower()) return positive(m[0]) && smallInteger(m[1]) != 0;
    if ((!m.isMultiplication() && !m.isAddition() && !m.isDivision() && !m.isInverse()) || !m.size())
        return false;
    for (size_t i = 0; i < m.size(); ++i) if (!positive(m[i])) return false;
    return true;
}

class LogGuards {
    std::vector<std::string> requirements;
    bool omitted = false;

    bool require(const MathStructure &expression, const char *test, bool proved) {
        if (proved) return true;
        if (!omitted) {
            auto text = domainExpression(expression) + test;
            if (std::find(requirements.begin(), requirements.end(), text) == requirements.end()) {
                if (text.size() > 32 || requirements.size() == 4) omitted = true;
                else requirements.push_back(std::move(text));
            }
        }
        return false;
    }

public:
    bool argument(const MathStructure &m) { return require(m, " > 0", positive(m)); }

    bool base(const Log &log) {
        if (!log.base) return true;
        const auto &m = *log.base;
        const bool aboveZero = argument(m);
        // Approximations and unresolved bases cannot prove b != 1.
        const bool notOne = m.isNumber() && !m.isApproximate() && !m.isOne() ||
            m.isVariable() && positive(m);
        return require(m, " ≠ 1", notOne) && aboveZero;
    }

    std::string text() const {
        if (omitted) return "positive arguments and a valid base";
        std::string text;
        auto ordered = requirements;
        std::sort(ordered.begin(), ordered.end());
        for (const auto &requirement : ordered) {
            if (!text.empty()) text += " and ";
            text += requirement;
        }
        return text;
    }
};

// Only bypass normal evaluation when the entire retained expression has a
// bounded, exact interpretation. In particular, a valid log term must not
// hide an invalid sibling.
static bool retainableSource(Calculator *c, const MathStructure &m, bool degrees) {
    if (const auto log = readLog(m)) {
        LogGuards guards;
        return positive(log->argument) && guards.base(*log);
    }
    if (const auto trig = readTrig(c, m, degrees))
        return retainableSource(c, trig->argument, degrees);
    if (m.isNumber()) return !m.isApproximate() && !m.isInfinity();
    if (m.isSymbolic() || m.isVariable() && (!m.variable()->isKnown() || positive(m))) return true;
    if (m.isInverse() || m.isDivision()) {
        if (!positive(m[m.size() - 1])) return false;
    } else if (m.isPower()) {
        if (smallInteger(m[1]) <= 0 && !positive(m[0])) return false;
        if (!smallInteger(m[1])) return false;
    } else if (!m.isAddition() && !m.isMultiplication() && !m.isNegate()) {
        return false;
    }
    for (size_t i = 0; i < m.size(); ++i) {
        if (!retainableSource(c, m[i], degrees)) return false;
    }
    return true;
}

static void preserveCalls(Calculator *c, MathStructure &m, bool degrees) {
    if (c->aborted()) return;
    if (const auto trig = readTrig(c, m, degrees)) {
        m = trig->call(trig->id, trig->argument);
    } else if (const auto log = readLog(m); log && log->base && m.size() == 1) {
        // Snapshot logarithm aliases as an explicit base.
        m = log->call(c, log->argument);
    } else if (arithmetic(m)) {
        for (size_t i = 0; i < m.size(); ++i) {
            preserveCalls(c, m[i], degrees);
            m.childUpdated(i + 1);
        }
    }
}

static void logFactors(const MathStructure &m, int sign, std::vector<std::pair<MathStructure, int>> &factors) {
    if (m.isMultiplication()) {
        for (size_t i = 0; i < m.size(); ++i) logFactors(m[i], sign, factors);
    } else if (m.isDivision()) {
        logFactors(m[0], sign, factors);
        logFactors(m[1], -sign, factors);
    } else if (m.isInverse()) {
        logFactors(m[0], -sign, factors);
    } else if (m.isPower() && smallInteger(m[1])) {
        factors.emplace_back(m[0], sign * smallInteger(m[1]));
    } else {
        factors.emplace_back(m, sign);
    }
}

static std::optional<MathStructure> expandLog(Calculator *c, const Log &log, LogGuards &guards) {
    std::vector<std::pair<MathStructure, int>> factors;
    logFactors(log.argument, 1, factors);
    if (factors.size() == 1 && factors[0].second == 1) return {};
    bool proved = guards.base(log);
    for (const auto &[factor, _] : factors) proved &= guards.argument(factor);
    if (!proved) return {};
    Harmonics expanded;
    for (const auto &[factor, exponent] : factors) expanded.add(log.call(c, factor), Number(exponent));
    return expanded.expression();
}

static std::optional<Log> logTerm(MathStructure term, int &coefficient) {
    if (term.isNegate()) {
        coefficient = -1;
        return readLog(term[0]);
    }
    if (term.isMultiplication() && term.size() == 2) {
        for (size_t i = 0; i < 2; ++i) {
            if (const int scale = smallInteger(term[i])) {
                coefficient = scale;
                return readLog(term[1 - i]);
            }
        }
    }
    coefficient = 1;
    return readLog(term);
}

static std::optional<MathStructure> condenseLogs(Calculator *c, const MathStructure &m, LogGuards &guards) {
    if (!m.isAddition() || m.size() < 2 || m.size() > 16) return {};
    std::vector<std::pair<Log, int>> terms;
    for (size_t i = 0; i < m.size(); ++i) {
        int coefficient;
        auto log = logTerm(m[i], coefficient);
        if (!log) return {};
        if (!terms.empty()) {
            const auto &first = terms.front().first;
            if (log->id != first.id || log->base.has_value() != first.base.has_value() ||
                (log->base && !log->base->equals(*first.base))) return {};
        }
        terms.emplace_back(std::move(*log), coefficient);
    }
    bool proved = guards.base(terms.front().first);
    for (const auto &[log, _] : terms) proved &= guards.argument(log.argument);
    if (!proved) return {};
    Number scalar(1);
    MathStructure argument(1);
    for (const auto &[log, coefficient] : terms) {
        const auto &factor = log.argument;
        if (factor.isNumber() && factor.number().isRational()) {
            auto value = factor.number();
            const auto &q = value.internalRational();
            // Keep the intermediate rational product bounded as well as the AST.
            const auto bits = std::max(mpz_sizeinbase(mpq_numref(q), 2), mpz_sizeinbase(mpq_denref(q), 2));
            if (bits > 32) return {};
            if (!value.raise(Number(coefficient))) return {};
            scalar *= value;
        } else {
            argument = product(argument, powerOf(factor, coefficient));
        }
    }
    return terms.front().first.call(c, product(MathStructure(scalar), argument));
}

static bool transform(Calculator *c, MathStructure &m, QalcFormID form, bool degrees, LogGuards &guards,
                      unsigned &remaining, unsigned &nodes, unsigned &terms, bool &exhausted) {
    if (c->aborted() || !remaining || exhausted) return false;
    --remaining;
    std::optional<MathStructure> replacement;
    if (form == QALC_FORM_EXPANDED_TRIG) {
        if (const auto trig = readTrig(c, m, degrees)) replacement = expandTrig(*trig);
    } else if (form == QALC_FORM_POWER_REDUCED) {
        Harmonics terms;
        if (reduceTerms(c, m, degrees, Number(1), terms)) replacement = terms.expression();
    } else if (form == QALC_FORM_EXPANDED_LOGS) {
        if (const auto log = readLog(m)) replacement = expandLog(c, *log, guards);
    } else if (form == QALC_FORM_CONDENSED) {
        replacement = condenseLogs(c, m, guards);
    }
    if (replacement) {
        if (!fits(c, *replacement, nodes, terms)) {
            exhausted = true;
            return false;
        }
        m = std::move(*replacement);
        return true;
    }
    if (!arithmetic(m) || form == QALC_FORM_POWER_REDUCED) return false;
    bool changed = false;
    for (size_t i = 0; i < m.size() && remaining; ++i) {
        if (transform(c, m[i], form, degrees, guards, remaining, nodes, terms, exhausted)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    }
    return changed;
}

static std::optional<MathStructure> view(Calculator *c, const MathStructure &source, QalcFormID form,
                                        bool degrees, std::string *requirement = nullptr) {
    if (form == QALC_FORM_EXPANDED) {
        if (readLog(source)) form = QALC_FORM_EXPANDED_LOGS;
        else if (readTrig(c, source, degrees)) form = QALC_FORM_EXPANDED_TRIG;
        else return {};
    }
    LogGuards guards;
    auto display = source;
    unsigned remaining = nodeLimit, nodes = nodeLimit, terms = termLimit;
    bool exhausted = false;
    const bool changed = transform(c, display, form, degrees, guards, remaining, nodes, terms, exhausted);
    const auto required = guards.text();
    if (requirement) *requirement = required;
    if (!changed || exhausted || !required.empty() || !fits(c, display) || display.equals(source)) return {};
    return display;
}

static void inspect(Calculator *c, const MathStructure &source, bool degrees, EvaluationEvidence &evidence) {
    if (source.isApproximate() || (!arithmetic(source) && !source.isFunction()) || !fits(c, source)) return;
    const auto roots = [&](auto &&roots, const MathStructure &part) -> unsigned {
        if (c->aborted()) return 0;
        if (part.isFunction()) {
            const int id = functionID(part);
            if (id == FUNCTION_ID_SIN || id == FUNCTION_ID_COS) return trig | power;
            return readLog(part) ? logs | condensed : 0;
        }
        unsigned found = 0;
        if (arithmetic(part))
            for (size_t i = 0; i < part.size(); ++i) found |= roots(roots, part[i]);
        return found;
    };
    const auto candidates = roots(roots, source);
    if (!candidates) return;
    if (readTrig(c, source, degrees)) evidence.rewriteOffers |= topTrig;
    if (readLog(source)) evidence.rewriteOffers |= topLog;
    for (auto [form, offer] : {std::pair{QALC_FORM_EXPANDED_TRIG, trig}, {QALC_FORM_POWER_REDUCED, power},
                               {QALC_FORM_EXPANDED_LOGS, logs}, {QALC_FORM_CONDENSED, condensed}}) {
        if (!(candidates & offer)) continue;
        auto *requirement = form == QALC_FORM_CONDENSED ? &evidence.condensedRequirement
            : form == QALC_FORM_EXPANDED_LOGS ? &evidence.expandedLogsRequirement : nullptr;
        std::string localRequirement;
        if (view(c, source, form, degrees, requirement && requirement->empty() ? &localRequirement : nullptr))
            evidence.rewriteOffers |= offer;
        if (!localRequirement.empty()) *requirement = std::move(localRequirement);
    }
}
} // namespace guarded_rewrite

static bool domainPureFunction(int id) {
    return isForwardTrig(id) || id == FUNCTION_ID_SQRT || id == FUNCTION_ID_ROOT ||
        id == FUNCTION_ID_LOG || id == FUNCTION_ID_LOGN || id == FUNCTION_ID_EXP ||
        id == FUNCTION_ID_ABS || id == FUNCTION_ID_ASIN || id == FUNCTION_ID_ACOS ||
        id == FUNCTION_ID_ATAN || id == FUNCTION_ID_SINH || id == FUNCTION_ID_COSH || id == FUNCTION_ID_TANH;
}

static bool domainCanEvaluate(const MathStructure &m, unsigned depth = 0) {
    if (depth > 32) return false;
    if (m.isVariable() && m.variable()->isKnown()) {
        const auto &name = m.variable()->referenceName();
        return name == "pi" || name == "e" || name == "i";
    }
    if (m.isFunction() && !domainPureFunction(m.function()->id())) return false;
    for (size_t i = 0; i < m.size(); ++i)
        if (!domainCanEvaluate(m[i], depth + 1)) return false;
    return true;
}

// Clipboard snapshots are a bounded value grammar. The decoder constructs nodes
// directly, so no clipboard string is passed to libqalculate's expression parser.
class ValueSnapshot {
    static constexpr unsigned maxNodes = 1100;
    static constexpr size_t maxBytes = 60 * 1024;
    unsigned nodes = 0;
    bool distribution = false;

    unsigned rationalBits() const { return distribution ? distributionFractionBits : 16'384; }
    long floatExponentLimit() const { return distribution ? 16'000'000 : 1'000'000; }

    static bool atom(const std::string &s) {
        return !s.empty() && s.size() <= 128 && s.find_first_of(" \t\n\r") == std::string::npos;
    }

    static bool integrationConstantName(const std::string &name) {
        return name == "C" || (name.size() > 2 && name.compare(0, 2, "C_") == 0 &&
            std::all_of(name.begin() + 2, name.end(), [](char digit) { return digit >= '0' && digit <= '9'; }));
    }

    static bool integerText(const std::string &s) {
        const auto start = !s.empty() && s.front() == '-' ? 1u : 0u;
        return s.size() > start && std::all_of(s.begin() + start, s.end(), [](unsigned char c) {
            return c >= '0' && c <= '9';
        });
    }

    static bool hexDigits(const std::string &s, size_t limit = 4097) {
        const auto start = !s.empty() && s[0] == '-' ? 1u : 0u;
        return s.size() > start && s.size() <= limit &&
            std::all_of(s.begin() + start, s.end(), [](unsigned char c) {
                return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            });
    }

    bool writeFloat(std::ostream &out, mpfr_srcptr value) const {
        if (!mpfr_number_p(value) || mpfr_get_prec(value) > 4096) return false;
        mpz_class mantissa;
        const auto exponent = mpfr_get_z_2exp(mantissa.get_mpz_t(), value);
        if (!mpfr_zero_p(value) && (exponent < -floatExponentLimit() || exponent > floatExponentLimit())) return false;
        out << (mpfr_zero_p(value) ? 0 : exponent) << ' ' << mantissa.get_str(16) << ' ';
        return true;
    }

    bool readFloat(std::istream &in, Number &number) const {
        long exponent;
        std::string mantissa;
        if (!(in >> exponent >> mantissa) || exponent < -floatExponentLimit() || exponent > floatExponentLimit() ||
            !hexDigits(mantissa))
            return false;
        mpz_class value(mantissa, 16);
        auto bits = mpz_sizeinbase(value.get_mpz_t(), 2);
        if (bits > 4096) return false;
        mpfr_t decoded;
        mpfr_init2(decoded, std::max<size_t>(bits, 2));
        mpfr_set_z_2exp(decoded, value.get_mpz_t(), exponent, MPFR_RNDN);
        number.setInternal(decoded);
        for (auto *endpoint : {&number.internalLowerFloat(), &number.internalUpperFloat()}) {
            mpfr_set_prec(*endpoint, mpfr_get_prec(decoded));
            mpfr_set(*endpoint, decoded, MPFR_RNDN);
        }
        mpfr_clear(decoded);
        return true;
    }

    bool writeNumber(std::ostream &out, const Number &number) const {
        if (number.hasImaginaryPart()) {
            out << "j ";
            return writeNumber(out, number.realPart()) && writeNumber(out, number.imaginaryPart());
        }
        if (number.isInfinite()) { out << (number.isNegative() ? "m " : "p "); return true; }
        const int precision = number.precision();
        if (precision < -1 || precision > 1233) return false;
        if (number.isRational()) {
            mpq_class rational(number.internalRational());
            if (mpz_sizeinbase(mpq_numref(rational.get_mpq_t()), 2) > rationalBits() ||
                mpz_sizeinbase(mpq_denref(rational.get_mpq_t()), 2) > rationalBits()) return false;
            out << "q " << precision << ' ' << number.isApproximate() << ' '
                << rational.get_num().get_str(16) << ' ' << rational.get_den().get_str(16) << ' ';
            return true;
        }
        if (!number.isFloatingPoint()) return false;
        out << (number.isInterval() ? "i " : "f ") << precision << ' ';
        return writeFloat(out, number.internalLowerFloat()) &&
            (!number.isInterval() || writeFloat(out, number.internalUpperFloat()));
    }

    bool readNumber(std::istream &in, Number &number, bool complex = true) const {
        char tag;
        if (!(in >> tag)) return false;
        if (tag == 'j' && complex) {
            Number imag;
            if (!readNumber(in, number, false) || !readNumber(in, imag, false)) return false;
            number.setImaginaryPart(imag);
            return true;
        }
        if (tag == 'p' || tag == 'm') {
            if (tag == 'p') number.setPlusInfinity(); else number.setMinusInfinity();
            return true;
        }
        int precision;
        if (!(in >> precision) || precision < -1 || precision > 1233) return false;
        if (tag == 'q') {
            bool approximate;
            std::string numerator, denominator;
            if (!(in >> approximate >> numerator >> denominator) ||
                !hexDigits(numerator, rationalBits() / 4 + 1) || !hexDigits(denominator, rationalBits() / 4 + 1))
                return false;
            mpz_class n(numerator, 16), d(denominator, 16);
            if (d <= 0 || (distribution && (mpz_sizeinbase(n.get_mpz_t(), 2) > rationalBits() ||
                mpz_sizeinbase(d.get_mpz_t(), 2) > rationalBits()))) return false;
            mpq_class rational(n, d);
            rational.canonicalize();
            number.setInternal(*reinterpret_cast<const mpq_t *>(rational.get_mpq_t()));
            number.setApproximate(approximate);
        } else if (tag == 'f' || tag == 'i') {
            if (!readFloat(in, number)) return false;
            if (tag == 'i') {
                Number lower(number), upper;
                if (!readFloat(in, upper) || lower.isGreaterThan(upper) || !number.setInterval(lower, upper)) return false;
                if (number.isFloatingPoint()) {
                    mpfr_set_prec(number.internalLowerFloat(), mpfr_get_prec(lower.internalLowerFloat()));
                    mpfr_set_prec(number.internalUpperFloat(), mpfr_get_prec(upper.internalUpperFloat()));
                    mpfr_set(number.internalLowerFloat(), lower.internalLowerFloat(), MPFR_RNDN);
                    mpfr_set(number.internalUpperFloat(), upper.internalUpperFloat(), MPFR_RNDN);
                }
            }
        } else return false;
        number.setPrecision(precision);
        return true;
    }

    static const std::map<char, StructureType> &operators() {
        static const std::map<char, StructureType> types{
            {'+', STRUCT_ADDITION}, {'*', STRUCT_MULTIPLICATION}, {'/', STRUCT_DIVISION},
            {'^', STRUCT_POWER}, {'-', STRUCT_NEGATE}, {'~', STRUCT_INVERSE}, {'[', STRUCT_VECTOR},
        };
        return types;
    }

    bool writeNode(std::ostream &out, const MathStructure &m, unsigned depth) {
        if (++nodes > maxNodes || depth >= 32 || out.tellp() > maxBytes) return false;
        if (m.isNumber()) { out << "n "; return writeNumber(out, m.number()); }
        if (m.isVariable() || m.isSymbolic()) {
            const auto &name = m.isSymbolic() ? m.symbol() : m.variable()->referenceName();
            if (!atom(name)) return false;
            if (m.isVariable() && !m.variable()->isKnown() && integrationConstantName(name)) {
                out << "k " << name << ' ';
            } else if (!m.isSymbolic() && m.variable()->isKnown()) {
                if (!domainCanEvaluate(m)) return false;
                out << "c " << name << ' ';
            } else out << (m.isSymbolic() ? "s " : "v ") << name << ' ';
            return true;
        }
        if (m.isUnit() || (m.isFunction() && dynamic_cast<const AngleUnitToken *>(m.function()))) {
            const bool opaque = !m.isUnit();
            const auto *unit = opaque ? static_cast<const AngleUnitToken *>(m.function())->unit : m.unit();
            const auto &name = unit->referenceName();
            const auto *prefix = opaque ? nullptr : m.prefix();
            const std::string prefixName = !prefix ? "-" : prefix == shared()->getDecimalNullPrefix() ? "~d"
                : prefix == shared()->getBinaryNullPrefix() ? "~b" : prefix->referenceName();
            if (!atom(name) || !atom(prefixName)) return false;
            out << (opaque ? "a " : "u ") << name << ' ' << prefixName << ' ';
            return true;
        }
        if (m.isFunction()) {
            int id = m.function()->id(), angle = -1, implicitLogBase = 0;
            if (const auto *call = symbolicCall(m)) {
                id = call->nativeID;
                if (isForwardTrig(id)) angle = int(call->angle);
                else if (id == FUNCTION_ID_SQRT) angle = -2;
                else implicitLogBase = call->logBase;
            }
            if (!domainPureFunction(id) && id != FUNCTION_ID_ERF) return false;
            out << "g " << id << ' ' << angle << ' ' << m.size() + (implicitLogBase != 0) << ' ';
            for (size_t i = 0; i < m.size(); ++i)
                if (!writeNode(out, m[i], depth + 1)) return false;
            return !implicitLogBase || writeNode(out, MathStructure(implicitLogBase), depth + 1);
        }
        for (const auto &[tag, type] : operators()) {
            if (m.type() != type) continue;
            out << tag << ' ' << m.size() << ' ';
            for (size_t i = 0; i < m.size(); ++i)
                if (!writeNode(out, m[i], depth + 1)) return false;
            return true;
        }
        return false;
    }

    bool readNode(std::istream &in, Calculator *c, MathStructure &m, unsigned depth) {
        char tag;
        if (++nodes > maxNodes || depth >= 32 || !(in >> tag)) return false;
        if (tag == 'n') {
            Number number;
            if (!readNumber(in, number)) return false;
            m.set(number);
            return true;
        }
        if (tag == 's' || tag == 'v' || tag == 'c' || tag == 'k' || tag == 'u' || tag == 'a') {
            std::string name;
            if (!(in >> name) || !atom(name)) return false;
            if (tag == 's') { m.set(name, false, true); return true; }
            if (tag == 'k') {
                if (!integrationConstantName(name)) return false;
                auto *constant = name == "C" ? c->getVariableById(VARIABLE_ID_C) : new UnknownVariable("", name);
                m.set(constant);
                if (name != "C") constant->destroy();
                return true;
            }
            if (tag == 'v') {
                auto *variable = c->getActiveVariable(name);
                if (variable && !variable->isKnown()) m.set(variable);
                else m.set(name, false, true);
                return true;
            }
            if (tag == 'c') {
                if (name != "pi" && name != "e" && name != "i") return false;
                auto *constant = c->getActiveVariable(name);
                if (!constant) return false;
                m.set(constant);
                return true;
            }
            std::string prefixName;
            if (!(in >> prefixName) || !atom(prefixName)) return false;
            auto *unit = c->getActiveUnit(name);
            auto *prefix = prefixName == "-" ? nullptr : prefixName == "~d" ? c->getDecimalNullPrefix()
                : prefixName == "~b" ? c->getBinaryNullPrefix() : c->getPrefix(prefixName);
            if (!unit || (prefixName != "-" && !prefix)) return false;
            m.set(unit, prefix);
            return tag == 'u' || substituteAngleUnits(c, m, false);
        }
        unsigned count;
        if (tag == 'g') {
            int id, angle;
            if (!(in >> id >> angle >> count) || (!domainPureFunction(id) && id != FUNCTION_ID_ERF) || count < 1 || count > 2)
                return false;
            auto *function = c->getFunctionById(id);
            if (!function || count < function->minargs() || count > function->maxargs()) return false;
            if (angle == -2 && id == FUNCTION_ID_SQRT) {
                function = principalSquareRoot();
            } else if (angle != -1) {
                if (!isForwardTrig(id) || angle < 0 || angle > int(AngleNotation::quantity)) return false;
                function = symbolicTrig(id, static_cast<AngleNotation>(angle));
            }
            m.set(function, nullptr);
        } else {
            const auto type = operators().find(tag);
            if (type == operators().end() || !(in >> count) || count > maxNodes - nodes) return false;
            if ((tag == '^' || tag == '/') && count != 2) return false;
            if ((tag == '-' || tag == '~') && count != 1) return false;
            if ((tag == '+' || tag == '*') && count < 2) return false;
            m.setType(type->second);
        }
        for (unsigned i = 0; i < count; ++i) {
            MathStructure child;
            if (!readNode(in, c, child, depth + 1)) return false;
            m.addChild(child);
        }
        return true;
    }

public:
    std::string write(const QalcValue &value) {
        if (value.polynomial || value.realSetWork) return {};
        std::ostringstream out;
        if (value.authoredAngleUncertainty) {
            out << "uncertain-angle ";
            return writeNode(out, value.exact, 0) && out.tellp() <= maxBytes ? out.str() : std::string();
        }
        if (value.measurement) {
            const auto &measurement = *value.measurement;
            out << "measurement " << measurement.id << ' ';
            if (!writeNumber(out, measurement.uncertainty) || !writeNode(out, measurement.nominal, 0)) return {};
            return out.tellp() <= maxBytes ? out.str() : std::string();
        }
        if (value.lineFit) {
            out << "line-fit ";
            return writeNumber(out, value.lineFit->slope) && writeNumber(out, value.lineFit->intercept)
                && out.tellp() <= maxBytes ? out.str() : std::string();
        }
        if (value.calculusExpansion) {
            const auto &result = *value.calculusExpansion;
            out << "calculus-expansion " << result.variable << ' ' << result.order << ' '
                << result.coefficients.size() << ' ';
            if (!writeNumber(out, rationalNumber(result.point))) return {};
            for (const auto &coefficient : result.coefficients)
                if (!writeNumber(out, rationalNumber(coefficient)) || out.tellp() > maxBytes) return {};
            if (result.order < 0 && !writeNode(out, result.factored, 0)) return {};
            return out.tellp() <= maxBytes ? out.str() : std::string();
        }
        if (value.realSet) {
            const auto &result = *value.realSet;
            out << "real-set " << result.variable << ' ' << result.domain << ' ' << result.set.roots.size() << ' ';
            for (const auto &root : result.set.roots) {
                out << root.index << ' ' << root.coefficients.size() << ' ';
                for (const auto &coefficient : root.coefficients) out << coefficient.get_str(16) << ' ';
                if (out.tellp() > maxBytes) return {};
            }
            out << result.set.intervals.size() << ' ';
            for (const auto &interval : result.set.intervals)
                out << interval.lower << ' ' << interval.upper << ' ' << interval.closedLower << ' ' << interval.closedUpper << ' ';
            return out.tellp() <= maxBytes ? out.str() : std::string();
        }
        if (value.characteristic) {
            const auto &polynomial = *value.characteristic;
            out << "characteristic " << polynomial.variable << ' ' << polynomial.coefficients.size() << ' ';
            for (const auto &coefficient : polynomial.coefficients)
                if (!writeNumber(out, rationalNumber(coefficient)) || out.tellp() > maxBytes) return {};
            return out.str();
        }
        if (value.affine) {
            out << "affine " << value.affine->complex << ' ' << value.affine->names.size() << ' ';
            for (const auto &name : value.affine->names) out << name << ' ';
            if (!writeNode(out, nativeMatrix(value.affine->solution.echelon), 0) || out.tellp() > maxBytes) return {};
            return out.str();
        }
        if (!value.solutionVariable.empty()) {
            if (!atom(value.solutionVariable)) return {};
            if (value.rootBracket) {
                const auto &scope = *value.rootBracket;
                out << "solution-bracket " << std::quoted(scope.lower) << ' ' << std::quoted(scope.upper) << ' '
                    << std::quoted(scope.errorBound) << ' ' << std::quoted(scope.lowerTree) << ' '
                    << std::quoted(scope.upperTree) << ' ';
            } else if (value.solutionSet) out << (value.complexSet ? "solution-set-complex " : "solution-set ");
            else if (!value.solveAlternatives.empty()) {
                out << "solution-conditional ";
                out << value.solveAlternatives.size() << ' ';
                for (const auto &branch : value.solveAlternatives) out << std::quoted(branch) << ' ';
            } else if (!value.periodParameter.empty()) out << "solution-periodic " << value.periodParameter << ' ';
            else if (value.solutionCoverage) out << "solution-" << value.solutionCoverage << ' ';
            else out << "solution ";
            out << value.solutionVariable << ' ';
        } else if (value.integerForm == IntegerForm::bezout) {
            out << "bezout " << value.bezoutOperands[0] << ' ' << value.bezoutOperands[1] << ' ';
        } else if (value.normalTail) {
            out << (value.normalTail->upper ? "normal-upper " : "normal-lower ");
            if (!writeNumber(out, value.normalTail->probability)) return {};
        } else if (value.matrixForm == MatrixForm::basis) out << "basis " << value.basisDimension << ' ';
        else if (const auto *form = matrixFormName(value.matrixForm)) out << form << ' ';
        else if (value.spectrumEstimate) out << "spectrum-estimate ";
        else if (value.certifiedSpectrum) out << "spectrum-certified ";
        else if (value.integerForm == IntegerForm::boolean) out << "integer-predicate ";
        else if (const auto *form = integerFormName(value.integerForm)) out << form << ' ';
        else if (value.coefficientVector) out << "coefficient-vector ";
        else if (value.antiderivative) out << "antiderivative ";
        else if (value.exactErf) out << "gaussian-integral ";
        else if (value.integralError >= 0) out << "quadrature " << std::setprecision(17) << value.integralError << ' ';
        else if (!value.collectVariable.empty()) out << "algebra-collected " << value.collectVariable << ' ';
        else if (value.distribution != DistributionResult::none) {
            distribution = true;
            out << (value.distribution == DistributionResult::estimate ? "distribution-estimate " : "distribution ");
        }
        else if (value.pairedScalar == PairedScalar::geometry) out << "paired-geometry ";
        else if (value.pairedScalar == PairedScalar::statistics) out << "paired-statistics ";
        else if (value.pairedScalar == PairedScalar::derived) out << "paired-derived ";
        else if (value.continuedFractionSource) {
            out << "certifiable-scalar ";
            if (!writeNode(out, *value.continuedFractionSource, 0)) return {};
        }
        else out << (value.algebra ? "algebra " : value.boolean ? "boolean " :
                     value.derivedInteger ? "derived-integer " : "value ");
        const auto &exact = value.spectrumEnclosures ? *value.spectrumEnclosures : value.exact;
        if (!writeNode(out, exact, 0) || out.tellp() > maxBytes) return {};
        return out.str();
    }

    std::optional<QalcValue> read(const char *snapshot) {
        if (std::strlen(snapshot) > maxBytes) return {};
        std::istringstream in(snapshot);
        std::string kind;
        if (!(in >> kind)) return {};
        QalcValue value;
        if (kind == "line-fit") {
            LineFit fit;
            if (!readNumber(in, fit.slope, false) || !readNumber(in, fit.intercept, false) ||
                !fit.slope.isReal() || !fit.intercept.isReal() || fit.slope.isInfinite() || fit.intercept.isInfinite() ||
                oversizedExact(MathStructure(fit.slope), pairedArithmeticBits) ||
                oversizedExact(MathStructure(fit.intercept), pairedArithmeticBits)) return {};
            in >> std::ws;
            if (!in.eof()) return {};
            value.exact.setUndefined();
            value.lineFit = std::move(fit);
            return value;
        }
        if (kind == "measurement") {
            MeasuredValue result;
            if (!(in >> result.id) || result.id.size() > 32 ||
                !std::all_of(result.id.begin(), result.id.end(), [](unsigned char ch) {
                    return (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-';
                }) || !readNumber(in, result.uncertainty, false) || !readNode(in, shared(), result.nominal, 0) ||
                !retainMeasurement(value, std::move(result))) return {};
            in >> std::ws;
            return in.eof() ? std::optional<QalcValue>(std::move(value)) : std::nullopt;
        }
        if (kind == "calculus-expansion") {
            CalculusExpansion result;
            size_t count;
            Number point;
            if (!(in >> result.variable >> result.order >> count) || !affineName(result.variable) ||
                result.order < -1 || result.order > int(polynomial::taylorOrderLimit) ||
                count > (result.order < 0 ? polynomial::closedSumDegreeLimit + 2 : unsigned(result.order + 1)) ||
                !readNumber(in, point, false) || !point.isRational() || point.isApproximate() ||
                oversizedExact(MathStructure(point), result.order < 0 ? 64 : 256) ||
                (result.order < 0 && !point.isInteger())) return {};
            result.point = mpq_class(point.internalRational());
            for (size_t i = 0; i < count; ++i) {
                Number coefficient;
                if (!readNumber(in, coefficient, false) || !coefficient.isRational() || coefficient.isApproximate() ||
                    oversizedExact(MathStructure(coefficient), result.order < 0 ? 512 : 4096)) return {};
                result.coefficients.emplace_back(coefficient.internalRational());
            }
            if (!result.coefficients.empty() && result.coefficients.back() == 0) return {};
            if (result.order < 0) {
                if (!readNode(in, shared(), result.factored, 0)) return {};
                const EvaluationOptions options;
                PolynomialSyntax syntax{shared(), nullptr, options};
                syntax.limitVariable = result.variable;
                const auto factored = syntax.read(result.factored);
                if (!factored || (!syntax.variables.empty() && syntax.variables != std::set<std::string>{result.variable}) ||
                    !polynomial::matchesClosedSum(*factored, result.coefficients, result.point)) return {};
            }
            in >> std::ws;
            if (!in.eof()) return {};
            value.exact.setUndefined();
            value.calculusExpansion = std::make_shared<CalculusExpansion>(std::move(result));
            return value;
        }
        if (kind == "real-set") {
            // Integer factors can have wider coefficients than the input
            // polynomial. Allow the degree-dependent factor height bound.
            constexpr auto factorBits = 4096 + 2 * polynomial::realSetDegreeLimit;
            RealSetValue result;
            size_t rootCount, intervalCount;
            if (!(in >> result.variable >> result.domain >> rootCount) || !polynomialVariable(result.variable) ||
                rootCount > polynomial::realSetEndpointLimit) return {};
            result.set.roots.resize(rootCount);
            for (auto &root : result.set.roots) {
                size_t coefficients;
                if (!(in >> root.index >> coefficients) || coefficients < 2 ||
                    coefficients > polynomial::realSetDegreeLimit + 1 || !root.index || root.index >= coefficients)
                    return {};
                for (size_t i = 0; i < coefficients; ++i) {
                    std::string hex;
                    if (!(in >> hex) || !hexDigits(hex) || hex.size() > (factorBits + 3) / 4 + 1) return {};
                    root.coefficients.emplace_back(hex, 16);
                    if (mpz_sizeinbase(root.coefficients.back().get_mpz_t(), 2) > factorBits) return {};
                }
                if (root.coefficients.back() == 0) return {};
                if (coefficients == 3 && root.coefficients[1] * root.coefficients[1] <=
                    4 * root.coefficients[0] * root.coefficients[2]) return {};
            }
            if (!(in >> intervalCount) || (result.domain ? intervalCount != 0 :
                !intervalCount || intervalCount > rootCount + 1)) return {};
            int previous = -1;
            bool previousClosed = false;
            for (size_t i = 0; i < intervalCount; ++i) {
                polynomial::Interval interval;
                if (!(in >> interval.lower >> interval.upper >> interval.closedLower >> interval.closedUpper)) return {};
                const auto [lo, hi, closedLo, closedHi] = interval;
                if (lo < -1 || lo >= int(rootCount) || hi < -1 || hi >= int(rootCount) ||
                    (lo == -1 && (i != 0 || closedLo)) ||
                    (hi == -1 && (i + 1 != intervalCount || closedHi)) ||
                    (lo >= 0 && hi >= 0 && (lo > hi || (lo == hi && !(closedLo && closedHi)))) ||
                    (i > 0 && (lo < previous || (lo == previous && (previousClosed || closedLo))))) return {};
                previous = hi;
                previousClosed = closedHi;
                result.set.intervals.push_back(interval);
            }
            in >> std::ws;
            if (!in.eof()) return {};
            value.exact.setUndefined();
            value.realSet = std::make_shared<RealSetValue>(std::move(result));
            return value;
        }
        if (kind == "characteristic") {
            CharacteristicPolynomial polynomial;
            size_t count;
            if (!(in >> polynomial.variable >> count) || !affineName(polynomial.variable) || count < 2 || count > 33)
                return {};
            for (size_t i = 0; i < count; ++i) {
                Number coefficient;
                if (!readNumber(in, coefficient, false) || !coefficient.isRational() || coefficient.isApproximate())
                    return {};
                polynomial.coefficients.emplace_back(coefficient.internalRational());
            }
            in >> std::ws;
            if (!in.eof() || polynomial.coefficients.back() != 1) return {};
            value.exact = polynomialExpression(polynomial.variable, polynomial.coefficients);
            value.characteristic = std::make_shared<CharacteristicPolynomial>(std::move(polynomial));
            return value;
        }
        if (kind == "affine") {
            AffineSystem system;
            size_t names;
            if (!(in >> system.complex >> names) || names > 32) return {};
            system.names.resize(names);
            std::set<std::string> distinct;
            for (auto &name : system.names)
                if (!(in >> name) || !affineName(name) || !distinct.insert(name).second) return {};
            MathStructure reduced;
            if (!readNode(in, shared(), reduced, 0)) return {};
            auto matrix = exactMatrix(reduced, 33);
            if (!matrix || matrix->columns < 2 || (names && names != matrix->columns - 1)) return {};
            system.solution = linear::affineFromEchelon(std::move(*matrix));
            if (system.solution.status != linear::AffineSolution::Status::ok) return {};
            in >> std::ws;
            if (!in.eof()) return {};
            value.exact = affineValue(system);
            value.affine = std::make_shared<AffineSystem>(std::move(system));
            return value;
        }
        if (kind == "rref") value.matrixForm = MatrixForm::rref;
        else if (kind == "residues") value.matrixForm = MatrixForm::residues;
        else if (kind == "rank") value.matrixForm = MatrixForm::rank;
        else if (kind == "basis") {
            value.matrixForm = MatrixForm::basis;
            if (!(in >> value.basisDimension) || !value.basisDimension || value.basisDimension > 32) return {};
        } else if (kind == "spectrum-estimate") value.spectrumEstimate = true;
        else if (kind == "spectrum-certified") {
            // Match the exact tag sealed by the private clipboard.
            if (std::strncmp(snapshot, "spectrum-certified ", 19) != 0) return {};
            value.certifiedSpectrum = true;
        }
        else if (kind == "algebra" || kind == "algebra-collected") {
            value.algebra = true;
            if (kind == "algebra-collected" && (!(in >> value.collectVariable) || !polynomialVariable(value.collectVariable)))
                return {};
        }
        else if (kind == "coefficient-vector") value.coefficientVector = true;
        else if (kind == "antiderivative") value.antiderivative = true;
        else if (kind == "gaussian-integral") value.exactErf = true;
        else if (kind == "quadrature") {
            if (!(in >> value.integralError) || !std::isfinite(value.integralError) || value.integralError < 0) return {};
        }
        else if (kind == "boolean") value.boolean = true;
        else if (kind == "derived-integer") value.derivedInteger = true;
        else if (kind == "integer-predicate") {
            value.boolean = true;
            value.integerForm = IntegerForm::boolean;
        } else if (kind == "congruence") value.integerForm = IntegerForm::congruence;
        else if (kind == "list") value.integerForm = IntegerForm::list;
        else if (kind == "tuple") value.integerForm = IntegerForm::tuple;
        else if (kind == "bezout") {
            value.integerForm = IntegerForm::bezout;
            value.bezoutOperands.resize(2);
            for (auto &text : value.bezoutOperands)
                if (!(in >> text) || text.size() > 1235 || !integerText(text)) return {};
        } else if (kind == "solution" || kind == "solution-conditional" || kind == "solution-periodic" ||
                   kind == "solution-complete" || kind == "solution-partial" || kind == "solution-searched" ||
                   kind == "solution-set" || kind == "solution-set-complex" || kind == "solution-bracket") {
            if (kind == "solution-bracket") {
                auto &scope = value.rootBracket.emplace();
                if (!(in >> std::quoted(scope.lower) >> std::quoted(scope.upper) >> std::quoted(scope.errorBound) >>
                      std::quoted(scope.lowerTree) >> std::quoted(scope.upperTree))) return {};
                const auto validLabel = [](const std::string &label) {
                    return !label.empty() && label.size() <= 128 && std::none_of(label.begin(), label.end(),
                        [](unsigned char ch) { return ch < 32 || ch == 127; });
                };
                if (!validLabel(scope.lower) || !validLabel(scope.upper) ||
                    scope.lowerTree.size() > 4096 || scope.upperTree.size() > 4096 ||
                    (!scope.errorBound.empty() && scope.errorBound != "0" &&
                     (scope.errorBound.size() > 10 || scope.errorBound.rfind("1e", 0) != 0 ||
                      !integerText(scope.errorBound.substr(2))))) return {};
                value.solutionCoverage = scope.errorBound.empty() ? "searched" : "bracketed";
            }
            value.solutionSet = kind == "solution-set" || kind == "solution-set-complex";
            value.complexSet = kind == "solution-set-complex";
            if (kind == "solution-complete") value.solutionCoverage = "complete";
            if (kind == "solution-partial") value.solutionCoverage = "partial";
            if (kind == "solution-searched") value.solutionCoverage = "searched";
            if (kind == "solution-periodic") {
                if (!(in >> value.periodParameter) || (value.periodParameter != "n" && value.periodParameter != "k")) return {};
                value.solutionCoverage = "complete";
            }
            if (kind == "solution-conditional") {
                value.solutionCoverage = "conditional";
                size_t count;
                if (!(in >> count) || count < 1 || count > 2) return {};
                value.solveAlternatives.resize(count);
                for (auto &branch : value.solveAlternatives)
                    if (!(in >> std::quoted(branch)) || branch.empty() || branch.size() > 512) return {};
            }
            if (!(in >> value.solutionVariable) || !atom(value.solutionVariable)) return {};
        } else if (kind == "normal-upper" || kind == "normal-lower") {
            Number tail;
            if (!readNumber(in, tail, false) || !tail.isPositive() || !tail.isLessThan(Number(1, 2))) return {};
            value.normalTail = NormalTail{tail, kind == "normal-upper"};
        } else if (kind == "uncertain-angle") value.authoredAngleUncertainty = true;
        else if (kind == "distribution-estimate" || kind == "distribution") {
            distribution = true;
            value.distribution = kind == "distribution-estimate" ? DistributionResult::estimate : DistributionResult::value;
        }
        else if (kind == "paired-geometry") value.pairedScalar = PairedScalar::geometry;
        else if (kind == "paired-statistics") value.pairedScalar = PairedScalar::statistics;
        else if (kind == "paired-derived") value.pairedScalar = PairedScalar::derived;
        else if (kind == "certifiable-scalar") {
            MathStructure source;
            if (!readNode(in, shared(), source, 0) || !ComparisonEnclosure(shared(), false).encloses(source)) return {};
            value.continuedFractionSource = std::make_shared<MathStructure>(std::move(source));
        }
        else if (kind != "value") return {};
        if (value.certifiedSpectrum) {
            SpectrumPrecision precision;
            if (!readNode(in, shared(), value.exact, 0)) return {};
            if (value.exact.isApproximate())
                value.spectrumEnclosures = std::make_shared<MathStructure>(value.exact);
        } else if (!readNode(in, shared(), value.exact, 0)) return {};
        if (value.boolean && !value.exact.isZero() && !value.exact.isOne()) return {};
        if (value.derivedInteger && !exactInteger(value.exact)) return {};
        if (!value.solutionVariable.empty() && !value.exact.isVector()) return {};
        const auto &exact = value.exact;
        if (value.pairedScalar != PairedScalar::none && (exact.containsUnknowns() || !exact.representsReal(true) ||
            exact.containsInfinity(false, true, true))) return {};
        if (value.distribution == DistributionResult::estimate && !exact.isApproximate()) return {};
        if (value.coefficientVector && (!exact.isVector() || exact.isMatrix() || !exact.size() || exact.size() > 129))
            return {};
        if (value.certifiedSpectrum &&
            (!exact.isVector() || exact.isMatrix() || exact.size() < 2 || exact.size() > linear::spectrumDegreeLimit))
            return {};
        if (value.rootBracket) {
            if (exact.size() != 1 || exact[0].isInfinity()) return {};
            const auto &root = exact[0];
            if (value.rootBracket->errorBound == "0") {
                if (root.isApproximate() || !root.representsReal()) return {};
            } else if (!root.isNumber() || !root.number().isReal() || !root.isApproximate() ||
                       root.number().isInterval()) return {};
        }
        if (value.exactErf && (exact.isApproximate() || exact.containsUnknowns() ||
            !exact.containsFunction(shared()->getFunctionById(FUNCTION_ID_ERF)) || !exact.representsReal())) return {};
        if (value.integralError >= 0 && (!exact.isNumber() || !exact.isApproximate() ||
            !exact.number().isReal() || exact.isInfinity())) return {};
        if (value.normalTail && (!exact.isNumber() || !exact.isApproximate() || !exact.number().isReal() ||
            !exact.number().isGreaterThanOrEqualTo(0) || !exact.number().isLessThanOrEqualTo(1))) return {};
        if (value.matrixForm == MatrixForm::basis &&
            (!exact.isVector() || (exact.size() && (!exact.isMatrix() || exact.columns() != value.basisDimension)))) return {};
        if ((value.matrixForm == MatrixForm::rref || value.matrixForm == MatrixForm::residues) && !exact.isMatrix()) return {};
        if (value.matrixForm == MatrixForm::rank && !exactInteger(exact)) return {};
        if (value.integerForm == IntegerForm::bezout || value.integerForm == IntegerForm::congruence ||
            value.integerForm == IntegerForm::list || value.integerForm == IntegerForm::tuple) {
            if (!exact.isVector() || exact.size() == 0) return {};
            for (size_t i = 0; i < exact.size(); ++i)
                if (!exactInteger(exact[i]) || oversizedExact(exact[i], integerOperandBits)) return {};
        }
        if (value.integerForm == IntegerForm::tuple && exact.size() != 2) return {};
        if (value.integerForm == IntegerForm::congruence &&
            (exact.size() != 2 || !exact[0].number().isNonNegative() || !exact[1].number().isPositive() ||
             !exact[0].number().isLessThan(exact[1].number()))) return {};
        if (value.integerForm == IntegerForm::bezout) {
            if (exact.size() != 3) return {};
            const mpz_class a(value.bezoutOperands[0], 10), b(value.bezoutOperands[1], 10);
            if (mpz_sizeinbase(a.get_mpz_t(), 2) > integerOperandBits ||
                mpz_sizeinbase(b.get_mpz_t(), 2) > integerOperandBits) return {};
            const mpz_class g(integer(exact[0].number())), s(integer(exact[1].number())), t(integer(exact[2].number()));
            mpz_class gcd;
            mpz_gcd(gcd.get_mpz_t(), a.get_mpz_t(), b.get_mpz_t());
            if (g != gcd || g != s * a + t * b) return {};
        }
        in >> std::ws;
        if (!in.eof()) return {};
        return value;
    }
};

char *qalc_value_snapshot(const QalcValue *value) {
    const auto snapshot = ValueSnapshot().write(*value);
    return snapshot.empty() ? nullptr : strdup(snapshot.c_str());
}

static const MathStructure *divisor(const MathStructure &m) {
    if (m.isDivision() && m.size() == 2) return &m[1];
    if (m.isInverse() && m.size() == 1) return &m[0];
    if (m.isPower() && m.size() == 2 && m[1].representsNegative()) return &m[0];
    return nullptr;
}

// Eliminate statically empty ranges before any traversal can inspect their operands.
// Bounds that depend on an enclosing index are checked by the runtime function.
static bool pruneEmptyRanges(MathStructure &m, const EvaluationOptions &eo, std::vector<MathStructure> &indices) {
    if (CALCULATOR->aborted()) return false;
    bool changed = false;
    const bool range = finiteRangeCall(m);
    for (size_t i = range ? 1 : 0; i < m.size(); ++i) {
        if (pruneEmptyRanges(m[i], eo, indices)) { m.childUpdated(i + 1); changed = true; }
    }
    auto pureBound = [&](const MathStructure &bound) {
        if (domainCanEvaluate(bound) || simpleConstant(bound)) return true;
        if (!(isCall(bound, FUNCTION_ID_MIN) || isCall(bound, FUNCTION_ID_MAX))) return false;
        for (size_t i = 0; i < bound.size(); ++i) if (!simpleConstant(bound[i])) return false;
        return true;
    };
    if (range && pureBound(m[1]) && pureBound(m[2])) {
        const auto from = evaluated(m[1], eo), to = evaluated(m[2], eo);
        bool empty = exactInteger(from) && exactInteger(to) && from.number().isGreaterThan(to.number());
        auto integerPolynomial = [&](auto &&test, const MathStructure &term) -> bool {
            if (exactInteger(term) || std::any_of(indices.begin(), indices.end(),
                [&](const auto &local) { return local.equals(term); })) return true;
            if (!term.isAddition() && !term.isMultiplication() && !term.isNegate()) return false;
            for (size_t i = 0; i < term.size(); ++i) if (!test(test, term[i])) return false;
            return true;
        };
        if (!empty && !indices.empty() && integerPolynomial(integerPolynomial, m[1]) &&
            integerPolynomial(integerPolynomial, m[2])) {
            auto difference = from;
            difference.calculateSubtract(to, eo);
            empty = exactInteger(difference) && difference.number().isPositive();
        }
        if (empty) {
            m.set(isCall(m, FUNCTION_ID_PRODUCT) ? 1 : 0);
            return true;
        }
    }
    if (range) {
        indices.push_back(m.size() > 3 && !m[3].isUndefined() ? m[3] :
                          MathStructure(CALCULATOR->getVariableById(VARIABLE_ID_X)));
        if (pruneEmptyRanges(m[0], eo, indices)) { m.childUpdated(1); changed = true; }
        indices.pop_back();
    }
    return changed;
}

static std::optional<MathStructure> inferredIntegralVariable(const MathStructure &body) {
    std::optional<MathStructure> variable;
    std::vector<MathStructure> locals;
    auto visit = [&](auto &&visit, const MathStructure &m) -> bool {
        if (CALCULATOR->aborted()) return false;
        if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) {
            if (std::any_of(locals.begin(), locals.end(), [&](const auto &local) { return m.equals(local); }))
                return true;
            if (variable) return m.equals(*variable);
            variable = m;
        }
        const bool binder = finiteRangeCall(m) || (isCall(m, FUNCTION_ID_INTEGRATE) &&
            m.size() >= 3 && !m[1].isUndefined() && !m[2].isUndefined());
        if (binder) {
            locals.push_back(m.size() > 3 ? m[3] : MathStructure(CALCULATOR->getVariableById(VARIABLE_ID_X)));
            const bool single = visit(visit, m[0]);
            locals.pop_back();
            return single && visit(visit, m[1]) && visit(visit, m[2]);
        }
        for (size_t i = 0; i < m.size(); ++i) if (!visit(visit, m[i])) return false;
        return true;
    };
    if (!visit(visit, body)) return std::nullopt;
    return variable.value_or(MathStructure(CALCULATOR->getVariableById(VARIABLE_ID_X)));
}

// Keep the symbolic proof in the real scalar grammar. Reject unbounded
// exponents and unknown calls before asking the calculator to transform them.
static bool calculusTree(const MathStructure &m, const MathStructure &variable, bool smooth,
                         bool angle = false, unsigned powerBudget = 64) {
    auto *c = CALCULATOR;
    if (c->aborted() || m.isApproximate()) return false;
    if (m.equals(variable) || m.isSymbolic()) return true;
    if (m.isNumber()) return m.number().isReal() && !m.isInfinity();
    if (m.isVariable()) {
        if (!m.variable()->isKnown() || m.variable()->id() == VARIABLE_ID_PI || m.variable()->id() == VARIABLE_ID_E)
            return true;
        if (m.variable()->isBuiltin()) return false;
        const auto &bound = static_cast<KnownVariable *>(m.variable())->get();
        return bound.isNumber() && !oversizedExact(bound, 4096) && calculusTree(bound, variable, smooth, angle, powerBudget);
    }
    if (m.isUnit()) return angle && !m.prefix() && m.unit() == c->getRadUnit();
    if (m.isPower()) {
        const auto &exponent = m[1];
        const bool exponential = m[0].isVariable() && m[0].variable()->id() == VARIABLE_ID_E;
        if (!exponential) {
            if (!exactInteger(exponent) || exponent.number().isLessThan(-static_cast<int>(powerBudget)) ||
                exponent.number().isGreaterThan(powerBudget)) return false;
            const auto magnitude = std::abs(exponent.number().intValue());
            if (magnitude > 1) powerBudget /= magnitude;
        }
    } else if (m.isFunction()) {
        if (m.size() != 1) return false;
        switch (m.function()->id()) {
            case FUNCTION_ID_SIN: case FUNCTION_ID_COS: case FUNCTION_ID_TAN:
                angle = true;
                break;
            case FUNCTION_ID_EXP: case FUNCTION_ID_LOG: case FUNCTION_ID_ATAN:
            case FUNCTION_ID_SINH: case FUNCTION_ID_COSH: case FUNCTION_ID_TANH:
                break;
            case FUNCTION_ID_ABS:
                if (smooth) return false;
                break;
            default: return false;
        }
    } else if (!guarded_rewrite::arithmetic(m)) return false;
    for (size_t i = 0; i < m.size(); ++i)
        if (!calculusTree(m[i], variable, smooth, angle, powerBudget)) return false;
    return true;
}

static EvaluationOptions exactCalculus(EvaluationOptions options) {
    options.approximation = APPROXIMATION_EXACT;
    options.auto_post_conversion = POST_CONVERSION_NONE;
    options.assume_denominators_nonzero = false;
    return options;
}

static void retainCalculusRadians(Calculator *c, MathStructure &m) {
    for (size_t i = 0; i < m.size(); ++i) {
        retainCalculusRadians(c, m[i]);
        m.childUpdated(i + 1);
    }
    if (!m.isFunction() || m.size() != 1 || !isForwardTrig(m.function()->id())) return;
    auto argument = m[0];
    if (takeAngle(c, argument, false) == AngleNotation::radians)
        m.set(symbolicTrig(m.function()->id(), AngleNotation::radians), &argument, nullptr);
}

static bool antiderivativeCall(const MathStructure &m) {
    if (!isCall(m, FUNCTION_ID_INTEGRATE) || !m.size() || (m.size() > 2 && !m[2].isUndefined())) return false;
    return m.size() == 1 || m[1].isUndefined() || m[1].isSymbolic() ||
        (m[1].isVariable() && !m[1].variable()->isKnown());
}

static bool containsAntiderivative(const MathStructure &m) {
    if (antiderivativeCall(m)) return true;
    for (size_t i = 0; i < m.size(); ++i)
        if (containsAntiderivative(m[i])) return true;
    return false;
}

static int checkedAntiderivative(MathStructure &result, const MathStructure &body, const MathStructure &variable,
                                 const EvaluationOptions &eo) {
    auto *c = CALCULATOR;
    auto unsupported = [] {
        runtimeFailure = {"Couldn't verify this antiderivative", QALC_STATUS_UNSUPPORTED};
        return 0;
    };
    if (!guarded_rewrite::fits(c, body)) {
        runtimeFailure = {"Antiderivative exceeds the calculation size limit", QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    if (!calculusTree(body, variable, false)) return unsupported();

    auto options = exactCalculus(eo);
    auto *unknown = new UnknownVariable("", symbolName(variable));
    auto *assumptions = new Assumptions;
    assumptions->setType(ASSUMPTION_TYPE_REAL);
    unknown->setAssumptions(assumptions);
    const MathStructure real(unknown);
    unknown->destroy();
    auto source = body;
    source.replace(variable, real);
    applyAngleDefaults(c, source, false);
    auto algebra = options;
    algebra.calculate_functions = false;

    std::vector<MathStructure> guards;
    auto rememberPoles = [&](auto &&visit, const MathStructure &m) -> bool {
        if (c->aborted()) return false;
        if (const auto *denominator = divisor(m)) {
            auto guard = evaluated(*denominator, algebra);
            if (guard.isZero() || guard.isUndefined() || guards.size() == 32) return false;
            guards.push_back(std::move(guard));
        }
        for (size_t i = 0; i < m.size(); ++i)
            if (!visit(visit, m[i])) return false;
        return true;
    };
    if (!rememberPoles(rememberPoles, source)) return unsupported();
    auto nonzero = [&](auto &&prove, const MathStructure &m) -> bool {
        const auto normalized = evaluated(m, algebra);
        if (normalized.representsNonZero()) return true;
        if (normalized.isPower() && exactInteger(normalized[1])) return prove(prove, normalized[0]);
        if (normalized.isMultiplication()) {
            for (size_t i = 0; i < normalized.size(); ++i)
                if (!prove(prove, normalized[i])) return false;
            return true;
        }
        return std::any_of(guards.begin(), guards.end(), [&](const auto &guard) {
            if (normalized.equals(guard)) return true;
            MathStructure quotient;
            if (!normalized.isRationalPolynomial() || !guard.isRationalPolynomial() ||
                !MathStructure::polynomialQuotient(guard, normalized, real, quotient, algebra)) return false;
            // libqalculate can return a quotient even with a nonzero remainder.
            quotient.multiply(normalized);
            quotient.subtract(guard);
            const auto remainder = evaluated(quotient, algebra);
            return remainder.isZero() && !remainder.isApproximate();
        });
    };
    // Certify where the original and the candidate are real and smooth.
    // For ln|u|, a nonzero u also proves (ln|u|)' = u'/u.
    auto onDomain = [&](auto &&visit, MathStructure &m, bool derivative) -> bool {
        if (c->aborted()) return false;
        if (const auto *denominator = divisor(m); denominator && !nonzero(nonzero, *denominator)) return false;
        if (m.isPower() && m[1].isZero() && !nonzero(nonzero, m[0])) return false;
        if (isCall(m, FUNCTION_ID_TAN)) return false;
        if (isCall(m, FUNCTION_ID_LOG)) {
            if (isCall(m[0], FUNCTION_ID_ABS)) {
                if (!nonzero(nonzero, m[0][0]) || !visit(visit, m[0][0], derivative)) return false;
                if (derivative) {
                    auto magnitude = m[0][0];
                    m.setChild(magnitude, 1);
                }
                return true;
            }
            if (!evaluated(m[0], algebra).representsPositive()) return false;
        }
        if (derivative && isCall(m, FUNCTION_ID_ABS) && !nonzero(nonzero, m[0])) return false;
        for (size_t i = 0; i < m.size(); ++i) {
            if (!visit(visit, m[i], derivative)) return false;
            m.childUpdated(i + 1);
        }
        return true;
    };
    if (!onDomain(onDomain, source, false)) return unsupported();

    c->beginTemporaryStopMessages();
    result = source;
    result.eval(options);
    const bool integrated = !result.isUndefined() && !result.isInfinity() &&
        result.integrate(real, options, true, 1, false, true, 3) > 0 &&
        guarded_rewrite::fits(c, result) && result.containsFunctionId(FUNCTION_ID_INTEGRATE, true) == 0;
    if (integrated) result.eval(options);
    auto derivative = result;
    bool verified = integrated && guarded_rewrite::fits(c, result) && calculusTree(result, real, false) &&
        onDomain(onDomain, derivative, true);
    if (verified) {
        applyAngleDefaults(c, derivative, false);
        verified = derivative.differentiate(real, options);
        if (verified) {
            derivative.replace(MathStructure(c->getRadUnit()), MathStructure(1));
            auto integrand = source;
            integrand.replace(MathStructure(c->getRadUnit()), MathStructure(1));
            derivative.subtract(integrand);
            // All divisors in the proof are valid on the authored components.
            options.assume_denominators_nonzero = true;
            options.warn_about_denominators_assumed_nonzero = false;
            derivative.eval(options);
            verified = derivative.isZero() && !derivative.isApproximate();
        }
    }
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return 0;
    if (!verified) return unsupported();
    result.replace(real, variable);
    // The symbol denotes an arbitrary constant independently on each
    // connected component. Keep it distinct from every authored parameter.
    std::string name = "C";
    for (unsigned suffix = 1; symbolName(variable) == name || containsAlgebraSymbol(body, name) ||
         (c->getActiveVariable(name) && c->getActiveVariable(name)->isKnown()); ++suffix)
        name = "C_" + std::to_string(suffix);
    auto *fresh = name == "C" ? c->getVariableById(VARIABLE_ID_C) : new UnknownVariable("", name);
    const MathStructure constant(fresh);
    if (name != "C") fresh->destroy();
    if (result.isZero()) result = constant;
    else result.add(constant);
    retainCalculusRadians(c, result);
    return 1;
}

static int checkedLimit(MathStructure &result, const MathStructure &arguments, const EvaluationOptions &eo) {
    auto *c = CALCULATOR;
    const auto unsupported = [] {
        runtimeFailure = {"Couldn't find this limit", QALC_STATUS_UNSUPPORTED};
        return 0;
    };
    const auto &body = arguments[0], &variable = arguments[2];
    const auto name = symbolName(variable);
    const auto options = exactCalculus(eo);
    if (name.empty()) {
        runtimeFailure = {"Choose the variable for this limit"};
        return 0;
    }
    if (!guarded_rewrite::fits(c, body) || !guarded_rewrite::fits(c, arguments[1])) {
        runtimeFailure = {"Limit exceeds the calculation size limit", QALC_STATUS_SIZE_LIMIT};
        return 0;
    }
    const auto &side = arguments[3];
    if (!exactInteger(side) || side.number().isLessThan(-1) || side.number().isGreaterThan(1)) {
        runtimeFailure = {"Use left or right for the limit direction"};
        return 0;
    }
    auto point = arguments[1];
    const auto infinitySyntax = [](const MathStructure &m) {
        if (m.isInfinity()) return true;
        if (!m.isVariable() || !m.variable()->isKnown()) return false;
        const auto &name = m.variable()->referenceName();
        return m.variable()->id() == VARIABLE_ID_PLUS_INFINITY || m.variable()->id() == VARIABLE_ID_MINUS_INFINITY ||
            name == "∞" || name == "infinity" || name == "inf" || name == "plus_infinity" || name == "minus_infinity";
    };
    const bool negatedInfinity = (point.isNegate() && infinitySyntax(point[0])) ||
        point.isMultiplication() && point.size() == 2 &&
        ((point[0].isMinusOne() && infinitySyntax(point[1])) || (infinitySyntax(point[0]) && point[1].isMinusOne()));
    if (!infinitySyntax(point) && !negatedInfinity && !calculusTree(point, variable, false)) return unsupported();
    point = evaluated(point, options);
    const bool infinite = point.isInfinity();
    if (point.containsUnknowns() || point.isApproximate() || (!infinite && !point.representsReal()) ||
        point.contains(variable) || hasUnit(point)) return unsupported();
    int direction = side.number().intValue();
    if (infinite) {
        if (direction != 0) {
            runtimeFailure = {"Left and right need a finite limit point"};
            return 0;
        }
        direction = point.number().isMinusInfinity() ? -1 : 1;
    }
    auto rationalLimit = [&](const MathStructure &operand) -> std::optional<polynomial::Limit> {
        if (!infinite && (!point.isNumber() || !point.number().isRational())) return {};
        PolynomialSyntax syntax{c, nullptr, options};
        syntax.limitVariable = name;
        const auto expression = syntax.read(operand);
        if (!expression || !hasIntegerPowers(*expression) ||
            (!syntax.variables.empty() && syntax.variables != std::set<std::string>{name})) return {};
        constexpr auto degree = polynomial::realSetDegreeLimit;
        if (oversizedExact(point, 256) || !PolynomialAdmission({name}, 2 * degree, degree).accepts(*expression))
            return polynomial::Limit{polynomial::Limit::Kind::tooLarge};
        const auto at = infinite ? std::nullopt : std::optional(mpq_class(point.number().internalRational()));
        return polynomial::rationalLimit(*expression, name, at, direction);
    };
    if (infinite || (point.isNumber() && point.number().isRational())) {
        if (const auto answer = rationalLimit(body)) {
            const auto &limit = *answer;
            using Kind = polynomial::Limit::Kind;
            switch (limit.kind) {
                case Kind::finite: result.set(rationalNumber(limit.value)); return 1;
                case Kind::positiveInfinity: case Kind::negativeInfinity: {
                    Number infinity;
                    if (limit.kind == Kind::negativeInfinity) infinity.setMinusInfinity();
                    else infinity.setPlusInfinity();
                    result.set(infinity);
                    return 1;
                }
                case Kind::differentSides:
                    runtimeFailure = {"Limit does not exist", QALC_STATUS_LIMIT_DNE, "complete"};
                    return 0;
                case Kind::nowhereDefined: return unsupported();
                case Kind::tooLarge:
                    runtimeFailure = {"Limit exceeds the calculation size limit", QALC_STATUS_SIZE_LIMIT};
                    return 0;
            }
        }
    }
    // For u -> 0 the base 1+u is eventually positive, and
    // log(1+u)/u tends to 1. Thus (1+u)^v tends to exp(lim(u*v)).
    if (body.isPower() && body.size() == 2) {
        auto increment = body[0];
        increment.subtract(MathStructure(1));
        using Kind = polynomial::Limit::Kind;
        const auto small = rationalLimit(increment);
        if (small && small->kind == Kind::finite && small->value == 0) {
            increment.multiply(body[1]);
            const auto exponent = rationalLimit(increment);
            if (exponent && exponent->kind == Kind::finite) {
                if (exponent->value == 0) result.set(1);
                else {
                    result.set(c->getVariableById(VARIABLE_ID_E));
                    if (exponent->value != 1) result.raise(rationalNumber(exponent->value));
                }
                return 1;
            }
        }
    }
    if (infinite || direction != 0) return unsupported();

    // libqalculate describes its general limit routine as unreliable. Use
    // its exact point values only after enclosing a real open neighborhood.
    const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
    ComparisonEnclosure::Ball center;
    if (!ComparisonEnclosure(c).bound(point, center.value)) return unsupported();
    auto continuous = [&](const MathStructure &m) {
        for (int radius : {-4, -12, -24, -48}) {
            ComparisonEnclosure::Ball neighborhood;
            arb_set(neighborhood.value, center.value);
            arb_add_error_2exp_si(neighborhood.value, radius);
            if (ComparisonEnclosure(c, variable, degrees, neighborhood.value).encloses(m)) return true;
        }
        return false;
    };
    auto atPoint = [&](MathStructure m) {
        m.replace(variable, point);
        m.eval(options);
        return m;
    };
    auto accept = [&](const MathStructure &m) {
        if (m.isUndefined() || m.isApproximate() || m.isInfinity() || m.containsUnknowns() ||
            !ComparisonEnclosure(c, variable, degrees).encloses(m)) return false;
        result = m;
        retainCalculusRadians(c, result);
        return true;
    };
    if (continuous(body) && accept(atPoint(body))) return 1;

    // Taylor's theorem on two smooth terms proves a quotient limit from the
    // first nonzero denominator derivative. Accept only a bounded order.
    MathStructure numerator(1), denominator(1);
    auto splitQuotient = [&](auto &&split, const MathStructure &m) -> void {
        if (m.isDivision()) {
            numerator.multiply(m[0]);
            denominator.multiply(m[1]);
        } else if (m.isInverse()) denominator.multiply(m[0]);
        else if (m.isPower() && exactInteger(m[1]) && m[1].number().isNegative() && !m[1].number().isLessThan(-16)) {
            auto factor = m[0];
            if (!m[1].isMinusOne()) factor.raise(MathStructure(-m[1].number().intValue()));
            denominator.multiply(factor);
        }
        else if (m.isMultiplication())
            for (size_t i = 0; i < m.size(); ++i) split(split, m[i]);
        else numerator.multiply(m);
    };
    splitQuotient(splitQuotient, body);
    // Exact radian differentiation includes its chain factor. Other angles
    // keep their existing explicit unsupported path for this proof.
    if (denominator.isOne() || (degrees && containsForwardTrig(body)) ||
        !calculusTree(numerator, variable, true) || !calculusTree(denominator, variable, true) ||
        !continuous(numerator) || !continuous(denominator) ||
        !atPoint(numerator).isZero() || !atPoint(denominator).isZero()) return unsupported();
    auto differentiate = [&](MathStructure &m) {
        applyAngleDefaults(c, m, false);
        if (!m.differentiate(variable, options) || !guarded_rewrite::fits(c, m)) return false;
        m.replace(MathStructure(c->getRadUnit()), MathStructure(1));
        m.eval(options);
        return guarded_rewrite::fits(c, m);
    };
    for (unsigned order = 1; order <= 4; ++order) {
        if (!differentiate(numerator) || !differentiate(denominator)) return unsupported();
        const auto slope = atPoint(denominator);
        auto ratio = atPoint(numerator);
        if (slope.representsNonZero()) {
            ratio.divide(slope);
            return accept(evaluated(ratio, options)) ? 1 : unsupported();
        }
        if (!slope.isZero() || !ratio.isZero()) break;
    }
    return unsupported();
}

static std::optional<AngleNotation> sincAngle(const MathStructure &body, const MathStructure &variable,
                                              bool degrees) {
    auto check = [&](const MathStructure &sine, const MathStructure &denominator) -> std::optional<AngleNotation> {
        if (!isCall(sine, FUNCTION_ID_SIN) || sine.size() != 1 || !denominator.equals(variable)) return {};
        auto argument = sine[0];
        const auto angle = takeAngle(CALCULATOR, argument, degrees);
        return argument.equals(variable) ? std::optional(angle) : std::nullopt;
    };
    if (body.isDivision()) return check(body[0], body[1]);
    if (body.isMultiplication() && body.size() == 2) {
        for (size_t i = 0; i < 2; ++i)
            if (const auto *denominator = divisor(body[i]); denominator &&
                (body[i].isInverse() || (body[i].isPower() && body[i][1].isMinusOne()))) {
                if (const auto angle = check(body[1 - i], *denominator)) return angle;
            }
    }
    return {};
}

// Use an exact local model for proved improper power integrals. Interval
// arithmetic then certifies the other denominators on the whole interval.
static RuntimeFailure integralDomain(const MathStructure &body, const MathStructure &variable, const MathStructure &a,
                                     const MathStructure &b, const EvaluationOptions &eo, unsigned *endpointSingularities) {
    const auto unknown = RuntimeFailure{"Couldn't verify the integral on this interval", QALC_STATUS_UNSUPPORTED};
    if (a.number().compare(b.number()) == COMPARISON_RESULT_UNKNOWN) return unknown;
    const auto &lo = a.number().isGreaterThan(b.number()) ? b.number() : a.number();
    const auto &hi = a.number().isGreaterThan(b.number()) ? a.number() : b.number();
    auto power = [&](const MathStructure &m) {
        const MathStructure *base = &m;
        Number exponent(1);
        while (base->size()) {
            if (base->isInverse()) exponent.negate();
            else if (isCall(*base, FUNCTION_ID_SQRT) && base->size() == 1) exponent.multiply(Number(1, 2));
            else if (base->isPower() && base->size() == 2 && simpleConstant((*base)[1])) {
                const auto value = evaluated((*base)[1], eo);
                if (!value.isNumber() || !value.number().isRational() || value.isApproximate()) break;
                exponent.multiply(value.number());
            } else break;
            base = &(*base)[0];
        }
        return std::pair(base, exponent);
    };
    auto root = [&](const MathStructure &base, Number &point, Number &slope) {
        if (!domainCanEvaluate(base) || !affine(base, variable, eo, slope, point)) return false;
        point.negate();
        return point.divide(slope);
    };
    const auto crosses = [&](const Number &point) {
        return lo.isLessThanOrEqualTo(point) && hi.isGreaterThanOrEqualTo(point);
    };
    const bool nonempty = lo.isLessThan(hi);
    auto enclosure = [&](const MathStructure &term) -> std::optional<Number> {
        Number interval;
        if (!interval.setInterval(lo, hi)) return {};
        auto bounded = term;
        bounded.replace(variable, MathStructure(interval));
        auto options = eo;
        options.approximation = APPROXIMATION_TRY_EXACT;
        options.interval_calculation = INTERVAL_CALCULATION_INTERVAL_ARITHMETIC;
        bounded = evaluated(bounded, options);
        if (bounded.isNumber() && !bounded.number().hasImaginaryPart()) return bounded.number();
        return {};
    };
    auto nonzero = [&](const MathStructure &term) {
        if (!domainCanEvaluate(term)) return false;
        const auto symbolic = evaluated(term, eo);
        if (symbolic.representsReal() && symbolic.representsNonZero()) return true;
        const auto range = enclosure(term);
        return range && (range->isPositive() || range->isNegative());
    };
    auto nonnegative = [&](const MathStructure &term) {
        if (!term.contains(variable) && term.representsNonNegative()) return true;
        const auto range = enclosure(term);
        return range && range->isNonNegative();
    };
    const auto coefficient = [](const MathStructure &m) {
        return m.isNumber() && m.number().isReal() && m.number().isNonZero() && !m.isInfinity();
    };
    const MathStructure *principal = &body;
    if (body.isMultiplication()) {
        const MathStructure *nonconstant = nullptr;
        for (size_t i = 0; i < body.size(); ++i) {
            if (coefficient(body[i])) continue;
            if (nonconstant) { nonconstant = nullptr; break; }
            nonconstant = &body[i];
        }
        if (nonconstant) principal = nonconstant;
    }
    const auto [base, exponent] = power(*principal);
    const bool infiniteTail = lo.isMinusInfinity() || hi.isPlusInfinity();
    if (nonempty && exponent.isInteger() && (exponent.isLessThanOrEqualTo(-1) || infiniteTail)) {
        Number point, slope;
        if (root(*base, point, slope)) {
            if (exponent.isLessThanOrEqualTo(-1) && crosses(point)) {
                PrintOptions shown;
                shown.use_unicode_signs = true;
                return {"Diverges at " + domainExpression(variable) + " = " + point.print(shown), QALC_STATUS_DIVERGENT};
            }
            if (infiniteTail && exponent.isGreaterThanOrEqualTo(-1))
                return {"Integral diverges at infinity", QALC_STATUS_DIVERGENT};
        }
    }
    if (nonempty && infiniteTail && coefficient(body))
        return {"Integral diverges at infinity", QALC_STATUS_DIVERGENT};

    // sin(k*x)/x with a fixed angle scale has a continuous extension at zero.
    if (sincAngle(body, variable, eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES)) return {};
    auto visit = [&](auto &&visit, const MathStructure &m, bool logarithmicEndpoint) -> bool {
        if (CALCULATOR->aborted()) return false;
        const auto [base, exponent] = power(m);
        const auto *denominator = divisor(m);
        if (!denominator && exponent.isNegative()) denominator = base;
        if (denominator && denominator->contains(variable)) {
            auto [radicand, order] = power(*denominator);
            if (m.isPower() || m.isInverse()) { radicand = base; order = exponent; order.negate(); }
            Number point, slope;
            if (root(*radicand, point, slope)) {
                if (crosses(point)) {
                    const bool endpoint = lo.equals(point) || hi.equals(point);
                    const bool positiveSide = (slope.isPositive() && lo.equals(point)) ||
                        (slope.isNegative() && hi.equals(point));
                    if (!(&m == principal && nonempty && endpoint && positiveSide && order.isPositive() && order.isLessThan(1)))
                        return false;
                    if (endpointSingularities) *endpointSingularities |= lo.equals(point) ? 1 : 2;
                }
            } else if (!nonzero(*denominator)) return false;
        }
        if (m.isPower() && m.contains(variable)) {
            const auto exponent = simpleConstant(m[1]) ? evaluated(m[1], eo) : m[1];
            if (exponent.isZero() && !nonzero(m[0])) return false;
            if (!exactInteger(exponent) && !m[0].representsPositive() &&
                (!nonnegative(m[0]) || (!nonzero(m[0]) && !nonnegative(exponent)))) {
                if (&m != principal || !denominator) return false;
            }
        }
        if (m.isFunction() && m.contains(variable)) {
            const auto &name = m.function()->referenceName();
            const int id = m.function()->id();
            if (id == FUNCTION_ID_TAN || name == "cot" || name == "sec" || name == "csc") {
                const int trig = id == FUNCTION_ID_TAN || name == "sec" ? FUNCTION_ID_COS : FUNCTION_ID_SIN;
                if (m.size() != 1 || !nonzero(MathStructure(CALCULATOR->getFunctionById(trig), &m[0], nullptr))) return false;
            } else if (id == FUNCTION_ID_LOG && m.size() == 1) {
                const auto range = enclosure(m[0]);
                if (!range || !range->isPositive()) {
                    Number point, slope;
                    if (!logarithmicEndpoint || !nonempty || !root(m[0], point, slope) ||
                        !((lo.equals(point) && slope.isPositive()) || (hi.equals(point) && slope.isNegative()))) return false;
                    if (endpointSingularities) *endpointSingularities |= lo.equals(point) ? 1 : 2;
                }
            } else if (id == FUNCTION_ID_SQRT && m.size() == 1) {
                if (!nonnegative(m[0])) return false;
            } else if (id != FUNCTION_ID_SIN && id != FUNCTION_ID_COS && id != FUNCTION_ID_EXP &&
                       id != FUNCTION_ID_SINH && id != FUNCTION_ID_COSH && id != FUNCTION_ID_TANH &&
                       id != FUNCTION_ID_ASINH && id != FUNCTION_ID_ATAN && id != FUNCTION_ID_ABS) {
                return false;
            }
        }
        const bool allowLog = logarithmicEndpoint && (m.isAddition() || m.isMultiplication() || m.isNegate());
        for (size_t i = 0; i < m.size(); ++i) if (!visit(visit, m[i], allowLog)) return false;
        return true;
    };
    return visit(visit, body, true) ? RuntimeFailure{} : unknown;
}

struct Gaussian {
    Number scale, center, height; // e^height * exp(-scale * (x - center)^2)
};

static std::optional<Gaussian> gaussianShape(const MathStructure &m, const MathStructure &variable,
                                             EvaluationOptions options) {
    const MathStructure *exponent = nullptr;
    if (isCall(m, FUNCTION_ID_EXP) && m.size() == 1) exponent = &m[0];
    if (m.isPower() && m[0].isVariable() && m[0].variable()->id() == VARIABLE_ID_E) exponent = &m[1];
    if (!exponent || !guarded_rewrite::fits(CALCULATOR, *exponent) || !exponent->isRationalPolynomial()) return {};
    options.approximation = APPROXIMATION_EXACT;
    options.expand = true;
    const auto normalized = evaluated(*exponent, options);
    MathStructure quadratic, linear, constant;
    normalized.coefficient(variable, Number(2), quadratic);
    normalized.coefficient(variable, Number(1), linear);
    normalized.coefficient(variable, Number(0), constant);
    for (const auto *coefficient : {&quadratic, &linear, &constant})
        if (!isExactRational(*coefficient) || oversizedExact(*coefficient, 128)) return {};
    if (!quadratic.number().isNegative()) return {};
    MathStructure model(variable), slope(variable);
    model.raise(MathStructure(2));
    model.multiply(quadratic);
    slope.multiply(linear);
    model.add(slope);
    model.add(constant);
    model.subtract(normalized);
    if (!evaluated(model, options).isZero()) return {};
    Gaussian shape{quadratic.number(), linear.number(), constant.number()};
    shape.scale.negate();
    shape.center.divide(shape.scale);
    shape.center.divide(2);
    Number correction(shape.center);
    correction.multiply(shape.center);
    correction.multiply(shape.scale);
    shape.height.add(correction);
    return shape;
}

static std::optional<MathStructure> gaussianIntegral(Calculator *c, const MathStructure &call,
                                                       const EvaluationOptions &eo) {
    const auto variable = integrationVariable(c, call);
    if (!guarded_rewrite::fits(c, call[0]) || !guarded_rewrite::fits(c, call[1]) ||
        !guarded_rewrite::fits(c, call[2])) return {};
    for (size_t i = 1; i <= 2; ++i)
        if (call[i].containsType(STRUCT_FUNCTION) && !domainCanEvaluate(call[i])) return {};
    if (indeterminate(call[0], eo, true) || indeterminate(call[1], eo, true) || indeterminate(call[2], eo, true))
        return {};
    auto options = eo;
    options.approximation = APPROXIMATION_EXACT;
    options.assume_denominators_nonzero = false;
    auto algebra = options;
    algebra.calculate_functions = false;
    const auto body = evaluated(call[0], algebra);
    Number coefficient(1);
    const MathStructure *exponential = &body;
    if (body.isMultiplication()) {
        exponential = nullptr;
        for (size_t i = 0; i < body.size(); ++i) {
            const auto &factor = body[i];
            if (isExactRational(factor) && !oversizedExact(factor, 128)) coefficient.multiply(factor.number());
            else if (exponential) return {};
            else exponential = &factor;
        }
    }
    if (!exponential || oversizedExact(MathStructure(coefficient), 128)) return {};
    const auto shape = gaussianShape(*exponential, variable, options);
    if (!shape) return {};

    const auto lower = evaluated(call[1], options), upper = evaluated(call[2], options);
    for (const auto *bound : {&lower, &upper}) {
        if (bound->isInfinity()) continue;
        if (bound->isApproximate() || oversizedExact(*bound, 128) || !ComparisonEnclosure(c, false).encloses(*bound))
            return {};
    }
    const auto from = integralEndpoint(lower, options), to = integralEndpoint(upper, options);
    if (!from.isNumber() || !to.isNumber() || from.number().hasImaginaryPart() || to.number().hasImaginaryPart() ||
        !integralDomain(call[0], variable, from, to, options).message.empty()) return {};

    const MathStructure half(Number(1, 2));
    MathStructure scaledVariable(variable), scaleRoot(shape->scale);
    scaleRoot.raise(half);
    scaledVariable.subtract(MathStructure(shape->center));
    scaledVariable.multiply(scaleRoot, true);
    MathStructure piRoot(c->getVariableById(VARIABLE_ID_PI));
    piRoot.raise(half);
    MathStructure multiplier(piRoot);
    multiplier.multiply(MathStructure(coefficient), true);
    multiplier.divide(MathStructure(2), true);
    if (!shape->scale.isOne()) multiplier.divide(scaleRoot, true);
    if (!shape->height.isZero()) {
        MathStructure height(c->getVariableById(VARIABLE_ID_E));
        height.raise(MathStructure(shape->height));
        multiplier.multiply(height, true);
    }
    MathStructure primitive(c->getFunctionById(FUNCTION_ID_ERF), &scaledVariable, nullptr);
    primitive.multiply(multiplier, true);

    auto derivative = primitive;
    if (!derivative.differentiate(variable, options)) return {};
    derivative.subtract(call[0]);
    const auto difference = evaluated(derivative, options);
    if (!difference.isZero() || difference.isApproximate() || c->aborted()) return {};

    // Evaluate exact endpoints, including the two known limits of erf.
    auto endpoint = [&](const MathStructure &point) {
        if (point.isInfinity()) {
            auto value = multiplier;
            if (point.number().isMinusInfinity()) value.negate();
            return value;
        }
        if (point.isNumber() && point.number().equals(shape->center)) return MathStructure(0);
        auto value = primitive;
        value.replace(variable, point);
        return value;
    };
    if (lower.equals(upper)) return lower.isInfinity() ? std::nullopt : std::optional(MathStructure(0));
    auto result = endpoint(upper);
    const auto start = endpoint(lower);
    if (!start.isZero()) result.subtract(start);
    result.eval(algebra);
    return result.isApproximate() || result.containsUnknowns() || c->aborted() ? std::nullopt : std::optional(result);
}

// Replace same-sign large erf terms by erfc before evaluating their difference.
static MathStructure stableErfDifference(Calculator *c, const MathStructure &value, EvaluationOptions options) {
    std::vector<MathStructure *> calls;
    auto result = value;
    auto collect = [&](auto &&visit, MathStructure &m) -> void {
        if (isCall(m, FUNCTION_ID_ERF)) { calls.push_back(&m); return; }
        for (size_t i = 0; i < m.size(); ++i) visit(visit, m[i]);
    };
    collect(collect, result);
    if (calls.empty() || calls.size() > 2) return value;
    std::optional<bool> negative;
    for (auto *call : calls) {
        ComparisonEnclosure comparison(c, false);
        const bool below = comparison.prove((*call)[0], MathStructure(-1), COMPARISON_LESS) == true;
        if (negative && *negative != below) return value;
        if (!below && comparison.prove((*call)[0], MathStructure(1), COMPARISON_GREATER) != true) return value;
        negative = below;
    }
    for (auto *call : calls) {
        auto argument = (*call)[0];
        if (*negative) argument.negate();
        MathStructure complement(c->getFunctionById(FUNCTION_ID_ERFC), &argument, nullptr);
        MathStructure term(1);
        term.subtract(complement);
        if (*negative) term.negate();
        *call = std::move(term);
    }
    options.approximation = APPROXIMATION_EXACT;
    options.calculate_functions = false;
    result.eval(options);
    return result;
}

// A Gaussian times bounded trigonometric factors admits a direct tail
// bound. A numerical transform alone says nothing about convergence.
static bool gaussianTail(const MathStructure &body, const MathStructure &variable,
                         const EvaluationOptions &eo, double &left, double &right, double &error) {
    std::optional<Gaussian> shape;
    double amplitude = 1;
    auto factor = [&](const MathStructure &m) {
        if (isExactRational(m) && !oversizedExact(m, 128)) {
            amplitude *= std::abs(m.number().floatValue());
            return true;
        }
        if (isCall(m, FUNCTION_ID_SIN) || isCall(m, FUNCTION_ID_COS)) return true;
        if (shape) return false;
        shape = gaussianShape(m, variable, eo);
        return shape.has_value();
    };
    if (body.isMultiplication()) {
        for (size_t i = 0; i < body.size(); ++i)
            if (!factor(body[i])) return false;
    } else if (!factor(body)) return false;
    if (!shape) return false;
    const double scale = shape->scale.floatValue(), center = shape->center.floatValue();
    amplitude *= std::exp(shape->height.floatValue());
    if (!(scale >= 1e-12 && scale <= 1e12 && amplitude > 0 && amplitude <= 1e12 && std::abs(center) <= 1e6))
        return false;
    const double radius = 10 / std::sqrt(scale);
    left = center - radius;
    right = center + radius;
    // For x >= R, integrate exp(-a*x^2) <= (x/R) exp(-a*x^2).
    // Use both tails and round the scale and amplitude conservatively.
    error = 2 * amplitude * std::exp(-99) / (scale * radius);
    return true;
}

// Split at 1 and use x=1/t on the tail. For even n >= 2 this gives
// c*(1+t^(n-2))/(1+t^n) on [0,1], with denominator at least 1.
// Reflection gives the negative and two-sided cases.
static std::optional<MathStructure> rationalTail(const MathStructure &body, const MathStructure &variable,
                                                  EvaluationOptions options, bool twoSided) {
    options.approximation = APPROXIMATION_EXACT;
    options.calculate_functions = false;
    const auto normalized = evaluated(body, options);
    Number coefficient(twoSided ? 2 : 1);
    const auto *fraction = &normalized;
    if (normalized.isMultiplication() && normalized.size() == 2 && isExactRational(normalized[0])) {
        coefficient.multiply(normalized[0].number());
        fraction = &normalized[1];
    }
    if (!fraction->isPower() || !(*fraction)[1].isMinusOne()) return {};
    const auto &denominator = (*fraction)[0];
    if (!denominator.isAddition() || denominator.size() != 2) return {};
    const auto &power = denominator[denominator[0].isOne() ? 1 : 0];
    const auto &constant = denominator[denominator[0].isOne() ? 0 : 1];
    if (!constant.isOne() || !power.isPower() || !power[0].equals(variable) || !exactInteger(power[1])) return {};
    const auto &degree = power[1].number();
    if (!degree.isEven() || degree.isLessThan(2) || degree.isGreaterThan(32)) return {};

    MathStructure numerator(1);
    Number exponent(degree);
    exponent.subtract(2);
    if (exponent.isZero()) numerator.set(2);
    else {
        MathStructure term(variable);
        term.raise(MathStructure(exponent));
        numerator.add(term);
    }
    numerator.multiply(MathStructure(coefficient));
    numerator.divide(denominator);
    return numerator;
}

static bool numericIntegral(Calculator *c, const MathStructure &call, const EvaluationOptions &eo,
                            MathStructure &result, double &error, Clock::time_point deadline) {
    if (call.size() < 3 || !guarded_rewrite::fits(c, call[0])) return false;
    const auto a = integralEndpoint(call[1], eo), b = integralEndpoint(call[2], eo);
    if (!a.isNumber() || !b.isNumber() || a.number().hasImaginaryPart() || b.number().hasImaginaryPart()) return false;
    const auto variable = integrationVariable(c, call);
    unsigned endpointSingularities = 0;
    if (!integralDomain(call[0], variable, a, b, eo, &endpointSingularities).message.empty()) return false;
    auto endpoint = [&](const MathStructure &source, const MathStructure &evaluated) {
        if (evaluated.number().isPlusInfinity()) return std::numeric_limits<double>::infinity();
        if (evaluated.number().isMinusInfinity()) return -std::numeric_limits<double>::infinity();
        ComparisonEnclosure::Ball ball;
        if (!ComparisonEnclosure(c, false).bound(isExactRational(evaluated) ? evaluated : source, ball.value))
            return std::nan("");
        return arf_get_d(arb_midref(ball.value), ARF_RND_NEAR);
    };
    const double aValue = endpoint(call[1], a), bValue = endpoint(call[2], b);
    if (std::isnan(aValue) || std::isnan(bValue)) return false;
    double lo = std::min(aValue, bValue), hi = std::max(aValue, bValue);
    auto body = call[0];
    bool transformedRational = false;
    if (a.isInfinity() || b.isInfinity()) {
        const bool twoSided = lo < 0 && hi > 0 && a.isInfinity() && b.isInfinity();
        const auto rational = (lo == 0 || hi == 0 || twoSided) ? rationalTail(body, variable, eo, twoSided) : std::nullopt;
        if (rational) {
            body = *rational;
            transformedRational = true;
            lo = 0;
            hi = 1;
        } else {
            double left = 0, right = 0;
            if (!gaussianTail(body, variable, eo, left, right, error)) return false;
            lo = std::max(lo, left);
            hi = std::min(hi, right);
        }
    }
    const double width = hi - lo;
    if (!std::isfinite(width) || width <= 0) return false;
    const double grid = std::max(std::nextafter(lo, hi) - lo, hi - std::nextafter(hi, lo));
    // The abscissas are binary64. Reject intervals whose scale or offset
    // cannot resolve their width to the required precision.
    if (grid > width * (32 * std::numeric_limits<double>::epsilon())) return false;

    const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
    const auto sinc = sincAngle(body, variable, degrees);
    ComparisonEnclosure::Ball angleScale;
    if (sinc) {
        arb_const_pi(angleScale.value, ComparisonEnclosure::precision);
        switch (*sinc) {
            case AngleNotation::radians: case AngleNotation::implicitRadians: arb_one(angleScale.value); break;
            case AngleNotation::degrees: case AngleNotation::implicitDegrees:
                arb_div_ui(angleScale.value, angleScale.value, 180, ComparisonEnclosure::precision); break;
            case AngleNotation::gradians: arb_div_ui(angleScale.value, angleScale.value, 200, ComparisonEnclosure::precision); break;
            case AngleNotation::turns: arb_mul_2exp_si(angleScale.value, angleScale.value, 1); break;
            default: return false;
        }
    }
    auto sincValue = [&](arb_t target, arb_srcptr interval) {
        arb_mul(target, interval, angleScale.value, ComparisonEnclosure::precision);
        arb_sinc(target, target, ComparisonEnclosure::precision);
        arb_mul(target, target, angleScale.value, ComparisonEnclosure::precision);
    };
    auto running = [&] { return !c->aborted() && Clock::now() < deadline; };
    auto point = [&](double t) {
        // A cubic endpoint map smooths the supported log and root singularities.
        const double u = t * t * (3 - 2 * t);
        return std::clamp(std::fma(width, u, lo), lo, hi);
    };
    const auto enclosure = [&](double left, double right, double &lower, double &upper) {
        ComparisonEnclosure::Ball interval, range;
        arf_t l, r;
        arf_init(l);
        arf_init(r);
        arf_set_d(l, left);
        arf_set_d(r, right);
        arb_set_interval_arf(interval.value, l, r, ComparisonEnclosure::precision);
        const mpq_class a(left), b(right);
        bool known;
        if (sinc) {
            sincValue(range.value, interval.value);
            known = arb_is_finite(range.value);
        } else {
            known = ComparisonEnclosure(c, variable, degrees, interval.value, &a, &b, true).bound(body, range.value);
        }
        if (known) {
            arb_get_lbound_arf(l, range.value, ComparisonEnclosure::precision);
            arb_get_ubound_arf(r, range.value, ComparisonEnclosure::precision);
            lower = arf_get_d(l, ARF_RND_FLOOR);
            upper = arf_get_d(r, ARF_RND_CEIL);
        }
        arf_clear(l);
        arf_clear(r);
        return known && std::isfinite(lower) && std::isfinite(upper);
    };
    struct Panel {
        double integral = 0, magnitude = 0;
        double low = std::numeric_limits<double>::infinity();
        double high = -std::numeric_limits<double>::infinity();
    };
    auto panel = [&](double left, double right) {
        static constexpr std::array nodes{0., -0.5384693101056831, 0.5384693101056831,
                                         -0.9061798459386640, 0.9061798459386640};
        static constexpr std::array weights{0.5688888888888889, 0.4786286704993665, 0.4786286704993665,
                                           0.2369268850561891, 0.2369268850561891};
        Panel p;
        const double mid = (left + right) / 2, radius = (right - left) / 2;
        for (size_t i = 0; i < nodes.size(); ++i) {
            if (!running()) { p.integral = std::nan(""); break; }
            const double t = mid + nodes[i] * radius;
            const double x = std::clamp(point(t), std::nextafter(lo, hi), std::nextafter(hi, lo));
            double y;
            if (sinc) {
                ComparisonEnclosure::Ball value;
                arb_set_d(value.value, x);
                sincValue(value.value, value.value);
                y = arf_get_d(arb_midref(value.value), ARF_RND_NEAR);
            } else y = sample(body, variable, x, eo);
            const double term = radius * weights[i] * (width * 6 * t * (1 - t)) * y;
            p.integral += term;
            p.magnitude += std::abs(term);
            p.low = std::min(p.low, y);
            p.high = std::max(p.high, y);
        }
        return p;
    };
    unsigned panels = 0;
    auto integrate = [&](auto &&self, double left, double right, Panel coarse, double tolerance, unsigned depth) -> double {
        if (!running() || !std::isfinite(coarse.integral) || ++panels > 4096 || depth == 28) return std::nan("");
        const double mid = (left + right) / 2;
        const auto first = panel(left, mid), second = panel(mid, right);
        const double fine = first.integral + second.integral;
        if (!std::isfinite(fine)) return std::nan("");
        const double difference = std::abs(fine - coarse.integral);
        const double l = point(left), r = point(right);
        double lower = 0, upper = 0;
        const double low = std::min({coarse.low, first.low, second.low});
        const double high = std::max({coarse.high, first.high, second.high});
        double rangeDiscrepancy = 0;
        bool resolved = false;
        if (transformedRational) {
            // The bounded-degree rational model has no poles or hidden scale.
            resolved = depth >= 4;
        } else if (r > l && enclosure(l, r, lower, upper)) {
            // A narrow peak can escape both rules. Require the sampled range to
            // account for the interval estimate before accepting agreement.
            const double slack = 8 * (high - low);
            rangeDiscrepancy = (r - l) * std::max({0., low - slack - lower, upper - high - slack});
            resolved = rangeDiscrepancy <= std::max(tolerance, 2e-15);
        } else if ((left == 0 && (endpointSingularities & 1)) || (right == 1 && (endpointSingularities & 2))) {
            // The domain check permits only proved endpoint models. Use an
            // interior interval here, where the untransformed integrand is finite.
            resolved = enclosure(point(left + (right - left) / 16), point(right - (right - left) / 16),
                                 lower, upper);
        }
        if (resolved && depth >= 2 && difference <= std::max(tolerance, 2e-16)) {
            error += rangeDiscrepancy + 2 * difference
                + (16 * std::numeric_limits<double>::epsilon() + grid / width) * (first.magnitude + second.magnitude);
            return fine;
        }
        const auto earlier = self(self, left, mid, first, tolerance / 2, depth + 1);
        if (!std::isfinite(earlier)) return earlier;
        return earlier + self(self, mid, right, second, tolerance / 2, depth + 1);
    };
    const double integral = integrate(integrate, 0, 1, panel(0, 1), 1e-12, 0);
    // Zero discrepancy and magnitude can mean every nonzero sample
    // underflowed. The native exact path already handles proved zero.
    if (!std::isfinite(integral) || !std::isfinite(error) || error <= 0 ||
        error > 1e-9 * std::max(1., std::abs(integral))) return false;
    Number estimate;
    estimate.setFloat(aValue <= bValue ? integral : -integral);
    estimate.setPrecision(12);
    estimate.setApproximate();
    result.set(estimate);
    return true;
}

static const char *rewriteDomainFailure(Calculator *c, const MathStructure &m, const EvaluationOptions &options,
                                        bool active) {
    if (c->aborted() || rewriteScopeBoundary(m)) return nullptr;
    active |= isSimplifyCall(m) || isRationalizeCall(m);
    for (size_t i = 0; i < m.size(); ++i)
        if (const auto *error = rewriteDomainFailure(c, m[i], options, active)) return error;
    if (!active) return nullptr;
    auto exact = options;
    exact.approximation = APPROXIMATION_EXACT;
    if (const auto *denominator = divisor(m); denominator && domainCanEvaluate(*denominator) &&
        evaluated(*denominator, exact).isZero()) return "Undefined";
    if (isCall(m, FUNCTION_ID_LOGN) && m.size() == 2 && domainCanEvaluate(m[1])) {
        const auto base = evaluated(m[1], exact);
        if (base.isZero() || base.isOne()) return "Log base cannot be zero or one";
    }
    if (isCall(m, FUNCTION_ID_TAN) && m.size() == 1 && !m[0].containsUnknowns() && domainCanEvaluate(m[0])) {
        MathStructure cosine(c->getFunctionById(FUNCTION_ID_COS), &m[0], nullptr);
        applyAngleDefaults(c, cosine, options.parse_options.angle_unit == ANGLE_UNIT_DEGREES);
        if (evaluated(cosine, exact).isZero()) return "tan is undefined at this angle";
    }
    return nullptr;
}

struct RadicalTerm {
    mpq_class coefficient = 1;
    mpz_class radicand = 1;

    mpq_class magnitudeSquared() const { return coefficient * coefficient * radicand; }
};

static bool boundedRadicalNumber(const Number &n) {
    return n.isRational() && !n.isApproximate() &&
        mpz_sizeinbase(mpq_numref(n.internalRational()), 2) <= 256 &&
        mpz_sizeinbase(mpq_denref(n.internalRational()), 2) <= 256;
}

static bool readRadicalTerm(const MathStructure &m, RadicalTerm &term, bool &rationalized, bool combineRoots = false) {
    const auto factor = [&](const MathStructure &part) {
        if (part.isNumber() && boundedRadicalNumber(part.number())) {
            term.coefficient *= mpq_class(part.number().internalRational());
            return true;
        }
        if ((!combineRoots && term.radicand != 1) || !part.isPower() || !part[0].isNumber() ||
            !part[0].number().isPositive() || !boundedRadicalNumber(part[0].number()) ||
            !part[1].isNumber() || !boundedRadicalNumber(part[1].number())) return false;
        const mpq_class exponent(part[1].number().internalRational());
        if (exponent.get_den() != 2 || exponent.get_num() < -15 || exponent.get_num() > 17) return false;
        const auto power = (exponent.get_num().get_si() - 1) / 2;
        const mpq_class radicand(part[0].number().internalRational());
        term.radicand *= radicand.get_num() * radicand.get_den();
        mpz_class numerator, denominator;
        mpz_pow_ui(numerator.get_mpz_t(), radicand.get_num_mpz_t(), std::abs(power));
        mpz_pow_ui(denominator.get_mpz_t(), radicand.get_den_mpz_t(), std::abs(power));
        const mpq_class factor(numerator, denominator);
        if (power < 0) term.coefficient /= factor;
        else term.coefficient *= factor;
        term.coefficient /= radicand.get_den();
        rationalized |= power < 0 || radicand.get_den() != 1;
        return true;
    };
    if (m.isNegate() && m.size() == 1) {
        term.coefficient = -1;
        return factor(m[0]);
    }
    if (!m.isMultiplication()) return factor(m);
    if (m.size() > 3) return false;
    for (size_t i = 0; i < m.size(); ++i) if (!factor(m[i])) return false;
    return true;
}

static std::optional<mpq_class> rationalSquareRoot(const mpq_class &value) {
    if (value < 0 || !mpz_perfect_square_p(value.get_num_mpz_t()) ||
        !mpz_perfect_square_p(value.get_den_mpz_t())) return {};
    mpq_class root;
    mpz_sqrt(root.get_num_mpz_t(), value.get_num_mpz_t());
    mpz_sqrt(root.get_den_mpz_t(), value.get_den_mpz_t());
    return root;
}

static std::optional<MathStructure> denestedRadical(const MathStructure &value) {
    const auto *root = &value;
    mpq_class scale = 1;
    // Qalc may have pulled a rational square factor out of the root.
    if (value.isMultiplication() && value.size() == 2 && value[0].isNumber() &&
        boundedRadicalNumber(value[0].number())) {
        scale = mpq_class(value[0].number().internalRational());
        root = &value[1];
    }
    if (!root->isPower() || !(*root)[1].equals(MathStructure(1, 2)) || value.isApproximate()) return {};
    const auto &sum = (*root)[0];
    if (!sum.isAddition() || sum.size() != 2) return {};
    const auto &constant = sum[sum[0].isNumber() ? 0 : 1];
    const auto &radical = sum[sum[0].isNumber() ? 1 : 0];
    if (!constant.isNumber() || !boundedRadicalNumber(constant.number()) || !constant.number().isPositive()) return {};
    RadicalTerm term;
    bool rationalized = false;
    if (!readRadicalTerm(radical, term, rationalized) || term.radicand == 1 || term.coefficient == 0) return {};
    const mpq_class a(constant.number().internalRational()), cross = term.magnitudeSquared();
    const auto difference = rationalSquareRoot(a * a - cross);
    if (!difference) return {};
    const mpq_class u = (a + *difference) / 2, v = (a - *difference) / 2;
    // Squaring gives u + v and the signed cross term 2√(uv). The
    // larger root comes first, so even subtraction has the principal sign.
    if (v < 0 || u < v || u + v != a || 4 * u * v != cross) return {};
    const auto termRoot = [](const mpq_class &radicand) {
        if (const auto exact = rationalSquareRoot(radicand)) return MathStructure(rationalNumber(*exact));
        MathStructure root(rationalNumber(radicand));
        root.raise(Number(1, 2));
        auto exact = EvaluationOptions{};
        exact.approximation = APPROXIMATION_EXACT;
        root.eval(exact);
        return root;
    };
    auto result = termRoot(u);
    auto other = termRoot(v);
    if (term.coefficient < 0) other.negate();
    if (other.isNumber() && term.coefficient > 0 && !result.isNumber()) {
        other.add(result);
        result = std::move(other);
    } else result.add(other);
    if (scale != 1) result.multiply(rationalNumber(scale));
    return result;
}

// The calculator can already denest some inputs while producing its exact value.
// Accept an explicit request for the equivalent view of an ordinary radical sum.
static bool alreadyDenestedRadical(const MathStructure &value) {
    const auto *sum = &value;
    RadicalTerm scale, first, second;
    bool rationalized = false;
    if (value.isMultiplication() && value.size() == 2) {
        if (value[0].isAddition()) sum = &value[0];
        else if (value[1].isAddition()) sum = &value[1];
        if (sum == &value || !readRadicalTerm(sum == &value[0] ? value[1] : value[0], scale, rationalized)) return false;
    }
    return sum->isAddition() && sum->size() == 2 && !value.isApproximate() &&
        readRadicalTerm((*sum)[0], first, rationalized, true) && readRadicalTerm((*sum)[1], second, rationalized, true) &&
        first.radicand != second.radicand;
}

static const MathStructure *squareRootOperand(const MathStructure &m) {
    if (isCall(m, FUNCTION_ID_SQRT) && m.size() == 1) return &m[0];
    if (m.isPower() && (m[1].equals(MathStructure(1, 2)) ||
        (m[1].isDivision() && m[1][0].isOne() && m[1][1].equals(MathStructure(2))))) return &m[0];
    return nullptr;
}

static bool boundedRadicand(const MathStructure &m, unsigned &remaining, unsigned &roots) {
    if (!remaining) return false;
    --remaining;
    if (m.isNumber()) return boundedRadicalNumber(m.number());
    if (const auto *operand = squareRootOperand(m)) {
        if (++roots > 1) return false;
        return boundedRadicand(*operand, remaining, roots);
    }
    if (m.isPower())
        return m[0].isNumber() && boundedRadicalNumber(m[0].number()) && exactInteger(m[1]) &&
            m[1].number().isGreaterThanOrEqualTo(-16) && m[1].number().isLessThanOrEqualTo(16);
    if (!guarded_rewrite::arithmetic(m)) return false;
    for (size_t i = 0; i < m.size(); ++i)
        if (!boundedRadicand(m[i], remaining, roots)) return false;
    return true;
}

// A TRY_EXACT evaluation can round the whole root before the view phase.
// Recover an exact value only from bounded, literal arithmetic.
static std::optional<MathStructure> recoverDenestableRoot(const MathStructure &source, EvaluationOptions eo) {
    const auto *operand = squareRootOperand(source);
    if (!operand) return {};
    unsigned remaining = 32, roots = 0;
    if (!boundedRadicand(*operand, remaining, roots) || roots != 1) return {};
    eo.approximation = APPROXIMATION_EXACT;
    auto *c = CALCULATOR;
    c->beginTemporaryStopMessages();
    auto radicand = evaluated(*operand, eo);
    c->endTemporaryStopMessages(false);
    radicand.raise(Number(1, 2));
    if (!c->aborted()) return denestedRadical(radicand);
    return {};
}

static bool radicalDenominator(const MathStructure &m) {
    if (m.isFunction() && (isCall(m, FUNCTION_ID_SQRT) || isCall(m, FUNCTION_ID_ROOT))) return true;
    if (m.isPower() && m[1].isNumber() && m[1].number().isRational() && !m[1].isInteger()) return true;
    if (m.isAddition() || m.isMultiplication() || m.isNegate() || m.isDivision() || m.isInverse()) {
        for (size_t i = 0; i < m.size(); ++i) if (radicalDenominator(m[i])) return true;
    }
    return false;
}

static bool authoredRadicalDenominator(const MathStructure &m) {
    if (const auto *denominator = divisor(m); denominator && radicalDenominator(*denominator)) return true;
    if (m.isPower() && m[1].equals(MathStructure(-1, 2))) return true;
    if (m.isAddition() || m.isMultiplication() || m.isNegate() || m.isDivision()) {
        for (size_t i = 0; i < m.size(); ++i) if (authoredRadicalDenominator(m[i])) return true;
    }
    return false;
}

// Form a common rational denominator for small sums of square-root terms.
// A two-term numeric denominator can also be cleared using its exact norm.
// The retained value stays in the engine's arithmetic representation.
static bool radicalDisplay(const MathStructure &value, MathStructure &display, const PrintOptions &po,
                           bool rationalizeSingleTerm) {
    if (value.isNumber() || value.isApproximate()) return false;
    std::vector<RadicalTerm> terms;
    bool rationalized = false;
    auto append = [&](const MathStructure &part) {
        RadicalTerm term;
        if (!readRadicalTerm(part, term, rationalized)) return false;
        terms.push_back(std::move(term));
        return true;
    };
    const MathStructure *inverse = &value;
    mpq_class prefactor = 1;
    if (value.isMultiplication() && value.size() == 2) {
        for (size_t i = 0; i < 2; ++i) {
            if (value[i].isNumber() && boundedRadicalNumber(value[i].number())) {
                prefactor = mpq_class(value[i].number().internalRational());
                inverse = &value[1-i];
                break;
            }
        }
    }
    const auto *sum = divisor(*inverse);
    if (value.isAddition()) {
        if (value.size() > 8) return false;
        for (size_t i = 0; i < value.size(); ++i) if (!append(value[i])) return false;
    } else if (sum && sum->isAddition() && sum->size() == 2 &&
               (inverse->isInverse() || (inverse->isPower() && (*inverse)[1].isMinusOne()))) {
        if (!append((*sum)[0]) || !append((*sum)[1])) return false;
        const mpq_class norm = terms[0].magnitudeSquared() - terms[1].magnitudeSquared();
        if (norm == 0) return false;
        terms[0].coefficient *= prefactor / norm;
        terms[1].coefficient *= -prefactor / norm;
        rationalized = true;
    } else if (!append(value)) return false;
    const auto radicals = std::count_if(terms.begin(), terms.end(), [](const auto &term) { return term.radicand != 1; });
    if (radicals == 0 || (!rationalized && radicals < 2) || (terms.size() == 1 && !rationalizeSingleTerm)) return false;

    std::stable_sort(terms.begin(), terms.end(), [](const RadicalTerm &a, const RadicalTerm &b) {
        return a.magnitudeSquared() > b.magnitudeSquared();
    });
    mpz_class denominator = 1;
    for (const auto &term : terms) {
        mpz_lcm(denominator.get_mpz_t(), denominator.get_mpz_t(), term.coefficient.get_den_mpz_t());
        if (mpz_sizeinbase(denominator.get_mpz_t(), 2) > 256) return false;
    }
    MathStructure numerator;
    numerator.setType(STRUCT_ADDITION);
    for (const auto &term : terms) {
        const mpz_class coefficient = term.coefficient.get_num() * (denominator / term.coefficient.get_den());
        if (mpz_sizeinbase(coefficient.get_mpz_t(), 2) > 256) return false;
        if (coefficient == 0) continue;
        MathStructure part(number(coefficient));
        if (term.radicand != 1) {
            MathStructure root(number(term.radicand));
            root.raise(MathStructure(1, 2));
            if (coefficient == 1) part = std::move(root);
            else part.multiply(root, true);
        }
        part.format(po);
        numerator.addChild(part);
    }
    if (numerator.size() == 0) return false;
    if (numerator.size() == 1) numerator.setToChild(1);
    if (denominator != 1) numerator.transform(STRUCT_DIVISION, MathStructure(number(denominator)));
    display = std::move(numerator);
    return true;
}

static bool hasAlgebraicDivisor(const MathStructure &m) {
    if (const auto *d = divisor(m); d && d->containsType(STRUCT_ADDITION)) return true;
    for (size_t i = 0; i < m.size(); ++i)
        if (hasAlgebraicDivisor(m[i])) return true;
    return false;
}

static bool algebraSymbol(const MathStructure &m, const std::string &name) {
    return (m.isSymbolic() && m.symbol() == name) ||
        (m.isVariable() && m.variable()->referenceName() == name);
}

static bool containsAlgebraSymbol(const MathStructure &m, const std::string &name) {
    if (algebraSymbol(m, name)) return true;
    for (size_t i = 0; i < m.size(); ++i)
        if (containsAlgebraSymbol(m[i], name)) return true;
    return false;
}

static std::string symbolName(const MathStructure &m) {
    if (m.isSymbolic()) return m.symbol();
    return m.isVariable() ? m.variable()->referenceName() : "";
}

static const MathStructure *findAlgebraSymbol(const MathStructure &m, const std::string &name) {
    if (algebraSymbol(m, name)) return &m;
    for (size_t i = 0; i < m.size(); ++i)
        if (const auto *symbol = findAlgebraSymbol(m[i], name)) return symbol;
    return nullptr;
}

static void expandGuardBindings(MathStructure &m, Calculator *calculator, const QalcRequest &request) {
    for (const auto &[name, binding] : request.bindings)
        if (auto *variable = calculator->getActiveVariable(name))
            m.replace(MathStructure(variable), binding->exact);
}

static bool prepareRetainedSubstitutions(MathStructure &m, Calculator *calculator, const QalcRequest &request) {
    if (calculator->aborted()) return false;
    bool changed = false;
    if (isCall(m, FUNCTION_ID_REPLACE) && m.size() >= 3) {
        auto operand = m[0];
        expandGuardBindings(operand, calculator, request);
        const auto name = symbolName(m[1]);
        if (!name.empty()) {
            if (const auto *symbol = findAlgebraSymbol(operand, name)) {
                m[1].set(*symbol);
                m.childUpdated(2);
            }
        }
        m[0].set(operand);
        m.childUpdated(1);
        changed = true;
    }
    for (size_t i = 0; i < m.size(); ++i) {
        if (prepareRetainedSubstitutions(m[i], calculator, request)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    }
    return changed;
}

static bool showsDivisor(const MathStructure &m, const MathStructure &guard, bool inDenominator = false) {
    if (inDenominator && (m == guard || domainExpression(m) == domainExpression(guard))) return true;
    if (const auto log = guarded_rewrite::readLog(m)) {
        if (showsDivisor(log->argument, guard, true)) return true;
        if (log->base) {
            if (showsDivisor(*log->base, guard, true)) return true;
            auto nonUnitBase = *log->base;
            nonUnitBase.add(MathStructure(-1), true);
            return nonUnitBase == guard || domainExpression(nonUnitBase) == domainExpression(guard);
        }
        return false;
    }
    const auto *denominator = divisor(m);
    for (size_t i = 0; i < m.size(); ++i) {
        const bool inside = &m[i] == denominator || (inDenominator &&
            (m.isMultiplication() || (m.isPower() && i == 0) ||
             ((isCall(m, FUNCTION_ID_SQRT) || isCall(m, FUNCTION_ID_ROOT)) && i == 0)));
        if (showsDivisor(m[i], guard, inside)) return true;
    }
    return false;
}

class RetainedDomain {
    Calculator *calculator;
    const QalcRequest &request;
    EvaluationOptions options;
    bool simplify, degrees;
    using Condition = polynomial::Condition;
    using Conditions = std::vector<Condition>;
    unsigned rangeGuardBudget = 10'000;

    static bool variableDependent(const MathStructure &m) {
        return m.containsUnknowns() || symbolic(m);
    }

    void add(Conditions &conditions, Condition condition) {
        for (auto &existing : conditions)
            if (existing.expression == condition.expression ||
                (!condition.symbol.empty() && condition.symbol == existing.symbol && condition.excluded == existing.excluded)) {
                existing.showExplicitly |= condition.showExplicitly;
                return;
            }
        if (conditions.size() >= 32 || condition.expression.size() > 4096) { tooLarge = true; return; }
        conditions.push_back(std::move(condition));
    }

    Condition makeCondition(const MathStructure &m) {
        std::string expression = domainExpression(m);
        if (isCall(m, FUNCTION_ID_COS))
            std::replace(expression.begin(), expression.end(), '"', '\'');
        if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) {
            const std::string name = m.isSymbolic() ? m.symbol() : m.variable()->referenceName();
            return {expression, name + " ≠ 0", name, "0"};
        }
        return {expression, expression + " ≠ 0"};
    }

    MathStructure parse(const std::string &expression) {
        auto syntax = options.parse_options;
        syntax.angle_unit = ANGLE_UNIT_NONE;
        // Only explicit angle units are admitted in guard syntax. Keep other ambiguously
        // named units (notably t) as algebra symbols.
        syntax.units_enabled = expression.find("°") != std::string::npos;
        for (size_t start = 0, end; !syntax.units_enabled && start < expression.size(); start = end) {
            const auto identifier = [](unsigned char ch) { return std::isalnum(ch) || ch == '_'; };
            end = start + 1;
            if (!identifier(expression[start])) continue;
            while (end < expression.size() && identifier(expression[end])) ++end;
            const auto token = std::string_view(expression).substr(start, end - start);
            syntax.units_enabled = token == "deg" || token == "rad" || token == "tr" ||
                token == "turn" || token == "gra" || token == "gon";
        }
        return calculator->parse(expression, syntax);
    }

    void substitute(Conditions &conditions, const MathStructure &symbol, const MathStructure &value) {
        Conditions remaining;
        auto replacement = value;
        expandGuardBindings(replacement, calculator, request);
        for (const auto &condition : conditions) {
            auto guard = parse(condition.expression);
            bool replaced = guard.replace(symbol, replacement);
            const auto name = symbolName(symbol);
            // Polynomial snapshots use literal symbols, which may have a native unknown counterpart.
            if (!name.empty()) {
                replaced |= guard.replace(MathStructure(name, true), replacement);
                auto *variable = calculator->getActiveVariable(name);
                if (variable && !variable->isKnown()) replaced |= guard.replace(MathStructure(variable), replacement);
            }
            if (!replaced) { add(remaining, condition); continue; }
            if (domainCanEvaluate(guard)) {
                auto exact = options;
                exact.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
                auto check = guard;
                const bool addedUnits = applyAngleDefaults(calculator, check, false);
                auto checked = evaluated(check, exact);
                if (checked.isUndefined() || checked.isZero()) { violated = true; continue; }
                if (!variableDependent(checked) && checked.representsNonZero()) continue;
                if (!addedUnits && variableDependent(checked)) guard = checked;
            }
            auto updated = makeCondition(guard);
            updated.showExplicitly = condition.showExplicitly;
            add(remaining, std::move(updated));
        }
        conditions = std::move(remaining);
    }

    void addDivisor(const MathStructure &m, Conditions &conditions, bool showExplicitly = false) {
        if (!variableDependent(m) || m.representsNonZero() || isCall(m, FUNCTION_ID_EXP)) return;
        if (m.isMultiplication() || m.isDivision()) {
            for (size_t i = 0; i < m.size(); ++i) addDivisor(m[i], conditions, showExplicitly);
        } else if (m.isNegate() || m.isInverse() || m.isPower()) {
            addDivisor(m[0], conditions, showExplicitly);
        } else {
            auto condition = makeCondition(m);
            condition.showExplicitly = showExplicitly;
            add(conditions, std::move(condition));
        }
    }

    // Resolve small matrix expressions without speculatively running arbitrary
    // callbacks. This happens before a surrounding substitution can erase
    // a restriction.
    std::optional<MathStructure> inverseOperand(const MathStructure &m, unsigned depth = 0) {
        if (depth > 8 || calculator->aborted()) return {};
        if (m.isVector()) return m;
        if (m.size() == 1 && (isCall(m, FUNCTION_ID_TRANSPOSE) || isCall(m, FUNCTION_ID_ADJOINT))) {
            auto operand = inverseOperand(m[0], depth + 1);
            if (!operand) return {};
            if (vectorOperand(*operand)) *operand = matrixRow(*operand);
            if (!operand->isMatrix() || operand->rows() > 3 || operand->columns() > 3) return {};
            if (isCall(m, FUNCTION_ID_TRANSPOSE)) operand->transposeMatrix();
            else if (!operand->adjointMatrix(options)) return {};
            return operand;
        }
        if (isCall(m, FUNCTION_ID_VECTOR) && m.size() <= 3) {
            MathStructure vector;
            vector.clearVector();
            for (size_t i = 0; i < m.size(); ++i) {
                const auto child = inverseOperand(m[i], depth + 1);
                vector.addChild(child ? *child : m[i]);
            }
            return vector;
        }
        if (isCall(m, FUNCTION_ID_MATRIX) && m.size() == 3 && exactInteger(m[0]) && exactInteger(m[1]) &&
            m[0].number().isPositive() && !m[0].number().isGreaterThan(3) && m[0] == m[1]) {
            const auto entries = inverseOperand(m[2], depth + 1);
            const auto size = m[0].number().intValue();
            if (!entries || !vectorOperand(*entries) || entries->size() != size_t(size * size)) return {};
            MathStructure matrix;
            matrix.clearVector();
            for (long r = 0; r < size; ++r) {
                MathStructure row;
                row.clearVector();
                for (long c = 0; c < size; ++c) row.addChild((*entries)[r * size + c]);
                matrix.addChild(row);
            }
            return matrix;
        }
        if (m.isPower() && (!exactInteger(m[1]) || m[1].number().isNegative() ||
                            m[1].number().isGreaterThan(3))) return {};
        if (m.isAddition() || m.isMultiplication() || m.isPower() || m.isNegate()) {
            auto prepared = m;
            bool hasMatrix = false;
            for (size_t i = 0; i < m.size(); ++i) {
                if (auto child = inverseOperand(m[i], depth + 1)) {
                    if (!child->isMatrix() || child->rows() > 3 || child->columns() > 3) return {};
                    prepared[i].set(*child);
                    prepared.childUpdated(i + 1);
                    hasMatrix = true;
                } else if (!m[i].isRationalPolynomial() || mayProduceMatrix(m[i])) return {};
            }
            if (hasMatrix) {
                auto exact = options;
                exact.approximation = APPROXIMATION_EXACT;
                exact.assume_denominators_nonzero = false;
                auto value = evaluated(prepared, exact);
                if (value.isMatrix()) return value;
            }
        }
        return {};
    }

    static bool dependsOnAnotherSymbol(const MathStructure &m, const std::string &binder) {
        if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) return !algebraSymbol(m, binder);
        for (size_t i = 0; i < m.size(); ++i)
            if (dependsOnAnotherSymbol(m[i], binder)) return true;
        return false;
    }

    static bool canCheckRangeBound(const MathStructure &bound) {
        if (domainCanEvaluate(bound) || simpleConstant(bound)) return true;
        if (!bound.isFunction()) return false;
        const auto &name = bound.function()->referenceName();
        if (name != "min" && name != "max" && name != "floor" && name != "ceil" &&
            name != "round" && !isCall(bound, FUNCTION_ID_GCD) && !isCall(bound, FUNCTION_ID_LCM)) return false;
        for (size_t i = 0; i < bound.size(); ++i)
            if (!simpleConstant(bound[i])) return false;
        return true;
    }

    void collectRange(const MathStructure &m, const std::string &binder, Conditions &conditions,
                      bool rewrites, bool inScope, bool derivative) {
        MathStructure from, to;
        from.setUndefined();
        to.setUndefined();
        if (canCheckRangeBound(m[1]) && canCheckRangeBound(m[2])) {
            auto exact = options;
            exact.approximation = APPROXIMATION_EXACT;
            from = evaluated(m[1], exact);
            to = evaluated(m[2], exact);
        }
        const bool finite = exactInteger(from) && exactInteger(to);
        if (finite && (from.number().isGreaterThan(to.number()) || exceedsRange(from, to))) return;

        Conditions operand;
        const bool earlierUnresolved = std::exchange(unresolvedRange, false);
        collect(m[0], operand, rewrites, inScope, derivative);
        const bool expandOperand = std::exchange(unresolvedRange, earlierUnresolved);
        Conditions perIndex;
        if (!expandOperand) {
            for (auto &condition : operand) {
                const auto guard = parse(condition.expression);
                if (!containsAlgebraSymbol(guard, binder)) add(conditions, std::move(condition));
                else if (finite && condition.symbol == binder && condition.excluded == "0") {
                    violated |= from.number().isNonPositive() && to.number().isNonNegative();
                } else if (finite || dependsOnAnotherSymbol(guard, binder)) add(perIndex, std::move(condition));
            }
        }
        if (expandOperand || !perIndex.empty()) {
            if (!finite) { unresolvedRange = true; return; }
            const auto index = m.size() > 3 && !m[3].isUndefined() ? m[3] :
                MathStructure(calculator->getVariableById(VARIABLE_ID_X));
            for (Number i = from.number(); i.isLessThanOrEqualTo(to.number()); i += 1) {
                if (calculator->aborted() || violated || tooLarge) return;
                if (rangeGuardBudget == 0) { tooLarge = true; return; }
                --rangeGuardBudget;
                if (expandOperand) {
                    auto term = m[0];
                    term.replace(index, MathStructure(i));
                    collect(term, conditions, rewrites, inScope, derivative);
                } else {
                    auto resolved = perIndex;
                    substitute(resolved, index, MathStructure(i));
                    for (auto &condition : resolved) add(conditions, std::move(condition));
                }
            }
        }
    }

    void collect(const MathStructure &m, Conditions &conditions, bool rewrites, bool inScope = true, bool derivative = false) {
        if (calculator->aborted() || violated || tooLarge) return;
        inScope = inScope && !rewriteScopeBoundary(m);
        rewrites = inScope && (rewrites || isSimplifyCall(m));
        if (m.isVariable() && m.variable()->isKnown()) {
            if (request.bindings.empty()) return;
            for (const auto &[name, value] : request.bindings) {
                if (m.variable()->referenceName() != name) continue;
                for (const auto &condition : value->conditions) add(conditions, condition);
                return;
            }
        }
        if (isCall(m, FUNCTION_ID_REPLACE) && m.size() >= 3) {
            Conditions operand;
            collect(m[0], operand, rewrites, inScope, derivative);
            substitute(operand, m[1], m[2]);
            for (auto &condition : operand) add(conditions, std::move(condition));
            for (size_t i = 1; i < m.size(); ++i) collect(m[i], conditions, rewrites, inScope, derivative);
            return;
        }
        std::string binder;
        if (m.isFunction() && m.size()) {
            const int id = m.function()->id();
            if (id == FUNCTION_ID_LIMIT) binder = m.size() > 2 ? symbolName(m[2]) : "x";
            else if (id == FUNCTION_ID_SUM || id == FUNCTION_ID_PRODUCT)
                binder = m.size() > 3 && !m[3].isUndefined() ? symbolName(m[3]) : "x";
            else if (id == FUNCTION_ID_INTEGRATE && m.size() >= 3 && !m[1].isUndefined() && !m[2].isUndefined())
                binder = m.size() > 3 ? symbolName(m[3]) : "x";
            else if (id == FUNCTION_ID_DIFFERENTIATE && m.size() > 3 && !m[3].isUndefined()) {
                Conditions operand;
                collect(m[0], operand, rewrites, inScope, true);
                substitute(operand, m[1], m[3]);
                for (auto &condition : operand) add(conditions, std::move(condition));
                for (size_t i = 1; i < m.size(); ++i) collect(m[i], conditions, rewrites, inScope);
                return;
            }
        }
        if (!binder.empty() && finiteRangeCall(m)) {
            collectRange(m, binder, conditions, rewrites, inScope, derivative);
            for (size_t i = 1; i < m.size(); ++i) collect(m[i], conditions, rewrites, inScope, derivative);
            return;
        }
        if (!binder.empty()) {
            Conditions operand;
            collect(m[0], operand, rewrites, inScope, derivative);
            for (auto &condition : operand)
                if (!containsAlgebraSymbol(parse(condition.expression), binder)) add(conditions, std::move(condition));
            for (size_t i = 1; i < m.size(); ++i) collect(m[i], conditions, rewrites, inScope);
            return;
        }
        for (size_t i = 0; i < m.size(); ++i)
            collect(m[i], conditions, rewrites, inScope, derivative || (i == 0 && isCall(m, FUNCTION_ID_DIFFERENTIATE)));
        if (const auto log = guarded_rewrite::readLog(m)) {
            auto argument = log->argument;
            if (!request.bindings.empty()) expandGuardBindings(argument, calculator, request);
            addDivisor(argument, conditions);
            if (log->base) {
                auto base = *log->base;
                if (!request.bindings.empty()) expandGuardBindings(base, calculator, request);
                addDivisor(base, conditions);
                if (variableDependent(base)) {
                    auto nonUnitBase = base;
                    nonUnitBase.add(MathStructure(-1), true);
                    auto condition = makeCondition(nonUnitBase);
                    if (const auto name = symbolName(base); base.isSymbolic() || (base.isVariable() && !base.variable()->isKnown())) {
                        condition.symbol = name;
                        condition.excluded = "1";
                        condition.text = name + " ≠ 1";
                    }
                    add(conditions, std::move(condition));
                }
            }
        }
        if (derivative && isCall(m, FUNCTION_ID_TAN) && m.size() == 1 && variableDependent(m[0])) {
            MathStructure guard(calculator->getFunctionById(FUNCTION_ID_COS), &m[0], nullptr);
            if (degrees) applyAngleDefaults(calculator, guard, true);
            add(conditions, makeCondition(guard));
        }
        if (rewrites) {
            if (const auto *cosine = trigIdentity(calculator, m, degrees, true)) {
                auto guard = *cosine;
                if (degrees) applyAngleDefaults(calculator, guard, true);
                add(conditions, makeCondition(guard));
            }
        }
        // Inverting a matrix introduces a determinant divisor that is absent
        // from the authored syntax. Collect it before replacements and copies.
        const MathStructure *inverse = isCall(m, FUNCTION_ID_INVERSE) && m.size() == 1 ? &m[0] :
            m.isPower() && m.size() == 2 && exactInteger(m[1]) && m[1].number().isNegative() ? &m[0] : nullptr;
        if (inverse) {
            auto expanded = *inverse;
            if (!request.bindings.empty()) expandGuardBindings(expanded, calculator, request);
            // det(A^n) is nonzero exactly when det(A) is, for nonzero
            // integer n. Reuse A here without expanding a symbolic power.
            const auto &base = expanded.isPower() && exactInteger(expanded[1]) && !expanded[1].isZero()
                ? expanded[0] : expanded;
            auto operand = guarded_rewrite::fits(calculator, base) ? inverseOperand(base) : std::nullopt;
            if (operand && vectorOperand(*operand)) *operand = matrixRow(*operand);
            if (operand && operand->isMatrix() && operand->rows() == operand->columns() && operand->rows() <= 3 &&
                variableDependent(*operand)) {
                MathStructure determinant;
                auto exact = options;
                exact.approximation = APPROXIMATION_EXACT;
                exact.assume_denominators_nonzero = false;
                operand->determinant(determinant, exact);
                if (!determinant.isUndefined()) addDivisor(determinant, conditions, true);
            } else if (!operand && isCall(m, FUNCTION_ID_INVERSE) && !mayProduceMatrix(expanded)) {
                addDivisor(expanded, conditions);
            }
        }
        const auto *denominator = m.isPower() && m[1].isZero() && !mayProduceMatrix(m[0]) ? &m[0] : divisor(m);
        if (denominator && !(inverse && mayProduceMatrix(*inverse))) {
            auto expanded = *denominator;
            if (!request.bindings.empty()) expandGuardBindings(expanded, calculator, request);
            if (degrees) applyAngleDefaults(calculator, expanded, true);
            addDivisor(expanded, conditions);
        }
    }

public:
    bool violated = false, tooLarge = false, invalidPaste = false, unresolvedRange = false;
    RetainedDomain(Calculator *c, const QalcRequest &request, EvaluationOptions options, bool simplify = false)
        : calculator(c), request(request), options(options), simplify(simplify),
          degrees(options.parse_options.angle_unit == ANGLE_UNIT_DEGREES) {
        this->options.parse_options.units_enabled = false;
        this->options.parse_options.preserve_format = true;
    }

    void readInput(const MathStructure &m, Conditions &conditions) {
        collect(m, conditions, simplify);
    }

    void read(const MathStructure &m, Conditions &conditions) {
        readInput(m, conditions);
        for (const auto &pasted : request.pastedGuards) {
            auto guard = parse(pasted.expression);
            if (!domainCanEvaluate(guard)) { invalidPaste = true; continue; }
            if (degrees) applyAngleDefaults(calculator, guard, true);
            if (!variableDependent(guard)) {
                auto exact = options;
                exact.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
                auto check = guard;
                applyAngleDefaults(calculator, check, false);
                const auto checked = evaluated(check, exact);
                if (checked.isZero() || checked.isUndefined()) { violated = true; continue; }
            }
            auto condition = makeCondition(guard);
            condition.showExplicitly = pasted.showExplicitly;
            if (condition.showExplicitly) condition.text = pasted.text;
            if (!pasted.symbol.empty()) {
                condition.symbol = pasted.symbol;
                condition.excluded = pasted.excluded;
                condition.text = pasted.symbol + " ≠ " + pasted.excluded;
            }
            add(conditions, std::move(condition));
        }
    }

    bool acceptsRoot(const MathStructure &variable, const MathStructure &root, const Conditions &conditions) {
        for (const auto &condition : conditions) {
            auto guard = parse(condition.expression);
            const auto name = symbolName(variable);
            bool bound = guard.replace(variable, root);
            if (!name.empty()) {
                bound |= guard.replace(MathStructure(name, true), root);
                if (auto *native = calculator->getActiveVariable(name); native && !native->isKnown())
                    bound |= guard.replace(MathStructure(native), root);
            }
            const auto checked = evaluated(guard, options);
            if (checked.isUndefined() || checked.isZero() ||
                (bound && (!checked.representsNonZero() || checked.isInfinity()))) return false;
        }
        return true;
    }

    bool independentOf(const MathStructure &variable, const Conditions &conditions) {
        const auto name = symbolName(variable);
        return std::none_of(conditions.begin(), conditions.end(), [&](const auto &condition) {
            return condition.symbol == name || containsAlgebraSymbol(parse(condition.expression), name);
        });
    }

    // Multiplying by denominators preserves the equation only when each is
    // independent of the solved variable and its nonzero guard is retained.
    bool clearParameterDenominators(MathStructure &difference, const MathStructure &variable,
                                    const Conditions &conditions, EvaluationOptions exact) {
        if (conditions.empty() || !independentOf(variable, conditions) ||
            !guarded_rewrite::fits(calculator, difference)) return false;
        std::vector<MathStructure> factors;
        const auto name = symbolName(variable);
        const auto collectDenominators = [&](const auto &collect, const MathStructure &m) -> bool {
            if (m.isNumber()) return isExactRational(m);
            if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) return true;
            if (!guarded_rewrite::arithmetic(m)) return false;
            if (m.isPower() && (!exactInteger(m[1]) || m[1].number().isGreaterThan(8) || m[1].number().isLessThan(-8)))
                return false;
            if (const auto *denominator = divisor(m)) {
                if (factors.size() >= 8 || !denominator->isRationalPolynomial() ||
                    denominator->containsType(STRUCT_FUNCTION) || hasUnit(*denominator) ||
                    containsAlgebraSymbol(*denominator, name)) return false;
                auto factor = *denominator;
                if (m.isPower()) { auto exponent = m[1].number(); exponent.negate(); factor.raise(exponent); }
                factors.push_back(std::move(factor));
                return !m.isDivision() || collect(collect, m[0]);
            }
            for (size_t i = 0; i < m.size(); ++i) if (!collect(collect, m[i])) return false;
            return true;
        };
        if (!collectDenominators(collectDenominators, difference)) return false;
        if (factors.empty()) return !difference.isApproximate() && difference.isRationalPolynomial();
        // Bound the expanded numerator before multiplying out parameter sums.
        constexpr size_t expandedTermLimit = 64;
        const auto terms = [&](const auto &count, const MathStructure &m) -> size_t {
            if (divisor(m)) return m.isDivision() ? count(count, m[0]) : 1;
            if (m.isPower()) {
                if (!exactInteger(m[1]) || m[1].number().isGreaterThan(8)) return expandedTermLimit + 1;
                size_t total = 1, base = count(count, m[0]);
                for (long exponent = m[1].number().intValue(); exponent > 0; --exponent) {
                    total *= base;
                    if (total > expandedTermLimit) return expandedTermLimit + 1;
                }
                return total;
            }
            size_t total = m.isAddition() ? 0 : 1;
            for (size_t i = 0; i < m.size(); ++i) {
                const auto child = count(count, m[i]);
                total = m.isAddition() ? total + child : total * child;
                if (total > expandedTermLimit) return expandedTermLimit + 1;
            }
            return total;
        };
        size_t expandedTerms = terms(terms, difference);
        for (const auto &factor : factors) {
            expandedTerms *= terms(terms, factor);
            if (expandedTerms > expandedTermLimit) return false;
        }
        auto cleared = difference;
        for (const auto &factor : factors) cleared.multiply(factor, true);
        exact.assume_denominators_nonzero = true;
        exact.expand = 1;
        cleared = evaluated(cleared, exact);
        if (calculator->aborted() || cleared.isApproximate() || !cleared.isRationalPolynomial()) return false;
        difference = std::move(cleared);
        return true;
    }

    void visibility(const MathStructure &display, Conditions &conditions) {
        for (auto &condition : conditions) {
            if (condition.showExplicitly) { condition.vanished = true; continue; }
            auto guard = parse(condition.expression);
            if (showsDivisor(display, guard)) { condition.vanished = false; continue; }
            auto withUnits = options.parse_options;
            withUnits.units_enabled = true;
            condition.vanished = !showsDivisor(display, calculator->parse(condition.expression, withUnits));
        }
    }
};

static bool integralIntroducesCondition(const MathStructure &body, const MathStructure &variable,
                                        const MathStructure &result,
                                         const EvaluationOptions &options) {
    if (!result.containsUnknowns() && !symbolic(result)) return false;
    const auto binder = symbolName(variable);
    const auto hasParameter = [&](auto &&contains, const MathStructure &m) -> bool {
        if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) return symbolName(m) != binder;
        for (size_t i = 0; i < m.size(); ++i)
            if (contains(contains, m[i])) return true;
        return false;
    };
    if (!hasParameter(hasParameter, body)) return false;
    const QalcRequest request;
    RetainedDomain domain(CALCULATOR, request, options);
    std::vector<polynomial::Condition> conditions;
    domain.readInput(body, conditions);
    const auto authoredCount = conditions.size();
    domain.readInput(result, conditions);
    return domain.violated || domain.tooLarge || domain.unresolvedRange || conditions.size() != authoredCount;
}

// Choose a compact display from the exact roots, before any print rounding.
static std::string compactRoots(Calculator *c, const MathStructure &roots, EvaluationOptions eo,
                                 const PrintOptions &po, std::string &json) {
    if (roots.size() != 2 || roots.isApproximate() || roots[0].containsUnknowns() || roots[1].containsUnknowns()) return {};
    eo.approximation = APPROXIMATION_EXACT;
    const auto radical = [&](const MathStructure &m, std::string &tree) {
        if (m.isPower() && m[0].isNumber() && m[0].number().isPositive() &&
            m[1].isNumber() && m[1].number().equals(Number(1, 2))) {
            tree += "[\"f\",\"sqrt\",";
            write(tree, m[0], po);
            tree += ']';
            return "√" + m[0].print(po);
        }
        auto shown = m;
        shown.format(po);
        write(tree, shown, po);
        return shown.print(po);
    };
    const auto opposite = [&](const MathStructure &a, const MathStructure &b) {
        auto sum = a;
        sum.add(b);
        auto zero = evaluated(sum, eo);
        return zero.isZero() && !zero.isApproximate();
    };
    if (roots[0].representsReal() && roots[1].representsReal() && opposite(roots[0], roots[1])) {
        const auto &magnitude = roots[0].representsPositive() ? roots[0] : roots[1];
        if (!magnitude.representsPositive()) return {};
        json = "[\"plus-minus\",null,";
        const auto text = radical(magnitude, json);
        json += ']';
        return "±" + text;
    }
    if (!hasComplexComponent(roots[0]) || !hasComplexComponent(roots[1])) return {};
    auto a = complexParts(c, roots[0], eo), b = complexParts(c, roots[1], eo);
    if (!a.real.equals(b.real) || !a.real.isNumber() || !a.real.number().isRational() ||
        !opposite(a.imaginary, b.imaginary)) return {};
    auto magnitude = a.imaginary.representsPositive() ? a.imaginary : b.imaginary;
    if (!magnitude.representsPositive()) return {};
    const auto denominator = a.real.number().denominator();
    const bool fraction = !denominator.isOne();
    if (fraction) {
        magnitude.multiply(MathStructure(denominator));
        magnitude = evaluated(magnitude, eo);
        json = "[\"/\",";
    }
    json += "[\"plus-minus\",";
    const auto center = a.real.number().numerator();
    if (center.isZero()) json += "null";
    else write(json, MathStructure(center), po);
    json += ',';
    std::string imaginary;
    if (magnitude.isOne()) {
        json += "[\"v\",\"i\"]";
        imaginary = "i";
    } else if (magnitude.isNumber()) {
        json += "[\"*\",";
        imaginary = radical(magnitude, json) + "i";
        json += ",[\"v\",\"i\"]]";
    } else {
        json += "[\"*\",[\"v\",\"i\"],";
        imaginary = "i" + radical(magnitude, json);
        json += ']';
    }
    json += ']';
    const auto sum = center.isZero() ? "±" + imaginary : center.print(po) + " ± " + imaginary;
    if (!fraction) return sum;
    json += ',';
    write(json, MathStructure(denominator), po);
    json += ']';
    return "(" + sum + ") ∕ " + denominator.print(po);
}

static QalcValue *restoreSnapshot(const char *snapshot, const QalcRequest &request) {
    auto exact = ValueSnapshot().read(snapshot);
    if (!exact) return nullptr;
    if (exact->calculusExpansion)
        return request.pastedGuards.empty() ? new QalcValue(std::move(*exact)) : nullptr;
    Calculator *c = shared();
    c->beginTemporaryStopMessages();
    RetainedDomain domain(c, request, EvaluationOptions{});
    std::vector<polynomial::Condition> conditions;
    domain.read(MathStructure(0), conditions);
    c->endTemporaryStopMessages(false);
    if (domain.violated || domain.tooLarge || domain.invalidPaste || conditions.size() != request.pastedGuards.size()) return nullptr;
    exact->conditions = std::move(conditions);
    return new QalcValue(std::move(*exact));
}

namespace continued_fraction {
constexpr size_t termLimit = 128;

struct Expansion {
    std::vector<std::string> terms;
    int period = -1;
    bool truncated = false;

    std::string text() const {
        std::string out = "[";
        for (size_t i = 0; i < terms.size(); ++i) {
            if (i == 1) out += "; ";
            else if (i > 1) out += period >= 0 && i > static_cast<size_t>(period) ? ",̅ " : ", ";
            for (char ch : terms[i]) {
                out += ch == '-' ? "−" : std::string(1, ch);
                if (period >= 0 && i >= static_cast<size_t>(period)) out += "̅";
            }
        }
        return out + (truncated ? (terms.size() == 1 ? "; …]" : ", …]") : "]");
    }

    std::string json() const {
        std::string out = "[\"continued-fraction\"," + std::to_string(period) + (truncated ? ",true,[" : ",false,[");
        for (size_t i = 0; i < terms.size(); ++i) {
            if (i) out += ',';
            quote(out, terms[i]);
        }
        return out + "]]";
    }
};

struct Algebraic {
    qqbar_t value;
    Algebraic() { qqbar_init(value); }
    ~Algebraic() { qqbar_clear(value); }
};

// Keep minimal-polynomial work small. The enclosure path handles higher
// degree expressions without computing their minimal polynomials.
static bool algebraic(const MathStructure &m, qqbar_t out, unsigned &budget, Calculator *c) {
    if (budget == 0 || c->aborted()) return false;
    --budget;
    if (m.isNumber() && m.number().isRational() && !m.isApproximate() && !oversizedExact(m, 1024)) {
        fmpq_t rational;
        fmpq_init(rational);
        fmpq_set_mpq(rational, m.number().internalRational());
        qqbar_set_fmpq(out, rational);
        fmpq_clear(rational);
        return true;
    }
    if (!m.size() || !algebraic(m[0], out, budget, c)) return false;
    if (m.isNegate()) qqbar_neg(out, out);
    else if (m.isInverse() && !qqbar_is_zero(out)) qqbar_inv(out, out);
    else if (isCall(m, FUNCTION_ID_SQRT) && qqbar_sgn_re(out) >= 0) qqbar_sqrt(out, out);
    else if (m.isPower() && m.size() == 2 && m[1].isNumber() && m[1].number().isRational() && !m[1].isApproximate()) {
        const mpq_class exponent(m[1].number().internalRational());
        if (exponent == mpq_class(1, 2) && qqbar_sgn_re(out) >= 0) qqbar_sqrt(out, out);
        else if (exponent.get_den() == 1 && exponent >= -16 && exponent <= 16 &&
                 (exponent >= 0 || !qqbar_is_zero(out)) && qqbar_height_bits(out) <= 256)
            qqbar_pow_si(out, out, exponent.get_num().get_si());
        else return false;
    } else if (m.isAddition() || m.isMultiplication() || (m.isDivision() && m.size() == 2)) {
        Algebraic part;
        for (size_t i = 1; i < m.size(); ++i) {
            if (!algebraic(m[i], part.value, budget, c) ||
                !qqbar_binop_within_limits(out, part.value, 4, 2048)) return false;
            if (m.isAddition()) qqbar_add(out, out, part.value);
            else if (m.isMultiplication()) qqbar_mul(out, out, part.value);
            else if (!qqbar_is_zero(part.value)) qqbar_div(out, out, part.value);
            else return false;
        }
    } else return false;
    return qqbar_is_real(out) && qqbar_degree(out) <= 4 && qqbar_height_bits(out) <= 2048;
}

static Expansion finite(mpz_class numerator, mpz_class denominator, Calculator *c) {
    Expansion expansion;
    size_t digits = 0;
    while (denominator != 0 && expansion.terms.size() < termLimit && !c->aborted()) {
        mpz_class quotient, remainder;
        mpz_fdiv_qr(quotient.get_mpz_t(), remainder.get_mpz_t(), numerator.get_mpz_t(), denominator.get_mpz_t());
        digits += mpz_sizeinbase(quotient.get_mpz_t(), 10);
        if (digits > scalarDisplayLimit - 6 * termLimit) break;
        expansion.terms.push_back(quotient.get_str());
        numerator = std::move(denominator);
        denominator = std::move(remainder);
    }
    expansion.truncated = denominator != 0;
    return expansion;
}

static Expansion quadratic(qqbar_srcptr value, Calculator *c) {
    mpz_class a, b, constant;
    fmpz_get_mpz(a.get_mpz_t(), QQBAR_COEFFS(value) + 2);
    fmpz_get_mpz(b.get_mpz_t(), QQBAR_COEFFS(value) + 1);
    fmpz_get_mpz(constant.get_mpz_t(), QQBAR_COEFFS(value));
    const mpz_class discriminant = b * b - 4 * a * constant;
    mpz_class root;
    mpz_sqrt(root.get_mpz_t(), discriminant.get_mpz_t());
    Algebraic centered;
    qqbar_mul_si(centered.value, value, 2);
    fmpz_t leading, linear;
    fmpz_init(leading);
    fmpz_init(linear);
    fmpz_set_mpz(leading, a.get_mpz_t());
    fmpz_set_mpz(linear, b.get_mpz_t());
    qqbar_mul_fmpz(centered.value, centered.value, leading);
    qqbar_add_fmpz(centered.value, centered.value, linear);
    fmpz_clear(linear);
    fmpz_clear(leading);
    const bool larger = qqbar_sgn_re(centered.value) > 0;
    mpz_class p = larger ? mpz_class(-b) : b;
    mpz_class q = larger ? mpz_class(2 * a) : mpz_class(-2 * a);
    Expansion expansion;
    std::map<std::pair<mpz_class, mpz_class>, int> positions;
    while (!c->aborted()) {
        const auto index = static_cast<int>(expansion.terms.size());
        auto [previous, inserted] = positions.emplace(std::make_pair(p, q), index);
        if (!inserted) {
            // Keep the integer part outside the period, even for a purely
            // periodic surd. Rotate its period by one complete quotient.
            if (previous->second == 0 && expansion.terms.size() < termLimit) {
                expansion.terms.push_back(expansion.terms.front());
                expansion.period = 1;
            } else expansion.period = previous->second;
            return expansion;
        }
        if (expansion.terms.size() == termLimit) break;
        // The complete quotient is (p + sqrt(discriminant)) / q.
        // With a negative denominator, use the ceiling of the irrational root.
        const mpz_class dividend = p + root + (q < 0 ? 1 : 0);
        mpz_class quotient;
        mpz_fdiv_q(quotient.get_mpz_t(), dividend.get_mpz_t(), q.get_mpz_t());
        expansion.terms.push_back(quotient.get_str());
        p = quotient * q - p;
        q = (discriminant - p * p) / q;
    }
    expansion.truncated = true;
    expansion.terms.resize(std::min<size_t>(5, expansion.terms.size()));
    return expansion;
}

static Expansion prefix(Calculator *c, const MathStructure &value, slong precision) {
    ComparisonEnclosure::Ball interval;
    if (!ComparisonEnclosure(c, false, precision).bound(value, interval.value)) return {};
    arf_t lower, upper;
    arf_init(lower);
    arf_init(upper);
    fmpz_t floorLower, floorUpper;
    fmpz_init(floorLower);
    fmpz_init(floorUpper);
    Expansion expansion;
    expansion.truncated = true;
    for (size_t i = 0; i < 5 && !c->aborted(); ++i) {
        arb_get_interval_arf(lower, upper, interval.value, precision);
        if (arf_cmpabs_2exp_si(lower, 8192) >= 0 || arf_cmpabs_2exp_si(upper, 8192) >= 0) break;
        arf_get_fmpz(floorLower, lower, ARF_RND_FLOOR);
        arf_get_fmpz(floorUpper, upper, ARF_RND_FLOOR);
        if (!fmpz_equal(floorLower, floorUpper)) break;
        mpz_class digit;
        fmpz_get_mpz(digit.get_mpz_t(), floorLower);
        expansion.terms.push_back(digit.get_str());
        arb_sub_fmpz(interval.value, interval.value, floorLower, precision);
        if (!arb_is_positive(interval.value)) break;
        arb_inv(interval.value, interval.value, precision);
    }
    fmpz_clear(floorUpper);
    fmpz_clear(floorLower);
    arf_clear(upper);
    arf_clear(lower);
    return expansion;
}

static Expansion read(Calculator *c, const MathStructure &value) {
    if (value.isApproximate()) return {};
    if (value.isNumber() && value.number().isRational()) {
        if (oversizedExact(value, 64'000)) return {};
        const mpq_class fraction(value.number().internalRational());
        return finite(fraction.get_num(), fraction.get_den(), c);
    }
    Algebraic exact;
    unsigned budget = 32;
    if (algebraic(value, exact.value, budget, c)) {
        if (qqbar_degree(exact.value) == 2) return quadratic(exact.value, c);
        if (qqbar_is_rational(exact.value)) {
            fmpq_t rational;
            fmpq_init(rational);
            qqbar_get_fmpq(rational, exact.value);
            mpq_class fraction;
            fmpq_get_mpq(fraction.get_mpq_t(), rational);
            fmpq_clear(rational);
            return finite(fraction.get_num(), fraction.get_den(), c);
        }
    }
    Expansion expansion;
    for (const slong bits : {ComparisonEnclosure::precision, 512L, 1024L}) {
        auto candidate = prefix(c, value, bits);
        if (candidate.terms.size() > expansion.terms.size()) expansion = std::move(candidate);
        if (expansion.terms.size() == 5 || c->aborted()) break;
    }
    return expansion;
}
}

static std::string visibleDomain(const std::vector<polynomial::Condition> &conditions) {
    std::string text;
    for (const auto &condition : conditions) {
        if (!condition.vanished) continue;
        if (!text.empty()) text += ", ";
        text += condition.text;
    }
    for (size_t pos = 0; (pos = text.find('-', pos)) != std::string::npos; pos += strlen("−"))
        text.replace(pos, 1, "−");
    return text.size() <= 180 ? text : "Original denominators must be nonzero";
}

static bool rationalFits(const mpq_class &q, size_t bits) {
    return mpz_sizeinbase(mpq_numref(q.get_mpq_t()), 2) <= bits &&
        mpz_sizeinbase(mpq_denref(q.get_mpq_t()), 2) <= bits;
}

static std::string superscript(unsigned value) {
    const char *digits[] = {"⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹"};
    std::string text;
    for (const char digit : std::to_string(value)) text += digits[digit - '0'];
    return text;
}

static MathStructure exactDivision(const MathStructure &numerator, const MathStructure &denominator) {
    MathStructure result;
    result.setType(STRUCT_DIVISION);
    result.addChild(numerator);
    result.addChild(denominator);
    return result;
}

static std::string renderSeries(const CalculusExpansion &series, const PrintOptions &po, std::string &json) {
    const auto &name = series.variable;
    const MathStructure variable(name, true);
    auto basis = variable;
    auto basisText = name;
    if (series.point != 0) {
        basis.add(MathStructure(rationalNumber(-series.point)));
        basisText = "(" + name + (series.point > 0 ? " − " : " + ") +
            rationalNumber(abs(series.point)).print(po) + ")";
    }
    std::string text;
    json = "[\"+\"";
    for (size_t degree = 0; degree < series.coefficients.size(); ++degree) {
        const auto &coefficient = series.coefficients[degree];
        if (coefficient == 0) continue;
        const auto magnitude = mpq_class(abs(coefficient));
        auto term = degree ? basis : MathStructure(rationalNumber(magnitude));
        std::string termText;
        if (degree) {
            if (degree > 1) term.raise(MathStructure(static_cast<int>(degree)));
            termText = basisText + (degree > 1 ? superscript(degree) : "");
            if (magnitude.get_num() != 1) {
                MathStructure product(rationalNumber(mpq_class(magnitude.get_num())));
                product.multiply(term);
                term = std::move(product);
                termText = magnitude.get_num().get_str() + termText;
            }
            if (magnitude.get_den() != 1) {
                term = exactDivision(term, MathStructure(rationalNumber(mpq_class(magnitude.get_den()))));
                termText += "/" + magnitude.get_den().get_str();
            }
        } else termText = magnitude.get_str();
        if (coefficient < 0) {
            MathStructure negative;
            negative.setType(STRUCT_NEGATE);
            negative.addChild(term);
            term = std::move(negative);
        }
        text += text.empty() ? (coefficient < 0 ? "−" : "") : (coefficient < 0 ? " − " : " + ");
        text += termText;
        json += ',';
        write(json, term, po);
    }
    const auto order = series.order + 1;
    if (order > 1) basis.raise(MathStructure(order));
    const auto remainderArgument = order > 1 ? basisText + superscript(order)
        : series.point != 0 ? basisText.substr(1, basisText.size() - 2) : basisText;
    const std::string remainderText = "O(" + remainderArgument + ")";
    std::string remainder = "[\"big-o\",";
    write(remainder, basis, po);
    remainder += ']';
    if (text.empty()) {
        json = remainder;
        return remainderText;
    }
    json += ',' + remainder + ']';
    return text + " + " + remainderText;
}

static std::string renderClosedSum(const CalculusExpansion &sum, const MathStructure &formula,
                                   const PrintOptions &po, std::string &json) {
    json = "[\"closed-sum\",";
    quote(json, sum.variable);
    json += ',';
    quote(json, sum.point.get_str());
    json += ',';
    write(json, formula, po);
    json += ']';
    auto output = formula.isDivision() && formula[0].isMultiplication()
        ? formula[0].print(po) + " ∕ " + formula[1].print(po) : formula.print(po);
    output.erase(std::remove(output.begin(), output.end(), '\''), output.end());
    return output;
}

static bool usesConditionedBinding(const QalcRequest &request, const MathStructure &operand) {
    return std::any_of(request.bindings.begin(), request.bindings.end(), [&](const auto &binding) {
        if (binding.second->conditions.empty()) return false;
        auto *variable = shared()->getActiveVariable(binding.first);
        return variable && operand.contains(MathStructure(variable));
    });
}

static RuntimeFailure readCalculusExpansion(const MathStructure &call, bool series, CalculatorSession &session,
                                            const EvaluationOptions &eo, CalculusExpansion &expansion) {
    const auto &request = session.owner();
    auto *c = shared();
    const auto unsupported = series ? "Taylor needs an analytic expression with rational coefficients"
        : "Closed sums need a polynomial in the index with rational coefficients";
    const auto sizeLimit = series ? "Taylor exceeds the exact series size limit" : "Closed sum exceeds the exact algebra size limit";
    if (request.approximateInput || !request.pastedGuards.empty()) return {unsupported, QALC_STATUS_UNSUPPORTED};
    if (call.size() != 4) return {series ? "Write taylor(f, x, a, n)" : "Write sum(f, k=a..b)"};

    const auto &binder = call[series ? 1 : 3];
    const auto name = symbolName(binder);
    if (!affineName(name) || (binder.isVariable() && binder.variable()->isKnown()))
        return {series ? "Choose a variable for Taylor" : "Choose an index for the sum"};
    const auto &point = call[series ? 2 : 1];
    const auto options = exactCalculus(eo);
    if (usesConditionedBinding(request, point) || (series && usesConditionedBinding(request, call[3])))
        return {series ? "Taylor needs a centre and order without domain restrictions"
                       : "Sum bounds need values without domain restrictions", QALC_STATUS_UNSUPPORTED};
    if (!simpleConstant(point) || indeterminate(point, options, true))
        return {series ? "Taylor needs a finite rational centre" : "Sum bounds must be whole numbers"};
    const auto evaluatedPoint = evaluated(point, options);
    if (!isExactRational(evaluatedPoint) || (!series && !evaluatedPoint.isInteger()))
        return {series ? "Taylor needs a finite rational centre" : "Sum bounds must be whole numbers"};
    if (oversizedExact(evaluatedPoint, series ? 256 : 64)) return {sizeLimit, QALC_STATUS_SIZE_LIMIT};
    expansion.point = mpq_class(evaluatedPoint.number().internalRational());
    if (series) {
        const auto &order = call[3];
        if (!simpleConstant(order) || indeterminate(order, options, true))
            return {"Taylor order must be a whole number from 0 to 32"};
        const auto degree = evaluated(order, options);
        if (!exactInteger(degree) || degree.isApproximate() || degree.number().isNegative())
            return {"Taylor order must be a whole number from 0 to 32"};
        if (degree.number().isGreaterThan(polynomial::taylorOrderLimit))
            return {"Taylor order is limited to 32", QALC_STATUS_SIZE_LIMIT};
        expansion.order = degree.number().intValue();
    }
    expansion.variable = series ? name : symbolName(call[2]);
    PolynomialSyntax syntax{c, &request, options};
    syntax.readSeries = series;
    syntax.limitVariable = name;
    auto body = syntax.read(call[0]);
    if (!body || (!syntax.variables.empty() && syntax.variables != std::set<std::string>{name}))
        return syntax.tooLarge ? RuntimeFailure{sizeLimit, QALC_STATUS_SIZE_LIMIT} : RuntimeFailure{unsupported, QALC_STATUS_UNSUPPORTED};

    const auto worker = FlintJob<polynomial::CalculusPolynomial>::start(
        [body = std::move(*body), series, point = expansion.point, order = expansion.order] {
            return series ? polynomial::taylor(body, point, order) : polynomial::closedSum(body, point.get_num());
        }, &session);
    if (!worker) return {"Busy with an earlier calculation", QALC_STATUS_BUSY};
    auto result = worker->wait(session, request.deadline);
    if (!result || !session.running()) return {};

    using Status = polynomial::CalculusPolynomial::Status;
    switch (result->status) {
        case Status::unsupported: return {unsupported, QALC_STATUS_UNSUPPORTED};
        case Status::tooLarge: return {sizeLimit, QALC_STATUS_SIZE_LIMIT};
        case Status::nonanalytic: return {series ? "Taylor needs an analytic expression at the centre" : unsupported,
                                          series ? QALC_STATUS_ERROR : QALC_STATUS_UNSUPPORTED};
        case Status::ok: break;
    }
    expansion.coefficients = std::move(result->coefficients);
    if (!series) {
        auto parse = eo.parse_options;
        parse.variables_enabled = false;
        parse.units_enabled = false;
        parse.preserve_format = true;
        expansion.factored = c->parse(result->factored, parse);
        auto &formula = expansion.factored;
        const MathStructure placeholder("x", true), upper(expansion.variable, true);
        formula.replace(placeholder, upper);
        auto &numerator = formula.isDivision() ? formula[0] : formula;
        if (numerator.isMultiplication()) {
            const size_t first = numerator[0].isNumber() ? 1 : 0;
            for (size_t i = first + 1; i < numerator.size(); ++i) {
                if (numerator[i].equals(upper)) {
                    for (; i > first; --i) numerator.swapChildren(i, i + 1);
                    if (formula.isDivision()) formula.childUpdated(1);
                    break;
                }
            }
        }
    }
    return {};
}

static bool interpolatePoints(MathStructure &call, CalculatorSession &session, const EvaluationOptions &eo) {
    auto &request = session.owner();
    if (call.size() < 1 || call.size() > 2) {
        runtimeFailure = {"Write interpolate(points, x)"};
        return false;
    }
    const auto variable = call.size() == 2 ? symbolName(call[1]) : std::string("x");
    if (!polynomialVariable(variable) || (call.size() == 2 && !call[1].isSymbolic())) {
        runtimeFailure = {"Use one letter from A–Z or a–z as the polynomial variable"};
        return false;
    }
    const auto pointLimit = [] {
        runtimeFailure = {"Interpolation is limited to 32 points", QALC_STATUS_SIZE_LIMIT};
        return false;
    };
    const auto &input = call[0];
    if (input.isVector() && input.size() > polynomial::interpolationPointLimit) return pointLimit();

    const char *exactPoints = "Interpolation needs finite exact rational coordinates";
    if (request.approximateInput) {
        runtimeFailure = {exactPoints};
        return false;
    }
    auto *c = shared();
    auto exact = eo;
    exact.approximation = APPROXIMATION_EXACT;
    c->beginTemporaryStopMessages();
    RetainedDomain domain(c, request, exact);
    std::vector<polynomial::Condition> conditions;
    MathStructure data;
    {
        // Nested libqalculate callbacks cannot release the calculator lane while
        // waiting for a worker. Already evaluated matrices and scalars are fine.
        InterpolationDataScope scope;
        domain.readInput(input, conditions);
        if (!domain.violated && !domain.tooLarge && !domain.unresolvedRange && conditions.empty())
            data = evaluated(input, exact);
    }
    std::vector<CalculatorMessage> messages;
    c->endTemporaryStopMessages(false, &messages);
    if (!session.running() || !runtimeFailure.message.empty()) return false;
    if (domain.tooLarge) {
        runtimeFailure = {"Too many conditions", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    if (domain.violated || domain.unresolvedRange || !conditions.empty() || std::any_of(messages.begin(), messages.end(), [](auto &issue) {
        return issue.type() == MESSAGE_ERROR || issue.type() == MESSAGE_WARNING;
    })) {
        runtimeFailure = {exactPoints};
        return false;
    }
    if (data.isVector() && data.size() > polynomial::interpolationPointLimit) return pointLimit();
    if (!data.isMatrix() || !data.rows() || data.columns() != 2) {
        runtimeFailure = {"Interpolation needs rows of two coordinates"};
        return false;
    }

    std::vector<polynomial::Point> points;
    points.reserve(data.rows());
    size_t workBits = 0;
    for (size_t i = 0; i < data.rows(); ++i) {
        const auto &row = data[i];
        if (!isExactRational(row[0]) || !isExactRational(row[1])) {
            runtimeFailure = {exactPoints};
            return false;
        }
        if (oversizedExact(row[0], 512) || oversizedExact(row[1], 512)) {
            runtimeFailure = {"Interpolation coordinates are limited to 512 bits", QALC_STATUS_SIZE_LIMIT};
            return false;
        }
        mpq_class x(row[0].number().internalRational()), y(row[1].number().internalRational());
        const auto duplicate = std::find_if(points.begin(), points.end(), [&](const auto &point) { return point.first == x; });
        if (duplicate != points.end()) {
            if (duplicate->second == y) continue;
            auto label = x.get_str();
            if (label.front() == '-') label.replace(0, 1, "−");
            runtimeFailure = {"Two points share x = " + label + " with different y"};
            return false;
        }
        for (const auto &q : {x.get_mpq_t(), y.get_mpq_t()})
            workBits += mpz_sizeinbase(mpq_numref(q), 2) + mpz_sizeinbase(mpq_denref(q), 2);
        points.emplace_back(std::move(x), std::move(y));
    }
    // Pairwise differences and products of their denominators drive the
    // interpolation cost even when every individual coordinate is small.
    if (workBits > 8192) {
        runtimeFailure = {"Interpolation coordinates exceed the exact calculation limit", QALC_STATUS_SIZE_LIMIT};
        return false;
    }
    auto work = FlintJob<polynomial::Interpolation>::start([points = std::move(points)] {
        return polynomial::interpolate(points);
    }, &session, true);
    if (!work) {
        if (session.running()) runtimeFailure = {"Busy with an earlier calculation", QALC_STATUS_BUSY};
        return false;
    }
    const auto answer = work->wait(session, request.deadline, true);
    if (!answer) return false;
    switch (answer->status) {
        case polynomial::Interpolation::Status::tooLarge:
            runtimeFailure = {"Interpolation exceeds the exact algebra size limit", QALC_STATUS_SIZE_LIMIT};
            return false;
        case polynomial::Interpolation::Status::verificationFailed:
            runtimeFailure = {"Couldn't verify the interpolation", QALC_STATUS_UNSUPPORTED};
            return false;
        case polynomial::Interpolation::Status::ok:
            call = polynomialExpression(variable, answer->coefficients);
            return true;
    }
}

// Resolve eager uses before entering a libqalculate callback so FLINT waits
// can release the calculator lane. Do not evaluate an unused branch.
template<class Resolve>
static bool resolveInterpolationCalls(MathStructure &m, MathFunction *function, Resolve &resolve) {
    if (CALCULATOR->aborted() || !runtimeFailure.message.empty()) return false;
    if (m.isFunction()) {
        if (m.function() == function) return resolve(m);
        const auto id = m.function()->id();
        if ((id == FUNCTION_ID_REPLACE || id == FUNCTION_ID_DIFFERENTIATE || id == FUNCTION_ID_SOLVE) && m.size() >= 2) {
            if (!resolveInterpolationCalls(m[0], function, resolve)) return false;
            m.childUpdated(1);
            const auto name = symbolName(m[1]);
            if (!name.empty())
                if (const auto *symbol = findAlgebraSymbol(m[0], name)) {
                    m[1].set(*symbol);
                    m.childUpdated(2);
                }
            return true;
        }
        if (polynomialCommand(m) == PolynomialForm::automatic && id != FUNCTION_ID_VECTOR) return false;
    } else if (!m.isVector() && !m.isAddition() && !m.isMultiplication() && !m.isPower() &&
               !m.isDivision() && !m.isInverse() && !m.isNegate() && !m.isComparison()) return false;
    bool changed = false;
    for (size_t i = 0; i < m.size(); ++i)
        if (resolveInterpolationCalls(m[i], function, resolve)) {
            m.childUpdated(i + 1);
            changed = true;
        }
    return changed;
}

// Read the authored operators before simplification can erase a variable divisor
// or turn a nonlinear equation into a claim about all points.
class AffineReader {
    using Row = std::vector<mpq_class>;
    const QalcRequest &request;
    const std::vector<std::string> &names;
    const EvaluationOptions &options;
    unsigned nodes = 0;

    static bool constant(const Row &row) {
        return std::all_of(row.begin(), row.end() - 1, [](const auto &q) { return q == 0; });
    }

    Row scalar(const mpq_class &number) const {
        Row result(names.size() + 1);
        result.back() = number;
        return result;
    }

    bool bounded(const Row &row) {
        if (std::all_of(row.begin(), row.end(), [](const auto &q) { return rationalFits(q, 4096); })) return true;
        failure = {matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
        return false;
    }

public:
    RuntimeFailure failure = {"System needs affine equations with exact rational coefficients", QALC_STATUS_UNSUPPORTED};

    AffineReader(const QalcRequest &request, const std::vector<std::string> &names, const EvaluationOptions &options)
        : request(request), names(names), options(options) {}

    std::optional<Row> read(const MathStructure &m, unsigned depth = 0) {
        if (CALCULATOR->aborted()) return {};
        if (++nodes > 8192 || depth > 48) {
            failure = {"Equations grow beyond the calculation limit", QALC_STATUS_SIZE_LIMIT};
            return {};
        }
        if (isExactRational(m)) {
            auto result = scalar(mpq_class(m.number().internalRational()));
            return bounded(result) ? std::optional(std::move(result)) : std::nullopt;
        }
        const auto name = symbolName(m);
        if (m.isSymbolic() || (m.isVariable() && !m.variable()->isKnown())) {
            const auto index = std::find(names.begin(), names.end(), name);
            if (index == names.end()) return {};
            auto result = scalar(0);
            result[index - names.begin()] = 1;
            return result;
        }
        if (m.isVariable()) {
            for (const auto &[alias, value] : request.bindings)
                if (name == alias && isExactRational(value->exact)) return read(value->exact, depth + 1);
            return {};
        }
        if (m.isAddition() || m.isMultiplication()) {
            auto result = scalar(m.isAddition() ? 0 : 1);
            for (size_t i = 0; i < m.size(); ++i) {
                auto next = read(m[i], depth + 1);
                if (!next) return {};
                if (m.isAddition()) {
                    for (size_t column = 0; column < result.size(); ++column) result[column] += (*next)[column];
                } else {
                    if (!constant(*next)) {
                        if (!constant(result)) return {};
                        result.swap(*next);
                    }
                    for (auto &q : result) q *= next->back();
                }
                if (!bounded(result)) return {};
            }
            return result;
        }
        if ((m.isDivision() || m.isPower()) && m.size() == 2 ||
            (m.isNegate() || m.isInverse()) && m.size() == 1) {
            auto base = m.isInverse() ? std::optional(scalar(1)) : read(m[0], depth + 1);
            if (!base) return {};
            if (m.isNegate()) {
                for (auto &q : *base) q = -q;
                return base;
            }
            auto operand = read(m[m.isInverse() ? 0 : 1], depth + 1);
            if (!operand || !constant(*operand)) return {};
            const auto &q = operand->back();
            if (!m.isPower()) {
                if (q == 0) { failure = {"Undefined", QALC_STATUS_UNDEFINED}; return {}; }
                for (auto &cell : *base) cell /= q;
                return bounded(*base) ? std::move(base) : std::nullopt;
            }
            if (q == 1) return base;
            if (!constant(*base)) return {};
            if (base->back() == 0 && q <= 0) { failure = {"Undefined", QALC_STATUS_UNDEFINED}; return {}; }
            if (q >= -4096 && q <= 4096 && q.get_den() <= 4096) {
                const auto magnitude = std::ceil(std::abs(q.get_d()));
                const auto &number = base->back();
                if (magnitude * std::max(mpz_sizeinbase(mpq_numref(number.get_mpq_t()), 2) - 1,
                                         mpz_sizeinbase(mpq_denref(number.get_mpq_t()), 2) - 1) <= 4096) {
                    MathStructure power(rationalNumber(number));
                    power.raise(MathStructure(rationalNumber(q)));
                    const auto result = evaluated(power, options);
                    if (result.isUndefined()) failure = {"Undefined", QALC_STATUS_UNDEFINED};
                    if (isExactRational(result)) return read(result, depth + 1);
                    return {};
                }
            }
            failure = {matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
            return {};
        }
        if (m.isFunction() && m.function()->id() == FUNCTION_ID_SQRT && m.size() == 1) {
            auto radicand = read(m[0], depth + 1);
            if (!radicand || !constant(*radicand)) return {};
            Number root = rationalNumber(radicand->back());
            if (root.isNegative() || !root.sqrt() || !root.isRational() || root.isApproximate()) return {};
            return scalar(mpq_class(root.internalRational()));
        }
        return {};
    }
};

static bool authoredVector(const MathStructure &m) {
    return m.isVector() || isCall(m, FUNCTION_ID_VECTOR);
}

static bool undefinedAffineLiteral(const MathStructure &m, const EvaluationOptions &options) {
    if (!authoredVector(m)) return simpleConstant(m) && indeterminate(m, options, true);
    for (size_t i = 0; i < m.size(); ++i)
        if (undefinedAffineLiteral(m[i], options)) return true;
    return false;
}

static RuntimeFailure readAffineInputs(const MathStructure &call, bool equations, CalculatorSession &session,
                                       EvaluationOptions options, AffineSystem &system, linear::Matrix &a,
                                       std::vector<mpq_class> &b) {
    options.approximation = APPROXIMATION_EXACT;
    if (equations) {
        if (call.size() != 3 || !authoredVector(call[0]) || !authoredVector(call[1]) ||
            !call[0].size() || !call[1].size() || !(call[2].isZero() || call[2].isOne()))
            return {"Use solve([equations], [distinct variables])"};
        a.rows = call[0].size();
        a.columns = call[1].size();
        if (a.rows > 32 || a.columns > 32) return {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
        system.complex = call[2].isOne();
        std::set<std::string> distinct;
        for (size_t column = 0; column < a.columns; ++column) {
            auto name = symbolName(call[1][column]);
            if (!affineName(name) || !distinct.insert(name).second)
                return {"Use solve([equations], [distinct variables])"};
            system.names.push_back(std::move(name));
        }
        AffineReader reader(session.owner(), system.names, options);
        for (size_t row = 0; row < a.rows; ++row) {
            const auto &equation = call[0][row];
            if (!equation.isComparison() || equation.comparisonType() != COMPARISON_EQUALS || equation.size() != 2)
                return {"Use solve([equations], [distinct variables])"};
            const auto left = reader.read(equation[0]), right = reader.read(equation[1]);
            if (!left || !right) return reader.failure;
            for (size_t column = 0; column < a.columns; ++column)
                a.entries.emplace_back((*left)[column] - (*right)[column]);
            b.emplace_back(right->back() - left->back());
        }
    } else {
        if (call.size() != 2) return {"linsolve needs a matrix and a right-hand side vector"};
        auto left = call[0], right = call[1];
        if (undefinedAffineLiteral(left, options) || undefinedAffineLiteral(right, options))
            return {"Undefined", QALC_STATUS_UNDEFINED};
        resolveMatrixCalls(left, session, options);
        resolveMatrixCalls(right, session, options);
        if (!session.running() || !runtimeFailure.message.empty()) return {};
        left.eval(options);
        right.eval(options);
        if (!session.running() || !runtimeFailure.message.empty()) return {};
        if (vectorOperand(left)) left = matrixRow(left);
        if (!left.isMatrix() || !left.rows() || !left.columns()) return {"Expected a rectangular matrix"};
        if (left.rows() > 32 || left.columns() > 32) return {matrixSizeLimit, QALC_STATUS_SIZE_LIMIT};
        const bool column = right.isMatrix() && right.columns() == 1;
        if ((!column && !vectorOperand(right)) || (column ? right.rows() : right.size()) != left.rows())
            return {"Right-hand side needs one entry per matrix row"};
        auto matrix = exactMatrix(left, 32);
        if (!matrix) return {"linsolve needs exact rational entries", QALC_STATUS_UNSUPPORTED};
        a = std::move(*matrix);
        for (size_t row = 0; row < a.rows; ++row) {
            const auto &cell = column ? right[row][0] : right[row];
            if (!isExactRational(cell)) return {"linsolve needs exact rational entries", QALC_STATUS_UNSUPPORTED};
            b.emplace_back(cell.number().internalRational());
        }
    }
    const auto fits = [](const mpq_class &q) { return rationalFits(q, 512); };
    return std::all_of(a.entries.begin(), a.entries.end(), fits) && std::all_of(b.begin(), b.end(), fits)
        ? RuntimeFailure{} : RuntimeFailure{matrixEntryLimit, QALC_STATUS_SIZE_LIMIT};
}

static std::string affineNumeral(const mpq_class &q) {
    auto text = q.get_str();
    if (const auto slash = text.find('/'); slash != std::string::npos) text.replace(slash, 1, " ∕ ");
    if (text.front() == '-') text.replace(0, 1, "−");
    return text;
}

static void writeAffineNames(std::string &json, const std::vector<std::string> &names) {
    json += '[';
    for (size_t i = 0; i < names.size(); ++i) {
        if (i) json += ',';
        quote(json, names[i]);
    }
    json += ']';
}

static std::string renderAffine(const AffineSystem &system, bool augmented, std::string &json, std::string &note) {
    const auto &solution = system.solution;
    if (augmented) {
        json = "[\"augmented-rref\",";
        writeAffineNames(json, system.names);
        auto text = std::string("[");
        const auto &matrix = solution.echelon;
        for (size_t row = 0; row < matrix.rows; ++row) {
            if (row) text += "; ";
            json += ",[\"[\"";
            for (size_t column = 0; column < matrix.columns; ++column) {
                if (column) text += column + 1 == matrix.columns ? " | " : "  ";
                const auto cell = affineNumeral(matrix.entries[row * matrix.columns + column]);
                text += cell;
                json += ",[\"n\",";
                quote(json, cell);
                json += ']';
            }
            json += ']';
        }
        json += ']';
        return text + ']';
    }
    const auto free = solution.directions.rows;
    std::vector<std::string> parameters;
    size_t index = 1;
    while (parameters.size() < free) {
        const auto candidate = free == 1 && index == 1 ? std::string("t") : "t" + std::to_string(index - (free == 1));
        ++index;
        if (std::find(system.names.begin(), system.names.end(), candidate) == system.names.end())
            parameters.push_back(candidate);
    }
    json = "[\"affine-solution\",";
    writeAffineNames(json, system.names);
    json += ',';
    writeAffineNames(json, parameters);
    json += system.complex ? ",true" : ",false";
    auto text = std::string();
    if (free && !system.names.empty()) {
        text += '(';
        for (size_t column = 0; column < system.names.size(); ++column) {
            if (column) text += ", ";
            text += system.names[column];
        }
        text += ") = ";
    }
    const auto append = [&](auto first, bool assignments) {
        if (!assignments) text += '[';
        json += ",[\"[\"";
        for (size_t column = 0; column < solution.particular.size(); ++column) {
            if (column) text += ", ";
            if (assignments) text += system.names[column] + " = ";
            const auto cell = affineNumeral(first[column]);
            text += cell;
            json += ",[\"n\",";
            quote(json, cell);
            json += ']';
        }
        json += ']';
        if (!assignments) text += ']';
    };
    append(solution.particular.begin(), !free && !system.names.empty());
    for (size_t row = 0; row < free; ++row) {
        text += " + " + parameters[row];
        append(solution.directions.entries.begin() + row * solution.directions.columns, false);
    }
    if (free == 1) note = parameters[0] + (system.complex ? " ∈ ℂ" : " ∈ ℝ");
    else if (free) note = system.complex ? "Parameters are complex" : "Parameters are real";
    json += ']';
    return text;
}

static void bracketPoint(arb_t out, const mpq_class &point) {
    fmpq_t rational;
    fmpq_init(rational);
    fmpq_set_mpq(rational, point.get_mpq_t());
    arb_set_fmpq(out, rational, ComparisonEnclosure::precision);
    fmpq_clear(rational);
}

// An inward dyadic bound lets us search inside a symbolic endpoint such as pi.
// Rational endpoints keep their exact value, including non-dyadic fractions.
static std::optional<mpq_class> bracketEndpoint(Calculator *c, const MathStructure &bound,
                                                 const MathStructure &variable, bool degrees, bool lower,
                                                 arb_t enclosure, bool &exact) {
    if (!ComparisonEnclosure(c, variable, degrees).bound(bound, enclosure)) return {};
    unsigned nodes = 128;
    if (auto rational = bracketRational(bound, variable, nullptr, nodes)) {
        exact = true;
        return rational;
    }
    exact = arb_is_exact(enclosure);
    arf_t lo, hi;
    arf_init(lo);
    arf_init(hi);
    arb_get_interval_arf(lo, hi, enclosure, ComparisonEnclosure::precision);
    auto point = lower ? hi : lo;
    std::optional<mpq_class> result;
    if (arf_is_zero(point) || (arf_cmpabs_2exp_si(point, 512) <= 0 && arf_cmpabs_2exp_si(point, -4096) >= 0)) {
        fmpq_t rational;
        fmpq_init(rational);
        arf_get_fmpq(rational, point);
        fmpq_get_mpq(result.emplace().get_mpq_t(), rational);
        fmpq_clear(rational);
    }
    arf_clear(lo);
    arf_clear(hi);
    return result;
}

struct BracketResult {
    std::optional<MathStructure> root;
    RootBracket scope;
    RuntimeFailure failure;
    bool certified = false;
};

// A bounded exact endpoint check covers identities such as sin(pi) and ln(e).
// The enclosure checks the original domain first. Powers and deeper formulas
// stay on the bounded numerical path.
static bool simpleBracketIdentity(const MathStructure &m, unsigned &remaining, unsigned depth = 0) {
    if (!remaining || depth >= 6 || m.isPower()) return false;
    --remaining;
    if (m.isNumber()) return isExactRational(m) && !oversizedExact(m, 256);
    for (size_t i = 0; i < m.size(); ++i)
        if (!simpleBracketIdentity(m[i], remaining, depth + 1)) return false;
    return true;
}

static BracketResult findBracketRoot(CalculatorSession &session, MathStructure call, bool degrees) {
    auto *c = CALCULATOR;
    BracketResult result;
    if (call.size() != 4 || symbolName(call[1]).empty() || !call[0].isComparison() ||
        call[0].comparisonType() != COMPARISON_EQUALS) {
        result.failure = {"Use nsolve(equation, variable, lower, upper)"};
        return result;
    }
    const auto &request = session.owner();
    // Conditions inherited from a stored value or public paste still apply.
    // The bounded elementary reader below certifies authored branches directly.
    const bool inheritedDomain = !request.pastedGuards.empty() ||
        std::any_of(request.bindings.begin(), request.bindings.end(), [](const auto &binding) {
            return !binding.second->conditions.empty();
        });
    if (!request.bindings.empty()) expandGuardBindings(call, c, request);
    const auto &variable = call[1];
    using Ball = ComparisonEnclosure::Ball;
    constexpr auto precision = ComparisonEnclosure::precision;
    Ball lowerBound, upperBound;
    bool exactLower = false, exactUpper = false;
    const auto lo = bracketEndpoint(c, call[2], variable, degrees, true, lowerBound.value, exactLower);
    const auto hi = bracketEndpoint(c, call[3], variable, degrees, false, upperBound.value, exactUpper);
    if (!lo || !hi || *lo >= *hi) {
        result.failure = {"nsolve needs finite real bounds with lower < upper"};
        return result;
    }

    auto label = [](MathStructure bound, std::string &tree) {
        PrintOptions options;
        options.use_unicode_signs = true;
        options.number_fraction_format = FRACTION_FRACTIONAL;
        bound.format(options);
        write(tree, bound, options);
        return bound.print(options);
    };
    result.scope.lower = label(call[2], result.scope.lowerTree);
    result.scope.upper = label(call[3], result.scope.upperTree);
    if (result.scope.lower.size() > 128 || result.scope.upper.size() > 128 ||
        result.scope.lowerTree.size() > 4096 || result.scope.upperTree.size() > 4096) {
        result.failure = {"nsolve bounds are too large to display", QALC_STATUS_SIZE_LIMIT};
        return result;
    }
    const RuntimeFailure uncertified{"Can't certify a root on " + result.scope.interval(),
                                      QALC_STATUS_UNCERTIFIED_BRACKET, "searched"};
    if (inheritedDomain) {
        result.failure = uncertified;
        return result;
    }
    const auto &lhs = call[0][0], &rhs = call[0][1];
    unsigned evaluations = 0;
    auto evaluate = [&](arb_srcptr enclosure, arb_t out, const mpq_class *a = nullptr, const mpq_class *b = nullptr) -> bool {
        if (evaluations >= 256 || !session.running()) return false;
        ++evaluations;
        ComparisonEnclosure evaluator(c, variable, degrees, enclosure, a, b);
        Ball right;
        if (!evaluator.bound(lhs, out) || !evaluator.bound(rhs, right.value)) return false;
        arb_sub(out, out, right.value, precision);
        return arb_is_finite(out);
    };
    // A symbolic endpoint uses a wider outer enclosure for continuity and an
    // inward point for sign tests. Signs at the inward points prove existence
    // within the authored range without using a rounded endpoint as exact.
    Ball interval, residual;
    arb_union(interval.value, lowerBound.value, upperBound.value, precision);
    auto panel = [&](const mpq_class &a, const mpq_class &b) {
        Ball low, high, hull;
        bracketPoint(low.value, a);
        bracketPoint(high.value, b);
        arb_union(hull.value, low.value, high.value, precision);
        return evaluate(hull.value, residual.value, &a, &b);
    };
    auto covers = [&](auto &&covers, const mpq_class &a, const mpq_class &b, unsigned depth) -> bool {
        if (evaluations >= 64 || !session.running()) return false;
        if (panel(a, b)) return true;
        if (!depth) return false;
        const mpq_class mid = (a + b) / 2;
        return covers(covers, a, mid, depth - 1) && covers(covers, mid, b, depth - 1);
    };
    const bool exactBounds = exactLower && exactUpper;
    const bool continuous = exactBounds ? covers(covers, *lo, *hi, 7)
        : evaluate(interval.value, residual.value);

    auto sign = [&](const mpq_class &point, arb_t value) -> std::optional<int> {
        Ball at;
        bracketPoint(at.value, point);
        if (!evaluate(at.value, value, &point, &point)) {
            arb_indeterminate(value);
            return {};
        }
        if (arb_is_positive(value)) return 1;
        if (arb_is_negative(value)) return -1;
        if (arb_is_zero(value)) return 0;
        unsigned remaining = 128;
        const auto left = bracketRational(lhs, variable, &point, remaining);
        const auto right = bracketRational(rhs, variable, &point, remaining);
        if (left && right) return (*left > *right) - (*left < *right);
        return {};
    };
    auto finishExact = [&](MathStructure point) {
        result.root = std::move(point);
        result.scope.errorBound = "0";
        result.certified = true;
    };
    Ball lowValue, highValue;
    const auto lowSign = sign(*lo, lowValue.value), highSign = sign(*hi, highValue.value);
    if (continuous) {
        if (exactLower && lowSign == 0) { finishExact(MathStructure(rationalNumber(*lo))); return result; }
        if (exactUpper && highSign == 0) { finishExact(MathStructure(rationalNumber(*hi))); return result; }
        auto authoredSign = [&](size_t i, bool exact, const std::optional<int> &sampled, arb_srcptr point) {
            if (exact && sampled) return true;
            Ball at;
            if (!evaluate(point, at.value)) return false;
            if (!arb_contains_zero(at.value)) return true;
            unsigned nodes = 24;
            if (!simpleBracketIdentity(call[0], nodes) || !simpleBracketIdentity(call[i], nodes)) return false;
            EvaluationOptions exactOptions;
            exactOptions.approximation = APPROXIMATION_EXACT;
            exactOptions.allow_complex = false;
            exactOptions.parse_options.angle_unit = degrees ? ANGLE_UNIT_DEGREES : ANGLE_UNIT_RADIANS;
            auto equation = call[0], bound = call[i];
            applyAngleDefaults(c, equation, degrees);
            applyAngleDefaults(c, bound, degrees);
            if (verifyRoot(c, equation, variable, bound, exactOptions))
                finishExact(evaluated(bound, exactOptions));
            return false;
        };
        const bool authoredLowerSign = authoredSign(2, exactLower, lowSign, lowerBound.value);
        if (result.root) return result;
        const bool authoredUpperSign = authoredSign(3, exactUpper, highSign, upperBound.value);
        if (result.root) return result;
        if ((!authoredLowerSign || !authoredUpperSign) && (!lowSign || !highSign || *lowSign == *highSign)) {
            result.failure = uncertified;
            return result;
        }
    }
    if (!lowSign || !highSign || *lowSign == 0 || *highSign == 0 || *lowSign == *highSign) {
        result.failure = continuous && lowSign && highSign && *lowSign == *highSign
            ? RuntimeFailure{"No root found in " + result.scope.interval(), QALC_STATUS_SEARCH_MISS, "searched"}
            : uncertified;
        return result;
    }

    // Measure residual reduction against the smaller endpoint residual.
    // Scaling the original equation by a small constant cannot hide a jump.
    arb_abs(lowValue.value, lowValue.value);
    arb_abs(highValue.value, highValue.value);
    Ball tolerance, factor;
    arb_min(tolerance.value, lowValue.value, highValue.value, precision);
    arb_set_str(factor.value, "1e-12", precision);
    arb_mul(tolerance.value, tolerance.value, factor.value, precision);
    mpq_class left = *lo, right = *hi;
    for (unsigned i = 0; i < 192 && session.running(); ++i) {
        mpq_class mid = (left + right) / 2;
        auto midSign = sign(mid, residual.value);
        if (continuous && midSign == 0) { finishExact(MathStructure(rationalNumber(mid))); return result; }
        const mpq_class width = right - left;
        arb_abs(residual.value, residual.value);
        if ((midSign == 0 || (width * 100000000000000L <= abs(mid) && arb_is_finite(residual.value) &&
                              arb_lt(residual.value, tolerance.value))) &&
            (continuous || (midSign == 0 ? panel(mid, mid) : panel(left, right)))) {
            // Keep the exact midpoint coordinates and mark their meaning as an
            // estimate. Copying a qalc float at a lower precision can widen it.
            Number root = rationalNumber(mid);
            root.setApproximate();
            result.root = MathStructure(root);
            result.certified = continuous;
            if (continuous) {
                // Round the retained absolute error bound up to a power of ten.
                long power = static_cast<long>(mpz_sizeinbase(mpq_numref(width.get_mpq_t()), 10)) -
                    static_cast<long>(mpz_sizeinbase(mpq_denref(width.get_mpq_t()), 10)) + 1;
                result.scope.errorBound = "1e" + std::to_string(power);
            }
            return result;
        }
        if (!midSign) {
            mid = (left + mid) / 2;
            midSign = sign(mid, residual.value);
        }
        if (!midSign) break;
        if (midSign == 0) {
            if (continuous) { finishExact(MathStructure(rationalNumber(mid))); return result; }
            break;
        }
        if (*midSign == *lowSign) left = mid;
        else right = mid;
    }
    result.failure = uncertified;
    return result;
}

static std::string bracketView(Calculator *c, const QalcValue &value, int form, int maxDecimals,
                               std::string &json, bool &rounded) {
    MathStructure root(value.exact[0]);
    PrintOptions options;
    options.use_unicode_signs = true;
    options.is_approximate = &rounded;
    options.number_fraction_format = FRACTION_FRACTIONAL;
    options.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;
    if (root.isApproximate() || form == 1 || form == 5) {
        c->setPrecision(10);
        options.number_fraction_format = FRACTION_DECIMAL;
        if (root.isApproximate()) options.show_ending_zeroes = true;
        if (!root.isApproximate() && form == 1) options.max_decimals = maxDecimals;
        if (form == 5) options.min_exp = EXP_PURE;
        if (!root.isNumber()) {
            EvaluationOptions numeric;
            numeric.approximation = APPROXIMATION_APPROXIMATE;
            root.eval(numeric);
        }
    }
    root.format(options);
    auto shown = root.print(options);
    rounded |= root.isApproximate();
    json = "[\"solutions\",";
    quote(json, value.solutionVariable);
    json += rounded ? ",true," : ",false,";
    write(json, root, options);
    json += ']';
    return value.solutionVariable + (rounded ? " ≈ " : " = ") + shown;
}

static std::string writeRealRoot(std::string &json, const polynomial::RealRoot &root,
                                 const std::string &name, const PrintOptions &options) {
    const auto &p = root.coefficients;
    MathStructure value;
    if (p.size() == 2) {
        mpq_class q(-p[0], p[1]);
        q.canonicalize();
        value.set(rationalNumber(q));
    } else if (p.size() == 3) {
        mpq_class center(-p[1], 2 * p[2]), radicand(p[1] * p[1] - 4 * p[0] * p[2], 4 * p[2] * p[2]);
        center.canonicalize();
        radicand.canonicalize();
        MathStructure magnitude(rationalNumber(radicand));
        magnitude.raise(MathStructure(Number(1, 2)));
        if (root.index == 1) magnitude.negate();
        value = std::move(magnitude);
        if (center != 0) {
            value = MathStructure(rationalNumber(center));
            value.add(magnitude);
        }
    } else {
        std::vector<mpq_class> coefficients(p.begin(), p.end());
        value = polynomialExpression(name, coefficients);
        value.format(options);
        json += "[\"f\",\"RootOf\",";
        write(json, value, options);
        json += ",[\"n\",\"" + std::to_string(root.index) + "\"]]";
        return "RootOf(" + value.print(options) + ", " + std::to_string(root.index) + ")";
    }
    value.format(options);
    write(json, value, options);
    return value.print(options);
}

static std::string writeRealSet(std::string &json, const RealSetValue &value, bool inequality, PrintOptions options) {
    options.min_exp = EXP_NONE;
    options.short_multiplication = true;
    options.number_fraction_format = FRACTION_FRACTIONAL;
    json = "[\"real-set\",";
    quote(json, value.variable);
    json += value.domain ? ",true" : ",false";
    json += inequality ? ",true" : ",false";
    std::string text;
    const auto &name = value.variable;
    auto endpoint = [&](int i, bool lower) -> std::string {
        if (i >= 0) return writeRealRoot(json, value.set.roots[i], name, options);
        json += lower ? "[\"-\",[\"v\",\"∞\"]]" : "[\"v\",\"∞\"]";
        return lower ? "−∞" : "∞";
    };
    if (value.domain) {
        text = inequality ? name + " ∈ ℝ" : "ℝ";
        if (inequality && !value.allReals()) text += ", ";
        for (size_t i = 0; i < value.set.roots.size(); ++i) {
            json += ',';
            auto hole = endpoint(int(i), false);
            if (inequality) text += (i ? " and " : "") + name + " ≠ " + hole;
            else text += (i ? ", " : " ∖ {") + hole;
            if (text.size() > 20000) return {};
        }
        if (!inequality && !value.allReals()) text += '}';
    } else {
        if (value.allReals()) text = inequality ? name + " ∈ ℝ" : "ℝ";
        for (const auto &[lower, upper, closedLower, closedUpper] : value.set.intervals) {
            json += ",[\"bounds\",";
            json += closedLower ? "true," : "false,";
            json += closedUpper ? "true," : "false,";
            auto lo = endpoint(lower, true);
            json += ',';
            auto hi = endpoint(upper, false);
            json += ']';
            if (value.allReals()) break;
            if (!text.empty()) text += inequality ? " or " : " ∪ ";
            if (lower >= 0 && lower == upper) text += inequality ? name + " = " + lo : "{" + lo + "}";
            else if (!inequality) text += (closedLower ? "[" : "(") + lo + ", " + hi + (closedUpper ? "]" : ")");
            else if (lower == -1) text += name + (closedUpper ? " ≤ " : " < ") + hi;
            else if (upper == -1) text += name + (closedLower ? " ≥ " : " > ") + lo;
            else text += lo + (closedLower ? " ≤ " : " < ") + name + (closedUpper ? " ≤ " : " < ") + hi;
            if (text.size() > 20000) return {};
        }
    }
    json += ']';
    return text;
}

static std::optional<polynomial::Relation> inequalityRelation(const MathStructure &comparison) {
    using Relation = polynomial::Relation;
    if (!comparison.isComparison() || comparison.size() != 2) return {};
    switch (comparison.comparisonType()) {
        case COMPARISON_LESS: return Relation::less;
        case COMPARISON_EQUALS_LESS: return Relation::lessEqual;
        case COMPARISON_GREATER: return Relation::greater;
        case COMPARISON_EQUALS_GREATER: return Relation::greaterEqual;
        case COMPARISON_NOT_EQUALS: return Relation::notEqual;
        default: return {};
    }
}

static char *evaluate(Calculator *c, CalculatorSession &session, const char *expression, int form, int max_decimals, int *flags, int *decimal_digits,
                      char **tree, char **message, char **note, QalcValue **value, bool approximate_binding,
                      const QalcValue *previous, EvaluationEvidence *evidence) {
    auto &request = session.owner();
    auto fail = [&](const std::string &reason, QalcStatusCode status = QALC_STATUS_ERROR,
                    const char *coverage = nullptr) -> char * {
        request.status = status;
        if (evidence) {
            evidence->status = status;
            evidence->coverage = coverage;
        }
        *flags = 4;
        if (message) *message = strdup(reason.c_str());
        return nullptr;
    };
    if (!definitionsLoaded) return fail("Sangi's math data is missing. Reinstall Sangi.");
    auto showMeasurement = [&](const QalcValue &retained) -> char * {
        std::string json;
        PrintOptions options;
        const auto answer = measuredDisplay(c, *retained.measurement, *evidence, options, json);
        if (c->aborted()) return nullptr;
        if (answer.empty()) return fail("Can't display this measured constant", QALC_STATUS_UNSUPPORTED);
        request.conditions = retained.conditions;
        if (note) *note = strdup(("± " + evidence->measurementUncertainty).c_str());
        if (tree) *tree = strdup(json.c_str());
        *flags = 1 | (hasUnit(retained.exact) ? 16 : 32);
        return strdup(answer.c_str());
    };
    if (request.formatted && request.formatted->measurement && evidence) {
        if (evidence->angleView != QALC_FORM_EXACT || evidence->numberForm != QALC_FORM_EXACT ||
            evidence->precision.kind != QALC_PARAMETER_NONE || ((form & 15) != 0 && (form & 15) != 1))
            return fail("Measured constants use the uncertainty to set the displayed precision", QALC_STATUS_UNSUPPORTED);
        return showMeasurement(*request.formatted);
    }
    if (request.formatted && evidence && evidence->numberForm == QALC_FORM_BINARY_WIDTH) {
        const auto &retained = *request.formatted;
        const auto &exact = retained.exact;
        const auto setting = evidence->precision;
        const bool signedWord = setting.kind == QALC_PARAMETER_SIGNED_WIDTH;
        if ((!signedWord && setting.kind != QALC_PARAMETER_UNSIGNED_WIDTH) ||
            setting.value < 1 || setting.value > static_cast<int>(machineWidthLimit))
            return fail("Choose a binary width from 1 to 64 bits");
        if (!exactInteger(exact) || exact.isApproximate() || retained.boolean || !retained.solutionVariable.empty())
            return fail("Fixed-width binary needs an exact whole number");
        const auto operand = integer(exact.number());
        const auto width = static_cast<unsigned>(setting.value);
        const bool negative = mpz_sgn(operand) < 0;
        if (negative && !signedWord) return fail("Use signed binary for a negative number");
        const mpz_class limit = mpz_class(1) << (signedWord ? width - 1 : width);
        if (mpz_cmp(operand, limit.get_mpz_t()) >= 0 ||
            (negative && mpz_cmpabs(operand, limit.get_mpz_t()) > 0)) {
            return fail("Number does not fit in " + std::to_string(width) + "-bit " +
                        (signedWord ? "signed" : "unsigned") + " binary");
        }
        mpz_class word;
        mpz_fdiv_r_2exp(word.get_mpz_t(), operand, width);
        auto bits = word.get_str(2);
        bits.insert(0, width - bits.size(), '0');
        const auto shown = markedBase(bits, 2);
        if (tree) {
            std::string json = "[\"x\",";
            quote(json, shown);
            json += ']';
            *tree = strdup(json.c_str());
        }
        request.conditions = retained.conditions;
        for (auto &condition : request.conditions) condition.vanished = true;
        *flags = 2 | 32;
        return strdup(shown.c_str());
    }
    c->clearMessages();
    const bool complex_roots = form & 512;
    const bool plotting = form & 1024;
    const bool factor_field = form & 2048;
    std::string result_note, solve_variable, thermalWarning;
    bool compactRate = false, convertedAngle = false;
    int polynomialZeros = -1;
    MathStructure authoredEquation, authoredVariable;
    std::vector<std::string> solveAlternatives;
    std::string periodParameter;
    double integral_error = request.formatted ? request.formatted->integralError : -1;
    bool exactErf = request.formatted && request.formatted->exactErf;
    std::string input = c->unlocalizeExpression(expression);
    bool factor = form & 16, expand = form & 32, preview = form & 64, canonical = form & 128, typed_factors = form & 256;
    const bool formatOnly = evidence && request.formatted;
    auto matrixForm = formatOnly ? request.formatted->matrixForm : MatrixForm::none;
    size_t basisDimension = formatOnly ? request.formatted->basisDimension : 0;
    bool spectrumEstimate = formatOnly && request.formatted->spectrumEstimate;
    bool certifiedSpectrum = formatOnly && request.formatted->certifiedSpectrum;
    auto spectrumEnclosures = formatOnly ? request.formatted->spectrumEnclosures : nullptr;
    auto distribution = formatOnly ? request.formatted->distribution : DistributionResult::none;
    const auto preferred = evidence ? evidence->preferred : PolynomialForm::automatic;
    EvaluationOptions eo;
    if (form & 4096) eo.parse_options.angle_unit = ANGLE_UNIT_DEGREES;
    const bool validate_xor = form & 8192;
    const bool check_xor = form & 16384;
    const bool compare = form & 32768;
    const bool simplify = form & 65536;
    const bool rationalize = form & 131072;
    const bool nonreal_field = form & 262144;
    form &= 15;

    eo.approximation = approximate_binding ? APPROXIMATION_TRY_EXACT : APPROXIMATION_EXACT;
    PrintOptions po;
    po.use_unicode_signs = true;
    po.number_fraction_format = FRACTION_FRACTIONAL;
    po.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;

    // "… to oct", "… to roman", "… to base 36", "… to mixed": libqalculate's own print targets become print options;
    // unit targets ("to cm") stay in the expression for calculate(). Sangi's forms (hex, decimal…) arrive as `form`.
    std::string to, units, from = input;
    if (c->separateToExpression(input, to, eo, true)) {
        if (evidence) evidence->conversion = true;
        from = input;
        Number base;
        bool to_factors = false;
        units = c->parseToExpression(to, eo, po, &base, nullptr, nullptr, &to_factors);
        if (po.base == BASE_CUSTOM) c->setCustomOutputBase(base);
        if (!units.empty()) {
            input += " to " + units;
            if (const auto *pound = c->getActiveUnit("lb"); pound && c->getActiveUnit(units) == pound)
                eo.mixed_units_conversion = MIXED_UNITS_CONVERSION_NONE;
        }
        if (!request.measuredID.empty()) eo.mixed_units_conversion = MIXED_UNITS_CONVERSION_NONE;
        factor = factor || to_factors;
    }
    if (from == "SangiSpeedOfLight" && units.empty() && !formatOnly) {
        units = "m/s";
        input = from + " to " + units;
    }
    if (evidence && evidence->numberForm == QALC_FORM_MIXED_UNITS && !formatOnly)
        eo.mixed_units_conversion = MIXED_UNITS_CONVERSION_NONE;
    if (evidence && !formatOnly && !compare && units.empty() && request.measuredID.empty()) {
        for (const auto &[name, bound] : request.bindings) {
            if (name != from || !bound->measurement) continue;
            char *answer = showMeasurement(*bound);
            if (answer && value) *value = new QalcValue(*bound);
            return answer;
        }
    }
    compactRate = units == "m/s" && from.find("SangiSpeedOfLight") != std::string::npos;
    if (canonical && po.base >= 2 && po.base <= 36) po.base = BASE_DECIMAL;
    if (evidence && evidence->outputBase != BASE_DECIMAL) po.base = evidence->outputBase;

    // Exact first: 2√2 + 1/3, 10/21, π/2. If that leaves a function unevaluated (sin(1)), give the number instead.
    MathStructure parsed, target;
    target.setUndefined();
    c->beginTemporaryStopMessages();
    if (request.formatted) parsed = request.formatted->exact;
    else if (plotting) {
        parsed.clearVector();
        size_t start = 0;
        do {
            const auto end = from.find('\x1e', start);
            parsed.addChild(c->parse(from.substr(start, end - start), eo.parse_options));
            if (end == std::string::npos) break;
            start = end + 1;
        } while (start < from.size());
    } else {
        auto syntax = eo.parse_options;
        syntax.preserve_format = from.rfind("sangiAffine(", 0) == 0 || from.rfind("nsolve(", 0) == 0 ||
            from.rfind("taylor(", 0) == 0 || from.rfind("series(", 0) == 0;
        c->parse(&parsed, from, syntax);
    }
    bool antiderivative = formatOnly ? request.formatted->antiderivative : antiderivativeCall(parsed);
    if (!formatOnly && parsed.isVariable() && parsed.variable()->isKnown()) {
        for (const auto &[name, binding] : request.bindings)
            if (parsed.variable()->referenceName() == name) antiderivative = binding->antiderivative;
    }
    const bool limitCall = !formatOnly && isCall(parsed, FUNCTION_ID_LIMIT);
    if (antiderivative && formatOnly && evidence->rewriteView == QALC_FORM_EXPANDED) {
        evidence->rewriteView = QALC_FORM_EXACT;
        expand = true;
    }
    if (expand && evidence && units.empty() &&
        (guarded_rewrite::readLog(parsed) || guarded_rewrite::functionID(parsed) == FUNCTION_ID_SIN ||
         guarded_rewrite::functionID(parsed) == FUNCTION_ID_COS)) expand = false;
    auto *matrixPowerMod = c->getActiveFunction("sangiMatrixPowerMod");
    const auto prepareMatrixPowers = [&](MathStructure &expression) {
        return expression.containsFunction(c->getFunctionById(FUNCTION_ID_MOD)) &&
            prepareModularMatrixPowers(expression, matrixPowerMod);
    };
    const bool preparedMatrixPowers = !formatOnly && prepareMatrixPowers(parsed);
    auto *characteristicFunction = c->getActiveFunction("charpoly");
    const QalcValue *retainedCharacteristic = formatOnly ? request.formatted : nullptr;
    bool nestedCharacteristic = !formatOnly && parsed.containsFunction(characteristicFunction);
    if (!formatOnly) {
        for (const auto &[name, bound] : request.bindings) {
            if (!bound->characteristic) continue;
            auto *binding = c->getActiveVariable(name);
            if (!binding || !parsed.contains(MathStructure(binding))) continue;
            nestedCharacteristic = true;
            if (to.empty() && !request.approximateInput && parsed.isVariable() && parsed.variable() == binding)
                retainedCharacteristic = bound;
        }
    }
    const bool bracketCall = !formatOnly && parsed.isFunction() && parsed.function() == c->getActiveFunction("nsolve");
    if (bracketCall || (formatOnly && request.formatted->rootBracket)) {
        c->setPrecision(50);
        if (evidence) evidence->kind = "solutions";
        QalcValue found;
        if (bracketCall) {
            if (factor_field || !to.empty()) {
                c->endTemporaryStopMessages(false);
                return fail("nsolve needs a real equation without a unit conversion");
            }
            const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
            auto bracket = findBracketRoot(session, parsed, degrees);
            if (!session.running()) {
                c->endTemporaryStopMessages(false);
                return nullptr;
            }
            if (!bracket.root) {
                if (evidence && bracket.failure.coverage) evidence->rootBracket = std::move(bracket.scope);
                c->endTemporaryStopMessages(false);
                return fail(bracket.failure.message, bracket.failure.status, bracket.failure.coverage);
            }
            found.exact.clearVector();
            found.exact.addChild(*bracket.root);
            found.solutionVariable = symbolName(parsed[1]);
            found.solutionCoverage = bracket.certified ? "bracketed" : "searched";
            found.rootBracket = std::move(bracket.scope);
        }
        const auto &retained = bracketCall ? found : *request.formatted;
        std::string json;
        bool rounded = false;
        const auto answer = bracketView(c, retained, form, max_decimals, json, rounded);
        c->endTemporaryStopMessages(false);
        if (!session.running()) return nullptr;
        const bool estimate = retained.exact.isApproximate();
        if (evidence) {
            evidence->rootBracket = retained.rootBracket;
            evidence->coverage = retained.solutionCoverage;
            evidence->estimate = estimate;
        }
        *flags = 32 | (rounded ? 1 : 0) | (!retained.exact[0].isInteger() ? 128 : 0);
        if (tree) *tree = strdup(json.c_str());
        if (note) {
            const auto qualifier = std::strcmp(retained.solutionCoverage, "searched") == 0 ? "candidate on " : "on ";
            *note = strdup((qualifier + retained.rootBracket->interval()).c_str());
        }
        if (value && bracketCall) *value = new QalcValue(std::move(found));
        return strdup(answer.c_str());
    }
    const bool affineEquationCall = parsed.isFunction() && parsed.function() == c->getActiveFunction("sangiAffine");
    const bool linearSolveCall = parsed.isFunction() && parsed.function() == c->getActiveFunction("linsolve");
    const QalcValue *retainedAffine = formatOnly && request.formatted->affine ? request.formatted : nullptr;
    if (!formatOnly && to.empty() && !request.approximateInput && parsed.isVariable() && parsed.variable()->isKnown()) {
        for (const auto &[name, value] : request.bindings)
            if (value->affine && parsed.variable()->referenceName() == name) retainedAffine = value;
    }
    if (evidence && (affineEquationCall || linearSolveCall || retainedAffine)) {
        evidence->kind = "solutions";
        evidence->affineSystem = true;
    }
    std::vector<MathStructure> rangeIndices;
    const bool prunedRanges = !request.formatted &&
        (parsed.containsFunction(c->getFunctionById(FUNCTION_ID_SUM)) ||
         parsed.containsFunction(c->getFunctionById(FUNCTION_ID_PRODUCT))) && pruneEmptyRanges(parsed, eo, rangeIndices);
    // The operator parser caches the original builtin independently of its named replacement.
    auto *guardedShift = !request.formatted && (from.find("<<") != std::string::npos || from.find(">>") != std::string::npos)
        ? c->getActiveFunction("shift") : nullptr;
    const bool guardedOperator = guardedShift && useBoundedShift(parsed, guardedShift);
    const char *limit = admissionLimit(parsed, eo);
    for (const auto &[name, bound] : request.bindings) {
        if (limit) break;
        limit = admissionLimit(bound->exact, eo);
    }
    if (limit) {
        c->endTemporaryStopMessages(false);
        return fail(limit, QALC_STATUS_SIZE_LIMIT);
    }
    auto *taylorFunction = c->getActiveFunction("taylor");
    const bool taylorCall = parsed.isFunction() && parsed.function() == taylorFunction;
    const bool sumCall = isCall(parsed, FUNCTION_ID_SUM) && parsed.size() == 4 &&
        (parsed[2].isSymbolic() || (parsed[2].isVariable() && !parsed[2].variable()->isKnown())) &&
        affineName(symbolName(parsed[2])) && simpleConstant(parsed[1]);
    auto calculus = formatOnly ? request.formatted->calculusExpansion : nullptr;
    bool substitutedClosedSum = false;
    if (!formatOnly) {
        for (const auto &[name, binding] : request.bindings) {
            if (!binding->calculusExpansion) continue;
            auto *variable = c->getActiveVariable(name);
            const auto &saved = *binding->calculusExpansion;
            if (parsed.isVariable() && parsed.variable() == variable) {
                calculus = binding->calculusExpansion;
            } else if (variable && parsed.contains(MathStructure(variable))) {
                const bool substitute = saved.order < 0 && isCall(parsed, FUNCTION_ID_REPLACE) && parsed.size() == 4 &&
                    (parsed[3].isZero() || parsed[3].isOne()) && parsed[0].isVariable() &&
                    parsed[0].variable() == variable && symbolName(parsed[1]) == saved.variable;
                if (!substitute) {
                    c->endTemporaryStopMessages(false);
                    return fail("Use the series or closed sum on its own line", QALC_STATUS_UNSUPPORTED);
                }
                const auto options = exactCalculus(eo);
                if (usesConditionedBinding(request, parsed[2])) {
                    c->endTemporaryStopMessages(false);
                    return fail("Sum bounds need values without domain restrictions", QALC_STATUS_UNSUPPORTED);
                }
                if (!simpleConstant(parsed[2]) || indeterminate(parsed[2], options, true) || request.approximateInput) {
                    c->endTemporaryStopMessages(false);
                    return fail("Sum bounds must be whole numbers");
                }
                const auto upper = evaluated(parsed[2], options);
                if (!exactInteger(upper) || upper.isApproximate()) {
                    c->endTemporaryStopMessages(false);
                    return fail("Sum bounds must be whole numbers");
                }
                if (oversizedExact(upper, 64)) {
                    c->endTemporaryStopMessages(false);
                    return fail("Closed sum bounds are limited to 64 bits", QALC_STATUS_SIZE_LIMIT);
                }
                const mpq_class n(upper.number().internalRational());
                mpq_class total;
                if (n >= saved.point) {
                    for (auto coefficient = saved.coefficients.rbegin(); coefficient != saved.coefficients.rend(); ++coefficient) {
                        total *= n;
                        total += *coefficient;
                    }
                }
                parsed.set(rationalNumber(total));
                substitutedClosedSum = true;
            }
        }
    }
    if (calculus || taylorCall || sumCall) {
        std::vector<CalculatorMessage> messages;
        c->endTemporaryStopMessages(false, &messages);
        if (!to.empty() || plotting)
            return fail("Use the series or closed sum on its own line", QALC_STATUS_UNSUPPORTED);
        if (!calculus) {
            for (auto &issue : messages)
                if (issue.type() == MESSAGE_ERROR || issue.type() == MESSAGE_WARNING) return fail(issue.message());
            CalculusExpansion expansion;
            if (sumCall) {
                auto syntax = eo.parse_options;
                syntax.preserve_format = true;
                parsed = c->parse(from, syntax);
            }
            const auto failure = readCalculusExpansion(parsed, taylorCall, session, eo, expansion);
            if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
            if (!failure.message.empty()) return fail(failure.message, failure.status);
            calculus = std::make_shared<CalculusExpansion>(std::move(expansion));
        }
        const bool series = calculus->order >= 0;
        std::string json, output;
        po.short_multiplication = true;
        po.min_exp = EXP_NONE;
        if (series) {
            output = renderSeries(*calculus, po, json);
        } else {
            const auto expanded = polynomialExpression(calculus->variable, calculus->coefficients);
            const bool expandSum = preferred == PolynomialForm::expanded || expand || form == int(PolynomialForm::expanded);
            output = renderClosedSum(*calculus, expandSum ? expanded : calculus->factored, po, json);
            auto lower = rationalNumber(calculus->point).print(po);
            const auto &name = calculus->variable;
            auto condition = name + " ∈ ℤ, " + name + " ≥ " + lower;
            request.conditions = {{ {}, condition, name, calculus->point.get_str(), true, true }};
            if (note) *note = strdup(("0 for " + name + " < " + lower).c_str());
            if (evidence) evidence->sameClosedSumForms = calculus->factored.equals(expanded);
        }
        if (evidence) {
            evidence->kind = series ? "series" : "closed-sum";
            evidence->coverage = series ? "complete" : "conditional";
        }
        if (output.size() > scalarDisplayLimit || json.size() > 60 * 1024)
            return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        if (!session.running()) return nullptr;
        if (tree) *tree = strdup(json.c_str());
        if (value && !formatOnly) {
            *value = new QalcValue;
            (*value)->exact.setUndefined();
            (*value)->calculusExpansion = std::move(calculus);
        }
        *flags = 0;
        return strdup(output.c_str());
    }
    if (!request.percent_start.empty() && evaluated(c->parse(request.percent_start, eo.parse_options), eo).isZero()) {
        c->endTemporaryStopMessages(false);
        return fail("Percent change needs a nonzero starting value");
    }
    if (validate_xor && invalidXOR(parsed, eo)) {
        c->endTemporaryStopMessages(false);
        return c->aborted() ? nullptr : fail("XOR needs whole numbers");
    }
    if (from.find_first_of("&|~") != std::string::npos && invalidBitwise(parsed, eo)) {
        c->endTemporaryStopMessages(false);
        return c->aborted() ? nullptr : fail("Bitwise operators need whole numbers");
    }
    if (check_xor) {
        c->endTemporaryStopMessages(false);
        *flags = 0;
        return nullptr;
    }
    const bool domainCall = !formatOnly && parsed.isFunction() && parsed.function() == c->getActiveFunction("domain");
    const bool inequalityCall = !formatOnly && isCall(parsed, FUNCTION_ID_SOLVE) && parsed.size() &&
        (inequalityRelation(parsed[0]) || parsed[0].isLogicalAnd() || parsed[0].isLogicalOr());
    const QalcValue *retainedRealSet = formatOnly && request.formatted->realSet ? request.formatted : nullptr;
    if (!formatOnly && to.empty() && parsed.isVariable() && parsed.variable()->isKnown()) {
        for (const auto &[name, bound] : request.bindings)
            if (bound->realSet && parsed.variable()->referenceName() == name) retainedRealSet = bound;
    }
    if (domainCall || inequalityCall || retainedRealSet) {
        if (evidence) evidence->kind = "solutions";
        auto retained = retainedRealSet ? retainedRealSet->realSet : nullptr;
        if (!retained) {
            const auto unsupported = domainCall ? "Domain needs an exact rational expression in one real variable"
                : "Use a rational inequality in one real variable";
            const auto sizeLimit = "Use degree at most 16 and at most 32 domain restrictions, within the exact algebra size limit";
            auto symbols = eo.parse_options;
            symbols.units_enabled = false;
            symbols.preserve_format = true;
            const auto authored = c->parse(from, symbols);
            const auto relation = domainCall ? std::optional(polynomial::Relation::domain)
                : authored.size() ? inequalityRelation(authored[0]) : std::nullopt;
            const auto name = authored.size() == 2 ? symbolName(authored[1]) : std::string();
            if (nonreal_field || complex_roots || !to.empty() || request.approximateInput || !relation ||
                (parsed.size() && hasUnit(parsed[0])) ||
                !polynomialVariable(name) || (authored[1].isVariable() && authored[1].variable()->isKnown())) {
                c->endTemporaryStopMessages(false);
                return fail(unsupported, QALC_STATUS_UNSUPPORTED);
            }
            PolynomialSyntax syntax{c, &request, eo};
            auto lhs = syntax.read(domainCall ? authored[0] : authored[0][0]);
            auto rhs = inequalityCall ? syntax.read(authored[0][1]) : std::nullopt;
            if (lhs && rhs) *lhs = {'+', {}, {std::move(*lhs), {'-', {}, {std::move(*rhs)}}}};
            if (lhs && !request.pastedGuards.empty()) {
                Expression guarded{'r', {}, {std::move(*lhs)}};
                symbols.variables_enabled = false;
                for (const auto &condition : request.pastedGuards) {
                    auto guard = syntax.read(c->parse(condition.expression, symbols));
                    if (!guard) {
                        lhs.reset();
                        break;
                    }
                    guarded.children.push_back(std::move(*guard));
                }
                if (lhs) *lhs = std::move(guarded);
            }
            std::vector<CalculatorMessage> messages;
            c->endTemporaryStopMessages(false, &messages);
            if (syntax.tooLarge) return fail(sizeLimit, QALC_STATUS_SIZE_LIMIT);
            if (!lhs || (inequalityCall && !rhs) || !hasIntegerPowers(*lhs) ||
                (!syntax.variables.empty() && syntax.variables != std::set<std::string>{name}))
                return fail(unsupported, QALC_STATUS_UNSUPPORTED);
            for (const auto &issue : messages)
                if (issue.type() == MESSAGE_ERROR || issue.type() == MESSAGE_WARNING)
                    return fail(issue.message());
            const std::vector<std::string> variables{name};
            constexpr auto degree = polynomial::realSetDegreeLimit;
            if (!PolynomialAdmission(variables, 2 * degree, degree).accepts(*lhs))
                return fail(sizeLimit, QALC_STATUS_SIZE_LIMIT);
            auto work = previous ? previous->realSetWork : nullptr;
            if (!work || !(work->expression == *lhs) || work->variable != name || work->relation != *relation) {
                auto job = FlintJob<polynomial::RealSet>::start(
                    [operand = *lhs, variables, op = *relation] { return polynomial::realSet(operand, variables, op); },
                    &session);
                if (!job) return session.running() ? fail("Busy with an earlier calculation", QALC_STATUS_BUSY) : nullptr;
                work = std::make_shared<RealSetWork>(RealSetWork{std::move(*lhs), name, *relation, std::move(job)});
            }
            auto set = work->job->wait(session, request.deadline);
            if (!set) {
                if (value) {
                    auto checkpoint = std::make_unique<QalcValue>();
                    checkpoint->realSetWork = std::move(work);
                    *value = checkpoint.release();
                }
                *flags = 8 | 256;
                return nullptr;
            }
            switch (set->status) {
                case polynomial::RealSet::Status::tooLarge: return fail(sizeLimit, QALC_STATUS_SIZE_LIMIT);
                case polynomial::RealSet::Status::unproved:
                    return fail("Couldn't certify the order of the real endpoints", QALC_STATUS_UNSUPPORTED);
                case polynomial::RealSet::Status::nowhereDefined:
                    return domainCall ? fail("Empty real domain", QALC_STATUS_OK, "proved-empty")
                                      : fail("Undefined", QALC_STATUS_UNDEFINED);
                case polynomial::RealSet::Status::ok: break;
            }
            request.conditions = std::move(set->conditions);
            if (inequalityCall && set->intervals.empty())
                return fail("No real solutions", QALC_STATUS_OK, "proved-empty");
            retained = std::make_shared<RealSetValue>(RealSetValue{name, domainCall, std::move(*set)});
        } else {
            c->endTemporaryStopMessages(false);
            request.conditions = retainedRealSet->conditions;
            for (auto &condition : request.conditions) condition.vanished = false;
        }
        std::string json;
        const auto answer = writeRealSet(json, *retained, evidence && evidence->inequalityView, po);
        if (!session.running()) return nullptr;
        if (answer.empty() || answer.size() > 20000) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        if (evidence) evidence->coverage = retained->allReals() ? "proved-all" : "complete";
        if (tree) *tree = strdup(json.c_str());
        *flags = 32;
        if (value && !formatOnly) {
            auto found = std::make_unique<QalcValue>();
            found->exact.setUndefined();
            found->conditions = request.conditions;
            found->realSet = std::move(retained);
            *value = found.release();
        }
        return strdup(answer.c_str());
    }
    if (affineEquationCall || linearSolveCall || retainedAffine) {
        std::shared_ptr<const AffineSystem> retained;
        if (retainedAffine) {
            retained = retainedAffine->affine;
            c->endTemporaryStopMessages(false);
            request.conditions = retainedAffine->conditions;
        } else {
            if (!to.empty() || request.approximateInput) {
                c->endTemporaryStopMessages(false);
                return fail("Linear solve needs exact rational coefficients and no unit conversion", QALC_STATUS_UNSUPPORTED);
            }
            RetainedDomain domain(c, request, eo);
            domain.read(parsed, request.conditions);
            AffineSystem system;
            system.complex = complex_roots;
            linear::Matrix a;
            std::vector<mpq_class> b;
            RuntimeFailure failure;
            if (domain.violated) failure = {"Undefined", QALC_STATUS_UNDEFINED};
            else if (domain.tooLarge) failure = {"Too many conditions", QALC_STATUS_SIZE_LIMIT};
            else if (domain.invalidPaste) failure = {"Invalid condition"};
            else if (domain.unresolvedRange || !request.conditions.empty())
                failure = {"Linear solve needs exact coefficients without domain restrictions", QALC_STATUS_UNSUPPORTED};
            std::vector<CalculatorMessage> messages;
            c->endTemporaryStopMessages(false, &messages);
            if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
            if (!failure.message.empty()) return fail(failure.message, failure.status);
            for (auto &issue : messages)
                if (issue.type() == MESSAGE_ERROR || issue.type() == MESSAGE_WARNING) return fail(issue.message());
            failure = readAffineInputs(parsed, affineEquationCall, session, eo, system, a, b);
            if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
            if (!failure.message.empty()) return fail(failure.message, failure.status);
            for (auto *issue = c->message(); issue; issue = c->nextMessage())
                if (issue->type() == MESSAGE_ERROR || issue->type() == MESSAGE_WARNING) return fail(issue->message());
            if (linear::liftedBits(a, &b) > 32'800)
                return fail("Matrix coefficients grow beyond the calculation limit", QALC_STATUS_SIZE_LIMIT);

            const auto small = [](const mpq_class &q) { return rationalFits(q, 16); };
            const bool inlineWork = !request.hold && a.rows * (a.columns + 1) <= 16 &&
                std::all_of(a.entries.begin(), a.entries.end(), small) && std::all_of(b.begin(), b.end(), small);
            auto compute = [a = std::move(a), b = std::move(b)] { return linear::solveAffine(a, b); };
            if (inlineWork) system.solution = compute();
            else {
                const auto job = FlintJob<linear::AffineSolution>::start(std::move(compute), &session);
                if (!job) return session.running() ? fail("Busy with an earlier calculation", QALC_STATUS_BUSY) : nullptr;
                auto solution = job->wait(session, request.deadline);
                if (!solution) return nullptr;
                system.solution = std::move(*solution);
            }
            if (!session.running()) return nullptr;
            switch (system.solution.status) {
                case linear::AffineSolution::Status::ok: break;
                case linear::AffineSolution::Status::inconsistent:
                    return fail("No solutions (inconsistent system)", QALC_STATUS_OK, "proved-empty");
                case linear::AffineSolution::Status::tooLarge:
                    return fail("System exceeds the exact matrix calculation or display limit", QALC_STATUS_SIZE_LIMIT);
                case linear::AffineSolution::Status::invalidEchelon:
                    return fail("Couldn't verify the reduced system", QALC_STATUS_UNSUPPORTED);
            }
            retained = std::make_shared<AffineSystem>(std::move(system));
        }
        std::string json, annotation;
        auto answer = renderAffine(*retained, evidence && evidence->augmentedRREF, json, annotation);
        if (answer.size() > 20'000) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        // Both forms are promised on the result. Check the family size even when
        // another caller requests the augmented view first.
        if (!formatOnly && evidence && evidence->augmentedRREF) {
            std::string unusedTree, unusedNote;
            if (renderAffine(*retained, false, unusedTree, unusedNote).size() > 20'000)
                return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        }
        if (!session.running()) return nullptr;
        if (tree) *tree = strdup(json.c_str());
        if (note && !annotation.empty()) *note = strdup(annotation.c_str());
        *flags = 0;
        if (evidence) evidence->coverage = "complete";
        if (value && !formatOnly) {
            *value = new QalcValue{affineValue(*retained)};
            (*value)->affine = std::move(retained);
            (*value)->conditions = request.conditions;
        }
        return strdup(answer.c_str());
    }
    if (validate_xor && units.find(" xor ") != std::string::npos && invalidXOR(c->parse(units, eo.parse_options), eo)) {
        c->endTemporaryStopMessages(false);
        return c->aborted() ? nullptr : fail("XOR needs whole numbers");
    }
    if (plotting) {
        bool out_of_range = false, dropped = false;
        const auto graph = plot(c, parsed, eo, out_of_range, dropped);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (graph.empty()) return fail(out_of_range ? "Values too large to plot" : "Couldn't plot a real-valued curve");
        if (dropped && note) *note = strdup(out_of_range ? "Some values are too large to plot" : "Some curves could not be plotted");
        if (tree) *tree = strdup(graph.c_str());
        *flags = 0;
        return strdup("Plot");
    }
    const auto emitSet = [&](const std::string &name, bool complex, const MathStructure &exclusions) {
        std::string json = "[\"solution-set\",";
        quote(json, name);
        json += complex ? ",true" : ",false";
        const auto guards = visibleDomain(request.conditions);
        json += guards.empty() ? ",false" : ",true";
        auto output = name + (complex ? " ∈ ℂ" : " ∈ ℝ");
        for (size_t i = 0; i < exclusions.size(); ++i) {
            output += i == 0 ? " ∖ {" : ", ";
            output += exclusions[i].print(po);
            json += ',';
            write(json, exclusions[i], po);
        }
        if (exclusions.size()) output += '}';
        if (!guards.empty()) output += " where defined";
        if (tree) *tree = strdup((json + ']').c_str());
        if (evidence) {
            evidence->kind = "solutions";
            evidence->coverage = "proved-all";
        }
        *flags = 0;
        if (note && !guards.empty()) *note = strdup(guards.c_str());
        if (value && !formatOnly) {
            auto *retained = new QalcValue{exclusions, nullptr, nullptr, request.conditions, name};
            retained->solutionSet = true;
            retained->complexSet = complex;
            *value = retained;
        }
        return strdup(output.c_str());
    };
    const auto *retainedSet = request.formatted;
    if (formatOnly && retainedSet->solutionSet) {
        c->endTemporaryStopMessages(false);
        request.conditions = retainedSet->conditions;
        for (auto &condition : request.conditions)
            if (condition.symbol == retainedSet->solutionVariable && retainedSet->exact.size()) condition.vanished = false;
        return emitSet(retainedSet->solutionVariable, retainedSet->complexSet, retainedSet->exact);
    }
    auto *interpolationFunction = c->getActiveFunction("interpolate");
    const bool interpolationCall = !formatOnly && parsed.isFunction() && parsed.function() == interpolationFunction;
    std::vector<MathStructure> interpolated;
    if (!formatOnly && parsed.containsFunction(interpolationFunction)) {
        auto resolve = [&](MathStructure &call) {
            if (!interpolatePoints(call, session, eo)) return false;
            interpolated.push_back(call);
            return true;
        };
        resolveInterpolationCalls(parsed, interpolationFunction, resolve);
        if (!session.running() || !runtimeFailure.message.empty()) {
            c->endTemporaryStopMessages(false);
            return nullptr;
        }
    }
    const bool resolvedInterpolation = !interpolated.empty();
    auto reuseInterpolation = [&](MathStructure &expression) {
        if (!resolvedInterpolation) return;
        auto next = interpolated.begin();
        auto replace = [&](MathStructure &call) {
            if (next == interpolated.end()) return false;
            call = *next++;
            return true;
        };
        // The symbol-only parse changes how units are read around the calls.
        // Reuse the original exact values, in call order, inside that tree.
        resolveInterpolationCalls(expression, interpolationFunction, replace);
    };
    const bool solveEquality = isCall(parsed, FUNCTION_ID_SOLVE) && parsed.size() >= 2 &&
        parsed[0].isComparison() && parsed[0].comparisonType() == COMPARISON_EQUALS;
    const bool retainedAlgebra = request.formatted && request.formatted->algebra;
    if (!antiderivative && (!request.formatted || retainedAlgebra) && to.empty() && (!factor_field || solveEquality || polynomialCommand(parsed) == PolynomialForm::zeros) &&
        (form == 0 || (form >= int(PolynomialForm::combined) && form <= int(PolynomialForm::division)))) {
        const auto command = polynomialCommand(parsed);
        const bool zerosCommand = command == PolynomialForm::zeros;
        const bool viewCommand = command == PolynomialForm::collected || command == PolynomialForm::coefficients;
        const bool nestedCollect = command == PolynomialForm::automatic &&
            parsed.containsFunction(c->getActiveFunction("collect"));
        const bool prefersView = preferred >= PolynomialForm::vertex;
        const bool gcd = command == PolynomialForm::gcd || command == PolynomialForm::lcm;
        const bool explicitCommand = command != PolynomialForm::automatic && !gcd;
        const bool requested = form >= int(PolynomialForm::combined);
        const bool boundAlgebra = std::any_of(request.bindings.begin(), request.bindings.end(), [](const auto &binding) {
            return binding.second->algebra || !binding.second->conditions.empty() || binding.second->exact.containsUnknowns();
        });
        const bool algebraicRatio = hasUnit(parsed) && hasAlgebraicDivisor(parsed);
        const bool trySymbolForm = (preferred != PolynomialForm::automatic || algebraicRatio || boundAlgebra) &&
            !requested && !explicitCommand && hasUnit(parsed) && !containsUnitQuantity(parsed);
        if (requested || explicitCommand || interpolationCall || parsed.containsUnknowns() || boundAlgebra ||
            trySymbolForm || retainedAlgebra || prefersView || nestedCollect) {
            if (viewCommand && parsed.size() && containsUnitQuantity(parsed[0])) {
                c->endTemporaryStopMessages(false);
                return fail("Use polynomials with rational coefficients");
            }
            MathStructure original;
            if (trySymbolForm) original = parsed;
            if (!retainedAlgebra && (explicitCommand || requested || trySymbolForm)) {
                auto symbols = eo.parse_options;
                symbols.units_enabled = false;
                parsed = c->parse(from, symbols);
                reuseInterpolation(parsed);
            }
            PolynomialSyntax syntax{c, &request, eo};
            std::vector<Expression> arguments;
            std::string collectVariable = evidence ? evidence->collectVariable : std::string();
            if (!retainedAlgebra && collectVariable.empty() && parsed.isVariable() && parsed.variable()->isKnown()) {
                for (const auto &[name, bound] : request.bindings)
                    if (parsed.variable()->referenceName() == name) collectVariable = bound->collectVariable;
            }
            bool valid = true;
            if (retainedAlgebra) {
                collectVariable = request.formatted->collectVariable;
                if (auto arg = syntax.retained(*request.formatted)) arguments.push_back(std::move(*arg));
                else valid = false;
            } else if (solveEquality) {
                auto lhs = syntax.read(parsed[0][0]), rhs = syntax.read(parsed[0][1]);
                const auto name = symbolName(parsed[1]);
                valid = lhs && rhs && hasIntegerPowers(*lhs) && hasIntegerPowers(*rhs) && !name.empty() &&
                    (syntax.variables.empty() || (syntax.variables.size() == 1 && syntax.variables.count(name)));
                if (valid) {
                    syntax.variables.insert(name);
                    arguments.push_back({'+', {}, {std::move(*lhs), {'*', {}, {{'n', "-1", {}}, std::move(*rhs)}}}});
                }
            } else if (viewCommand) {
                valid = parsed.size() == 1 || parsed.size() == 2;
                if (valid && parsed.size() == 2) {
                    const auto variable = symbolName(parsed[1]);
                    if (variable != inferPolynomialVariable) {
                        collectVariable = variable;
                        valid = polynomialVariable(collectVariable) &&
                            !(parsed[1].isVariable() && parsed[1].variable()->isKnown());
                    }
                    if (!valid) {
                        c->endTemporaryStopMessages(false);
                        return fail("Use a single letter as the polynomial variable");
                    }
                }
                auto arg = valid && !request.approximateInput ? syntax.read(parsed[0]) : std::nullopt;
                if (arg) arguments.push_back(std::move(*arg));
                else valid = false;
            } else if (command != PolynomialForm::automatic) {
                const size_t minimum = gcd || (command >= PolynomialForm::quotient && command <= PolynomialForm::divrem) ? 2 : 1;
                valid = parsed.size() >= minimum && (gcd || parsed.size() == minimum);
                for (size_t i = 0; valid && i < parsed.size(); ++i) {
                    if (auto arg = syntax.read(parsed[i])) arguments.push_back(std::move(*arg));
                    else valid = false;
                }
            } else if (auto arg = syntax.read(parsed)) arguments.push_back(std::move(*arg));
            else valid = false;
            const bool equationZeros = solveEquality || zerosCommand;
            if (valid && equationZeros && !request.pastedGuards.empty()) {
                auto guarded = Expression{'r', {}, {arguments.front()}};
                auto symbols = eo.parse_options;
                symbols.variables_enabled = false;
                symbols.units_enabled = false;
                const auto baseVariables = syntax.variables;
                for (const auto &condition : request.pastedGuards) {
                    auto guard = syntax.read(c->parse(condition.expression, symbols));
                    if (!guard || !hasIntegerPowers(*guard) || syntax.variables != baseVariables) continue;
                    guarded.children.push_back(std::move(*guard));
                }
                syntax.variables = baseVariables;
                if (guarded.children.size() > 1) arguments.front() = std::move(guarded);
            }
            if (valid && !retainedAlgebra && symbolic(parsed)) {
                auto strict = eo.parse_options;
                strict.limit_implicit_multiplication = true;
                if (explicitCommand || requested || trySymbolForm) strict.units_enabled = false;
                const auto checked = c->parse(from, strict);
                if (unknownPolynomialWord(viewCommand && checked.isFunction() && checked.size() ? checked[0] : checked))
                    valid = false;
            }
            if (valid && !solveEquality && !retainedAlgebra && !requested && !factor && !expand && !interpolationCall &&
                !prefersView && !nestedCollect && command == PolynomialForm::automatic &&
                linearDegree(arguments.front()) <= 1) valid = false;
            if (syntax.tooLarge && (solveEquality || ((requested || explicitCommand || parsed.containsUnknowns()) &&
                !parsed.containsType(STRUCT_FUNCTION) && !hasUnit(parsed)))) {
                c->endTemporaryStopMessages(false);
                return fail("Polynomial exceeds the exact algebra size limit", QALC_STATUS_SIZE_LIMIT);
            }
            if (!valid && (requested || explicitCommand || (gcd && parsed.containsUnknowns()))) {
                c->endTemporaryStopMessages(false);
                return syntax.tooLarge ? fail("Polynomial exceeds the exact algebra size limit", QALC_STATUS_SIZE_LIMIT)
                                       : fail("Use polynomials with rational coefficients");
            }
            if (valid && (requested || explicitCommand || interpolationCall || !syntax.variables.empty() || retainedAlgebra ||
                preferred == PolynomialForm::horner || !collectVariable.empty() || nestedCollect)) {
                auto mode = solveEquality ? PolynomialForm::zeros : command;
                if (!solveEquality && !gcd && command < PolynomialForm::quotient) {
                    if (requested) mode = static_cast<PolynomialForm>(form);
                    else if (factor) mode = PolynomialForm::factored;
                    else if (expand || nestedCollect || interpolationCall) mode = PolynomialForm::expanded;
                }
                auto work = previous ? previous->polynomial : nullptr;
                if (!work || work->arguments != arguments || work->form != mode ||
                    work->preferred != preferred || work->variable != collectVariable) {
                    std::vector<std::string> variables(syntax.variables.begin(), syntax.variables.end());
                    if (!PolynomialAdmission(variables).accepts(arguments)) {
                        c->endTemporaryStopMessages(false);
                        return fail("Polynomial exceeds the exact algebra size limit", QALC_STATUS_SIZE_LIMIT);
                    }
                    const auto view = request.approximateInput && prefersView ? PolynomialForm::automatic : preferred;
                    auto job = FlintJob<polynomial::Result>::start([arguments, variables, mode, view, collectVariable] {
                        return polynomial::evaluate(arguments, variables, mode, view, collectVariable);
                    }, &session, true);
                    if (!job) {
                        c->endTemporaryStopMessages(false);
                        return fail("Busy with an earlier calculation", QALC_STATUS_BUSY);
                    }
                    work = std::make_shared<PolynomialWork>(PolynomialWork{
                        std::move(arguments), mode, preferred, collectVariable, std::move(job)});
                }
                const auto answer = work->job->wait(session, request.deadline, true);
                if (!answer) {
                    c->endTemporaryStopMessages(false);
                    if (value) *value = new QalcValue{parsed, nullptr, work};
                    *flags = 8 | 256;
                    return nullptr;
                }
                if (!answer->error.empty()) {
                    c->endTemporaryStopMessages(false);
                    const auto status = (answer->error == "Division by zero" || answer->error == "Undefined") ? QALC_STATUS_UNDEFINED :
                        answer->error == "Polynomial exceeds the exact algebra size limit" ? QALC_STATUS_SIZE_LIMIT : QALC_STATUS_ERROR;
                    return fail(answer->error, status);
                }
                const bool accept = !trySymbolForm || answer->form == preferred ||
                    (preferred == PolynomialForm::automatic && (boundAlgebra || (answer->forms & 1)));
                if (evidence && accept && (!answer->display.empty() || !answer->rootVariable.empty())) {
                    evidence->kind = !answer->rootVariable.empty() ? "solutions"
                        : !answer->coefficients.empty() ? "other"
                        : (answer->forms & 1) ? "rational-expression" : "polynomial";
                    if (!request.approximateInput) evidence->polynomialViews = answer->views;
                    evidence->polynomialView = answer->form;
                    evidence->collectVariable = answer->collectVariable;
                }
                auto emit = [&]() {
                    auto parseOptions = eo.parse_options;
                    parseOptions.preserve_format = true;
                    parseOptions.units_enabled = false;
                    parseOptions.variables_enabled = false;
                    po.use_unicode_signs = true;
                    po.short_multiplication = true;
                    po.min_exp = EXP_NONE;
                    const bool coefficients = !answer->coefficients.empty();
                    MathStructure display;
                    std::string output;
                    std::string json;
                    if (coefficients) {
                        display.clearVector();
                        for (const auto &item : answer->coefficients) display.addChild(c->parse(item, parseOptions));
                        output = writeCoefficients(json, display, po);
                    } else if (!answer->hornerSteps.empty()) {
                        output = writeHorner(json, *answer, c, parseOptions, po);
                    } else {
                        display = c->parse(answer->display, parseOptions);
                        output = display.print(po);
                    }
                    if (coefficients && output.size() > scalarDisplayLimit) {
                        c->endTemporaryStopMessages(false);
                        return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
                    }
                    if (message && (rationalize || (simplify && display.equals(c->parse(from, parseOptions)))))
                        *message = strdup("No supported rewrite found");
                    output.erase(std::remove(output.begin(), output.end(), '\''), output.end());
                    if (tree) {
                        if (json.empty()) write(json, display, po);
                        *tree = strdup(json.c_str());
                    }
                    request.conditions = answer->conditions;
                    if (!request.pastedGuards.empty()) {
                        RetainedDomain domain(c, request, eo);
                        domain.read(MathStructure(0), request.conditions);
                        if (domain.violated || domain.tooLarge || domain.invalidPaste) {
                            c->endTemporaryStopMessages(false);
                            if (domain.violated) return fail("Undefined", QALC_STATUS_UNDEFINED);
                            if (domain.tooLarge) return fail("Too many conditions", QALC_STATUS_SIZE_LIMIT);
                            return fail("Invalid condition");
                        }
                    }
                    if (note && !request.conditions.empty()) {
                        const auto domain = visibleDomain(request.conditions);
                        if (!domain.empty()) *note = strdup(domain.c_str());
                    }
                    if (value) {
                        auto retained = coefficients ? display : c->parse(answer->value, parseOptions);
                        for (const char *name : {"x", "y", "z"})
                            if (auto *variable = c->getActiveVariable(name); variable && !variable->isKnown())
                                retained.replace(MathStructure(name, true), MathStructure(variable));
                        if (request.approximateInput) retained.setApproximate(true, true);
                        *value = new QalcValue{std::move(retained), nullptr, nullptr, request.conditions, {}, false, !coefficients};
                        (*value)->collectVariable = answer->collectVariable;
                        (*value)->coefficientVector = coefficients;
                    }
                    const auto legacyDisplay = answer->form >= PolynomialForm::combined && answer->form <= PolynomialForm::division
                        ? int(answer->form) - 8 : 0;
                    *flags = (coefficients ? 0 : 512) | (request.approximateInput ? 1 : 0) | (answer->forms << 10) |
                        (legacyDisplay << 15) |
                        (answer->equivalentForms << 18) | (answer->deferredForms << 23);
                    c->endTemporaryStopMessages(false);
                    return strdup(output.c_str());
                };
                if (!answer->rootVariable.empty()) {
                    if (zerosCommand) {
                        auto symbols = eo.parse_options;
                        symbols.variables_enabled = false;
                        symbols.units_enabled = false;
                        authoredEquation = parsed[0];
                        authoredVariable = c->parse(answer->rootVariable, symbols);
                        if (auto *native = c->getActiveVariable(answer->rootVariable); native && !native->isKnown() &&
                            authoredEquation.contains(MathStructure(native))) authoredVariable = MathStructure(native);
                        authoredEquation.transform(STRUCT_COMPARISON, MathStructure(0));
                        authoredEquation.setComparisonType(COMPARISON_EQUALS);
                    } else {
                        authoredEquation = parsed[0];
                        authoredVariable = parsed[1];
                    }
                    request.conditions = answer->conditions;
                    if (!request.pastedGuards.empty()) {
                        RetainedDomain domain(c, request, eo);
                        domain.read(MathStructure(0), request.conditions);
                        if (domain.violated || domain.tooLarge || domain.invalidPaste) {
                            c->endTemporaryStopMessages(false);
                            return domain.violated ? fail("Undefined", QALC_STATUS_UNDEFINED) :
                                domain.tooLarge ? fail("Too many conditions", QALC_STATUS_SIZE_LIMIT) : fail("Invalid condition");
                        }
                    }
                    if (answer->value == "0") {
                        MathStructure exclusions;
                        exclusions.clearVector();
                        auto symbols = eo.parse_options;
                        symbols.variables_enabled = false;
                        symbols.units_enabled = false;
                        for (auto &condition : request.conditions) {
                            if (condition.symbol != answer->rootVariable) continue;
                            exclusions.addChild(evaluated(c->parse(condition.excluded, symbols), eo));
                            condition.vanished = false;
                        }
                        c->endTemporaryStopMessages(false);
                        return emitSet(answer->rootVariable, complex_roots, exclusions);
                    }
                    polynomialZeros = complex_roots ? answer->distinctZeros : answer->realZeros;
                    if (polynomialZeros == 0) {
                        if (evidence) evidence->complexRetry = !complex_roots && answer->distinctZeros > 0 && answer->distinctZeros <= 2;
                        c->endTemporaryStopMessages(false);
                        return fail(complex_roots ? "No complex solutions" : "No real solutions", QALC_STATUS_OK, "proved-empty");
                    }
                    eo.parse_options.units_enabled = false;
                    eo.parse_options.variables_enabled = false;
                    from = input = "solve((" + answer->value + ")=0," + answer->rootVariable + ")";
                    parsed = c->parse(from, eo.parse_options);
                    result_note = answer->note;
                } else if (accept && !answer->display.empty()) {
                    if (formatOnly && prefersView && answer->form != preferred) {
                        c->endTemporaryStopMessages(false);
                        return fail(preferred == PolynomialForm::vertex ? "Vertex form needs a quadratic" :
                            preferred == PolynomialForm::horner ? "Horner form needs a single-variable polynomial" :
                            "Collected needs a polynomial and a variable", QALC_STATUS_UNSUPPORTED);
                    }
                    return emit();
                }
            }
            if (trySymbolForm) parsed = original;
        }
    }
    if (!formatOnly && !antiderivative && parsed.containsFunctionId(FUNCTION_ID_INTEGRATE, true) > 0 &&
        containsAntiderivative(parsed)) {
        c->endTemporaryStopMessages(false);
        return fail("Use an antiderivative as a whole-line command", QALC_STATUS_UNSUPPORTED);
    }
    const QalcValue *boundPrimitive = nullptr;
    if (!formatOnly) {
        const bool substitutes = parsed.containsFunctionId(FUNCTION_ID_REPLACE, true) > 0;
        for (const auto &[name, binding] : request.bindings) {
            if (!binding->antiderivative) continue;
            auto *variable = c->getActiveVariable(name);
            if (!variable || !parsed.contains(MathStructure(variable))) continue;
            // Distinct families and separate points can use independent
            // constants. The displayed C cannot prove a cancellation.
            auto hasRepeatedUse = [&](auto &&visit, const MathStructure &m, unsigned &uses) -> bool {
                if (m.isVariable() && m.variable() == variable && ++uses > 1) return true;
                for (size_t i = 0; i < m.size(); ++i)
                    if (visit(visit, m[i], uses)) return true;
                return false;
            };
            unsigned uses = 0;
            if ((boundPrimitive && boundPrimitive != binding) || (substitutes && hasRepeatedUse(hasRepeatedUse, parsed, uses))) {
                c->endTemporaryStopMessages(false);
                return fail("Use one antiderivative value at a time", QALC_STATUS_UNSUPPORTED);
            }
            boundPrimitive = binding;
        }
    }
    RetainedDomain domain(c, request, eo, simplify);
    if (request.formatted) request.conditions = request.formatted->conditions;
    else if (polynomialZeros < 0) domain.read(parsed, request.conditions);
    if (domain.unresolvedRange && !domain.violated && !domain.tooLarge) {
        c->endTemporaryStopMessages(false);
        return fail("Couldn't retain the conditions of this range", QALC_STATUS_UNSUPPORTED);
    }
    if (domain.violated || domain.tooLarge || domain.invalidPaste) {
        c->endTemporaryStopMessages(false);
        return domain.violated ? fail("Undefined", QALC_STATUS_UNDEFINED)
            : domain.tooLarge ? fail("Too many conditions", QALC_STATUS_SIZE_LIMIT) : fail("Invalid condition");
    }
    const QalcValue *retainedFit = formatOnly && request.formatted->lineFit ? request.formatted : nullptr;
    if (!formatOnly) {
        for (const auto &[name, bound] : request.bindings) {
            if (!bound->lineFit) continue;
            auto *variable = c->getActiveVariable(name);
            if (!variable || !parsed.contains(MathStructure(variable))) continue;
            if (parsed.isVariable() && parsed.variable() == variable) retainedFit = bound;
            else {
                c->endTemporaryStopMessages(false);
                return fail("Use a line fit on its own line", QALC_STATUS_UNSUPPORTED);
            }
        }
    }
    const bool fitCall = parsed.isFunction() && parsed.function() == c->getActiveFunction("linreg");
    if (retainedFit || fitCall) {
        c->endTemporaryStopMessages(false);
        if (!to.empty() || plotting) return fail("Use a line fit on its own line", QALC_STATUS_UNSUPPORTED);
        if (fitCall && parsed.size() != 2) return fail("linreg needs two lists of values");
        LineFit fit;
        if (retainedFit) fit = *retainedFit->lineFit;
        else {
            c->beginTemporaryStopMessages();
            auto options = eo;
            options.approximation = APPROXIMATION_EXACT;
            options.auto_post_conversion = POST_CONVERSION_NONE;
            bool constantResponse = false;
            bool calculated = lineFit(parsed, fit, constantResponse, options);
            if (!calculated && session.running() && runtimeFailure.message.empty()) {
                c->setPrecision(50);
                options.approximation = APPROXIMATION_TRY_EXACT;
                calculated = lineFit(parsed, fit, constantResponse, options);
            }
            c->endTemporaryStopMessages(false);
            if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
            if (!calculated) return fail("linreg needs two lists of finite real values");
            if (request.approximateInput) {
                fit.slope.setApproximate(true);
                fit.intercept.setApproximate(true);
            }
        }
        const bool coefficients = evidence && evidence->coefficients;
        po.base = BASE_DECIMAL;
        std::string json;
        const auto output = writeLineFit(c, fit, coefficients, po, json);
        if (!session.running()) return nullptr;
        if (output.size() > scalarDisplayLimit) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        if (evidence) evidence->kind = "line-fit";
        const auto conditionText = visibleDomain(request.conditions);
        if (note && !conditionText.empty()) *note = strdup(conditionText.c_str());
        if (tree) *tree = strdup(json.c_str());
        *flags = fit.approximate() ? 1 : 0;
        if (value && !formatOnly) {
            *value = new QalcValue;
            (*value)->exact.setUndefined();
            (*value)->lineFit = std::move(fit);
            (*value)->conditions = request.conditions;
        }
        return strdup(output.c_str());
    }
    const QalcValue *retainedCoefficients = formatOnly && request.formatted->coefficientVector ? request.formatted : nullptr;
    if (!formatOnly && to.empty() && parsed.isVariable() && parsed.variable()->isKnown()) {
        for (const auto &[name, bound] : request.bindings)
            if (bound->coefficientVector && parsed.variable()->referenceName() == name) retainedCoefficients = bound;
    }
    if (retainedCoefficients) {
        auto options = po;
        options.base = BASE_DECIMAL;
        options.min_exp = EXP_NONE;
        options.short_multiplication = true;
        options.use_unicode_signs = true;
        std::string json;
        const auto output = writeCoefficients(json, retainedCoefficients->exact, options);
        c->endTemporaryStopMessages(false);
        if (!session.running()) return nullptr;
        if (output.size() > scalarDisplayLimit) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        if (evidence) evidence->kind = "other";
        if (note) {
            const auto conditionText = visibleDomain(request.conditions);
            if (!conditionText.empty()) *note = strdup(conditionText.c_str());
        }
        if (tree) *tree = strdup(json.c_str());
        if (value && !formatOnly) {
            *value = new QalcValue(*retainedCoefficients);
            (*value)->conditions = request.conditions;
        }
        *flags = 0;
        return strdup(output.c_str());
    }
    auto emitCharacteristic = [&](const CharacteristicPolynomial &polynomial, const MathStructure &exact) -> char * {
        std::string answer, json;
        auto options = po;
        options.base = BASE_DECIMAL;
        options.min_exp = EXP_NONE;
        options.allow_non_usable = true;
        if (evidence && evidence->coefficients) {
            MathStructure coefficients;
            coefficients.clearVector();
            for (auto entry = polynomial.coefficients.rbegin(); entry != polynomial.coefficients.rend(); ++entry)
                coefficients.addChild(MathStructure(rationalNumber(*entry)));
            answer = writeCoefficients(json, coefficients, options);
        } else {
            auto display = exact;
            display.format(options);
            answer = display.print(options);
            write(json, display, options, false, true);
        }
        if (!session.running()) return nullptr;
        if (answer.size() > scalarDisplayLimit) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        domain.visibility(exact, request.conditions);
        if (!session.running()) return nullptr;
        *flags = 512;
        if (tree) *tree = strdup(json.c_str());
        return strdup(answer.c_str());
    };
    if (retainedCharacteristic && retainedCharacteristic->characteristic) {
        c->endTemporaryStopMessages(false);
        auto *answer = emitCharacteristic(*retainedCharacteristic->characteristic, retainedCharacteristic->exact);
        if (answer && value && !formatOnly) {
            *value = new QalcValue(*retainedCharacteristic);
            (*value)->conditions = request.conditions;
        }
        return answer;
    }
    struct IntegralContext {
        Calculator *calculator;
        int precision;
        bool active;
        ~IntegralContext() {
            if (active) calculator->endTemporaryEnableIntervalArithmetic();
            if (calculator->getPrecision() != precision) calculator->setPrecision(precision);
        }
    } integral_context{c, c->getPrecision(), false};
    MathStructure result, prepared(parsed);
    std::optional<MathStructure> beforeApproximation;
    RewriteProgress rewriteProgress;
    bool preserveSymbolic = false;
    bool retainRewriteSource = false;
    bool boolean = false, changed = resolvedInterpolation || preparedMatrixPowers, composite_modulus = false;
    IntegerForm integerForm = IntegerForm::none;
    std::vector<std::string> bezoutOperands;
    std::optional<NormalTail> normalTail;
    TemperatureSyntax temperatures(c, request);
    std::optional<Temperature> temperatureResult;
    const bool thermalSource = !formatOnly && (hasUnit(parsed) || !request.bindings.empty()) && temperatures.hasReading(parsed);
    if (thermalSource) {
        auto syntax = eo.parse_options;
        syntax.preserve_format = true;
        auto thermal = c->parse(preserveTemperatureSigns(from), syntax);
        temperatureResult = temperatures.read(thermal);
        if (!temperatureResult && temperatures.prepare(thermal)) {
            prepared = std::move(thermal);
            changed = true;
        }
        if (!temperatures.error.empty()) {
            c->endTemporaryStopMessages(false);
            return fail(temperatures.error);
        }
    }
    if (thermalSource && !temperatureResult && !units.empty()) {
        std::string target = units, rest;
        c->separateToExpression(target, rest, eo, false);
        if (temperatureScale(c, c->parse(target, eo.parse_options))) {
            c->endTemporaryStopMessages(false);
            return fail("Can’t determine whether this is an absolute temperature or a difference");
        }
    }
    if (formatOnly && preview && !units.empty()) temperatureResult = temperatures.read(parsed);
    std::optional<MathStructure> angleResult;
    if (!formatOnly && !temperatureResult && !units.empty() && !preview)
        angleResult = convertAngleTargets(c, parsed, prepared, request, units, eo, result_note);
    if (angleResult) {
        result = std::move(*angleResult);
        convertedAngle = true;
        c->endTemporaryStopMessages(false);
    } else if (temperatureResult) {
        std::string error;
        const bool converted = convertTemperature(c, *temperatureResult, units, eo, thermalWarning, error);
        temperatureResult->magnitude = evaluated(temperatureResult->magnitude, eo);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (!converted) return fail(error);
        if (preview && !thermalWarning.empty()) return fail("Choose a temperature difference unit");
        if (!temperatureResult->magnitude.representsReal() || hasUnit(temperatureResult->magnitude))
            return fail("Temperature needs a real magnitude");
        result = temperatureResult->quantity(c);
    } else if (formatOnly) {
        result = request.formatted->exact;
        solve_variable = request.formatted->solutionVariable;
        solveAlternatives = request.formatted->solveAlternatives;
        periodParameter = request.formatted->periodParameter;
        if (evidence && !solve_variable.empty()) {
            evidence->kind = "solutions";
            evidence->coverage = request.formatted->solutionCoverage;
            evidence->estimate = evidence->coverage && std::strcmp(evidence->coverage, "searched") == 0;
        }
        boolean = request.formatted->boolean;
        integerForm = request.formatted->integerForm;
        normalTail = request.formatted->normalTail;
        c->endTemporaryStopMessages(false);
    } else {
    // Source evaluation. Retained values enter directly at the display stage below.
    for (const char *name : {"together", "cancel", "apart", "zeros", "quotient", "remainder", "divrem",
                            "coefficients", "collect"}) {
        if (parsed.containsFunction(c->getActiveFunction(name))) {
            c->endTemporaryStopMessages(false);
            return fail(std::string("Use ") + name + " as a whole-line algebra command");
        }
    }
    integral_context.active = isCall(parsed, FUNCTION_ID_INTEGRATE) && parsed.size() >= 3 &&
        !parsed[1].isUndefined() && !parsed[2].isUndefined();
    if (integral_context.active) {
        c->setPrecision(12);
        c->beginTemporaryEnableIntervalArithmetic();
    }
    const bool nestedRewrite = (from.find("simplify") != std::string::npos && parsed.containsFunction(c->getActiveFunction("simplify"))) ||
        (from.find("rationali") != std::string::npos && (parsed.containsFunction(c->getActiveFunction("rationalize")) ||
            parsed.containsFunction(c->getActiveFunction("rationalise"))));
    if (simplify || rationalize || nestedRewrite) {
        if (const auto *error = rewriteDomainFailure(c, parsed, eo, simplify || rationalize)) {
            c->endTemporaryStopMessages(false);
            return fail(error, QALC_STATUS_UNDEFINED);
        }
    }
    const bool checkComparison = compare || (evidence && (parsed.isComparison() || isCall(parsed, FUNCTION_ID_SOLVE)));
    const bool undefined = indeterminate(parsed, eo, checkComparison)
        || (compare && hasUnit(parsed) && incompatibleUnitSum(parsed, eo));
    const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
    const bool trig = parsed.containsUnknowns() && containsForwardTrig(parsed);
    if (evidence && evidence->rewriteView != QALC_FORM_EXACT && !undefined && !compare && units.empty() && !preview &&
        guarded_rewrite::fits(c, parsed)) {
        const auto form = evidence->rewriteView;
        const bool topLog = guarded_rewrite::readLog(parsed).has_value();
        if (form == QALC_FORM_EXPANDED && topLog) evidence->rewriteOffers |= guarded_rewrite::topLog;
        auto *requirement = form == QALC_FORM_CONDENSED ? &evidence->condensedRequirement
            : form == QALC_FORM_EXPANDED_LOGS || (form == QALC_FORM_EXPANDED && topLog)
                ? &evidence->expandedLogsRequirement : nullptr;
        if (requirement || (!parsed.containsUnknowns() && (form == QALC_FORM_EXPANDED ||
                            form == QALC_FORM_EXPANDED_TRIG || form == QALC_FORM_POWER_REDUCED))) {
            const auto rewrite = guarded_rewrite::view(c, parsed, form, degrees, requirement);
            retainRewriteSource = rewrite.has_value() && !approximate_binding && !request.approximateInput &&
                guarded_rewrite::retainableSource(c, parsed, degrees);
        }
    }
    if (expand && evidence && trig) expand = false;
    const bool trigDerivative = trig && isCall(parsed, FUNCTION_ID_DIFFERENTIATE) && parsed.size() >= 2
        && containsForwardTrig(parsed[0]);
    const bool bareRadians = trigDerivative && !degrees && !hasAngleUnit(c, parsed[0]);
    const bool angleDerivative = trigDerivative && (!bareRadians ||
        (parsed.size() >= 3 && !parsed[2].isOne() && !parsed[2].isUndefined()));
    auto angleSyntax = eo.parse_options;
    angleSyntax.angle_unit = ANGLE_UNIT_NONE;
    const char *angleCalculusUnsupported = "Symbolic trig calculus in degrees isn't supported yet";
    auto unsupportedAngle = [&](const char *reason) {
        auto *answer = fail(reason, QALC_STATUS_UNSUPPORTED);
        if (!evidence) *flags = 0;  // The legacy bar presents this as a warning.
        return answer;
    };
    std::vector<DerivativeAngle> derivativeAngles;
    auto exactAngles = eo;
    exactAngles.approximation = APPROXIMATION_EXACT;
    exactAngles.calculate_functions = false;
    exactAngles.parse_options = angleSyntax;
    if (trig && hasUnsupportedAngleCalculus(c, parsed, degrees)) {
        c->endTemporaryStopMessages(false);
        const bool scaled = degrees || containsScaledSymbolicTrig(c, parsed);
        return unsupportedAngle(scaled ? angleCalculusUnsupported : "Couldn't differentiate this angle exactly");
    }
    if (angleDerivative) {
        if (degrees && std::any_of(angleFunctions.begin(), angleFunctions.end(), [&](int id) {
            return parsed[0].containsFunction(c->getFunctionById(id));
        })) {
            c->endTemporaryStopMessages(false);
            return unsupportedAngle(angleCalculusUnsupported);
        }
        if (degrees || !hasAngleUnit(c, parsed[0])) {
            prepared = c->parse(from, angleSyntax);
            prepareMatrixPowers(prepared);
            reuseInterpolation(prepared);
            for (size_t i = 1; i < prepared.size(); ++i) {
                if (applyAngleDefaults(c, prepared[i], degrees)) prepared.childUpdated(i + 1);
            }
        }
        if (!normalizeDerivativeAngles(c, prepared[0], exactAngles, degrees, derivativeAngles)) {
            c->endTemporaryStopMessages(false);
            if (c->aborted()) return nullptr;
            return unsupportedAngle(degrees ? angleCalculusUnsupported : "Couldn't differentiate this angle exactly");
        }
        prepared.childUpdated(1);
        changed = true;
        eo.approximation = APPROXIMATION_EXACT;
        eo.parse_options.angle_unit = ANGLE_UNIT_NONE;
        eo.transform_trigonometric_functions = false;
    } else if (retainRewriteSource) {
        guarded_rewrite::preserveCalls(c, prepared, degrees);
        preserveSymbolic = true;
    } else if (!undefined && !factor && !expand && parsed.containsUnknowns()) {
        if (trig && degrees && !isCall(parsed, FUNCTION_ID_SOLVE) && !isCall(parsed, FUNCTION_ID_LIMIT)) {
            prepared = c->parse(from, angleSyntax);
            prepareMatrixPowers(prepared);
            reuseInterpolation(prepared);
        }
        if (simplify || nestedRewrite)
            changed |= prepareRewrites(c, prepared, degrees, simplify, rewriteProgress);
        preserveSymbolic = units.empty() && !substitutesNumericValue(parsed) && !rewriteScopeBoundary(parsed) &&
            (rewriteProgress.preserve || ((simplify || rationalize) && needsUnverifiedRewrite(parsed)));
        changed |= prepareSymbolicCalls(c, prepared, degrees, !simplify);
    }
    if (!request.formatted && !request.bindings.empty() &&
        prepared.containsFunction(c->getFunctionById(FUNCTION_ID_REPLACE)))
        changed |= prepareRetainedSubstitutions(prepared, c, request);
    if (!undefined && (prepared.containsFunction(c->getFunctionById(FUNCTION_ID_IS_PRIME)) ||
                       prepared.containsFunction(c->getFunctionById(FUNCTION_ID_NEXT_PRIME)) ||
                       prepared.containsFunction(c->getFunctionById(FUNCTION_ID_PREV_PRIME)) ||
                       prepared.containsFunction(c->getFunctionById(FUNCTION_ID_NTH_PRIME))))
        changed |= resolvePrimeCalls(prepared, session, eo);
    if (!session.running() || !runtimeFailure.message.empty()) {
        c->endTemporaryStopMessages(false);
        return nullptr;
    }
    changed = request.formatted || (!undefined && !preserveSymbolic && normalizeCalls(c, prepared, eo)) ||
        prunedRanges || substitutedClosedSum || changed;
    if (guardedShift) changed = useBoundedShift(prepared, guardedShift) || guardedOperator || changed;
    if (eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES && !units.empty() &&
        std::any_of(angleFunctions.begin(), angleFunctions.end(), [&](int id) { return isCall(parsed, id); })) {
        const auto target = c->getActiveUnit(units);
        if (target && target->baseUnit() == c->getRadUnit()->baseUnit()) {
            prepared.multiply(MathStructure(c->getDegUnit()));
            changed = true;
        }
    }
    const bool zero_modulus = (isCall(prepared, FUNCTION_ID_MOD) || isCall(prepared, FUNCTION_ID_REM)) &&
        prepared.size() == 2 && evaluated(prepared[1], eo).isZero();
    const bool kept_modular = !undefined && units.empty() && modular(session, prepared, eo, result, result_note, composite_modulus);
    if (!session.running() || request.status == QALC_STATUS_BUSY || request.status == QALC_STATUS_SIZE_LIMIT) {
        c->endTemporaryStopMessages(false);
        if (!session.running()) return nullptr;
        return request.status == QALC_STATUS_BUSY
            ? fail("Busy with an earlier calculation", QALC_STATUS_BUSY)
            : fail("Modular calculation exceeds the size limit", QALC_STATUS_SIZE_LIMIT);
    }
    const auto fib_function = c->getActiveFunction("fibonacci");
    bool oversized_fib = false;
    if (!undefined && canonical && prepared.isFunction() && prepared.function() == fib_function && prepared.size() == 1 &&
        prepared[0].containsUnknowns()) {
        c->endTemporaryStopMessages(false);
        return fail("Fibonacci needs a whole-number index", QALC_STATUS_UNSUPPORTED);
    }
    if (!zero_modulus && !kept_modular && prepared.containsFunction(fib_function))
        changed |= exactFibonacci(prepared, fib_function, eo, oversized_fib);
    if (!undefined && units.empty() && isCall(parsed, FUNCTION_ID_IS_PRIME) && parsed.size() == 1) {
        const auto n = evaluated(prepared[0], eo);
        if (n.isInteger() && n.number().isRational()) {
            boolean = true;
            const mpz_class value(integer(n.number()));
            if (value > 0 && mpz_sizeinbase(value.get_mpz_t(), 2) > primeProofBits) {
                c->endTemporaryStopMessages(false);
                return fail("Primality proof is limited to 1,024 bits", QALC_STATUS_SIZE_LIMIT);
            }
            bool proof;
            if (mpz_sizeinbase(value.get_mpz_t(), 2) <= 64 || value < 2) {
                proof = flintPrime(value.get_mpz_t());
            } else {
                const auto job = FlintJob<bool>::start([value] { return flintPrime(value.get_mpz_t()); }, &session, true);
                if (!job) {
                    c->endTemporaryStopMessages(false);
                    return fail("Busy with an earlier calculation", QALC_STATUS_BUSY);
                }
                const auto is_prime = job->wait(session, request.deadline, true);
                if (!is_prime) {
                    c->endTemporaryStopMessages(false);
                    return nullptr;
                }
                proof = *is_prime;
            }
            result.set(proof ? 1 : 0);
            integerForm = IntegerForm::boolean;
        }
    }
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return nullptr;
    if (compare && evidence) evidence->kind = "boolean";
    if (undefined) return fail("Undefined", QALC_STATUS_UNDEFINED);
    if (zero_modulus) return fail("Can't take mod 0", QALC_STATUS_UNDEFINED);
    if (oversized_fib) return fail("Fibonacci index too large for exact evaluation", QALC_STATUS_SIZE_LIMIT);
    if (parsed.isVector() && !parsed.isMatrix() && from.find(';') != std::string::npos && from.front() == '[')
        return fail("Matrix rows have different lengths");
    if (to.empty() && hasUnit(parsed) && thermalDenominator(c, parsed)) {
        eo.auto_post_conversion = POST_CONVERSION_NONE;
        eo.sync_nonlinear_unit_relations = false;
    }
    const std::string name = parsed.isFunction() ? parsed.function()->referenceName() : "";
    auto matrixOp = prepared.isFunction() && units.empty() ? matrixOperation(prepared.function()) : std::nullopt;
    if (matrixOp && !matrixArity(*matrixOp, prepared.size())) matrixOp.reset();
    if (!undefined && from.find_first_of("([") != std::string::npos && !preserveSymbolic) {
        if (matrixOp) {
            for (size_t i = 0; i < prepared.size(); ++i) {
                if (resolveMatrixCalls(prepared[i], session, eo)) {
                    prepared.childUpdated(i + 1);
                    changed = true;
                }
            }
        } else if (!integral_context.active) {
            changed |= resolveMatrixCalls(prepared, session, eo, units.empty() ? &matrixForm : nullptr);
        }
    }
    if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
    const std::string divisor = parsed.size() != 1 ? "" : isCall(parsed, FUNCTION_ID_TOTIENT) ? "phi" :
        isCall(parsed, FUNCTION_ID_DIVISORS) ? "divisors" : name;
    const bool guardedParameterSolve = polynomialZeros < 0 && !request.conditions.empty() &&
        isCall(parsed, FUNCTION_ID_SOLVE) && parsed.size() >= 2 && [&] {
            const bool authored = authoredEquation.isComparison();
            const auto &equation = authored ? authoredEquation : parsed[0];
            const auto &variable = authored ? authoredVariable : parsed[1];
            return equation.isComparison() && equation.comparisonType() == COMPARISON_EQUALS &&
                !equation.containsType(STRUCT_FUNCTION) && !hasUnit(equation) &&
                domain.independentOf(variable, request.conditions);
        }();
    if (compare) {
        const auto decision = decideComparison(c, prepared, eo);
        if (c->aborted() || !runtimeFailure.message.empty()) return nullptr;
        if (!decision.failure.message.empty()) return fail(decision.failure.message, decision.failure.status);
        if (!decision.value || request.approximateInput)
            return fail("Can't decide: too close to call at 50 digits", QALC_STATUS_UNDECIDABLE);
        result.set(*decision.value ? 1 : 0);
        boolean = true;
        integerForm = IntegerForm::boolean;
    } else if (preserveSymbolic || guardedParameterSolve) {
        // The affine proof below owns these equations. Native solve may
        // expand their parameter denominators before the proof's work cap.
        result = prepared;
    } else if (matrixOp) {
        using Op = linear::Operation;
        if (*matrixOp == Op::modularInverse) {
            prepared[0] = evaluated(prepared[0], eo);
            prepared.childUpdated(1);
        }
        const bool scalarModular = *matrixOp == Op::modularInverse && !prepared[0].isVector();
        if (scalarModular) {
            result = c->calculate(prepared, eo);
        } else {
            if (*matrixOp == Op::characteristicPolynomial && request.approximateInput)
                return fail("Characteristic polynomial needs exact rational entries", QALC_STATUS_UNSUPPORTED);
            std::shared_ptr<const CharacteristicPolynomial> characteristic;
            const auto evaluatedMatrix = calculateMatrix(*matrixOp, result, prepared, eo, &session,
                                                          &basisDimension, &result_note, &spectrumEstimate, &characteristic,
                                                          &certifiedSpectrum, &spectrumEnclosures);
            if (!session.running() || !runtimeFailure.message.empty()) return nullptr;
            if (!evaluatedMatrix) return fail("Couldn't evaluate this matrix operation");
            if (characteristic) {
                auto *answer = emitCharacteristic(*characteristic, result);
                if (answer && value) {
                    *value = new QalcValue{result};
                    (*value)->characteristic = std::move(characteristic);
                    (*value)->conditions = request.conditions;
                }
                return answer;
            }
            if (*matrixOp == Op::conjugateTranspose || *matrixOp == Op::trace) {
                // The fallback should evaluate cells or the sum, not run the
                // callback again (which can collapse a singleton matrix).
                prepared = result;
                changed = true;
            }
            if (*matrixOp == Op::rank) matrixForm = MatrixForm::rank;
            if (*matrixOp == Op::rref) matrixForm = MatrixForm::rref;
            if (*matrixOp == Op::nullspace) matrixForm = MatrixForm::basis;
            if (*matrixOp == Op::modularInverse) matrixForm = MatrixForm::residues;
            if (*matrixOp == Op::inverse && !result.isMatrix()) result.eval(eo);
        }
    } else if (divisor == "phi" || divisor == "dsum" || divisor == "dcount" || divisor == "divisors") {
        const auto argument = evaluated(prepared[0], eo);
        const auto operation = divisor == "phi" ? DivisorOperation::totient : divisor == "dsum" ? DivisorOperation::sum :
            divisor == "dcount" ? DivisorOperation::count : DivisorOperation::list;
        if (!divisorFunction(argument, operation, result, &session)) {
            if (!session.running()) return nullptr;
            if (request.status == QALC_STATUS_BUSY)
                return fail("Busy with an earlier calculation", QALC_STATUS_BUSY);
            return fail(divisorError(argument, divisor == "dsum" ? "σ" : divisor == "dcount" ? "d" : divisor),
                        argument.isZero() ? QALC_STATUS_UNDEFINED : QALC_STATUS_ERROR);
        }
        if (operation == DivisorOperation::list) integerForm = IntegerForm::list;
    } else if ((name == "normcdf" || name == "normsf") && prepared.size() >= 1 && units.empty()) {
        auto *normal = static_cast<const NormalProbability *>(prepared.function());
        NormalTail tail{Number(0), false};
        auto numeric = eo;
        numeric.approximation = APPROXIMATION_TRY_EXACT;
        if (!normal->probability(result, prepared, numeric, &tail)) {
            if (c->aborted() || !runtimeFailure.message.empty()) return nullptr;
            return fail(name + " needs real numbers and a positive scale");
        }
        if (tail.probability.isPositive()) normalTail = std::move(tail);
    } else if (integral_context.active) {
        bool verified = false;
        if (units.empty() && !request.approximateInput && (prepared.size() < 5 || prepared[4].isZero())) {
            c->beginTemporaryStopMessages();
            verified = session.within(100ms, [&](auto) {
                const auto candidate = gaussianIntegral(c, prepared, eo);
                if (!candidate) return false;
                result = *candidate;
                return true;
            });
            c->endTemporaryStopMessages(false);
            if (!session.running()) return nullptr;
        }
        if (verified) exactErf = result.containsFunction(c->getFunctionById(FUNCTION_ID_ERF));
        else {
            auto remaining = [&] {
                return std::chrono::duration_cast<std::chrono::milliseconds>(
                    request.deadline - std::chrono::steady_clock::now()).count();
            };
            {
                std::lock_guard lock(request.mutex);
                const auto time = remaining();
                if (request.cancelled || time <= 0) return nullptr;
                c->startControl(std::min(static_cast<int>(time), 300));
            }
            result = c->calculate(prepared, eo, units);
            if (!runtimeFailure.message.empty()) {
                c->endTemporaryStopMessages(false);
                return nullptr;
            }
            {
                std::lock_guard lock(request.mutex);
                const auto time = remaining();
                if (request.cancelled || time <= 0) return nullptr;
                if (c->aborted()) {
                    result.setUndefined();
                    c->clearMessages();
                    while (c->endTemporaryStopMessages(static_cast<int *>(nullptr)) >= 0) {}
                }
                c->startControl(static_cast<int>(time));
            }
        }
    } else if (!kept_modular && !boolean) {
        if (name == "egcd" && prepared.size() == 2) {
            for (size_t i = 0; i < 2; ++i) {
                const auto operand = evaluated(prepared[i], eo);
                if (!exactInteger(operand) || oversizedExact(operand, integerOperandBits)) break;
                prepared[i] = operand;
                prepared.childUpdated(i + 1);
                bezoutOperands.push_back(mpz_class(integer(operand.number())).get_str());
            }
            changed = true;
        }
        result = changed ? c->calculate(prepared, eo, preview ? "" : units)
            : c->calculate(preview ? from : input, eo, &parsed, &target);
        if (!runtimeFailure.message.empty()) {
            if (name == "crt" && runtimeFailure.coverage && units.empty())
                runtimeFailure.status = QALC_STATUS_OK;
            else if (runtimeFailure.status != QALC_STATUS_LIMIT_DNE) runtimeFailure.coverage = nullptr;
            return nullptr;
        }
        if (units.empty() && result.isVector()) {
            if (name == "egcd" && bezoutOperands.size() == 2) integerForm = IntegerForm::bezout;
            if (name == "crt") integerForm = IntegerForm::congruence;
            if (name == "idivrem") integerForm = IntegerForm::tuple;
        }
        if (units.empty() && name == "issquare" && (result.isZero() || result.isOne())) {
            boolean = true;
            integerForm = IntegerForm::boolean;
        }
    }
    const MathStructure *typed_unit = nullptr;
    if (!boolean && to.empty() && !result.isAddition() && from.find('%') == std::string::npos && from.find(" per ") == std::string::npos &&
        hasUnit(parsed) && sharedUnit(parsed, typed_unit) && typed_unit) {
        eo.keep_prefixes = true;
        eo.auto_post_conversion = POST_CONVERSION_NONE;
        result = c->calculate(changed ? prepared : parsed, eo);
        if (!typed_unit->prefix() && typed_unit->unit()->subtype() == SUBTYPE_BASE_UNIT)
            po.prefix = c->getDecimalNullPrefix();
    }
    if (c->aborted()) return nullptr;
    if (const char *limit = admissionLimit(result, eo, false)) return fail(limit, QALC_STATUS_SIZE_LIMIT);
    if (angleDerivative && result.containsUnknowns()) {
        if (result.isApproximate() || result.containsFunction(c->getFunctionById(FUNCTION_ID_DIFFERENTIATE))) {
            return unsupportedAngle(degrees ? angleCalculusUnsupported : "Couldn't differentiate this angle exactly");
        }
        restoreDerivativeAngles(c, result, exactAngles, derivativeAngles, bareRadians);
    } else if (bareRadians && result.containsUnknowns() && !result.isApproximate()) {
        restoreDerivativeAngles(c, result, exactAngles, {}, true);
    }
    // A successful symbolic calculation can still contain meaningful calls
    // such as cos(x) or ln(pi). Re-running it numerically rounds unrelated
    // exact constants throughout the tree.
    if (result.containsUnknowns() && !result.isApproximate())
        prepareSymbolicCalls(c, result, degrees, false);
    const bool exactSymbolic = result.containsUnknowns() &&
        (containsPreservedCall(result) || (!result.isApproximate() && !hasUnit(result)));
    const bool derivativeExpression = isCall(parsed, FUNCTION_ID_DIFFERENTIATE) &&
        (parsed.size() < 4 || parsed[3].isUndefined());
    const bool closedSymbolic = !formatOnly && !result.isApproximate() && result.containsType(STRUCT_FUNCTION) &&
        (derivativeExpression || finiteRangeCall(parsed) || simplify || result.isMatrix()) &&
        (parsed.contains(MathStructure(c->getVariableById(VARIABLE_ID_E))) ||
         parsed.contains(MathStructure(c->getVariableById(VARIABLE_ID_PI)))) &&
        [&] {
            unsigned cells = 32;
            const auto proved = [&](auto &&visit, const MathStructure &node) -> bool {
                if (node.isVector()) {
                    for (size_t i = 0; i < node.size(); ++i)
                        if (!visit(visit, node[i])) return false;
                    return true;
                }
                if (cells == 0) return false;
                --cells;
                return ComparisonEnclosure(c, false).encloses(node);
            };
            return proved(proved, result);
        }();
    if (closedSymbolic && !degrees && !hasAngleUnit(c, parsed))
        restoreDerivativeAngles(c, result, exactAngles, {}, true);
    if (!preserveSymbolic && !guardedParameterSolve && !exactSymbolic && !closedSymbolic && !limitCall && !antiderivative &&
        (!angleDerivative || !result.containsUnknowns()) &&
        !integral_context.active && result.containsType(STRUCT_FUNCTION)) {
        if (evidence) beforeApproximation = result;
        c->clearMessages();
        eo.approximation = APPROXIMATION_TRY_EXACT;
        target.setUndefined();
        result = changed ? c->calculate(prepared, eo, preview ? "" : units)
            : c->calculate(preview ? from : input, eo, &parsed, &target);
        if (c->aborted()) return nullptr;
        if (!runtimeFailure.message.empty()) return nullptr;
        if (const MathStructure *call = failedInverse(result)) {
            const auto operand = (*call)[0].isMatrix() ? "Matrix" : (*call)[0].print(po);
            return fail(operand + " has no inverse mod " + (*call)[call->size() - 1].print(po));
        }
    }
    if (validate_xor) {
        c->beginTemporaryStopMessages();
        const bool invalid = result.containsType(STRUCT_BITWISE_XOR) || invalidXOR(parsed, eo);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (invalid) return fail("XOR needs whole numbers");
    }
    if (isCall(parsed, FUNCTION_ID_SOLVE) && parsed.size() >= 2 && parsed[0].isComparison()
        && parsed[0].comparisonType() == COMPARISON_EQUALS) {
        const auto &variable = parsed[1];
        solve_variable = variable.isSymbolic() ? variable.symbol() : variable.print(po);
        const bool resolvedCharacteristic = nestedCharacteristic && changed && isCall(prepared, FUNCTION_ID_SOLVE) &&
            prepared.size() >= 2 && prepared[0].isComparison() && !prepared[0].containsFunction(characteristicFunction);
        const auto &original = resolvedCharacteristic ? prepared[0] : authoredEquation.isComparison() ? authoredEquation : parsed[0];
        const auto &originalVariable = resolvedCharacteristic ? prepared[1] : authoredEquation.isComparison() ? authoredVariable : variable;
        if (evidence) evidence->kind = "solutions";
        auto exactSolve = eo;
        exactSolve.approximation = APPROXIMATION_EXACT;
        exactSolve.test_comparisons = -1;
        c->beginTemporaryStopMessages();
        auto difference = equationDifference(original, exactSolve);
        const bool parameterDomain = !original.containsType(STRUCT_FUNCTION) && !hasUnit(original) &&
            domain.clearParameterDenominators(difference, originalVariable, request.conditions, exactSolve);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        bool affineRoot = false;
        auto expanded = exactSolve;
        expanded.expand = 1;
        const auto rationalPolynomial = [&](const MathStructure &operand) {
            const auto value = evaluated(operand, expanded);
            return !value.isApproximate() && (value.isZero() ||
                (!value.containsType(STRUCT_FUNCTION) && value.isRationalPolynomial()));
        };
        if (polynomialZeros < 0 && !difference.isApproximate() &&
            difference.isRationalPolynomial() && difference.degree(originalVariable).equals(1) &&
            (parameterDomain || request.conditions.empty() && rationalPolynomial(original[0]) && rationalPolynomial(original[1]))) {
            MathStructure slope, offset;
            difference.coefficient(originalVariable, Number(1), slope);
            difference.coefficient(originalVariable, Number(0), offset);
            if (slope.representsNegative() || (slope.isMultiplication() && slope[0].isNumber() &&
                slope[0].number().isNegative())) {
                slope.negate();
                offset.negate();
                slope = evaluated(slope, exactSolve);
                offset = evaluated(offset, exactSolve);
            }
            // Coefficient extraction proves both branches without asking the
            // engine to simplify a second expression with a symbolic fraction.
            const auto coefficient = domainExpression(slope);
            const bool constrained = std::any_of(request.conditions.begin(), request.conditions.end(), [&](const auto &condition) {
                return condition.expression == coefficient;
            });
            const bool conditional = !slope.isNumber() && !slope.representsNonZero() && !constrained;
            auto root = offset;
            root.negate();
            root = evaluated(root, exactSolve);
            if (!slope.isOne() && !root.isZero()) root.transform(STRUCT_DIVISION, slope);
            result = root;
            affineRoot = true;
            if (conditional) {
                // On the nonzero branch, an exact polynomial quotient proves
                // that the offset also vanishes whenever the coefficient does.
                auto nonzeroSlope = exactSolve;
                nonzeroSlope.assume_denominators_nonzero = true;
                c->beginTemporaryStopMessages();
                auto quotient = evaluated(root, nonzeroSlope);
                c->endTemporaryStopMessages(false);
                const bool exactQuotient = !quotient.isApproximate() && quotient.isRationalPolynomial();
                if (exactQuotient) result = std::move(quotient);
                auto lhs = original[0], rhs = original[1];
                lhs.replace(originalVariable, MathStructure(0));
                rhs.replace(originalVariable, MathStructure(0));
                lhs = evaluated(lhs, exactSolve);
                rhs = evaluated(rhs, exactSolve);
                const auto field = complex_roots ? "ℂ" : "ℝ";
                auto shownSlope = slope;
                shownSlope.format(po);
                const auto leading = shownSlope.print(po);
                const auto whenZero = leading + " = 0";
                if (exactQuotient || lhs.equals(rhs)) {
                    solveAlternatives = {"all " + solve_variable + " ∈ " + field + " if " + whenZero};
                } else {
                    const auto when = whenZero + " and " + lhs.print(po);
                    solveAlternatives = {
                        "all " + solve_variable + " ∈ " + field + " if " + when + " = " + rhs.print(po),
                        "no solutions if " + when + " ≠ " + rhs.print(po)
                    };
                }
                const auto symbol = symbolName(slope);
                request.conditions.push_back({coefficient, leading + " ≠ 0", symbol, symbol.empty() ? "" : "0"});
            }
            if (evidence) evidence->coverage = conditional ? "conditional" : "complete";
        }
        for (size_t side = 0; side < 2; ++side) {
            const auto &term = parsed[0][side];
            if (!parsed[0][1 - side].equals(variable) || term.size() != 1 || !term[0].equals(variable)) continue;
            if (isCall(term, FUNCTION_ID_ABS)) return fail("Every " + solve_variable + " ≥ 0 is a solution");
            if (isCall(term, FUNCTION_ID_FLOOR)) return fail("Every integer " + solve_variable + " is a solution");
        }
        if (const auto *call = roundingCall(parsed[0], variable)) {
            if (complex_roots) return fail("Rounding equations need a real variable", QALC_STATUS_UNSUPPORTED);
            Number lower, upper;
            bool closedLower, closedUpper;
            c->beginTemporaryStopMessages();
            const char *reason = roundingInterval(parsed[0], *call, variable, eo, lower, upper, closedLower, closedUpper);
            c->endTemporaryStopMessages(false);
            if (c->aborted()) return nullptr;
            if (reason) {
                if (std::strcmp(reason, "No real solution") == 0)
                    return fail(complex_roots ? "No complex solutions" : "No real solutions", QALC_STATUS_OK, "proved-empty");
                return fail(reason);
            }

            auto bounds = po;
            bounds.min_exp = EXP_NONE;
            bool rounded = false;
            if (form == 1) {
                bounds.number_fraction_format = FRACTION_DECIMAL;
                bounds.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
                bounds.use_max_decimals = true;
                bounds.max_decimals = max_decimals;
                bounds.is_approximate = &rounded;
            }
            auto exactBounds = [&](const Number &bound) {
                auto options = bounds;
                rounded = false;
                if (form == 1) {
                    auto repeating = options;
                    repeating.use_max_decimals = false;
                    const auto text = bound.print(repeating);
                    const auto point = text.find('.');
                    if (!rounded && point != std::string::npos && text.find("¯") != std::string::npos &&
                        text.size() - point - 1 - strlen("¯") <= static_cast<size_t>(max_decimals))
                        return repeating;
                    rounded = false;
                    bound.print(options);
                }
                return rounded ? po : options;
            };
            const auto lowOptions = exactBounds(lower), highOptions = exactBounds(upper);
            const auto interval = lower.print(lowOptions) + (closedLower ? " ≤ " : " < ") + solve_variable
                + (closedUpper ? " ≤ " : " < ") + upper.print(highOptions);
            if (tree) {
                std::string json = "[\"interval\",";
                quote(json, solve_variable);
                json += ',';
                write(json, MathStructure(lower), lowOptions);
                json += ',';
                write(json, MathStructure(upper), highOptions);
                json += closedLower ? ",true" : ",false";
                json += closedUpper ? ",true]" : ",false]";
                *tree = strdup(json.c_str());
            }
            if (evidence) evidence->coverage = "complete";
            *flags = lower.isInteger() && upper.isInteger() ? 0 : 128;
            return strdup(interval.c_str());
        }
        c->beginTemporaryStopMessages();
        bool needsComplex = false;
        const auto periodic = request.conditions.empty()
            ? periodicSolutions(c, original, originalVariable, exactSolve, needsComplex, periodParameter) : std::nullopt;
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (periodic) {
            if (needsComplex && !complex_roots) {
                if (evidence) evidence->complexRetry = true;
                return fail("No real solutions", QALC_STATUS_OK, "proved-empty");
            }
            result = *periodic;
            if (evidence) evidence->coverage = "complete";
        }
        for (size_t side = 0; side < 2; ++side) {
            const auto &term = parsed[0][side];
            if (!isCall(term, FUNCTION_ID_MOD) || term.size() != 2 || !term[0].equals(variable)) continue;
            const auto m = evaluated(term[1], eo), r = evaluated(parsed[0][1 - side], eo);
            if (!m.isNumber() || !r.isNumber() || !m.number().isPositive() || !r.number().isReal()) continue;
            if (r.number().isNegative() || !r.number().isLessThan(m.number()))
                return fail(complex_roots ? "No complex solutions" : "No real solutions", QALC_STATUS_OK, "proved-empty");
            return fail("Solutions repeat modulo " + m.print(po));
        }
        std::vector<MathStructure> roots;
        bool unverifiedReality = false;
        auto append = [&](const MathStructure &root) {
            if (c->aborted() || root.isApproximate() || root.isUndefined() ||
                isCall(root, FUNCTION_ID_SOLVE) || root.contains(variable)) return;
            MathStructure shown(root);
            if (shown.replace(MathStructure(c->getRadUnit()), MathStructure(1))) shown.eval(exactSolve);
            if (!affineRoot && !periodic && (!domain.acceptsRoot(originalVariable, shown, request.conditions) ||
                !verifyRoot(c, original, originalVariable, shown, exactSolve))) return;
            if (!complex_roots && !affineRoot && !periodic && !shown.representsReal()) {
                const auto parts = complexParts(c, shown, exactSolve);
                if (!parts.imaginary.isZero() || parts.imaginary.isApproximate()) {
                    unverifiedReality |= polynomialZeros < 0;
                    return;
                }
            }
            if (std::none_of(roots.begin(), roots.end(), [&](const auto &other) { return other.equals(shown); }))
                roots.push_back(shown);
        };
        c->beginTemporaryStopMessages();
        if (result.isVector()) {
            for (size_t i = 0; i < result.size(); ++i) append(result[i]);
        } else if (!result.isComparison() && (original.contains(originalVariable) || affineRoot)) append(result);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;

        bool numeric = false;
        if (roots.empty()) {
            if (guardedParameterSolve)
                return fail("Couldn’t verify solutions with these symbolic coefficients", QALC_STATUS_UNSUPPORTED);
            if (complex_roots || unverifiedReality || hasComplexComponent(original[0]) || hasComplexComponent(original[1]))
                return fail("Couldn’t verify the solutions", QALC_STATUS_UNSUPPORTED);
            auto parameters = difference;
            parameters.replace(originalVariable, MathStructure(0));
            if (!original.containsType(STRUCT_FUNCTION) && (parameters.containsUnknowns() || symbolic(parameters)))
                return fail("Couldn’t verify solutions with these symbolic coefficients", QALC_STATUS_UNSUPPORTED);
            // A midpoint residual cannot test an equation with an authored
            // interval. Check syntax and bindings before numerical evaluation.
            auto pointEquation = original;
            if (!request.bindings.empty()) expandGuardBindings(pointEquation, c, request);
            if (authoredUncertainty(pointEquation) || from.find("±") != std::string::npos ||
                from.find("+/-") != std::string::npos)
                return fail("Numeric solve needs point values", QALC_STATUS_UNSUPPORTED);
            c->beginTemporaryStopMessages();
            bool sampled = false;
            const auto candidates = numericRoots(c, original, originalVariable, exactSolve, sampled,
                                                 polynomialZeros >= 0 ? 8 : 10);
            for (size_t i = 0; i < candidates.size() && !c->aborted(); ++i) {
                const auto &candidate = candidates[i];
                // The approximate display value suppresses integer predicates.
                // Check the exact dyadic point for authored poles and guards.
                Number point;
                mpq_set_d(point.internalRational(), candidate.number().floatValue());
                auto equation = original;
                equation.replace(originalVariable, MathStructure(point));
                if (!equationDefined(c, equation, exactSolve) ||
                    !domain.acceptsRoot(originalVariable, MathStructure(point), request.conditions)) continue;
                numeric = true;
                roots.push_back(candidate);
            }
            c->endTemporaryStopMessages(false);
            if (c->aborted()) return nullptr;
            if (roots.empty()) {
                if (!sampled) return fail("Couldn’t evaluate this equation in the search range", QALC_STATUS_UNSUPPORTED);
                return fail("No root found in −20…20", QALC_STATUS_SEARCH_MISS, "searched");
            }
        }
        if (evidence) {
            if (numeric) {
                evidence->coverage = "searched";
                evidence->estimate = true;
            } else if (polynomialZeros >= 0 && roots.size() == static_cast<size_t>(polynomialZeros)) {
                evidence->coverage = "complete";
            } else if (!evidence->coverage) {
                evidence->coverage = "partial";
            }
        }
        if (polynomialZeros >= 0 && !complex_roots) {
            auto numericOptions = eo;
            numericOptions.approximation = APPROXIMATION_APPROXIMATE;
            std::stable_sort(roots.begin(), roots.end(), [&](const MathStructure &a, const MathStructure &b) {
                const auto x = evaluated(a, numericOptions), y = evaluated(b, numericOptions);
                return x.isNumber() && y.isNumber() && x.number().isLessThan(y.number());
            });
        }
        if (std::all_of(roots.begin(), roots.end(), [](const auto &root) { return root.isNumber() && root.number().isReal(); })) {
            std::sort(roots.begin(), roots.end(), [](const auto &a, const auto &b) { return a.number().isLessThan(b.number()); });
        }
        result.clearVector();
        for (const auto &root : roots) result.addChild(root);
        if (numeric) result_note = std::to_string(roots.size()) + (roots.size() == 1 ? " candidate in −" : " candidates in −")
            + std::to_string(rootRange) + "…" + std::to_string(rootRange);
        c->clearMessages();
    }
    if (auto error = domainFailure(result, c, eo, evidence ? &parsed : nullptr); !error.message.empty()) {
        if (error.status == QALC_STATUS_ERROR && beforeApproximation) {
            const auto exactError = domainFailure(*beforeApproximation, c, eo, &*beforeApproximation);
            if (exactError.message == error.message) error.status = exactError.status;
        }
        return fail(error.message, error.status);
    }
    if (isCall(parsed, FUNCTION_ID_LIMIT) && result.containsUnknowns()) return fail("Couldn't find this limit");
    const bool default_angle = !hasUnit(parsed) && std::any_of(angleFunctions.begin(), angleFunctions.end(), [&](int id) {
        return parsed.containsFunction(c->getFunctionById(id));
    });
    if (!angleDerivative && units.empty() && (default_angle || isCall(parsed, FUNCTION_ID_DIFFERENTIATE))) {
        if (result.replace(MathStructure(c->getRadUnit()), MathStructure(1))) result.eval(eo);
        if (isCall(parsed, FUNCTION_ID_DIFFERENTIATE)) {
            result.factorize(eo);
            result.replace(MathStructure(c->getRadUnit()), MathStructure(1));
        }
    }
    if (isCall(parsed, FUNCTION_ID_INTEGRATE) && parsed.size() >= 3 &&
        !parsed[1].isUndefined() && !parsed[2].isUndefined()) {
        const MathStructure variable = integrationVariable(c, parsed);
        const auto lower = evaluated(parsed[1], eo), upper = evaluated(parsed[2], eo);
        c->beginTemporaryStopMessages();
        // libqalculate returns Si(x) + C when it cannot apply the improper bounds.
        if (lower.isInfinity() || upper.isInfinity()) {
            MathStructure integrand(parsed[0]);
            integrand.multiply(variable);
            auto simplify = eo;
            simplify.approximation = APPROXIMATION_EXACT;
            simplify.assume_denominators_nonzero = true;
            integrand.eval(simplify);
            if (isCall(integrand, FUNCTION_ID_SIN) && integrand.size() == 1) {
                auto angle = integrand[0];
                angle.replace(MathStructure(c->getRadUnit()), MathStructure(1));
                angle.eval(eo);
                if (angle.equals(variable) && ((lower.isZero() && upper.isInfinity()) ||
                                               (lower.isInfinity() && upper.isZero()))) {
                    result = MathStructure(c->getActiveVariable("pi"));
                    result.divide(MathStructure(2));
                    if ((lower.isNumber() && lower.number().isPlusInfinity()) ||
                        (upper.isNumber() && upper.number().isMinusInfinity())) result.negate();
                }
            }
        }
        double error = 0;
        auto integrate = [&](MathStructure &target) {
            return session.within(500ms, [&](auto deadline) {
                return numericIntegral(c, parsed, eo, target, error, deadline);
            });
        };
        const bool unfinished = result.contains(variable) || result.containsFunction(c->getFunctionById(FUNCTION_ID_INTEGRATE)) ||
            result.isUndefined();
        if (!exactErf && (unfinished || result.isApproximate())) {
            if (!integrate(result)) {
                c->endTemporaryStopMessages(false);
                if (c->aborted()) return nullptr;
                return fail("Couldn't verify the integral on this interval", QALC_STATUS_UNSUPPORTED);
            }
        } else if (result.containsFunction(c->getFunctionById(FUNCTION_ID_FRESNEL_S)) ||
                   result.containsFunction(c->getFunctionById(FUNCTION_ID_FRESNEL_C))) {
            auto numeric = eo;
            numeric.approximation = APPROXIMATION_APPROXIMATE;
            auto approximation = evaluated(result, numeric);
            if (approximation.isNumber() || integrate(approximation)) {
                if (form == 1) result = approximation;
                else {
                    auto decimal = po;
                    decimal.number_fraction_format = FRACTION_DECIMAL;
                    result_note = "≈ " + approximation.print(decimal);
                }
            }
        } else if (!exactErf && !result.isNumber() && result.containsType(STRUCT_FUNCTION)) {
            if (!integrate(result)) {
                c->endTemporaryStopMessages(false);
                if (c->aborted()) return nullptr;
                return fail("Couldn't verify the integral on this interval", QALC_STATUS_UNSUPPORTED);
            }
        }
        if (!hasUnit(parsed[0]) && units.empty() && result.replace(MathStructure(c->getRadUnit()), MathStructure(1)))
            result.eval(eo);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (result.isInfinity() || (result.isNumber() && result.isApproximate() && !result.number().isReal()))
            return fail("Couldn't verify a finite integral", QALC_STATUS_UNSUPPORTED);
        if (result.isNumber() && result.number().isReal() && result.isApproximate())
            integral_error = error;
        if (integral_context.active) c->clearMessages();
    }
    if (!boolean && matrixForm != MatrixForm::residues && parsed.size() && (isCall(parsed, FUNCTION_ID_POWER_MOD) ||
        (isCall(parsed, FUNCTION_ID_MOD) && parsed.size() == 2 && parsed[0].isPower()) ||
        (parsed.isFunction() && parsed.function() == matrixPowerMod))) {
        c->beginTemporaryStopMessages();
        const auto modulus = evaluated(parsed[parsed.size() - 1], eo);
        if (exactInteger(modulus) && mpz_fits_ulong_p(integer(modulus.number())) && flintPrime(integer(modulus.number()))) {
            PrintOptions plain = po;
            plain.min_exp = EXP_NONE;
            result_note = modulus.print(plain) + " is prime";
        }
        c->endTemporaryStopMessages(false);
    }
    }
    if (preview && !temperatureResult) {
        *flags = 4;
        if (units.empty() || !result.containsType(STRUCT_UNIT) || result.containsUnknowns()) return nullptr;
        result = c->convert(result, units, eo, &target);
        // Ordinary conversions permit partial targets (km/h to m). Suggestions require the entire dimension.
        c->beginTemporaryStopMessages();
        MathStructure requested = c->parse(units, eo.parse_options);
        EvaluationOptions compare = eo;
        compare.approximation = APPROXIMATION_TRY_EXACT;
        MathStructure ratio(result);
        ratio.divide(requested);
        ratio.eval(compare);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) { *flags = 8; return nullptr; }
        if (!requested.containsType(STRUCT_UNIT) || !result.containsType(STRUCT_UNIT)
            || !ratio.representsNumber() || ratio.containsType(STRUCT_UNIT)) return nullptr;
    }
    if (result.isZero() && !formatOnly && units.empty() && hasAngleUnit(c, parsed) && isAngleSum(c, parsed)) {
        const auto scale = angleQuantity(c, parsed).value_or(
            eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES ? AngleNotation::degrees : AngleNotation::radians);
        const MathStructure *authored = nullptr;
        if (sharedUnit(parsed, authored) && authored) result.transform(STRUCT_MULTIPLICATION, *authored);
        else result.transform(STRUCT_MULTIPLICATION, angleUnit(c, scale));
    }
    if (evidence && !formatOnly && evidence->angleView == QALC_FORM_DMS && request.measuredID.empty() && units.empty() && !boolean &&
        !hasUnit(result) && !hasArgumentUnit(parsed) && !result.containsUnknowns() && result.representsReal() && !result.isInfinity()) {
        const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
        result.transform(STRUCT_MULTIPLICATION, angleUnit(c, degrees ? AngleNotation::degrees : AngleNotation::radians));
        result_note = degrees ? "Read as degrees" : "Read as radians";
    }
    if (evidence && request.measuredID.empty() && hasUnit(result)) {
        MathStructure magnitude;
        if (const auto scale = compoundAngle(c, result, magnitude)) {
            evidence->kind = "angle";
            evidence->authoredAngleUncertainty = formatOnly ? request.formatted->authoredAngleUncertainty
                : authoredUncertainty(parsed) || from.find("±") != std::string::npos || from.find("+/-") != std::string::npos;
            evidence->dmsAvailable = magnitude.representsReal() && !magnitude.isInfinity() &&
                !evidence->authoredAngleUncertainty;
            evidence->dmsEquivalent = *scale == AngleNotation::degrees && angleQuantity(c, result) &&
                magnitude.isInteger() && !magnitude.isApproximate();
        }
        evidence->mixedFamily = mixedFamily(c, result);
    }
    if (formatOnly && (evidence->angleView == QALC_FORM_DMS || evidence->numberForm == QALC_FORM_MIXED_UNITS)) {
        const bool dms = evidence->angleView == QALC_FORM_DMS;
        bool rounded = false;
        if (dms && !evidence->dmsAvailable) return fail("DMS needs a finite angle with determinate arcseconds", QALC_STATUS_UNSUPPORTED);
        c->beginTemporaryStopMessages();
        const auto view = dms ? dmsDisplay(c, result, eo, po, rounded)
                              : mixedQuantityDisplay(c, result, evidence->mixedUnits, eo, po);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (!view) return fail(dms ? "DMS needs a finite angle with determinate arcseconds"
                                   : "Mixed units needs an exact quantity compatible with the target units",
                               QALC_STATUS_UNSUPPORTED);
        request.conditions = request.formatted->conditions;
        for (auto &condition : request.conditions) condition.vanished = true;
        if (tree) *tree = strdup(view->tree.c_str());
        *flags = 16 | 32 | (rounded ? 1 : 0);
        return strdup(view->text.c_str());
    }
    if (formatOnly && evidence->angleView != QALC_FORM_EXACT) {
        MathStructure magnitude;
        const auto source = compoundAngle(c, result, magnitude);
        if (!source) return fail("This view needs an angle", QALC_STATUS_UNSUPPORTED);
        magnitude.eval(eo);
        result = convertAngle(c, magnitude, *source, angleForm(evidence->angleView), eo);
        if (measurementDecimal(c, parsed, result, true)) {
            form = 1;
            evidence->significantFigures = 6;
        }
    }
    bool normalizedDenested = false;
    if (!formatOnly && units.empty() && !boolean && !compare && solve_variable.empty() &&
        !request.approximateInput && !approximate_binding) {
        const auto denested = result.isApproximate() ? recoverDenestableRoot(parsed, eo) : denestedRadical(result);
        if (c->aborted()) return nullptr;
        if (denested) {
            result = *denested;
            normalizedDenested = true;
        }
    }
    const bool original_integer = !boolean && result.isInteger() && !result.isApproximate();
    std::vector<MathStructure> integerBinders;
    const bool derivedInteger = original_integer &&
        (formatOnly ? request.formatted->derivedInteger : symbolicIntegerSource(parsed, request, integerBinders));
    if (evidence) evidence->derivedInteger = derivedInteger;
    const bool factorableInteger = original_integer && !derivedInteger &&
        !result.isZero() && !result.isOne() && !result.isMinusOne();
    const bool roman = original_integer && result.number().isGreaterThan(0) && !result.number().isGreaterThan(9999);
    bool real = !boolean && !result.containsUnknowns() && (result.representsReal() || (limitCall && !result.isInfinity()));
    if (!formatOnly && !boolean && !real && !result.isVector() && !result.containsUnknowns()) {
        MathStructure normalized;
        // A nonzero quadratic norm proves the reciprocal is real even when
        // libqalculate cannot infer the sign of the original denominator.
        if (radicalDisplay(result, normalized, po, canonical || rationalize)) {
            normalized.unformat(eo);
            if (normalized.representsReal()) {
                result = std::move(normalized);
                real = true;
            }
        }
    }
    if (evidence && !real && !boolean && solve_variable.empty() && !result.isApproximate() &&
        !result.isNumber() && !result.isVector() && !result.containsUnknowns() && !symbolic(result) &&
        !hasUnit(result) && ComparisonEnclosure(c, false).encloses(result)) {
        // The native sign checker can leave even small positive radicands
        // unclassified. A finite real enclosure establishes the scalar kind
        // while the original expression remains exact.
        evidence->kind = "exact-real";
        real = true;
    }
    std::string sanity_warning;
    if (boundPrimitive && result.containsUnknowns() && !isCall(parsed, FUNCTION_ID_DIFFERENTIATE))
        antiderivative = true;
    if (request.approximateInput) result.setApproximate(true, true);
    const MathStructure exact = result;
    if (!formatOnly && to.empty() && !request.approximateInput && parsed.isVariable()) {
        for (const auto &[name, bound] : request.bindings)
            if (name == parsed.variable()->referenceName() && bound->certifiedSpectrum) {
                certifiedSpectrum = true;
                spectrumEnclosures = bound->spectrumEnclosures;
            }
    }
    if (evidence && !preview && units.empty() && !boolean && !compare && solve_variable.empty()) {
        const bool degrees = eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES;
        if (evidence->rewriteView == QALC_FORM_DENESTED || evidence->rewriteView == QALC_FORM_EXACT || !formatOnly) {
            const auto denested = denestedRadical(exact);
            if (denested) {
                evidence->rewriteOffers |= guarded_rewrite::denested;
                evidence->kind = "exact-real";
                real = true;
            } else if (alreadyDenestedRadical(exact)) {
                evidence->rewriteOffers |= normalizedDenested ? guarded_rewrite::denested : guarded_rewrite::alreadyDenested;
                evidence->kind = "exact-real";
                real = true;
            }
            if (formatOnly && evidence->rewriteView == QALC_FORM_DENESTED) {
                if (denested) result = *denested;
                else if (!(evidence->rewriteOffers & guarded_rewrite::alreadyDenested))
                    return fail("No supported rewrite found", QALC_STATUS_UNSUPPORTED);
            }
        }
        if (formatOnly && evidence->rewriteView != QALC_FORM_EXACT && evidence->rewriteView != QALC_FORM_DENESTED) {
            std::string requirement;
            const auto rewrite = !exact.isApproximate() && guarded_rewrite::fits(c, exact)
                ? guarded_rewrite::view(c, exact, evidence->rewriteView, degrees, &requirement) : std::nullopt;
            if (!rewrite) {
                if (c->aborted()) return nullptr;
                const auto *label = evidence->rewriteView == QALC_FORM_CONDENSED ? "Condensed" : "Expanded logs";
                return fail(requirement.empty() ? "No supported rewrite found" :
                            std::string(label) + " needs " + requirement, QALC_STATUS_UNSUPPORTED);
            }
            result = *rewrite;
        }
        guarded_rewrite::inspect(c, exact, degrees, *evidence);
    }
    if (exact.isApproximate() && !certifiedSpectrum) {
        spectrumEstimate |= usedSpectrumEstimate;
        for (const auto &[name, bound] : request.bindings) {
            if (!bound->spectrumEstimate) continue;
            auto *variable = c->getActiveVariable(name);
            if (variable && parsed.contains(MathStructure(variable))) spectrumEstimate = true;
        }
    }
    if (!formatOnly && real && !hasUnit(exact) && !exact.isVector()) {
        distribution = usedDistribution;
        for (const auto &[name, bound] : request.bindings) {
            if (bound->distribution <= distribution) continue;
            auto *variable = c->getActiveVariable(name);
            if (variable && parsed.contains(MathStructure(variable)))
                distribution = bound->distribution;
        }
        if (distribution == DistributionResult::estimate && !exact.isApproximate())
            distribution = DistributionResult::value;
    }
    const auto polynomialTerm = [](auto &&visit, const MathStructure &node) -> bool {
        if (node.isNumber()) return node.number().isRational();
        if (node.isSymbolic()) return true;
        if (node.isVariable()) return !node.variable()->isKnown() || node.variable()->id() == VARIABLE_ID_E ||
            node.variable()->id() == VARIABLE_ID_PI;
        if (node.isPower()) return exactInteger(node[1]) && node[1].number().isNonNegative() && visit(visit, node[0]);
        if (!node.isAddition() && !node.isMultiplication() && !node.isNegate()) return false;
        for (size_t i = 0; i < node.size(); ++i)
            if (!visit(visit, node[i])) return false;
        return true;
    };
    const bool constantPolynomial = (factor || expand || form == 4) &&
        !exact.isApproximate() && exact.containsUnknowns() &&
        (exact.contains(MathStructure(c->getVariableById(VARIABLE_ID_E))) ||
         exact.contains(MathStructure(c->getVariableById(VARIABLE_ID_PI)))) && polynomialTerm(polynomialTerm, exact);
    bool factored = false;
    if (factor || form == 4) {
        if (original_integer && !factorableInteger && evidence) {
            sanity_warning = derivedInteger ? "Factored needs an integer expression" :
                result.isZero() ? "Zero has no prime factorization" : "Factored needs an integer with magnitude at least 2";
        } else if (original_integer) {
            if (result.isZero() && (!canonical || form == 4))
                sanity_warning = "Zero has no prime factorization";
            factored = true;
            if ((!canonical || form == 4) && !result.isZero() &&
                !result.isOne() && !result.isMinusOne()) {
                const mpz_class original(integer(result.number()));
                auto work = previous && previous->factors && previous->exact.equals(exact) &&
                    previous->factors->source == expression && previous->factors->form == form
                    ? std::make_shared<FactorWork>(*previous->factors) : std::make_shared<FactorWork>();
                if (work->pending.empty()) {
                    mpz_class odd = abs(original);
                    const auto twos = mpz_scan1(odd.get_mpz_t(), 0);
                    mpz_fdiv_q_2exp(odd.get_mpz_t(), odd.get_mpz_t(), twos);
                    if (mpz_sizeinbase(odd.get_mpz_t(), 2) > 1024)
                        return fail("Factoring is limited to a 1,024-bit odd cofactor", QALC_STATUS_SIZE_LIMIT);
                    if (twos) work->found[mpz_class(2)] = twos;
                    if (odd > 1) work->pending.push_back({std::move(odd)});
                }
                using factor_worker::Outcome;
                const auto outcome = factorInteger(session, *work);
                if (outcome == Outcome::busy) return fail("Busy with an earlier calculation", QALC_STATUS_BUSY);
                if (outcome == Outcome::failed) return fail("Couldn't finish factoring");
                if (!session.running() && work->pending.empty()) return nullptr;
                if (!work->pending.empty()) {
                    mpz_class rest = 1;
                    for (const auto &piece : work->pending) {
                        mpz_class power;
                        mpz_pow_ui(power.get_mpz_t(), piece.n.get_mpz_t(), piece.exponent);
                        rest *= power;
                    }
                    if (note) *note = strdup(std::to_string(rest.get_str().size()).c_str());
                    if (work->hasCheckpoint && value) {
                        work->source = expression;
                        work->form = form;
                        *value = new QalcValue{exact, work, nullptr, request.conditions};
                    }
                    if (evidence) {
                        evidence->kind = "integer";
                        evidence->coverage = "partial";
                    }
                    *flags = 8 | (work->hasCheckpoint ? 256 : partialWithoutCheckpoint);
                    if (work->found.empty()) return nullptr;
                    std::string partial = original < 0 ? "−" : "";
                    std::string json = "[\"*\"";
                    bool first = true;
                    for (const auto &[n, exponent] : work->found) {
                        if (!first) partial += " ⋅ ";
                        partial += n.get_str();
                        if (exponent > 1) partial += "^" + std::to_string(exponent);
                        if (first && original < 0) json += ",[\"-\"";
                        else json += ',';
                        if (exponent > 1) json += "[\"^\" ,";
                        json += "[\"n\",\"" + n.get_str() + "\"]";
                        if (exponent > 1) json += ",[\"n\",\"" + std::to_string(exponent) + "\"]]";
                        if (first && original < 0) json += ']';
                        first = false;
                    }
                    json += ",[\"x\",\"…\"]]";
                    if (tree) *tree = strdup(json.c_str());
                    return strdup((partial + " ⋅ …").c_str());
                }
                result = factorProduct(work->found, original < 0);
            }
        } else if (result.containsUnknowns() && !hasUnit(result) && !result.isComparison() && !result.isVector()) {
            MathStructure trial(result);
            trial.factorize(eo);
            if (factor_field) {
                c->beginTemporaryStopMessages();
                splitQuadratics(c, trial, eo, complex_roots);
                c->endTemporaryStopMessages(false);
            }
            factored = !trial.equals(result) || (constantPolynomial && trial.isMultiplication());
            if (factored && (!canonical || !typed_factors || form == 4 || constantPolynomial)) result = trial;
        }
        if (!factored) {
            if (result.containsUnknowns() && result.isRationalPolynomial()) {
                const MathStructure x(c->getActiveVariable("x"));
                const auto field = complex_roots ? "ℂ" : factor_field ? "ℝ" : "ℤ";
                const bool higher_degree = factor_field && result.degree(x).isGreaterThan(2);
                sanity_warning = std::string(higher_degree ? "Couldn’t factor this polynomial over " :
                                             "Doesn’t factor further over ") + field;
            } else sanity_warning = "Factored needs a whole number";
        }
    }
    if (expand) result.expand(eo, false);
    if (c->aborted()) return nullptr;
    int result_flags = !boolean && (original_integer
        || (result.isInteger() && !result.isApproximate())) ? 2 : 0;
    if (hasUnit(result)) result_flags |= 16;
    if (real) result_flags |= 32;
    if (factored) result_flags |= 64;
    // The rational-polynomial formatter does not accept e and pi as
    // coefficients. Advertise the exact native rewrite we actually performed.
    if (constantPolynomial) {
        if (expand) result_flags |= (1 << 12) | (3 << 15);
        else if (factored) result_flags |= (1 << 11) | (2 << 15);
    }

    std::string unit_error;
    c->beginTemporaryStopMessages();
    ParseOptions strict = eo.parse_options;
    strict.limit_implicit_multiplication = true;
    MathStructure whole_words;
    // Preserve the offending word even when libqalculate splits it into fictitious symbols.
    if (!formatOnly && periodParameter.empty() && (hasUnit(parsed) || symbolic(result))) {
        c->parse(&whole_words, from, strict);
        if (const MathStructure *word = splitUnitWord(c, whole_words, parsed, eo.parse_options)) {
            unit_error = "Unknown name \"" + word->symbol() + "\"";
        } else if (const MathStructure *unknown = symbolic(result)) {
            const MathStructure *word = symbolic(whole_words);
            if (word) {
                MathStructure split = c->parse(word->symbol(), eo.parse_options);
                if (symbolic(split)) unknown = word;
            }
            if (from.find("\"" + unknown->symbol() + "\"") == std::string::npos
                && from.find("'" + unknown->symbol() + "'") == std::string::npos
                && !(nestedCharacteristic && std::any_of(request.bindings.begin(), request.bindings.end(),
                    [&](const auto &binding) {
                        return binding.second->characteristic && binding.second->characteristic->variable == unknown->symbol();
                    }))) {
                unit_error = "Unknown name \"" + unknown->symbol() + "\"";
            }
        }
    }
    if (unit_error.empty() && result.isAddition() && result.containsType(STRUCT_UNIT)) {
        for (size_t i = 1; i < result.size(); i++) {
            if (incompatibleUnits(result[0], result[i], eo)) {
                unit_error = "Can't add quantities with different units";
                if (parsed.isAddition() && parsed.size() == 2) {
                    const char *left = simpleDimension(c, parsed[0]);
                    const char *right = simpleDimension(c, parsed[1]);
                    if (left && right && strcmp(left, right) != 0) {
                        unit_error = std::string("Can’t add a ") + left + " and a " + right;
                    }
                }
                break;
            }
        }
    }
    bool fullConversion = convertedAngle || temperatureResult.has_value() && !units.empty();
    if (unit_error.empty() && !units.empty() && !preview && !temperatureResult && !convertedAngle) {
        MathStructure source = changed ? c->calculate(prepared, eo) : c->calculate(from, eo);
        std::string rest;
        size_t target_index = 0;
        for (std::string segment = units; unit_error.empty() && !segment.empty(); segment = rest, ++target_index) {
            auto targetError = [&](const char *message) {
                unit_error = std::string(message) + " at target " + std::to_string(target_index);
            };
            rest.clear();
            bool chain = c->separateToExpression(segment, rest, eo, false);
            MathStructure requested = c->parse(segment, strict);
            UnitPowers powers;
            if ((segment == "%" || segment == "percent") && !hasUnit(source)) break;
            if (requested.isAddition() || segment.find(',') != std::string::npos
                || segment.find(" and ") != std::string::npos) {
                targetError("Convert to one unit");
            } else if (!hasUnit(requested) || !unitPowers(requested, powers, 1, true) || unitless(requested, eo)) {
                const MathStructure *word = symbolic(requested);
                if (word && (word->symbol().size() > 1 || hasUnit(c->parse(word->symbol(), eo.parse_options))))
                    unit_error = "Unknown name \"" + word->symbol() + "\"";
                else targetError("isn’t a unit");
            } else if (!hasUnit(source)) {
                if (!source.isDateTime() && std::count(from.begin(), from.end(), ':') != 2)
                    unit_error = "has no unit";
            } else {
                // Juxtaposed units in the same dimension are usually a request for mixed output.
                if (requested.isMultiplication()) {
                    for (size_t i = 0; i < requested.size(); i++) {
                        for (size_t j = 0; j < i; j++) {
                            if (requested[i].isUnit() && requested[j].isUnit()
                                && requested[i].unit()->baseUnit() == requested[j].unit()->baseUnit()) {
                                targetError("Convert to one unit");
                            }
                        }
                    }
                }
                if (!unit_error.empty()) break;
                MathStructure converted = chain ? c->convert(source, segment, eo) : result;
                MathStructure ratio(source);
                ratio.divide(requested);
                fullConversion = unitless(ratio, eo);
                if (!fullConversion && !request.measuredID.empty()) {
                    targetError("Can't convert to incompatible units");
                } else if (!fullConversion) {
                    MathStructure product(source);
                    product.multiply(requested);
                    if (unitless(product, eo)) {
                        // Reciprocal speed and pace are two common ways to express the same rate.
                        MathStructure speed = c->parse("m/s", strict);
                        speed.multiply(requested);
                        const bool pace = unitless(speed, eo);
                        MathStructure inverse_speed = c->parse("s/m", strict);
                        inverse_speed.multiply(requested);
                        if (segment == "km/h" && (pace || unitless(inverse_speed, eo))) compactRate = true;
                        if (!pace && !unitless(inverse_speed, eo)) sanity_warning = "Inverted";
                    } else {
                        MathStructure preserved(source);
                        preserved.divide(converted);
                        MathStructure typed_units = c->parse(from, strict);
                        if (!hasUnit(converted) || !unitless(preserved, eo)
                            || !partialConversion(typed_units, converted, powers)) {
                            targetError("Can't convert to incompatible units");
                        }
                    }
                }
                source = converted;
            }
        }
    }
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return nullptr;
    if (evidence && !request.measuredID.empty()) {
        if (!unit_error.empty()) return fail(unit_error);
        Number deviation(request.measuredUncertainty), original(request.measuredNominal);
        const auto *part = numericMagnitude(result);
        if (!part || !deviation.divide(original) || !deviation.multiply(part->number()))
            return fail("Can't convert this measured constant");
        auto retained = std::make_unique<QalcValue>();
        retained->conditions = request.conditions;
        if (!retainMeasurement(*retained, {request.measuredID, result, deviation}))
            return fail("Can't convert this measured constant exactly", QALC_STATUS_UNSUPPORTED);
        char *answer = showMeasurement(*retained);
        if (answer && value) *value = retained.release();
        return answer;
    }
    if (result.isInteger() || (parsed.isFunction() && parsed.function()->referenceName() == "crt"))
        po.min_exp = EXP_NONE;   // every digit of 1000!, not 4023…E249
    const int explicitRadix = form == 2 ? 16 : form == 3 ? 2 : evidence ? evidence->radix : 0;
    const bool legacyQuantityBase = explicitRadix && form == 8 && hasUnit(exact);
    if (legacyQuantityBase) po.base = explicitRadix;
    const int radix = legacyQuantityBase ? 0 : explicitRadix ? explicitRadix : (form == 0 || form == 8) &&
        !factor && po.base >= 2 && po.base <= 36 && po.base != BASE_DECIMAL && exact.isNumber() ? po.base : 0;
    if (!radix && po.base != BASE_DECIMAL && form == 0) {
        if (po.base == BASE_ROMAN_NUMERALS && !roman) {
            sanity_warning = "Roman needs a whole number from 1 to 9999";
        } else if (po.base == BASE_BIJECTIVE_26 && (!original_integer || !result.number().isGreaterThan(0))) {
            sanity_warning = "Bijective needs a positive whole number";
        } else if (!original_integer && po.base != BASE_CUSTOM && !(result_flags & 16 && to.rfind("base ", 0) == 0)) {
            sanity_warning = std::string(po.base == BASE_OCTAL ? "Octal" : "This base") + " needs a whole number";
        }
        if (!sanity_warning.empty() && sanity_warning != "Inverted") po.base = BASE_DECIMAL;
        if (canonical || factor) po.base = BASE_DECIMAL;
    }
    if (evidence && evidence->outputBase != BASE_DECIMAL && (!original_integer || !sanity_warning.empty()))
        return fail(sanity_warning.empty() ? "This base needs a whole number" : sanity_warning, QALC_STATUS_UNSUPPORTED);
    if (form == 8 && po.base == BASE_DECIMAL) form = 0;
    if (form == 0 && hasUnit(result)) {
        po.number_fraction_format = FRACTION_DECIMAL_EXACT;
        if (fullConversion || units.empty() && formatOnly || from == "SangiPlanckConstant") {
            if (const auto *part = numericMagnitude(result); part && terminatingDecimal(part->number())) {
                const auto &n = part->number();
                // Enough precision for all digits of a terminating rational, including
                // any zeros before its first significant digit in fixed notation.
                const auto digits = mpz_sizeinbase(mpq_numref(n.internalRational()), 10) +
                    mpz_sizeinbase(mpq_denref(n.internalRational()), 2);
                if (digits <= 2048) c->setPrecision(std::max(c->getPrecision(), static_cast<int>(digits)));
            }
        }
    }
    if (evidence && formatOnly) {
        evidence->pairedScalar = request.formatted->pairedScalar;
        evidence->statistics = evidence->pairedScalar == PairedScalar::statistics && !hasUnit(result);
    }
    if (evidence && !formatOnly && !preview && !boolean && solve_variable.empty()) {
        evidence->authoredUncertainty = from.find("±") != std::string::npos ||
            from.find("+/-") != std::string::npos || authoredUncertainty(parsed);
        evidence->statistics = statisticsResult(parsed, result);
        if (parsed.isFunction()) {
            const auto &name = parsed.function()->referenceName();
            if (name == "corr" || name == "weightedmean") evidence->pairedScalar = PairedScalar::statistics;
            if (name == "distance" || name == "hypot") evidence->pairedScalar = PairedScalar::geometry;
        }
        if (evidence->pairedScalar == PairedScalar::none && result.representsReal(true) && !result.isVector()) {
            if (usedPairedScalar && result.isApproximate()) evidence->pairedScalar = PairedScalar::derived;
            for (const auto &[name, bound] : request.bindings) {
                if (bound->pairedScalar == PairedScalar::none) continue;
                auto *variable = c->getActiveVariable(name);
                if (parsed.isVariable() && parsed.variable() == variable) {
                    evidence->pairedScalar = bound->pairedScalar;
                    break;
                }
                if (result.isApproximate() && variable && parsed.contains(MathStructure(variable)))
                    evidence->pairedScalar = PairedScalar::derived;
            }
        }
        evidence->measurementDecimal = !evidence->authoredUncertainty &&
            measurementDecimal(c, parsed, result, !units.empty(), evidence->statistics);
        if (!evidence->conversion && real && !hasUnit(result) && !result.isNumber())
            evidence->authoredConstant = authoredConstant(parsed);
    }
    if (form == 0 && (from == "SangiPlanckConstant" || from == "planck")) {
        if (const auto *part = numericMagnitude(result); part && terminatingDecimal(part->number())) {
            po.min_exp = EXP_PURE;
            po.number_fraction_format = FRACTION_DECIMAL;
        }
    }
    const bool roundDecimal = isCall(parsed, FUNCTION_ID_ROUND) && roundDecimalOperand(from) &&
        result.isNumber() && !result.isInteger() && terminatingDecimal(result.number());
    if (evidence) evidence->roundDecimal = roundDecimal;
    if (roundDecimal && !canonical && form == 0) po.number_fraction_format = FRACTION_DECIMAL_EXACT;
    if (parsed.isFunction() && parsed.function()->referenceName() == "eig") po.restrict_to_parent_precision = false;
    bool negative_scientific = false;
    const bool exactSymbolicCalls = (result.containsUnknowns() || form == 0) && containsPreservedCall(result);
    bool automaticRounded = false;
    std::string automaticNumber, numberTree;
    const QalcFormID numberForm = evidence ? evidence->numberForm : QALC_FORM_EXACT;
    const QalcFormParameter setting = evidence ? evidence->precision : QalcFormParameter{};
    const bool fixed = setting.kind == QALC_PARAMETER_PLACES;
    const bool nearest = setting.kind == QALC_PARAMETER_NEAREST;
    const bool exactDecimal = setting.kind == QALC_PARAMETER_EXACT_DECIMAL;
    const bool percent = numberForm == QALC_FORM_PERCENT;
    const bool engineering = numberForm == QALC_FORM_ENGINEERING;
    const bool precisionSetting = fixed || nearest || evidence && evidence->significantFigures && form == 1;
    if (exactErf && (form == 1 || form == 5 || precisionSetting || engineering))
        result = stableErfDifference(c, result, eo);
    const int retainedPrecision = c->getPrecision();
    if ((precisionSetting || engineering) && !numericMagnitude(result) && !result.isApproximate())
        c->setPrecision(std::max(retainedPrecision, (fixed ? setting.value : evidence->significantFigures) + 32));
    if (radix) {
        std::string refusal;
        if (!boolean && solve_variable.empty() && exact.isNumber() && exact.number().isRational() && !exact.isApproximate())
            automaticNumber = radixText(exact.number(), radix, refusal);
        else refusal = "This base needs an exact rational number";
        if (c->aborted()) return nullptr;
        if (automaticNumber.empty()) {
            if (explicitRadix) return fail(refusal, QALC_STATUS_UNSUPPORTED);
            sanity_warning = refusal;
        } else {
            numberTree = "[\"x\",";
            quote(numberTree, automaticNumber);
            numberTree += ']';
        }
        po.base = BASE_DECIMAL;
    } else if (numberForm == QALC_FORM_CONTINUED_FRACTION) {
        if (boolean || !solve_variable.empty() || hasUnit(exact) || exact.isVector() || exact.isInfinity())
            return fail("Continued fraction needs a finite real number", QALC_STATUS_UNSUPPORTED);
        const auto *source = formatOnly ? request.formatted->continuedFractionSource.get() : nullptr;
        auto expansion = continued_fraction::read(c, source ? *source : exact);
        if (expansion.terms.empty())
            return fail("Couldn't certify a continued fraction for this value", QALC_STATUS_UNSUPPORTED);
        automaticRounded = expansion.truncated;
        automaticNumber = expansion.text();
        numberTree = expansion.json();
    } else if (numberForm == QALC_FORM_MIXED) {
        if (!mixedEligible(exact)) return fail("Mixed needs a fraction larger than 1", QALC_STATUS_UNSUPPORTED);
        automaticNumber = mixedNumber(exact.number(), numberTree);
        if (automaticNumber.empty()) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
    } else if (fixed || nearest || percent || engineering || exactDecimal) {
        if (boolean || !solve_variable.empty() || exact.isInfinity() ||
            (!real && !hasUnit(exact)) || ((percent || engineering) && hasUnit(exact)))
            return fail("This view needs a finite real number", QALC_STATUS_UNSUPPORTED);
        if (!numericMagnitude(result)) {
            eo.approximation = APPROXIMATION_APPROXIMATE;
            eo.keep_prefixes = true;
            result.eval(eo);
        }
        auto *part = numericMagnitude(result);
        if (!part || part->number().isInfinite()) return fail("This view needs a finite real number", QALC_STATUS_UNSUPPORTED);
        const Number original(part->number());
        if (fixed && exact.isApproximate() && exceedsRetainedPrecision(original, setting.value, 0, retainedPrecision))
            return fail("Value has too few reliable digits for this precision", QALC_STATUS_UNSUPPORTED);
        Number number(original);
        if (fixed || nearest) {
            const Number step = fixed ? Number(1, 1, -setting.value) : precisionStep(setting.literal ? setting.literal : "");
            if (!roundToStep(number, step)) return fail("Can't round this value", QALC_STATUS_UNSUPPORTED);
            automaticRounded = original.isApproximate() || !original.equals(number);
            evidence->roundedToZero = number.isZero() && !original.isZero();
        }
        if (percent) number.multiply(100);
        const int places = fixed ? setting.value : (!engineering ? exactDecimalPlaces(number) : -1);
        if (places >= 0) {
            Number scaled(number);
            scaled.multiply(Number(1, 1, places));
            automaticNumber = fixedDecimal(scaled, places);
        } else if (nearest || exactDecimal) {
            PrintOptions fraction = po;
            fraction.min_exp = EXP_NONE;
            automaticNumber = number.print(fraction);
        } else {
            automaticNumber = roundForDisplay(c, number, 16, engineering ? 3 : 0, po, automaticRounded);
        }
        if (c->aborted()) return nullptr;
        if (automaticNumber.empty() || automaticNumber.size() > scalarDisplayLimit)
            return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
        if (percent) {
            numberTree = "[\"*\",[\"n\",";
            quote(numberTree, automaticNumber);
            numberTree += "],[\"u\",\"%\"]]";
            automaticNumber += "%";
            automaticRounded |= original.isApproximate();
        }
        if (part != &result) {
            part->set(number);
            if (places >= 0) {
                po.number_fraction_format = FRACTION_DECIMAL;
                po.min_exp = EXP_NONE;
                po.use_min_decimals = fixed;
                po.min_decimals = places;
                po.use_max_decimals = true;
                po.max_decimals = places;
                po.show_ending_zeroes = fixed;
            }
            automaticNumber.clear();
        }
    } else if (evidence && evidence->significantFigures && (form == 1 || form == 5) && !exactSymbolicCalls) {
        if (!numericMagnitude(result)) {
            eo.approximation = APPROXIMATION_APPROXIMATE;
            eo.keep_prefixes = true;
            result.eval(eo);
        }
        if (auto *part = numericMagnitude(result); part && !part->number().isInfinite()) {
            Number number(part->number());
            if (form == 1 && exact.isApproximate() &&
                exceedsRetainedPrecision(number, -1, evidence->significantFigures, retainedPrecision))
                return fail("Value has too few reliable digits for this precision", QALC_STATUS_UNSUPPORTED);
            auto numberText = roundForDisplay(c, number, evidence->significantFigures, form == 5 ? 1 : 0, po, automaticRounded);
            part->set(number);
            if (part == &result) automaticNumber = std::move(numberText);
            else result.setApproximate(false, true);
        }
    } else if (!canonical && !formatOnly && form == 0 && certifiedSpectrum && !exact.isApproximate()) {
        // The original evaluator and forced-form goldens keep their numeric
        // spectrum rendering. The resolver's Exact uses the retained radicals.
        auto numeric = eo;
        numeric.approximation = APPROXIMATION_APPROXIMATE;
        result.eval(numeric);
    } else if (form == 1 && !exactSymbolicCalls) {
        // Decimal: rationals stay exact with the repeating period marked (0.¯476190); anything else is approximated.
        if (!result.isNumber()) {
            if (exactErf) c->setPrecision(std::max(40, c->getPrecision()));
            eo.approximation = APPROXIMATION_APPROXIMATE;
            eo.keep_prefixes = true;
            result.eval(eo);
        }
        po.base = BASE_DECIMAL;
        po.max_decimals = max_decimals;
        po.number_fraction_format = FRACTION_DECIMAL;
        po.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
        if (result.isNumber() && !result.number().isComplex()) po = decimalOptions(result.number(), po);
    } else if (form == 4) {
        po.base = BASE_DECIMAL;
    } else if (form == 5) {
        if (!result.isNumber()) {
            eo.approximation = APPROXIMATION_APPROXIMATE;
            result.eval(eo);
        }
        if (result.isNumber()) {   // libqalculate keeps integers exact even when approximating
            Number n(result.number());
            negative_scientific = n.isNegative();
            n.abs();
            n.setToFloatingPoint();
            n.setApproximate();
            n.setPrecision(4);
            result.set(n);
        }
        po.base = BASE_DECIMAL;
        po.min_exp = EXP_PURE;
        po.show_ending_zeroes = true;
    }
    if (automaticNumber.empty() && exactInteger(result) && po.base >= 2 && po.base <= 36 && form != 5) {
        const auto n = integer(result.number());
        const auto size = mpz_sizeinbase(n, po.base);
        if (size > 2'000'001) return fail("Answer has too many digits to format");
        if (size > (po.base == BASE_DECIMAL ? 1'000'000 : 100'000)) {
            std::string digits = mpz_class(n).get_str(po.base == 16 ? -16 : po.base);
            const bool negative = digits.front() == '-';
            if (negative) digits.erase(0, 1);
            if (negative) digits = "−" + digits;
            if (form == 8 || (form == 0 && po.base != BASE_DECIMAL)) digits = markedBase(digits, po.base);
            if (tree) {
                std::string json = po.base == BASE_DECIMAL ? "[\"n\"," : "[\"x\",";
                quote(json, digits);
                *tree = strdup((json + "]").c_str());
            }
            if (decimal_digits && form == 0)
                *decimal_digits = static_cast<int>(mpz_class(n).get_str().size() - negative);
            if (value && !formatOnly) *value = new QalcValue{exact, nullptr, nullptr, request.conditions};
            *flags = result_flags;
            return strdup(digits.c_str());
        }
    }
    if (result.isNumber() && result.isApproximate() && result.number().isReal() && !result.isInfinity())
        result_flags |= 128;
    bool approx = false;
    po.is_approximate = &approx;
    const int precision = c->getPrecision();
    const bool searched = evidence && evidence->coverage && std::strcmp(evidence->coverage, "searched") == 0;
    const bool precise_display = result.isApproximate() && (integral_error >= 0 || searched);
    if (precise_display) c->setPrecision(integral_error >= 0 ? 12 : 10);
    MathStructure display(result);
    if (exactSymbolicCalls && !antiderivative && !limitCall) displayAngles(c, display);
    std::string exactAngle;
    const bool normalizedRadical = form == 0 && po.base == BASE_DECIMAL && solve_variable.empty() &&
        radicalDisplay(result, display, po, canonical || rationalize);
    if (solve_variable.empty() && !normalizedRadical && !(form == 0 && po.base == BASE_DECIMAL &&
        exactAngleDisplay(c, result, display, po, exactAngle))) display.format(po);
    const bool denestedDisplay = normalizedDenested && form == 0 ||
        formatOnly && evidence->rewriteView == QALC_FORM_DENESTED;
    if (denestedDisplay && display.isAddition() && display.size() == 2 &&
        display[1].isNumber() && display[1].number().isPositive()) display.swapChildren(1, 2);
    if (result.isMatrix() && result.rows() == 1) {
        MathStructure row;
        row.clearVector();
        for (size_t i = 0; i < result.columns(); ++i) {
            MathStructure cell(result[0][i]);
            cell.format(po);
            row.addChild(cell);
        }
        display = matrixRow(row);
    } else if (result.isVector() && result.size() == 1 && !result.isMatrix()) {
        display = result;
        display[0].format(po);
        display.childUpdated(1);
    }
    if (exactSymbolicCalls && !antiderivative && !limitCall) groupAngleScale(c, display);
    PrintOptions text_options = po;
    if (nestedCharacteristic || resolvedInterpolation) text_options.allow_non_usable = true;
    if (form == 0 && po.base == BASE_DECIMAL && !result.isApproximate() && !hasUnit(result))
        text_options.exp_display = EXP_POWER_OF_10;
    std::string componentTree, complexTree, complexText;
    const auto complexView = evidence ? evidence->complexView : QALC_FORM_EXACT;
    const bool requestPhase = complexView == QALC_FORM_POLAR || complexView == QALC_FORM_EXPONENTIAL;
    const bool scalar = (requestPhase || !real) && unit_error.empty() && solve_variable.empty() &&
        !boolean && !exact.isVector() && po.base == BASE_DECIMAL && form == 0 && !hasUnit(exact) && !exact.containsUnknowns();
    const bool scalarComplex = scalar && !real && hasComplexComponent(exact);
    unsigned complexity = 0;
    const bool phaseEligible = (scalarComplex || requestPhase && scalar && real) &&
        !exact.isZero() && phaseFits(exact, complexity);
    if (evidence) evidence->phaseEligible = phaseEligible;
    if (requestPhase) {
        if (!phaseEligible)
            return fail("This view needs a finite nonzero complex number within display limits", QALC_STATUS_UNSUPPORTED);
        c->beginTemporaryStopMessages();
        bool rounded = false;
        complexText = phaseDisplay(c, complexView, (complexView == QALC_FORM_POLAR) && (eo.parse_options.angle_unit == ANGLE_UNIT_DEGREES),
                                   exact, eo, po, complexTree, rounded);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (complexText.empty()) return fail("Couldn’t determine the complex phase", QALC_STATUS_UNSUPPORTED);
        automaticRounded |= rounded;
    } else if (scalarComplex && phaseEligible) {
        c->beginTemporaryStopMessages();
        auto components = eo;
        components.parse_options.angle_unit = ANGLE_UNIT_RADIANS;
        complexText = rectangularDisplay(complexParts(c, exact, components), components, po, complexTree);
        c->endTemporaryStopMessages(false);
        if (c->aborted()) return nullptr;
        if (evidence) evidence->rectangular = !complexText.empty();
    }
    if (complexText.size() > scalarDisplayLimit) return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
    const bool decimalComponents = form == 1 && solve_variable.empty() &&
        (result.isVector() || (result.isNumber() && result.number().isComplex()));
    std::string answer = !complexText.empty() ? complexText : !automaticNumber.empty() ? automaticNumber : decimalComponents ? formattedVector(result, po, componentTree)
        : boolean ? (result.isOne() ? "true" : "false") : !exactAngle.empty() ? exactAngle : display.print(text_options);
    if (exactErf && form == 0 && display.isDivision() && display[0].isMultiplication() && display[1].isNumber())
        answer = display[0].print(text_options) + " ∕ " + display[1].print(text_options);
    if (denestedDisplay) {
        const std::string root = "√(";
        for (size_t at = 0; (at = answer.find(root, at)) != std::string::npos; ++at) {
            const auto digit = at + root.size();
            const auto end = answer.find_first_not_of("0123456789", digit);
            if (end != digit && end != std::string::npos && answer[end] == ')') {
                answer.erase(end, 1);
                answer.erase(digit - 1, 1);
            }
        }
    }
    if (formatOnly && (evidence->rewriteView == QALC_FORM_EXPANDED_TRIG ||
        (evidence->rewriteView == QALC_FORM_EXPANDED && (evidence->rewriteOffers & guarded_rewrite::topTrig)))) {
        const std::string dot = " ⋅ ";
        for (size_t at = 0; (at = answer.find(dot, at)) != std::string::npos; ++at)
            answer.replace(at, dot.size(), " ");
    }
    if (result.isMatrix() && result.rows() == 1 && !decimalComponents) answer = display[0].print(text_options);
    if (result.isVector() && result.size() == 1 && !result.isMatrix() && !decimalComponents &&
        (answer.empty() || answer.front() != '[')) answer = "[" + answer + "]";
    if (matrixForm == MatrixForm::basis) {
        if (result.size()) result_note = "Basis vectors as rows";
        else {
            answer = "{0}";
            result_note = "Ambient dimension " + std::to_string(basisDimension);
        }
    }
    if ((result.isMatrix() || antiderivative || certifiedSpectrum) && answer.size() > scalarDisplayLimit)
        return fail("Answer is too large to display", QALC_STATUS_SIZE_LIMIT);
    if (integral_error >= 0 && (form == 0 || form == 1)) result_note = integrationError(integral_error, answer);
    if (form == 5 && result.isNumber() && result.number().isReal() && !result.number().isInfinite()) {
        if (result.isZero()) answer = "0";
        else if (answer.find('E') == std::string::npos) answer += "E0";
    }
    if (negative_scientific) answer = "−" + answer;
    if (form == 5 && automaticNumber.empty() && exact.isNumber() && exact.number().isReal() && !exact.isApproximate()) {
        std::string literal = answer;
        for (size_t pos = 0; (pos = literal.find("−", pos)) != std::string::npos; ++pos)
            literal.replace(pos, strlen("−"), "-");
        if (exact.number().equals(Number(literal))) {
            approx = false;
            result.setApproximate(false);
        }
    }
    if ((compactRate || evidence && evidence->significantFigures) && hasUnit(result)) {
        for (size_t pos = 0; (pos = answer.find(" ∕ ", pos)) != std::string::npos; ++pos)
            answer.replace(pos, strlen(" ∕ "), "/");
    }
    if (const auto scale = angleQuantity(c, result); scale == AngleNotation::turns && answer.size() >= 3 && answer.compare(answer.size() - 3, 3, " tr") == 0)
        answer.replace(answer.size() - 2, 2, "turn");
    const bool base_mark = po.base != BASE_DECIMAL && (form == 0 || form == 8) && original_integer && !answer.empty();
    if (base_mark) answer = markedBase(answer, po.base);
    if ((exactErf || (limitCall && exactSymbolicCalls && real && !result.isNumber())) && form == 0)
        result_flags |= 128;
    if (canonical && !exactErf && !retainRewriteSource && !exactSymbolicCalls && !(result_flags & 2) && form == 0 && !result.isApproximate() && !approx) {
        c->beginTemporaryStopMessages();
        PrintOptions decimal = po;
        decimal.is_approximate = nullptr;
        decimal.number_fraction_format = FRACTION_DECIMAL;
        decimal.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
        MathStructure trial(result);
        if (!trial.isNumber() && !(isCall(parsed, FUNCTION_ID_DIFFERENTIATE) && trial.containsUnknowns())) {
            EvaluationOptions numeric = eo;
            numeric.approximation = APPROXIMATION_APPROXIMATE;
            numeric.keep_prefixes = true;
            trial.eval(numeric);
        }
        trial.format(decimal);
        if (result.isMatrix()) {
            std::string unusedExact, unusedDecimal;
            // Compare the same cell structure in each notation. Matrix punctuation and
            // an algebraically equivalent rearrangement do not make Decimal distinct.
            if (trial.isApproximate() || formattedVector(result, decimal, unusedDecimal) !=
                formattedVector(result, po, unusedExact, false)) result_flags |= 128;
        } else if (trial.print(decimal) != display.print(po)) result_flags |= 128;
        c->endTemporaryStopMessages(false);
    }
    if (c->aborted()) {
        if (precise_display) c->setPrecision(precision);
        return nullptr;
    }
    std::string error, warning;
    for (CalculatorMessage *m = c->message(); m; m = c->nextMessage()) {
        if (m->type() == MESSAGE_ERROR && error.empty()) error = m->message();
        if (m->type() == MESSAGE_WARNING && warning.empty()) warning = m->message();
    }
    if (!unit_error.empty()) error = unit_error;
    if (warning.find("No unknown variable/symbol") != std::string::npos && !result.containsType(STRUCT_FUNCTION)) warning.clear();
    if (isCall(parsed, FUNCTION_ID_LIMIT)) warning.clear();
    if (!sanity_warning.empty()) warning = sanity_warning;
    if (!thermalWarning.empty()) warning = thermalWarning;
    if (simplify && warning.empty() && (preserveSymbolic ? !rewriteProgress.matched : parsed.equals(exact)))
        warning = "No supported rewrite found";
    if (rationalize && warning.empty() && (preserveSymbolic || exact.isApproximate() ||
        (!normalizedRadical && (!authoredRadicalDenominator(parsed) || authoredRadicalDenominator(exact)))))
        warning = "No supported rewrite found";
    if (warning.empty() && composite_modulus) warning = "Composite modulus";
    if (warning.empty() && result.isApproximate() && !request.formatted) {
        for (size_t i = 1; i + 1 < from.size(); ++i) {
            if ((from[i] != 'e' && from[i] != 'E') || from[i - 1] < '0' || from[i - 1] > '9') continue;
            const char *digits = from.c_str() + i + 1;
            if (*digits == '-' || *digits == '+') ++digits;
            else if (std::strncmp(digits, "−", strlen("−")) == 0) digits += strlen("−");
            if (std::strtoul(digits, nullptr, 10) >= 1'000'000) {
                warning = "Result lost precision at the calculation limit";
                break;
            }
        }
    }
    if (automaticRounded || (automaticNumber.empty() && (approx || result.isApproximate()))) result_flags |= 1;
    std::string json;
    if (tree) {
        if (isCall(parsed, FUNCTION_ID_DIFFERENTIATE) && display.isMultiplication() && display.size() == 2 &&
            display[0].isAddition() && display[1].isPower()) {
            display.swapChildren(1, 2);
            if (display[1].size() == 2 && display[1][0].isOne()) display[1].swapChildren(1, 2);
        }
        if (!solve_variable.empty()) {
            json = "[\"solutions\",";
            quote(json, solve_variable);
            std::string items, rootsJSON;
            bool rounded = result.isApproximate();
            for (size_t i = 0; i < result.size(); ++i) {
                MathStructure root(result[i]);
                auto options = po;
                bool rootRounded = false;
                options.is_approximate = &rootRounded;
                root.format(options);
                if (i) items += ", ";
                auto text = root.print(options);
                text.erase(std::remove(text.begin(), text.end(), '\''), text.end());
                items += text;
                rounded |= rootRounded;
                rootsJSON += ',';
                write(rootsJSON, root, options);
                rounded |= rootRounded;
            }
            json += rounded ? ",true" : ",false";
            json += rootsJSON;
            answer = solve_variable + (rounded ? " ≈ " : " = ") + items;
            if (rounded) result_flags |= 1;
            if (form == 0 && !rounded) {
                std::string compact;
                c->beginTemporaryStopMessages();
                const auto shown = compactRoots(c, exact, eo, po, compact);
                c->endTemporaryStopMessages(false);
                if (!shown.empty()) {
                    json += ",[\"compact\"," + compact + ']';
                    answer = solve_variable + " = " + shown;
                }
            }
            json += ']';
        } else if (integerForm != IntegerForm::none && integerForm != IntegerForm::boolean) {
            auto integral = po;
            integral.min_exp = EXP_NONE;
            write(json, exact, integral);
        } else if (!complexText.empty()) {
            json = std::move(complexTree);
        } else if (!numberTree.empty()) {
            json = std::move(numberTree);
        } else if (decimalComponents) {
            json = std::move(componentTree);
        } else if (boolean || base_mark || !automaticNumber.empty() || form == 5 && result.isNumber()) {
            json = boolean || base_mark ? "[\"x\"," : "[\"n\",";
            quote(json, answer);
            json += ']';
        } else write(json, display, po, antiderivative || limitCall, nestedCharacteristic || resolvedInterpolation, antiderivative);
    }
    if (!json.empty() && matrixForm == MatrixForm::rref) json = "[\"rref\"," + json + ']';
    if (!json.empty() && matrixForm == MatrixForm::basis)
        json = "[\"basis\"," + std::to_string(basisDimension) + "," + json + ']';
    if (precise_display) c->setPrecision(precision);
    if (decimal_digits && (result_flags & 2) && form == 0) {
        std::string decimal = answer;
        if (radix || po.base != BASE_DECIMAL || factored) {
            PrintOptions plain;
            plain.min_exp = EXP_NONE;
            if (result.isNumber()) decimal = result.number().print(plain);
            else if (exact.isNumber()) decimal = exact.number().print(plain);
        }
        *decimal_digits = static_cast<int>(std::count_if(decimal.begin(), decimal.end(), [](char ch) {
            return ch >= '0' && ch <= '9';
        }));
    }
    if (c->aborted()) return nullptr;
    if (!error.empty()) result_flags |= 4;
    *flags = result_flags | (roman ? 1 << 28 : 0);
    if (!request.conditions.empty() && polynomialZeros < 0) {
        c->beginTemporaryStopMessages();
        domain.visibility(display, request.conditions);
        c->endTemporaryStopMessages(false);
        if (!solveAlternatives.empty())
            for (auto &condition : request.conditions) condition.vanished = true;
        if (result_note.empty()) result_note = visibleDomain(request.conditions);
    }
    if (result_note.empty() && beforeApproximation && !beforeApproximation->isApproximate() && exact.isApproximate())
        result_note = "Evaluated numerically";
    if (!periodParameter.empty()) result_note = periodParameter + " ∈ ℤ";
    else if (evidence && solve_variable.size() && evidence->coverage && std::strcmp(evidence->coverage, "partial") == 0)
        result_note = "Other solutions may exist";
    if (certifiedSpectrum && (result_flags & 1)) {
        if (!result_note.empty()) result_note += "  ·  ";
        result_note += "certified";
    }
    if (note && !result_note.empty()) *note = strdup(result_note.c_str());
    if (message && (!error.empty() || !warning.empty())) *message = strdup((error.empty() ? warning : error).c_str());
    if (tree && !json.empty()) *tree = strdup(json.c_str());
    if (value && !formatOnly && error.empty() && !answer.empty()) {
        auto *retained = new QalcValue{exact, nullptr, nullptr, request.conditions, solve_variable, boolean,
                                       false, integerForm, std::move(bezoutOperands), normalTail, solveAlternatives, periodParameter};
        if (evidence && !solve_variable.empty()) retained->solutionCoverage = evidence->coverage;
        retained->integralError = integral_error;
        retained->exactErf = exactErf;
        retained->matrixForm = matrixForm;
        retained->basisDimension = basisDimension;
        retained->spectrumEstimate = spectrumEstimate;
        retained->certifiedSpectrum = certifiedSpectrum;
        retained->spectrumEnclosures = std::move(spectrumEnclosures);
        retained->distribution = distribution;
        if (evidence) retained->pairedScalar = evidence->pairedScalar;
        retained->antiderivative = antiderivative;
        retained->derivedInteger = derivedInteger;
        retained->authoredAngleUncertainty = evidence && evidence->authoredAngleUncertainty;
        // Preserve the exact expression used to obtain a rounded scalar only
        // when the interval evaluator can bound it independently.
        if (canonical && beforeApproximation && exact.isApproximate() && real && !hasUnit(exact) &&
            solve_variable.empty() && !approximate_binding && !request.approximateInput &&
            retained->pairedScalar == PairedScalar::none && distribution == DistributionResult::none &&
            ComparisonEnclosure(c, false).encloses(*beforeApproximation)) {
            retained->continuedFractionSource = std::make_shared<MathStructure>(std::move(*beforeApproximation));
        }
        *value = retained;
    }
    if (evidence) {
        if (antiderivative) {
            evidence->kind = "antiderivative";
            evidence->antiderivativePolynomial = !exact.containsType(STRUCT_FUNCTION) && exact.isRationalPolynomial();
        }
        evidence->solveAlternatives = solveAlternatives;
        evidence->periodParameter = periodParameter;
        if (normalTail) evidence->normalTail = normalTailText(c, *normalTail, po);
        if (boolean) evidence->kind = "boolean";
        evidence->spectrumEstimate = spectrumEstimate;
        evidence->certifiedSpectrum = certifiedSpectrum;
        evidence->spectrumEnclosure = certifiedSpectrum && exact.isApproximate();
        evidence->estimate |= integral_error >= 0 || spectrumEstimate || distribution == DistributionResult::estimate;
        if (error == "tan is undefined at this angle" || error == "Log base cannot be zero or one" ||
            error.rfind("Division by zero", 0) == 0 || warning.rfind("Division by zero", 0) == 0 ||
            error == "Undefined") evidence->status = QALC_STATUS_UNDEFINED;
    }
    return answer.empty() ? nullptr : strdup(answer.c_str());
}

static char *runEvaluation(QalcRequest *request, const char *expression, int form, int max_decimals,
                           int *flags, int *decimal_digits, char **tree, char **message, char **note, QalcValue **value,
                           EvaluationEvidence *evidence) {
    request->status = QALC_STATUS_OK;
    request->conditions.clear();
    if (qalc_request_cancelled(request)) {
        request->status = QALC_STATUS_STOPPED;
        return nullptr;
    }
    request->deadline = Clock::now() + 30s;
    Calculator *c = shared();
    runtimeFailure = {};
    usedSpectrumEstimate = false;
    usedDistribution = DistributionResult::none;
    usedPairedScalar = false;
    char *answer;
    {
        CalculatorSession session(c, *request);
        bool approximate_binding = request->formatted && request->formatted->exact.isApproximate();
        for (const auto &[name, bound] : request->bindings) approximate_binding |= bound->exact.isApproximate();
        if ((form & 15) == 1) c->setPrecision(std::max(c->getPrecision(), max_decimals + 12));
        answer = evaluate(c, session, expression, form, max_decimals, flags, decimal_digits, tree, message, note, value,
                          approximate_binding, request->previous, evidence);
    }
    const bool discarded = request->status == QALC_STATUS_STOPPED ||
        (request->status == QALC_STATUS_TIMEOUT && !(*flags & (256 | partialWithoutCheckpoint)));
    if (discarded || !runtimeFailure.message.empty()) {
        free(answer);
        answer = nullptr;
        for (char **field : {tree, message, note}) {
            if (field) { free(*field); *field = nullptr; }
        }
        if (value) { qalc_value_destroy(*value); *value = nullptr; }
        if (discarded) *flags = 8;
        else {
            *flags = 4;
            request->status = runtimeFailure.status;
            if (evidence) {
                *evidence = {};
                evidence->status = request->status;
                evidence->coverage = runtimeFailure.coverage;
                if (runtimeFailure.coverage && runtimeFailure.status == QALC_STATUS_OK) evidence->kind = "congruence";
            }
            if (message) *message = strdup(runtimeFailure.message.c_str());
        }
    }
    return answer;
}

// libqalculate recurses while parsing. Give it a larger stack and join before releasing
// the request, bindings and output pointers or starting another calculation.
static bool onCalculatorThread(std::function<void()> work) {
    pthread_attr_t attributes;
    pthread_t thread;
    int error = pthread_attr_init(&attributes);
    if (error == 0) {
        error = pthread_attr_setstacksize(&attributes, size_t(512) << 20);
        if (error == 0) {
            error = pthread_create(&thread, &attributes, [](void *body) -> void * {
                (*static_cast<std::function<void()> *>(body))();
                flint_cleanup();
                return nullptr;
            }, &work);
        }
        pthread_attr_destroy(&attributes);
    }
    if (error != 0) return false;
    pthread_join(thread, nullptr);
    return true;
}

QalcValue *qalc_value_restore(const char *snapshot, QalcRequest *request) {
    QalcValue *value = nullptr;
    if (!onCalculatorThread([&] {
        if (qalc_request_cancelled(request)) return;
        request->deadline = Clock::now() + 30s;
        {
            CalculatorSession session(shared(), *request);
            if (session.running()) value = restoreSnapshot(snapshot, *request);
        }
        if (request->status != QALC_STATUS_OK) {
            delete value;
            value = nullptr;
        }
    })) return nullptr;
    return value;
}

char *qalc_eval(QalcRequest *request, const char *expression, int form, int max_decimals, int *flags, int *decimal_digits,
                char **tree, char **message, char **note, QalcValue **value) {
    *flags = 8;
    if (tree) *tree = nullptr;
    if (message) *message = nullptr;
    if (note) *note = nullptr;
    if (value) *value = nullptr;
    if (decimal_digits) *decimal_digits = 0;
    char *answer = nullptr;
    if (!onCalculatorThread([&] {
        answer = runEvaluation(request, expression, form, max_decimals, flags, decimal_digits, tree, message, note, value, nullptr);
    })) {
        *flags = 4;
        request->status = QALC_STATUS_ERROR;
        if (message) *message = strdup("Couldn't start the calculator");
    }
    return answer;
}

static int legacyOptions(const QalcEvalOptions &options, bool formatting, EvaluationEvidence &evidence) {
    int form = 0;
    switch (options.form_id) {
        case QALC_FORM_EXACT: break;
        case QALC_FORM_DECIMAL: form = 1; break;
        case QALC_FORM_HEX: form = 2; break;
        case QALC_FORM_BINARY: form = 3; break;
        case QALC_FORM_BINARY_WIDTH:
            evidence.numberForm = options.form_id;
            evidence.precision = options.parameter;
            break;
        case QALC_FORM_FACTORED:
            if (formatting) form = 4;
            else {
                evidence.preferred = PolynomialForm::factored;
                if (!(options.mode & QALC_MODE_CANONICAL)) form |= 16;
            }
            break;
        case QALC_FORM_SCIENTIFIC: form = 5; break;
        case QALC_FORM_BASE:
            form = 8;
            if (options.parameter.kind == QALC_PARAMETER_BASE && options.parameter.value >= 2 && options.parameter.value <= 36)
                evidence.radix = options.parameter.value;
            break;
        case QALC_FORM_OCTAL: evidence.radix = 8; break;
        case QALC_FORM_ROMAN: evidence.outputBase = BASE_ROMAN_NUMERALS; break;
        case QALC_FORM_RADIANS:
        case QALC_FORM_DEGREES:
        case QALC_FORM_TURNS:
        case QALC_FORM_DMS: evidence.angleView = options.form_id; break;
        case QALC_FORM_MIXED_UNITS:
            evidence.numberForm = options.form_id;
            if (options.parameter.kind == QALC_PARAMETER_MIXED_UNITS) evidence.mixedUnits = options.parameter.value;
            break;
        case QALC_FORM_RECTANGULAR:
        case QALC_FORM_POLAR:
        case QALC_FORM_EXPONENTIAL: evidence.complexView = options.form_id; break;
        case QALC_FORM_MIXED:
        case QALC_FORM_PERCENT:
        case QALC_FORM_ENGINEERING:
        case QALC_FORM_CONTINUED_FRACTION: evidence.numberForm = options.form_id; break;
        case QALC_FORM_COMBINED: evidence.preferred = PolynomialForm::combined; break;
        case QALC_FORM_EXPANDED:
            evidence.preferred = PolynomialForm::expanded;
            evidence.rewriteView = options.form_id;
            break;
        case QALC_FORM_EXPANDED_TRIG:
        case QALC_FORM_POWER_REDUCED:
        case QALC_FORM_EXPANDED_LOGS:
        case QALC_FORM_DENESTED:
        case QALC_FORM_CONDENSED: evidence.rewriteView = options.form_id; break;
        case QALC_FORM_PARTIAL_FRACTIONS: evidence.preferred = PolynomialForm::apart; break;
        case QALC_FORM_LONG_DIVISION: evidence.preferred = PolynomialForm::division; break;
        case QALC_FORM_AUGMENTED_RREF: evidence.augmentedRREF = true; break;
        case QALC_FORM_COEFFICIENTS: evidence.coefficients = true; break;
        case QALC_FORM_VERTEX: evidence.preferred = PolynomialForm::vertex; break;
        case QALC_FORM_HORNER: evidence.preferred = PolynomialForm::horner; break;
        case QALC_FORM_SERIES: case QALC_FORM_INTERVALS: break;
        case QALC_FORM_INEQUALITY: evidence.inequalityView = true; break;
        case QALC_FORM_COLLECTED:
            evidence.preferred = PolynomialForm::collected;
            if (options.parameter.kind == QALC_PARAMETER_POLYNOMIAL_VARIABLE &&
                options.parameter.value >= 'A' && options.parameter.value <= 'z') {
                std::string variable(1, char(options.parameter.value));
                if (polynomialVariable(variable)) evidence.collectVariable = std::move(variable);
            }
            break;
    }
    if (options.mode & QALC_MODE_FACTOR) form |= 16;
    if (options.mode & QALC_MODE_EXPAND) form |= 32;
    if (options.unit_preview) form |= 64;
    if (options.mode & QALC_MODE_CANONICAL) form |= 128;
    if (options.mode & QALC_MODE_TYPED_FACTORS) form |= 256;
    if (options.mode & QALC_MODE_COMPLEX_ROOTS) form |= 512;
    if (options.mode & QALC_MODE_PLOT) form |= 1024;
    if (options.mode & QALC_MODE_FACTOR_FIELD) form |= 2048;
    if (options.degrees) form |= 4096;
    if (options.mode & QALC_MODE_VALIDATE_XOR) form |= 8192;
    if (options.mode & QALC_MODE_COMPARE) form |= 32768;
    if (options.mode & QALC_MODE_SIMPLIFY) form |= 65536;
    if (options.mode & QALC_MODE_RATIONALIZE) form |= 131072;
    if (options.mode & QALC_MODE_NONREAL_FIELD) form |= 262144;
    return form;
}

static const char *valueKind(const MathStructure &value) {
    if (value.isMatrix()) return "matrix";
    if (hasUnit(value)) return angleQuantity(shared(), value) ? "angle" : "quantity";
    if (value.representsComplex()) return "complex";
    if (!value.isApproximate() && value.isNumber() && value.number().isRational())
        return value.isInteger() ? "integer" : "rational";
    if (value.representsReal() && !value.containsUnknowns()) return "exact-real";
    return "other";
}

static std::string conditionsJSON(const std::vector<polynomial::Condition> &conditions) {
    std::string json = "[";
    for (const auto &condition : conditions) {
        if (json.size() > 1) json += ',';
        std::string text = condition.text;
        for (size_t pos = 0; (pos = text.find('-', pos)) != std::string::npos; pos += strlen("−"))
            text.replace(pos, 1, "−");
        json += "{\"text\":";
        quote(json, text);
        json += condition.vanished ? ",\"vanished\":true" : ",\"vanished\":false";
        if (condition.showExplicitly) json += ",\"showExplicitly\":true";
        json += ",\"predicate\":{\"kind\":";
        if (condition.integerLowerBound) {
            json += "\"integerAtLeast\",\"symbol\":";
            quote(json, condition.symbol);
            json += ",\"value\":";
            quote(json, condition.excluded);
        } else if (condition.symbol.empty()) {
            json += "\"nonzero\",\"expression\":";
            quote(json, condition.expression);
        } else {
            json += "\"notEqual\",\"symbol\":";
            quote(json, condition.symbol);
            json += ",\"value\":";
            quote(json, condition.excluded);
        }
        json += "}}";
    }
    return json + ']';
}

char *qalc_request_conditions(const QalcRequest *request) {
    return request->conditions.empty() ? nullptr : strdup(conditionsJSON(request->conditions).c_str());
}

static void evaluateTyped(QalcRequest *request, const char *expression, const QalcEvalOptions &options, QalcEvalResult *result) {
    EvaluationEvidence evidence;
    if (options.parameter.kind == QALC_PARAMETER_PLACES || options.parameter.kind == QALC_PARAMETER_NEAREST ||
        options.parameter.kind == QALC_PARAMETER_EXACT_DECIMAL)
        evidence.precision = options.parameter;
    if (options.parameter.kind == QALC_PARAMETER_SIGNIFICANT_FIGURES)
        evidence.significantFigures = std::clamp(options.parameter.value, 1, 30);
    const int form = legacyOptions(options, request->formatted && !request->formatted->algebra, evidence);
    const int places = std::clamp(options.parameter.kind == QALC_PARAMETER_PLACES
        ? options.parameter.value : options.max_decimals, 0, 30);
    int flags = 8, digits = 0;
    char *note = nullptr;
    QalcValue *value = nullptr;
    result->text = runEvaluation(request, expression, form, places, &flags, &digits, &result->tree_json,
                                 &result->message, &note, &value, &evidence);
    result->status_code = request->status == QALC_STATUS_STOPPED || request->status == QALC_STATUS_TIMEOUT
        ? request->status : (flags & 8) ? QALC_STATUS_TIMEOUT
        : evidence.status != QALC_STATUS_OK ? evidence.status
        : (flags & 4) && !evidence.coverage ? QALC_STATUS_ERROR : QALC_STATUS_OK;
    if (flags & 256) result->checkpoint = value;
    else if (result->status_code == QALC_STATUS_OK) result->value = value;
    else qalc_value_destroy(value);

    const auto *retained = request->formatted ? request->formatted : result->value;
    const auto *integerForm = retained ? integerFormName(retained->integerForm) : nullptr;
    const auto matrixForm = retained ? retained->matrixForm : MatrixForm::none;
    const bool taggedMatrix = matrixForm == MatrixForm::rref || matrixForm == MatrixForm::basis || matrixForm == MatrixForm::residues;
    const bool characteristic = retained && retained->characteristic;
    const char *kind = evidence.kind ? evidence.kind : characteristic ? "polynomial" : integerForm ? integerForm
        : taggedMatrix ? "matrix" : retained ? (evidence.rectangular ? "complex" : valueKind(retained->exact)) : "other";
    const char *fidelity = evidence.estimate ? "estimate" : evidence.spectrumEnclosure ? "enclosure"
        : retained && (retained->exact.isApproximate() || (retained->lineFit && retained->lineFit->approximate()))
            ? "rounded" : "exact";
    std::string json = "{\"kind\":";
    quote(json, kind);
    if (evidence.affineSystem) json += ",\"affineSystem\":true";
    if (evidence.antiderivativePolynomial) json += ",\"antiderivativePolynomial\":true";
    if (evidence.sameClosedSumForms) json += ",\"sameClosedSumForms\":true";
    if (evidence.certifiedSpectrum) json += ",\"certifiedSpectrum\":true";
    if (retained && retained->continuedFractionSource) json += ",\"certifiableContinuedFraction\":true";
    if (retained && retained->exactErf) json += ",\"exactErf\":true";
    if (retained && retained->integralError >= 0 && std::isfinite(retained->integralError)) {
        std::ostringstream error;
        error.imbue(std::locale::classic());
        error << std::setprecision(4) << retained->integralError;
        json += ",\"estimatedError\":";
        quote(json, error.str());
    }
    if (characteristic) json += ",\"characteristicPolynomial\":true";
    if (!evidence.collectVariable.empty()) {
        json += ",\"collectVariable\":";
        quote(json, evidence.collectVariable);
    }
    if (const auto *form = matrixFormName(matrixForm)) {
        json += ",\"matrixForm\":";
        quote(json, form);
    }
    if (integerForm) {
        json += ",\"integerForm\":";
        quote(json, integerForm);
        if (retained->integerForm == IntegerForm::bezout) {
            json += ",\"bezoutOperands\":[";
            quote(json, retained->bezoutOperands[0]);
            json += ',';
            quote(json, retained->bezoutOperands[1]);
            json += ']';
        }
    }
    json += ",\"retainedFidelity\":";
    quote(json, fidelity);
    json += ",\"displayFidelity\":";
    quote(json, evidence.estimate ? "estimate" : (flags & 1) ? "rounded" : fidelity);
    json += ",\"coverage\":";
    if (evidence.coverage) quote(json, evidence.coverage);
    else if (result->status_code == QALC_STATUS_OK && result->text && !evidence.spectrumEstimate &&
             std::strcmp(kind, "solutions") != 0)
        quote(json, "complete");
    else json += "null";
    if (evidence.rootBracket) {
        json += ",\"bracketedSolve\":true,\"searchLower\":";
        quote(json, evidence.rootBracket->lower);
        json += ",\"searchUpper\":";
        quote(json, evidence.rootBracket->upper);
        json += ",\"bracketLowerTree\":";
        quote(json, evidence.rootBracket->lowerTree);
        json += ",\"bracketUpperTree\":";
        quote(json, evidence.rootBracket->upperTree);
        if (!evidence.rootBracket->errorBound.empty()) {
            json += ",\"retainedRootErrorBound\":";
            quote(json, evidence.rootBracket->errorBound);
        }
    } else if (evidence.coverage && std::strcmp(evidence.coverage, "searched") == 0)
        json += ",\"searchLower\":\"" + std::to_string(-rootRange) + "\",\"searchUpper\":\"" + std::to_string(rootRange) + "\"";
    if (!evidence.periodParameter.empty()) {
        json += ",\"periodParameter\":";
        quote(json, evidence.periodParameter);
    }
    if (evidence.complexRetry) json += ",\"complexRetry\":true";
    if (!evidence.solveAlternatives.empty()) {
        json += ",\"solveAlternatives\":[";
        for (size_t i = 0; i < evidence.solveAlternatives.size(); ++i) {
            if (i) json += ',';
            quote(json, evidence.solveAlternatives[i]);
        }
        json += ']';
    }
    if (!evidence.measurementID.empty()) {
        json += R"(,"measurement":{"id":)";
        quote(json, evidence.measurementID);
        json += R"(,"uncertainty":)";
        quote(json, evidence.measurementUncertainty);
        json += R"(,"copy":)";
        quote(json, evidence.measurementCopy);
        json += '}';
    }
    json += R"(,"conditions":)" + conditionsJSON(request->conditions);
    json += ",\"decimalDigits\":" + std::to_string(digits);
    json += evidence.measurementDecimal ? ",\"measurementDecimal\":true" : ",\"measurementDecimal\":false";
    if (evidence.statistics) json += ",\"statistics\":true";
    if (evidence.pairedScalar != PairedScalar::none) json += ",\"pairedScalar\":true";
    if (evidence.pairedScalar == PairedScalar::geometry) json += ",\"pairedGeometry\":true";
    json += evidence.conversion ? ",\"conversion\":true" : ",\"conversion\":false";
    json += evidence.authoredConstant ? ",\"authoredConstant\":true" : ",\"authoredConstant\":false";
    json += evidence.authoredUncertainty ? ",\"authoredUncertainty\":true" : ",\"authoredUncertainty\":false";
    json += evidence.roundDecimal ? ",\"roundDecimal\":true" : ",\"roundDecimal\":false";
    json += evidence.roundedToZero ? ",\"roundedToZero\":true" : ",\"roundedToZero\":false";
    if (!evidence.normalTail.empty()) {
        json += ",\"normalTail\":";
        quote(json, evidence.normalTail);
    }
    if (retained && retained->distribution != DistributionResult::none) json += ",\"distribution\":true";
    json += ",\"offers\":{";
    auto offer = [&](const char *name, bool available) {
        quote(json, name);
        json += available ? ":true," : ":false,";
    };
    if (evidence.mixedFamily) json += "\"mixedFamily\":" + std::to_string(evidence.mixedFamily) + ',';
    offer("integer", flags & 2);
    if (evidence.derivedInteger) offer("derivedInteger", true);
    if (std::strcmp(kind, "angle") == 0) {
        offer("dms", evidence.dmsAvailable);
        offer("dmsEquivalent", evidence.dmsEquivalent);
    }
    offer("rectangular", evidence.rectangular);
    offer("phaseEligible", evidence.phaseEligible);
    offer("hasUnits", flags & 16);
    offer("isReal", flags & 32);
    offer("canFactor", flags & 64);
    offer("hasDistinctDecimal", flags & 128);
    offer("isAlgebra", flags & 512);
    offer("roman", flags & (1 << 28));
    offer("mixed", retained && mixedEligible(retained->exact));
    const auto &views = evidence.polynomialViews;
    offer("vertex", views.vertex);
    offer("horner", views.horner);
    offer("collected", views.collected);
    offer("sameVertex", views.sameVertex);
    offer("sameHorner", views.sameHorner);
    offer("sameCollected", views.sameCollected);
    json += "\"rewrites\":" + std::to_string(evidence.rewriteOffers) + ',';
    if (std::strcmp(kind, "rational") == 0 && retained && retained->exact.isNumber()) {
        const auto &n = retained->exact.number().internalRational();
        if (mpz_popcount(mpq_denref(n)) == 1) {
            offer("binaryFraction", radixFractionFits(mpq_numref(n), mpq_denref(n), 2));
            offer("octalFraction", radixFractionFits(mpq_numref(n), mpq_denref(n), 8));
            offer("hexFraction", radixFractionFits(mpq_numref(n), mpq_denref(n), 16));
        }
    }
    const char *algebraForms[] = {"combined", "factored", "expanded", "partial-fractions", "long-division"};
    const char *displayed = nullptr;
    json += "\"algebraForms\":[";
    bool first = true;
    for (unsigned i = 0; i < std::size(algebraForms); ++i) {
        if (unsigned((flags >> 15) & 7) == i + 1) displayed = algebraForms[i];
        if (!(flags & (1 << (10 + i)))) continue;
        if (!first) json += ',';
        quote(json, algebraForms[i]);
        first = false;
    }
    if (evidence.polynomialView == PolynomialForm::vertex) displayed = "vertex";
    if (evidence.polynomialView == PolynomialForm::horner) displayed = "horner";
    if (evidence.polynomialView == PolynomialForm::collected) displayed = "collected";
    json += "],\"algebraForm\":";
    if (displayed) quote(json, displayed);
    else json += "null";
    json += ",\"equivalentAlgebra\":" + std::to_string((flags >> 18) & 31);
    json += ",\"deferredAlgebra\":" + std::to_string((flags >> 23) & 31);
    if (!evidence.condensedRequirement.empty()) {
        json += ",\"condensedRequirement\":";
        quote(json, evidence.condensedRequirement);
    }
    if (!evidence.expandedLogsRequirement.empty()) {
        json += ",\"expandedLogsRequirement\":";
        quote(json, evidence.expandedLogsRequirement);
    }
    json += "},\"note\":";
    if (note) quote(json, note);
    else json += "null";
    free(note);
    json += '}';
    result->metadata_json = strdup(json.c_str());
}

static void runTypedOnWorker(QalcRequest *request, const char *expression, const QalcEvalOptions &options,
                             QalcEvalResult *result) {
    if (!onCalculatorThread([&] { evaluateTyped(request, expression, options, result); })) {
        result->status_code = QALC_STATUS_ERROR;
        result->message = strdup("Couldn't start the calculator");
    }
}

void qalc_evaluate(QalcRequest *request, const char *expression, const QalcEvalOptions *options, QalcEvalResult *result) {
    qalc_eval_result_clear(result);
    runTypedOnWorker(request, expression, *options, result);
}

void qalc_format(QalcRequest *request, const QalcValue *value, const QalcFormatOptions *options, QalcEvalResult *result) {
    const bool algebraForm = options->form_id == QALC_FORM_COMBINED ||
        options->form_id == QALC_FORM_PARTIAL_FRACTIONS || options->form_id == QALC_FORM_LONG_DIVISION ||
        options->form_id == QALC_FORM_VERTEX || options->form_id == QALC_FORM_HORNER || options->form_id == QALC_FORM_COLLECTED;
    const bool invalidBase = options->form_id == QALC_FORM_BASE &&
        (options->parameter.kind != QALC_PARAMETER_BASE || options->parameter.value < 2 || options->parameter.value > 36);
    if ((algebraForm && !value->algebra) || invalidBase) {
        qalc_eval_result_clear(result);
        result->status_code = QALC_STATUS_UNSUPPORTED;
        result->message = strdup("This form cannot format a retained value");
        return;
    }
    const auto *previous = request->formatted;
    request->formatted = value;
    QalcEvalResult formatted{};
    runTypedOnWorker(request, "", *options, &formatted);
    request->formatted = previous;
    qalc_eval_result_clear(result);
    *result = formatted;
}

void qalc_eval_result_clear(QalcEvalResult *result) {
    qalc_value_destroy(result->value);
    qalc_value_destroy(result->checkpoint);
    free(result->text);
    free(result->tree_json);
    free(result->metadata_json);
    free(result->message);
    *result = {};
}

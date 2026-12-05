#pragma once

#include <gmpxx.h>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace polynomial {
enum class Form { automatic, combined = 9, factored, expanded, apart, division,
                  gcd, lcm, quotient, remainder, divrem, zeros, vertex, horner, collected, coefficients };

struct Views {
    bool vertex = false, horner = false, collected = false;
    bool sameVertex = false, sameHorner = false, sameCollected = false;
};

struct Expression {
    char operation;
    std::string atom;
    std::vector<Expression> children;

    bool operator==(const Expression &other) const {
        return operation == other.operation && atom == other.atom && children == other.children;
    }
};

struct Condition {
    std::string expression, text, symbol, excluded;
    bool vanished = true;
    bool integerLowerBound = false;
    bool showExplicitly = false;
};

struct HornerStep {
    std::string factor, offset;
};

struct Result {
    std::string display, value, note, error, rootVariable;
    std::string collectVariable;
    std::vector<std::string> coefficients;
    std::string hornerStart;
    std::vector<HornerStep> hornerSteps;
    Views views;
    std::vector<Condition> conditions;
    unsigned forms = 0;
    unsigned equivalentForms = 0, deferredForms = 0;
    int realZeros = -1, distinctZeros = -1;
    Form form = Form::automatic;
};

Result evaluate(const std::vector<Expression> &arguments, const std::vector<std::string> &variables, Form form,
                Form preferred = Form::automatic, const std::string &variable = {});

constexpr unsigned realSetDegreeLimit = 16;
constexpr unsigned realSetGuardLimit = 32;
constexpr unsigned realSetEndpointLimit = (realSetGuardLimit + 2) * realSetDegreeLimit;
enum class Relation { domain, less, lessEqual, greater, greaterEqual, notEqual };

struct RealRoot {
    std::vector<mpz_class> coefficients; // Ascending powers of the primitive irreducible factor.
    unsigned index;                      // One-based among this factor's real roots, in increasing order.
};

struct Interval {
    int lower, upper; // -1 denotes the unbounded end.
    bool closedLower, closedUpper;
};

struct RealSet {
    enum class Status { ok, tooLarge, unproved, nowhereDefined } status = Status::ok;
    std::vector<RealRoot> roots;
    std::vector<Interval> intervals;
    std::vector<Condition> conditions;
};

RealSet realSet(const Expression &expression, const std::vector<std::string> &variables, Relation relation);

struct Limit {
    enum class Kind { finite, positiveInfinity, negativeInfinity, differentSides, nowhereDefined, tooLarge } kind;
    mpq_class value = 0;
};

// An absent point denotes either infinity. Direction is -1 from the left
// (or at negative infinity), 1 from the right, and 0 for both finite sides.
Limit rationalLimit(const Expression &expression, const std::string &variable,
                    const std::optional<mpq_class> &point, int direction);

constexpr size_t interpolationPointLimit = 32;
using Point = std::pair<mpq_class, mpq_class>;
struct Interpolation {
    enum class Status { ok, tooLarge, verificationFailed } status = Status::ok;
    std::vector<mpq_class> coefficients;
};

// The bridge supplies bounded, nonempty points with distinct abscissas.
Interpolation interpolate(const std::vector<Point> &points);

constexpr unsigned taylorOrderLimit = 32;
constexpr unsigned closedSumDegreeLimit = 16;
struct CalculusPolynomial {
    enum class Status { ok, nonanalytic, unsupported, tooLarge } status = Status::ok;
    std::vector<mpq_class> coefficients; // Ascending powers.
    std::string factored; // For a closed sum only.
};

CalculusPolynomial taylor(const Expression &expression, const mpq_class &center, unsigned order);
CalculusPolynomial closedSum(const Expression &expression, const mpz_class &lower);
bool matchesClosedSum(const Expression &factored, const std::vector<mpq_class> &coefficients, const mpq_class &lower);
}

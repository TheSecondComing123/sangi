#pragma once

#include <gmpxx.h>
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

constexpr size_t interpolationPointLimit = 32;
using Point = std::pair<mpq_class, mpq_class>;
struct Interpolation {
    enum class Status { ok, tooLarge, verificationFailed } status = Status::ok;
    std::vector<mpq_class> coefficients;
};

// The bridge supplies bounded, nonempty points with distinct abscissas.
Interpolation interpolate(const std::vector<Point> &points);
}

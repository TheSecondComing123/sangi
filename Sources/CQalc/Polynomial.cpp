#include "Polynomial.hpp"
#include <gmpxx.h>
#include <flint/fmpq.h>
#include <flint/fmpq_poly.h>
#include <flint/fmpz_mpoly_factor.h>
#include <flint/fmpz_mpoly_q.h>
#include <flint/fmpz_poly.h>
#include <algorithm>
#include <array>
#include <set>
#include <stdexcept>
#include <utility>

namespace polynomial {
namespace {
constexpr slong degreeLimit = 128;
constexpr slong termLimit = 256;
struct UnsupportedExponent {};

struct Context {
    fmpz_mpoly_ctx_t value;
    explicit Context(slong variables) { fmpz_mpoly_ctx_init(value, std::max<slong>(1, variables), ORD_DEGLEX); }
    ~Context() { fmpz_mpoly_ctx_clear(value); }
};

struct Rational {
    const fmpz_mpoly_ctx_struct *context;
    fmpz_mpoly_q_t value;
    explicit Rational(const Context &context) : context(context.value) { fmpz_mpoly_q_init(value, this->context); }
    Rational(Rational &&other) : context(other.context) {
        fmpz_mpoly_q_init(value, context);
        std::swap(*value, *other.value);
    }
    ~Rational() { fmpz_mpoly_q_clear(value, context); }
    fmpz_mpoly_struct *num() { return fmpz_mpoly_q_numref(value); }
    fmpz_mpoly_struct *den() { return fmpz_mpoly_q_denref(value); }
    const fmpz_mpoly_struct *num() const { return fmpz_mpoly_q_numref(value); }
    const fmpz_mpoly_struct *den() const { return fmpz_mpoly_q_denref(value); }
};

struct Factors {
    const fmpz_mpoly_ctx_struct *context;
    fmpz_mpoly_factor_t value;
    bool complete;
    Factors(const fmpz_mpoly_struct *p, const Context &context) : context(context.value) {
        fmpz_mpoly_factor_init(value, this->context);
        complete = fmpz_mpoly_factor(value, p, this->context);
    }
    ~Factors() { fmpz_mpoly_factor_clear(value, context); }
};

struct Univariate {
    fmpq_poly_t value;
    Univariate() { fmpq_poly_init(value); }
    Univariate(const Univariate &) = delete;
    ~Univariate() { fmpq_poly_clear(value); }
};

static void tooLarge() { throw std::runtime_error("Polynomial exceeds the exact algebra size limit"); }
static std::string takeString(char *text) {
    std::string value(text);
    flint_free(text);
    return value;
}
static std::string ratio(const std::string &numerator, const std::string &denominator) {
    if (denominator == "1") return numerator;
    if (numerator == "0") return numerator;
    return "(" + numerator + ")/(" + denominator + ")";
}
static void appendSum(std::string &sum, const std::string &term) {
    if (term == "0") return;
    if (!sum.empty() && term.front() != '-') sum += '+';
    sum += term;
}

static unsigned offer(Form form) { return 1u << (int(form) - int(Form::combined)); }

class Algebra {
    const std::vector<std::string> &variables;
    Context context;
    std::vector<const char *> names;
    std::vector<std::string> guards;
    bool hadVariableDenominator = false;

    slong degree(const fmpz_mpoly_struct *p) const {
        return std::max<slong>(0, fmpz_mpoly_total_degree_si(p, context.value));
    }
    bool constant(const fmpz_mpoly_struct *p) const {
        return fmpz_mpoly_is_fmpz(p, context.value);
    }
    bool zero(const Rational &r) const { return fmpz_mpoly_q_is_zero(r.value, context.value); }
    std::string print(const fmpz_mpoly_struct *p) {
        return takeString(fmpz_mpoly_get_str_pretty(p, names.data(), context.value));
    }
    std::string print(const Univariate &p) const {
        std::string output;
        fmpq_t coefficient;
        fmpq_init(coefficient);
        for (slong i = fmpq_poly_degree(p.value); i >= 0; --i) {
            fmpq_poly_get_coeff_fmpq(coefficient, p.value, i);
            if (fmpq_is_zero(coefficient)) continue;
            const bool negative = fmpq_sgn(coefficient) < 0;
            if (negative) fmpq_neg(coefficient, coefficient);
            std::string term = negative ? "-" : "";
            if (i == 0 || !fmpq_is_one(coefficient)) {
                const auto text = takeString(fmpq_get_str(nullptr, 10, coefficient));
                term += i > 0 && !fmpz_is_one(fmpq_denref(coefficient)) ? "(" + text + ")" : text;
                if (i > 0) term += '*';
            }
            if (i > 0) term += names[0];
            if (i > 1) term += "^" + std::to_string(i);
            appendSum(output, term);
        }
        fmpq_clear(coefficient);
        return output.empty() ? "0" : output;
    }
    std::string termFraction(Univariate &numerator, std::string denominator) const {
        const bool negative = fmpz_sgn(fmpq_poly_numref(numerator.value) + fmpq_poly_degree(numerator.value)) < 0;
        if (negative) fmpq_poly_neg(numerator.value, numerator.value);
        const auto *scale = fmpq_poly_denref(numerator.value);
        if (!fmpz_is_one(scale)) {
            denominator = takeString(fmpz_get_str(nullptr, 10, scale)) + "*(" + denominator + ")";
            fmpz_one(fmpq_poly_denref(numerator.value));
        }
        return (negative ? "-" : "") + ratio(print(numerator), denominator);
    }

    void bound(const fmpz_mpoly_struct *p) const {
        if (degree(p) > degreeLimit || p->length > termLimit || std::abs(fmpz_mpoly_max_bits(p)) > 4096) tooLarge();
    }
    void boundProduct(const fmpz_mpoly_struct *a, const fmpz_mpoly_struct *b) const {
        if (degree(a) + degree(b) > degreeLimit || a->length * b->length > 8192) tooLarge();
    }
    void addGuard(const std::string &guard) {
        if (std::find(guards.begin(), guards.end(), guard) == guards.end()) guards.push_back(guard);
        if (guards.size() > 32) tooLarge();
    }
    void requireNonzero(const Rational &r) {
        if (zero(r)) throw std::runtime_error("Division by zero");
        if (!constant(r.num())) {
            hadVariableDenominator = true;
            Factors factors(r.num(), context);
            if (factors.complete) {
                std::vector<std::string> divisors;
                for (slong i = 0; i < factors.value->num; ++i) divisors.push_back(print(factors.value->poly + i));
                std::sort(divisors.begin(), divisors.end());
                for (const auto &divisor : divisors) addGuard(divisor);
            } else addGuard(print(r.num()));
        }
    }
    bool guardZeroPowers = false;

    Rational read(const Expression &e) {
        Rational out(context);
        switch (e.operation) {
            case 'n': {
                const mpq_class number(e.atom);
                fmpq_t q;
                fmpq_init(q);
                fmpq_set_mpq(q, number.get_mpq_t());
                fmpz_mpoly_q_set_fmpq(out.value, q, context.value);
                fmpq_clear(q);
                return out;
            }
            case 'v':
                fmpz_mpoly_q_gen(out.value, std::find(variables.begin(), variables.end(), e.atom) - variables.begin(), context.value);
                return out;
            case 'r': // Session value plus its original nonzero conditions.
                for (size_t i = 1; i < e.children.size(); ++i) requireNonzero(read(e.children[i]));
                return read(e.children[0]);
            case 'c': {
                auto operand = read(e.children[0]);
                if (!constant(operand.den())) throw std::runtime_error("Collected needs a polynomial");
                if (e.atom.empty() && !constant(operand.num()) && singleVariable(operand).empty())
                    throw std::runtime_error("Choose a variable for collect");
                return operand;
            }
            case '^': {
                auto base = read(e.children[0]);
                const auto exponent = read(e.children[1]);
                if (!constant(exponent.num()) || !fmpz_mpoly_is_one(exponent.den(), context.value))
                    throw UnsupportedExponent{};
                fmpz_t integer;
                fmpz_init(integer);
                fmpz_mpoly_get_fmpz(integer, exponent.num(), context.value);
                const bool fits = fmpz_fits_si(integer);
                const auto power = fits ? fmpz_get_si(integer) : 0;
                fmpz_clear(integer);
                if (!fits || power < -degreeLimit || power > degreeLimit) tooLarge();
                if (power < 0) requireNonzero(base);
                if (power == 0) {
                    if (zero(base)) throw std::runtime_error("Undefined");
                    if (guardZeroPowers) requireNonzero(base);
                }
                const auto count = static_cast<ulong>(std::abs(power));
                if (degree(base.num()) * count > degreeLimit || degree(base.den()) * count > degreeLimit ||
                    std::abs(fmpz_mpoly_max_bits(base.num())) * count > 4096 ||
                    std::abs(fmpz_mpoly_max_bits(base.den())) * count > 4096) tooLarge();
                if (variables.size() > 1 && count > 1 &&
                    (base.num()->length > 1 || base.den()->length > 1) && count > 24) tooLarge();
                // Squaring incrementally keeps sparse multivariate expansion within the term budget.
                fmpz_mpoly_q_one(out.value, context.value);
                for (ulong n = count; n;) {
                    if (n & 1) multiply(out, base);
                    n >>= 1;
                    if (n) multiply(base, base);
                }
                if (power < 0) fmpz_mpoly_q_inv(out.value, out.value, context.value);
                return out;
            }
            default: break;
        }

        auto first = read(e.children[0]);
        if (e.operation == '-') {
            fmpz_mpoly_q_neg(first.value, first.value, context.value);
            return first;
        }
        for (size_t i = 1; i < e.children.size(); ++i) {
            auto next = read(e.children[i]);
            if (e.operation == '/') {
                requireNonzero(next);
                fmpz_mpoly_q_inv(next.value, next.value, context.value);
            }
            if (e.operation == '+') {
                boundProduct(first.num(), next.den());
                boundProduct(first.den(), next.num());
                boundProduct(first.den(), next.den());
                fmpz_mpoly_q_add(first.value, first.value, next.value, context.value);
                bound(first.num());
                bound(first.den());
            } else multiply(first, next);
        }
        return first;
    }

    void multiply(Rational &a, const Rational &b) const {
        boundProduct(a.num(), b.num());
        boundProduct(a.den(), b.den());
        fmpz_mpoly_q_mul(a.value, a.value, b.value, context.value);
        bound(a.num());
        bound(a.den());
    }
    std::string factored(const fmpz_mpoly_struct *p) {
        if (constant(p)) return print(p);
        Factors factors(p, context);
        if (!factors.complete) throw std::runtime_error("Couldn’t factor this polynomial over Q");
        auto coefficient = takeString(fmpz_get_str(nullptr, 10, factors.value->constant));
        std::vector<slong> order;
        for (slong i = 0; i < factors.value->num; ++i) order.push_back(i);
        std::sort(order.begin(), order.end(), [&](slong a, slong b) {
            const auto *left = factors.value->poly + a, *right = factors.value->poly + b;
            if (variables.size() == 1) {
                const bool leftMonomial = fmpz_mpoly_is_gen(left, 0, context.value);
                const bool rightMonomial = fmpz_mpoly_is_gen(right, 0, context.value);
                if (leftMonomial != rightMonomial) return !leftMonomial;
            }
            if (degree(left) != degree(right)) return degree(left) < degree(right);
            return fmpz_mpoly_cmp(left, right, context.value) < 0;
        });
        if (order.size() == 1 && fmpz_mpoly_factor_get_exp_si(factors.value, order[0], context.value) == 1 && coefficient == "1")
            return print(factors.value->poly + order[0]);
        std::string out = coefficient == "1" ? "" : coefficient == "-1" ? "-" : coefficient;
        for (const slong i : order) {
            if (!out.empty() && out != "-") out += '*';
            out += "(" + print(factors.value->poly + i) + ")";
            const auto exponent = fmpz_mpoly_factor_get_exp_si(factors.value, i, context.value);
            if (exponent > 1) out += "^" + std::to_string(exponent);
        }
        return out;
    }

    // For primitive linear polynomials and irreducible primitive quadratics,
    // factored() emits exactly the expanded text. Check only bounded cases.
    bool unchangedByFactoring(const fmpz_mpoly_struct *p) const {
        if (constant(p)) return true;
        const auto d = degree(p);
        if (d > 2 || (d == 2 && variables.size() != 1) ||
            fmpz_sgn(fmpz_mpoly_leadcoeff(p)) <= 0) return false;
        fmpz_t content;
        fmpz_init(content);
        for (slong i = 0; i < p->length && !fmpz_is_one(content); ++i)
            fmpz_gcd(content, content, p->coeffs + i);
        const bool primitive = fmpz_is_one(content);
        fmpz_clear(content);
        if (!primitive || d == 1) return primitive;
        fmpz_poly_t z;
        fmpz_poly_init(z);
        const bool univariate = fmpz_mpoly_get_fmpz_poly(z, p, 0, context.value);
        fmpz_t discriminant;
        fmpz_init(discriminant);
        if (univariate) {
            fmpz_mul(discriminant, z->coeffs + 2, z->coeffs);
            fmpz_mul_2exp(discriminant, discriminant, 2);
            fmpz_neg(discriminant, discriminant);
            fmpz_addmul(discriminant, z->coeffs + 1, z->coeffs + 1);
        }
        const bool irreducible = univariate &&
            (fmpz_sgn(discriminant) < 0 || !fmpz_is_square(discriminant));
        fmpz_clear(discriminant);
        fmpz_poly_clear(z);
        return irreducible;
    }

    void univariate(Univariate &q, const fmpz_mpoly_struct *p) const {
        fmpz_poly_t z;
        fmpz_poly_init(z);
        const bool ok = fmpz_mpoly_get_fmpz_poly(z, p, 0, context.value);
        if (ok) fmpq_poly_set_fmpz_poly(q.value, z);
        fmpz_poly_clear(z);
        if (!ok) throw std::runtime_error("This operation needs one variable");
    }
    void univariate(Univariate &q, const Rational &r) const {
        univariate(q, r.num());
        if (!constant(r.den())) throw std::runtime_error("Polynomial division needs polynomial operands");
        fmpz_t scale;
        fmpz_init(scale);
        fmpz_mpoly_get_fmpz(scale, r.den(), context.value);
        fmpq_poly_scalar_div_fmpz(q.value, q.value, scale);
        fmpz_clear(scale);
    }

    static std::string powerOf(const std::string &name, slong exponent) {
        return exponent == 1 ? name : name + "^" + std::to_string(exponent);
    }

    // Work on the canonical terms. A variable appearing only in an original
    // denominator (or in terms that cancel) is not a polynomial indeterminate.
    std::string singleVariable(const Rational &r) const {
        std::string name;
        for (size_t i = 0; i < variables.size(); ++i) {
            if (fmpz_mpoly_degree_si(r.num(), i, context.value) <= 0) continue;
            if (!name.empty()) return {};
            name = variables[i];
        }
        return name;
    }

    size_t variableIndex(const std::string &name) const {
        return std::find(variables.begin(), variables.end(), name) - variables.begin();
    }

    bool vertexMatchesFactors(const Rational &r, size_t index) const {
        const fmpz zero = 0;
        const fmpz *a = r.num()->coeffs, *b = &zero, *c = &zero;
        for (slong i = 1; i < r.num()->length; ++i) {
            const auto exponent = fmpz_mpoly_get_term_var_exp_si(r.num(), i, index, context.value);
            if (exponent == 1) b = r.num()->coeffs + i;
            else c = r.num()->coeffs + i;
        }
        fmpz_t discriminant, twiceA;
        fmpz_init(discriminant);
        fmpz_init(twiceA);
        fmpz_mul(discriminant, a, c);
        fmpz_mul_2exp(discriminant, discriminant, 2);
        fmpz_submul(discriminant, b, b);
        fmpz_mul_si(twiceA, a, 2);
        const bool same = fmpz_is_zero(discriminant) && fmpz_divisible(b, twiceA);
        fmpz_clear(twiceA);
        fmpz_clear(discriminant);
        return same;
    }

    Views viewOffers(const Rational &r, const std::string &single, const std::string &collected) const {
        if (!constant(r.den())) return {};
        const bool integral = fmpz_mpoly_is_one(r.den(), context.value);
        Views views;
        views.collected = !collected.empty();
        const auto index = variableIndex(collected);
        views.sameCollected = integral && (collected == single ||
            (views.collected && (index == variables.size() || fmpz_mpoly_degree_si(r.num(), index, context.value) <= 0)));
        if (!single.empty()) {
            views.vertex = degree(r.num()) == 2;
            views.horner = true;
            views.sameHorner = integral && (r.num()->length == 1 ||
                (r.num()->length == 2 &&
                    fmpz_mpoly_get_term_var_exp_si(r.num(), 1, variableIndex(single), context.value) == 0));
            views.sameVertex = views.vertex && integral &&
                (views.sameHorner || vertexMatchesFactors(r, variableIndex(single)));
        }
        return views;
    }

    std::vector<Rational> group(const Rational &r, const std::string &variable) const {
        const auto index = variableIndex(variable);
        const slong highest = index == variables.size() ? 0
            : std::max<slong>(0, fmpz_mpoly_degree_si(r.num(), index, context.value));
        std::vector<Rational> groups;
        groups.reserve(highest + 1);
        for (slong i = 0; i <= highest; ++i) groups.emplace_back(context);
        for (slong term = 0; term < r.num()->length; ++term) {
            std::array<ulong, 4> powers{};
            fmpz_mpoly_get_term_exp_ui(powers.data(), r.num(), term, context.value);
            const auto exponent = index == variables.size() ? 0 : powers[index];
            if (index < variables.size()) powers[index] = 0;
            // Removing the same power from each term of a group preserves term order.
            fmpz_mpoly_push_term_fmpz_ui(groups[exponent].num(), r.num()->coeffs + term, powers.data(), context.value);
        }
        for (auto &coefficient : groups) {
            fmpz_mpoly_set(coefficient.den(), r.den(), context.value);
            fmpz_mpoly_q_canonicalise(coefficient.value, context.value);
        }
        return groups;
    }

    std::string groupedTerm(const Rational &coefficient, const std::string &power) {
        if (power.empty() && fmpz_mpoly_is_one(coefficient.den(), context.value)) return print(coefficient.num());
        const bool negative = fmpz_sgn(fmpz_mpoly_leadcoeff(coefficient.num())) < 0;
        Rational magnitude(context);
        if (negative) fmpz_mpoly_q_neg(magnitude.value, coefficient.value, context.value);
        const auto &positive = negative ? magnitude : coefficient;
        std::string term = negative ? "-" : "";
        if (power.empty()) return term + ratio(print(positive.num()), print(positive.den()));
        if (fmpz_mpoly_q_is_one(positive.value, context.value)) return term + power;
        if (positive.num()->length > 1 && fmpz_mpoly_is_one(positive.den(), context.value))
            term += "(" + print(positive.num()) + ")";
        else term += ratio(print(positive.num()), print(positive.den()));
        return term + "*" + power;
    }

    std::string vertex(const Rational &r, const std::string &name) {
        const auto groups = group(r, name);
        auto number = [&](size_t i) {
            return mpq_class(print(groups[i].num()) + "/" + print(groups[i].den()));
        };
        const mpq_class a = number(2), b = number(1), c = number(0);
        const mpq_class shift = b / (2 * a), offset = c - a * shift * shift;
        std::string base = name;
        if (shift != 0) {
            appendSum(base, shift.get_str());
            base = "(" + base + ")";
        }
        const auto leading = a == 1 ? std::string() : a == -1 ? "-" :
            (a.get_den() == 1 ? a.get_str() : "(" + a.get_str() + ")") + "*";
        auto result = leading + base + "^2";
        appendSum(result, offset.get_str());
        return result;
    }

    void polynomialView(const Rational &r, Result &result, Form form, const std::string &name) {
        if (form == Form::vertex) result.display = vertex(r, name);
        else {
            const auto groups = group(r, name);
            size_t previous = groups.size() - 1;
            bool sum = false;
            for (size_t i = groups.size(); i-- > 0;) {
                const auto &coefficient = groups[i];
                const bool hasTerm = !zero(coefficient);
                if (form == Form::coefficients)
                    result.coefficients.push_back(ratio(print(coefficient.num()), print(coefficient.den())));
                if (form == Form::horner && !result.display.empty() && (i == 0 || hasTerm)) {
                    const auto power = powerOf(name, previous - i);
                    if (!sum) result.display = groupedTerm(groups[previous], power);
                    else {
                        if (result.hornerSteps.empty()) result.hornerStart = result.display;
                        result.hornerSteps.push_back({power, hasTerm ? groupedTerm(coefficient, "") : ""});
                        result.display = "(" + result.display + ")*" + power;
                    }
                    previous = i;
                    sum = true;
                }
                if (!hasTerm) continue;
                const auto power = form != Form::horner && i > 0 ? powerOf(name, i) : "";
                appendSum(result.display, groupedTerm(coefficient, power));
            }
        }
        if (result.display.empty()) result.display = "0";
        if (result.display.size() > 20000) tooLarge();
        Rational check(context);
        if (fmpz_mpoly_q_set_str_pretty(check.value, result.display.c_str(), names.data(), context.value) != 0 ||
            !fmpz_mpoly_q_equal(check.value, r.value, context.value))
            throw std::runtime_error("Couldn’t verify this polynomial view");
    }
    std::string partial(const Rational &r, const Univariate &den, const Univariate &remainder, std::string out) const {
        Factors factors(r.den(), context);
        if (!factors.complete) throw std::runtime_error("Couldn’t decompose this fraction over Q");
        for (slong i = 0; i < factors.value->num; ++i) {
            Univariate base, power, other, gcd, inverse, tmp, current, quotient, term;
            univariate(base, factors.value->poly + i);
            const slong exponent = fmpz_mpoly_factor_get_exp_si(factors.value, i, context.value);
            fmpq_poly_pow(power.value, base.value, exponent);
            fmpq_poly_div(other.value, den.value, power.value);
            fmpq_poly_xgcd(gcd.value, inverse.value, tmp.value, other.value, power.value);
            if (!fmpq_poly_is_one(gcd.value)) throw std::runtime_error("Couldn’t decompose this fraction over Q");
            fmpq_poly_mul(tmp.value, remainder.value, inverse.value);
            fmpq_poly_rem(current.value, tmp.value, power.value);
            const auto factor = "(" + print(base) + ")";
            for (slong k = exponent; k > 0; --k) {
                fmpq_poly_divrem(quotient.value, term.value, current.value, base.value);
                if (!fmpq_poly_is_zero(term.value))
                    appendSum(out, termFraction(term, factor + (k > 1 ? "^" + std::to_string(k) : "")));
                fmpq_poly_swap(quotient.value, current.value);
            }
        }
        return out.empty() ? "0" : out;
    }

    void zeros(const Rational &r, Result &result) {
        Univariate remaining, condition, common;
        univariate(remaining, r.num());
        if (fmpq_poly_is_zero(remaining.value)) {
            result.value = "0";
            return;
        }
        Rational guard(context);
        for (const auto &text : guards) {
            if (fmpz_mpoly_set_str_pretty(guard.num(), text.c_str(), names.data(), context.value) != 0)
                throw std::runtime_error("Couldn’t determine the expression’s domain");
            univariate(condition, guard.num());
            for (;;) {
                fmpq_poly_gcd(common.value, remaining.value, condition.value);
                if (fmpq_poly_degree(common.value) <= 0) break;
                fmpq_poly_div(remaining.value, remaining.value, common.value);
            }
        }
        Univariate derivative;
        fmpq_poly_derivative(derivative.value, remaining.value);
        fmpq_poly_gcd(common.value, remaining.value, derivative.value);
        if (fmpq_poly_degree(common.value) > 0)
            fmpq_poly_div(remaining.value, remaining.value, common.value);
        fmpz_poly_t rootPolynomial;
        fmpz_poly_init(rootPolynomial);
        fmpq_poly_get_numerator(rootPolynomial, remaining.value);
        result.realZeros = fmpz_poly_num_real_roots(rootPolynomial);
        result.distinctZeros = fmpz_poly_degree(rootPolynomial);
        fmpz_poly_clear(rootPolynomial);
        result.value = print(remaining);
    }

    void domain(const fmpz_mpoly_struct *denominator, Result &result) {
        Rational guard(context), quotient(context);
        for (const auto &expression : guards) {
            Condition condition{expression, expression + " ≠ 0"};
            const bool parsed = fmpz_mpoly_set_str_pretty(guard.num(), expression.c_str(), names.data(), context.value) == 0;
            if (variables.size() == 1 && parsed && degree(guard.num()) == 1) {
                Univariate line;
                univariate(line, guard.num());
                fmpq_t intercept, slope;
                fmpq_init(intercept);
                fmpq_init(slope);
                fmpq_poly_get_coeff_fmpq(intercept, line.value, 0);
                fmpq_poly_get_coeff_fmpq(slope, line.value, 1);
                fmpq_div(intercept, intercept, slope);
                fmpq_neg(intercept, intercept);
                condition.symbol = variables[0];
                condition.excluded = takeString(fmpq_get_str(nullptr, 10, intercept));
                condition.text = condition.symbol + " ≠ " + condition.excluded;
                fmpq_clear(slope);
                fmpq_clear(intercept);
            }
            condition.vanished = !denominator || !parsed ||
                !fmpz_mpoly_divides(quotient.num(), denominator, guard.num(), context.value);
            if (condition.vanished) {
                if (!result.note.empty()) result.note += ", ";
                result.note += condition.text;
            }
            result.conditions.push_back(std::move(condition));
        }
    }

    Result polynomialOperation(std::vector<Rational> &args, Form form) {
        Result result;
        for (const auto &arg : args)
            if (!constant(arg.den())) throw std::runtime_error("This operation needs polynomial operands");
        if (form == Form::gcd || form == Form::lcm) {
            Rational accum(context), gcd(context), reduced(context);
            fmpz_mpoly_set(accum.num(), args[0].num(), context.value);
            for (size_t i = 1; i < args.size(); ++i) {
                if (!fmpz_mpoly_gcd(gcd.num(), accum.num(), args[i].num(), context.value))
                    throw std::runtime_error("Couldn’t compute polynomial GCD");
                if (form == Form::gcd) fmpz_mpoly_swap(accum.num(), gcd.num(), context.value);
                else if (zero(accum) || zero(args[i])) fmpz_mpoly_zero(accum.num(), context.value);
                else {
                    if (!fmpz_mpoly_divides(reduced.num(), accum.num(), gcd.num(), context.value))
                        throw std::runtime_error("Couldn’t compute polynomial LCM");
                    boundProduct(reduced.num(), args[i].num());
                    fmpz_mpoly_mul(accum.num(), reduced.num(), args[i].num(), context.value);
                    bound(accum.num());
                }
            }
            // Over Q, gcd and lcm are monic, with gcd(0,0) = lcm(a,0) = 0.
            if (!zero(accum))
                fmpz_mpoly_set_fmpz(accum.den(), fmpz_mpoly_leadcoeff(accum.num()), context.value);
            fmpz_mpoly_q_canonicalise(accum.value, context.value);
            result.display = ratio(print(accum.num()), print(accum.den()));
        } else {
            if (variables.size() > 1) throw std::runtime_error("Polynomial division needs one variable");
            Univariate a, b, q, r;
            univariate(a, args[0]);
            univariate(b, args[1]);
            if (fmpq_poly_is_zero(b.value)) throw std::runtime_error("Division by zero");
            fmpq_poly_divrem(q.value, r.value, a.value, b.value);
            if (form == Form::quotient) result.display = print(q);
            else if (form == Form::remainder) result.display = print(r);
            else result.display = "[" + print(q) + "," + print(r) + "]";
        }
        result.value = result.display;
        return result;
    }

public:
    explicit Algebra(const std::vector<std::string> &variables) : variables(variables), context(variables.size()) {
        for (const auto &name : variables) names.push_back(name.c_str());
        if (names.empty()) names.push_back("x");
    }

    Result run(const std::vector<Expression> &arguments, Form form, Form preferred, const std::string &variable) {
        guardZeroPowers = form == Form::zeros;
        std::vector<Rational> args;
        for (const auto &e : arguments) args.push_back(read(e));
        const auto &r = args[0];
        const bool fraction = !constant(r.den());
        Result result;
        if (form >= Form::gcd && form <= Form::divrem) {
            result = polynomialOperation(args, form);
        } else if (form == Form::zeros) {
            if (variables.size() > 1) throw std::runtime_error("Zeros needs one variable");
            zeros(r, result);
            result.rootVariable = names[0];
        } else {
            result.value = ratio(print(r.num()), print(r.den()));
            const bool rational = hadVariableDenominator || fraction;
            const auto single = constant(r.den()) ? singleVariable(r) : std::string();
            const auto collected = !variable.empty() ? variable :
                form == Form::collected && constant(r.num()) ? "x" : single;
            result.views = viewOffers(r, single, collected);
            if (!fraction && form != Form::coefficients && (form == Form::collected || !variable.empty()))
                result.collectVariable = collected;
            if (!fraction && constant(r.num()) && preferred == Form::horner) {
                result.views.horner = true;
                result.views.sameHorner = true;
            }
            if (form == Form::coefficients) {
                if (fraction) throw std::runtime_error("Coefficients needs a polynomial");
                if (collected.empty() && !constant(r.num()))
                    throw std::runtime_error("Choose a variable for coefficients");
                polynomialView(r, result, form, collected);
                domain(nullptr, result);
                return result;
            }
            if (form == Form::collected && !result.views.collected) {
                if (fraction) throw std::runtime_error("Collected needs a polynomial");
                if (!constant(r.num())) throw std::runtime_error("Choose a variable for collect");
            }
            if (form == Form::automatic) {
                if (!rational && degree(r.num()) < 2 && preferred != Form::horner && preferred != Form::collected &&
                    variable.empty()) return {};
                form = rational ? Form::combined : Form::expanded;
            }
            if (rational) result.forms |= offer(Form::combined);
            if (rational || degree(r.num()) >= 2 || form == Form::factored || form == Form::expanded ||
                form == Form::collected) {
                result.forms |= offer(Form::factored) | offer(Form::expanded);
            }
            const bool improper = degree(r.num()) >= degree(r.den());
            if (fraction && variables.size() == 1) {
                result.forms |= offer(Form::apart);
                if (improper) result.forms |= offer(Form::division);
            }
            if (preferred >= Form::combined && preferred <= Form::division && (result.forms & offer(preferred)))
                form = preferred;
            if ((preferred == Form::vertex && result.views.vertex) ||
                (preferred == Form::horner && result.views.horner) ||
                (preferred == Form::collected && result.views.collected)) form = preferred;
            if (form >= Form::combined && form <= Form::division) result.forms |= offer(form);
            result.form = form;
            const bool sameNumerator = unchangedByFactoring(r.num());
            const bool sameDenominator = unchangedByFactoring(r.den());
            if (sameNumerator) result.equivalentForms |= offer(Form::factored);
            if (rational && sameDenominator) result.equivalentForms |= offer(Form::expanded);
            if (fraction && !improper && sameDenominator && variables.size() == 1 &&
                !zero(r) && fmpz_sgn(fmpz_mpoly_leadcoeff(r.num())) > 0)
                result.equivalentForms |= offer(Form::apart);
            if (degree(r.num()) > (variables.size() == 1 ? 16 : 8))
                result.deferredForms |= offer(Form::factored);
            if (degree(r.den()) > 16) result.deferredForms |= offer(Form::apart);
            if (form == Form::combined || form == Form::factored) {
                const auto numerator = print(r.num());
                const auto denominator = print(r.den());
                const auto shownDenominator = sameDenominator ? denominator : factored(r.den());
                result.display = ratio(form == Form::combined || sameNumerator ? numerator : factored(r.num()), shownDenominator);
            }
            if (form == Form::expanded) result.display = result.value;
            if (form == Form::vertex || form == Form::horner || form == Form::collected)
                polynomialView(r, result, form, form == Form::collected ? collected : single);
            if (form == Form::apart || form == Form::division) {
                if (variables.size() > 1) throw std::runtime_error("This form needs one variable");
                Univariate n, d, q, rem;
                univariate(n, r.num());
                univariate(d, r.den());
                fmpq_poly_divrem(q.value, rem.value, n.value, d.value);
                result.display = print(q);
                if (form == Form::apart && fraction) result.display = partial(r, d, rem, fmpq_poly_is_zero(q.value) ? "" : result.display);
                else if (!fmpq_poly_is_zero(rem.value)) {
                    if (fmpq_poly_is_zero(q.value)) result.display.clear();
                    appendSum(result.display, termFraction(rem, print(d)));
                }
            }
        }
        domain(result.rootVariable.empty() && (form < Form::gcd || form >= Form::vertex) ? r.den() : nullptr, result);
        if (result.display.size() + result.value.size() > 24000 || result.note.size() > 12000) tooLarge();
        return result;
    }
};
}

Result evaluate(const std::vector<Expression> &arguments, const std::vector<std::string> &variables, Form form,
                Form preferred, const std::string &variable) {
    try {
        return Algebra(variables).run(arguments, form, preferred, variable);
    } catch (const UnsupportedExponent &) {
        Result result;
        if (form != Form::automatic && form != Form::factored && form != Form::expanded)
            result.error = "Exact rational algebra needs integer exponents";
        return result;
    } catch (const std::runtime_error &error) {
        Result result;
        result.error = error.what();
        return result;
    }
}

Interpolation interpolate(const std::vector<Point> &points) {
    struct Coordinates {
        std::array<fmpq, interpolationPointLimit> x, y;
        explicit Coordinates(const std::vector<Point> &points) {
            for (size_t i = 0; i < x.size(); ++i) {
                fmpq_init(&x[i]);
                fmpq_init(&y[i]);
            }
            for (size_t i = 0; i < points.size(); ++i) {
                fmpq_set_mpq(&x[i], points[i].first.get_mpq_t());
                fmpq_set_mpq(&y[i], points[i].second.get_mpq_t());
            }
        }
        ~Coordinates() {
            for (size_t i = 0; i < x.size(); ++i) {
                fmpq_clear(&x[i]);
                fmpq_clear(&y[i]);
            }
        }
    } coordinates(points);
    using Status = Interpolation::Status;
    Univariate polynomial;
    if (!fmpq_poly_interpolate_fmpq_vec(polynomial.value, coordinates.x.data(), coordinates.y.data(), points.size()))
        return {Status::verificationFailed, {}};

    // The polynomial renderer works with a common denominator and bounded integer
    // numerators. Apply that same limit before converting to calculator structures.
    if (fmpz_bits(fmpq_poly_denref(polynomial.value)) > 4096) return {Status::tooLarge, {}};
    const auto length = fmpq_poly_length(polynomial.value);
    size_t displayBytes = 0;
    for (slong i = 0; i < length; ++i) {
        const auto *numerator = fmpq_poly_numref(polynomial.value) + i;
        if (fmpz_bits(numerator) > 4096) return {Status::tooLarge, {}};
        if (!fmpz_is_zero(numerator)) displayBytes += fmpz_sizeinbase(numerator, 10) + 12;
    }
    if (displayBytes + fmpz_sizeinbase(fmpq_poly_denref(polynomial.value), 10) > 12'000)
        return {Status::tooLarge, {}};

    Interpolation result;
    result.coefficients.reserve(length);
    fmpq_t value;
    fmpq_init(value);
    for (size_t i = 0; i < points.size(); ++i) {
        fmpq_poly_evaluate_fmpq(value, polynomial.value, &coordinates.x[i]);
        if (!fmpq_equal(value, &coordinates.y[i])) {
            fmpq_clear(value);
            return {Status::verificationFailed, {}};
        }
    }
    for (slong i = 0; i < length; ++i) {
        fmpq_poly_get_coeff_fmpq(value, polynomial.value, i);
        fmpq_get_mpq(result.coefficients.emplace_back().get_mpq_t(), value);
    }
    fmpq_clear(value);
    return result;
}
}

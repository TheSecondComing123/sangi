#include "qalc.h"
#include <libqalculate/qalculate.h>
#include <algorithm>
#include <cstring>
#include <mutex>
#include <map>
#include <set>
#include <vector>

static Calculator *shared() {
    static Calculator *c = [] {
        auto c = new Calculator();
        c->loadGlobalDefinitions();
        c->loadLocalDefinitions();
        // The bar evaluates pasted expressions immediately. Keep file I/O and external processes out of it.
        for (int id : {FUNCTION_ID_COMMAND, FUNCTION_ID_LOAD, FUNCTION_ID_EXPORT, FUNCTION_ID_PLOT}) {
            if (MathFunction *f = c->getFunctionById(id)) f->setActive(false);
        }
        // Names people type that libqalculate knows by others.
        for (auto [name, alias] : {std::pair{"mean", "avg"}, {"mean", "average"}, {"factorial", "fact"}, {"binomial", "nCr"},
                                   {"binomial", "choose"}, {"perm", "nPr"}, {"fibonacci", "fib"}, {"stdevp", "pstdev"}}) {
            if (MathFunction *f = c->getActiveFunction(name)) { f->addName(alias); c->nameChanged(f); }
        }
        for (auto [name, formula] : {std::pair{"modinv", R"(powmod(\x,-1,\y))"},
                                     {"normcdf", R"(normdist(\x,\y,\z,1))"},
                                     {"catalan", R"(binomial(2*\x,\x)/(\x+1))"},
                                     {"dsum", R"(total(divisors(\x)))"},
                                     {"dcount", R"(dimension(divisors(\x)))"}}) {
            c->addFunction(new UserFunction("", name, formula, false));
        }
        if (Unit *knot = c->getActiveUnit("knot")) { knot->addName("kn"); c->nameChanged(knot); }
        return c;
    }();
    return c;
}

struct QalcValue { MathStructure exact; };

struct QalcRequest {
    std::mutex mutex;
    bool cancelled = false;
    Calculator *active = nullptr;
    std::vector<std::pair<std::string, const QalcValue *>> bindings;
};

QalcRequest *qalc_request_create(void) { return new QalcRequest; }

void qalc_request_destroy(QalcRequest *request) { delete request; }
void qalc_value_destroy(QalcValue *value) { delete value; }

void qalc_request_bind(QalcRequest *request, const char *name, const QalcValue *value) {
    request->bindings.emplace_back(name, value);
}

void qalc_cancel(QalcRequest *request) {
    std::lock_guard lock(request->mutex);
    request->cancelled = true;
    // abort() is the library's cross-thread signal. Synchronous calculate() avoids its worker wait.
    if (request->active) request->active->abort();
}

int qalc_function_arity(const char *name) {
    MathFunction *function = shared()->getActiveFunction(name);
    if (!function) return -2;
    // Reading rewrites the modular overloads before calling libqalculate.
    if (strcasecmp(name, "pow") == 0) return 3;
    if (strcasecmp(name, "inv") == 0) return 2;
    for (const char *list : {"mean", "median", "stdev", "stdevp", "min", "max", "total", "gcd", "lcm"}) {
        if (function->referenceName() == list) return -1;
    }
    return function->maxargs();
}

int qalc_is_function(const char *name) { return qalc_function_arity(name) != -2; }
int qalc_value_kind(const char *name) {
    Calculator *c = shared();
    Variable *variable = c->getActiveVariable(name);
    if (c->getActiveUnit(name)) return 1;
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

// The display structure as nested JSON arrays: [tag, children…] or [tag, "text"].
static void write(std::string &out, const MathStructure &m, const PrintOptions &po) {
    auto leaf = [&](const char *tag, const std::string &text) {
        out += "[\""; out += tag; out += "\","; quote(out, text); out += ']';
    };
    auto node = [&](const char *tag, const std::string *name = nullptr) {
        out += "[\""; out += tag; out += '"';
        if (name) { out += ','; quote(out, *name); }
        for (size_t i = 0; i < m.size(); i++) { out += ','; write(out, m[i], po); }
        out += ']';
    };
    switch (m.type()) {
        case STRUCT_NUMBER: leaf(po.base == BASE_DECIMAL ? "n" : "x", m.number().print(po)); break;
        case STRUCT_VARIABLE: leaf("v", m.variable()->preferredDisplayName(true, true).name); break;
        case STRUCT_SYMBOLIC: leaf("v", m.symbol()); break;
        case STRUCT_UNIT: leaf("u", m.print(po)); break;
        case STRUCT_ADDITION: node("+"); break;
        case STRUCT_MULTIPLICATION: node("*"); break;
        case STRUCT_DIVISION: node("/"); break;
        case STRUCT_POWER: node("^"); break;
        case STRUCT_NEGATE: node("-"); break;
        case STRUCT_VECTOR: node("["); break;
        case STRUCT_INVERSE: out += "[\"/\",[\"n\",\"1\"],"; write(out, m[0], po); out += ']'; break;
        case STRUCT_FUNCTION: {
            std::string name = m.function()->preferredDisplayName(true, true).name;
            node("f", &name);
            break;
        }
        default: leaf("x", m.print(po)); break;
    }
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
    if (base == BASE_OCTAL) return digits[0] == '-' ? "-0o" + digits.substr(1)
        : digits.rfind("−", 0) == 0 ? "−0o" + digits.substr(strlen("−")) : "0o" + digits;
    if (base < 2 || base > 36) return digits;
    const char *subscript[] = {"₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉"};
    std::string marked = digits;
    for (char d : std::to_string(base)) marked += subscript[d - '0'];
    return marked;
}

static bool isCall(const MathStructure &expression, int id) {
    return expression.isFunction() && expression.function()->id() == id;
}

// A composite modulus is fine for ordinary remainder. The combination board flags it for modular combinatorics.
static bool compositeBinomialModulus(Calculator *c, const MathStructure &parsed, const EvaluationOptions &eo) {
    if (!isCall(parsed, FUNCTION_ID_MOD) || parsed.size() != 2 || !isCall(parsed[0], FUNCTION_ID_BINOMIAL)) return false;
    MathStructure modulus(parsed[1]);
    modulus.eval(eo);
    if (!modulus.isInteger() || !modulus.number().isGreaterThan(1)) return false;
    MathStructure args;
    args.addChild(modulus);
    return c->getFunctionById(FUNCTION_ID_IS_PRIME)->calculate(args, eo).isZero();
}

static char *evaluate(Calculator *c, const char *expression, int form, int *flags, int *decimal_digits,
                      char **tree, char **message, QalcValue **value, bool approximate_binding) {
    c->clearMessages();
    std::string input = c->unlocalizeExpression(expression);
    bool factor = form & 16, expand = form & 32, preview = form & 64, canonical = form & 128, typed_factors = form & 256;
    form &= 15;

    EvaluationOptions eo;
    eo.approximation = approximate_binding ? APPROXIMATION_TRY_EXACT : APPROXIMATION_EXACT;
    PrintOptions po;
    po.use_unicode_signs = true;
    po.number_fraction_format = FRACTION_FRACTIONAL;
    po.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;

    // "… to oct", "… to roman", "… to base 36", "… to mixed": libqalculate's own print targets become print options;
    // unit targets ("to cm") stay in the expression for calculate(). Sangi's forms (hex, decimal…) arrive as `form`.
    std::string to, units, from = input;
    if (c->separateToExpression(input, to, eo, true)) {
        from = input;
        Number base;
        bool to_factors = false;
        units = c->parseToExpression(to, eo, po, &base, nullptr, nullptr, &to_factors);
        if (po.base == BASE_CUSTOM) c->setCustomOutputBase(base);
        if (!units.empty()) input += " to " + units;
        factor = factor || to_factors;
    }

    // Exact first: 2√2 + 1/3, 10/21, π/2. If that leaves a function unevaluated (sin(1)), give the number instead.
    MathStructure parsed, target;
    target.setUndefined();
    MathStructure result = c->calculate(preview ? from : input, eo, &parsed, &target);
    if (c->aborted()) return nullptr;
    if ((isCall(parsed, FUNCTION_ID_GCD) || isCall(parsed, FUNCTION_ID_LCM)) && parsed.size() >= 2) {
        std::vector<Number> values;
        c->beginTemporaryStopMessages();
        for (size_t i = 0; i < parsed.size(); i++) {
            MathStructure operand(parsed[i]);
            operand.eval(eo);
            if (!operand.isNumber() || !operand.number().isRational()) break;
            values.push_back(operand.number());
        }
        c->endTemporaryStopMessages(false);
        if (values.size() == parsed.size() && std::any_of(values.begin(), values.end(), [](const Number &n) { return n.isZero(); })) {
            Number n = values.front();
            for (size_t i = 1; i < values.size(); i++) {
                if (isCall(parsed, FUNCTION_ID_GCD)) {
                    if (n.isZero()) n = values[i];
                    else if (!values[i].isZero()) n.gcd(values[i]);
                } else if (n.isZero() || values[i].isZero()) n.clear();
                else n.lcm(values[i]);
            }
            n.abs();
            result.set(n);
            c->clearMessages();
        }
    }
    if (result.containsType(STRUCT_FUNCTION)) {
        c->clearMessages();
        eo.approximation = APPROXIMATION_TRY_EXACT;
        target.setUndefined();
        result = c->calculate(preview ? from : input, eo, &parsed, &target);
        if (c->aborted()) return nullptr;
        if (const MathStructure *call = failedInverse(result)) {
            *flags = 4;
            if (message) *message = strdup(((*call)[0].print(po) + " has no inverse mod " + (*call)[2].print(po)).c_str());
            return nullptr;
        }
    }
    if (preview) {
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
    const bool original_integer = result.isInteger() && !result.isApproximate();
    const bool real = result.representsReal() && !result.containsUnknowns();
    std::string sanity_warning;
    const MathStructure exact = result;
    bool factored = false;
    if (factor || form == 4) {
        if (original_integer) {
            factored = true;
            if (!canonical || !typed_factors || form == 4) result.integerFactorize();
        } else if (result.containsUnknowns() && !hasUnit(result) && !result.isComparison() && !result.isVector()) {
            MathStructure trial(result);
            trial.factorize(eo);
            factored = !trial.equals(result);
            if (factored && (!canonical || !typed_factors || form == 4)) result = trial;
        }
        if (!factored) sanity_warning = "Factors needs a whole number";
    }
    if (expand) result.expand(eo, false);
    if (c->aborted()) return nullptr;
    int result_flags = ((original_integer && (!factor || typed_factors || form == 4)) || (result.isInteger() && !result.isApproximate())) ? 2 : 0;
    if (hasUnit(result)) result_flags |= 16;
    if (real) result_flags |= 32;
    if (factored) result_flags |= 64;

    std::string unit_error;
    c->beginTemporaryStopMessages();
    ParseOptions strict = eo.parse_options;
    strict.limit_implicit_multiplication = true;
    MathStructure whole_words;
    // Preserve the offending word even when libqalculate splits it into fictitious symbols.
    if (hasUnit(parsed) || symbolic(result)) {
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
                && from.find("'" + unknown->symbol() + "'") == std::string::npos) {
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
    if (unit_error.empty() && !units.empty() && !preview) {
        MathStructure source = c->calculate(from, eo);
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
                if (!unitless(ratio, eo)) {
                    MathStructure product(source);
                    product.multiply(requested);
                    if (unitless(product, eo)) {
                        // Reciprocal speed and pace are two common ways to express the same rate.
                        MathStructure speed = c->parse("m/s", strict);
                        speed.multiply(requested);
                        const bool pace = unitless(speed, eo);
                        MathStructure inverse_speed = c->parse("s/m", strict);
                        inverse_speed.multiply(requested);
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
    const bool composite_modulus = compositeBinomialModulus(c, parsed, eo);
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return nullptr;
    if (result.isInteger()) po.min_exp = EXP_NONE;   // every digit of 1000!, not 4023…E249
    if (po.base != BASE_DECIMAL && form == 0) {
        if (po.base == BASE_ROMAN_NUMERALS && (!original_integer || !result.number().isGreaterThan(0) || result.number().isGreaterThan(9999))) {
            sanity_warning = "Roman needs a whole number from 1 to 9999";
        } else if (po.base == BASE_BIJECTIVE_26 && (!original_integer || !result.number().isGreaterThan(0))) {
            sanity_warning = "Bijective needs a positive whole number";
        } else if (!original_integer && po.base != BASE_CUSTOM && !(result_flags & 16 && to.rfind("base ", 0) == 0)) {
            sanity_warning = std::string(po.base == BASE_OCTAL ? "Octal" : "This base") + " needs a whole number";
        }
        if (!sanity_warning.empty() && sanity_warning != "Inverted") po.base = BASE_DECIMAL;
        if (canonical || factor) po.base = BASE_DECIMAL;
    }
    if (form == 8 && po.base == BASE_DECIMAL) form = 0;
    bool negative_scientific = false;
    if (form == 1) {
        // Decimal: rationals stay exact with the repeating period marked (0.¯476190); anything else is approximated.
        if (!result.isNumber()) {
            eo.approximation = APPROXIMATION_APPROXIMATE;
            eo.keep_prefixes = true;
            result.eval(eo);
        }
        po.base = BASE_DECIMAL;
        po.number_fraction_format = FRACTION_DECIMAL;
        po.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
    } else if (form == 2 || form == 3) {
        po.base = form == 2 ? BASE_HEXADECIMAL : BASE_BINARY;
        po.base_display = BASE_DISPLAY_NORMAL;   // 0x168, 1 0110 1000
        if (form == 3 && result.isInteger()) {
            po.twos_complement = false;
            po.binary_bits = result.number().integerLength();
        }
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
            result.set(n);
        }
        po.base = BASE_DECIMAL;
        po.min_exp = EXP_PURE;
        po.show_ending_zeroes = false;
    }
    bool approx = false;
    po.is_approximate = &approx;
    MathStructure display(result);
    display.format(po);
    PrintOptions text_options = po;
    if (form == 0 && po.base == BASE_DECIMAL && !result.isApproximate() && !hasUnit(result))
        text_options.exp_display = EXP_POWER_OF_10;
    std::string answer = display.print(text_options);
    if (form == 5 && result.isNumber() && result.number().isReal() && !result.number().isInfinite()
        && answer.find('E') == std::string::npos) answer += "E0";
    if (negative_scientific) answer = "−" + answer;
    const bool base_mark = po.base != BASE_DECIMAL && (form == 0 || form == 8) && original_integer && !answer.empty();
    if (base_mark) answer = markedBase(answer, po.base);
    if (canonical && !(result_flags & 2) && form == 0 && !result.isApproximate() && !approx) {
        c->beginTemporaryStopMessages();
        PrintOptions decimal = po;
        decimal.is_approximate = nullptr;
        decimal.number_fraction_format = FRACTION_DECIMAL;
        decimal.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
        MathStructure trial(result);
        if (!trial.isNumber()) {
            EvaluationOptions numeric = eo;
            numeric.approximation = APPROXIMATION_APPROXIMATE;
            numeric.keep_prefixes = true;
            trial.eval(numeric);
        }
        trial.format(decimal);
        if (trial.print(decimal) != display.print(po)) result_flags |= 128;
        c->endTemporaryStopMessages(false);
    }
    if (c->aborted()) return nullptr;
    std::string error, warning;
    for (CalculatorMessage *m = c->message(); m; m = c->nextMessage()) {
        if (m->type() == MESSAGE_ERROR && error.empty()) error = m->message();
        if (m->type() == MESSAGE_WARNING && warning.empty()) warning = m->message();
    }
    if (!unit_error.empty()) error = unit_error;
    if (warning.find("No unknown variable/symbol") != std::string::npos && !result.containsType(STRUCT_FUNCTION)) warning.clear();
    if (!sanity_warning.empty()) warning = sanity_warning;
    if (warning.empty() && composite_modulus) warning = "Composite modulus";
    if (approx || result.isApproximate()) result_flags |= 1;
    std::string json;
    if (tree) {
        if (base_mark || form == 5 && result.isNumber()) {
            json = base_mark ? "[\"x\"," : "[\"n\",";
            quote(json, answer);
            json += ']';
        } else write(json, display, po);
    }
    if (decimal_digits && (result_flags & 2) && form == 0) {
        std::string decimal = answer;
        if (po.base != BASE_DECIMAL || factored) {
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
    *flags = result_flags;
    if (message && (!error.empty() || !warning.empty())) *message = strdup((error.empty() ? warning : error).c_str());
    if (tree && !json.empty()) *tree = strdup(json.c_str());
    if (value && error.empty() && !answer.empty()) *value = new QalcValue{exact};
    return answer.empty() ? nullptr : strdup(answer.c_str());
}

char *qalc_eval(QalcRequest *request, const char *expression, int form, int *flags, int *decimal_digits,
                char **tree, char **message, QalcValue **value) {
    *flags = 8;
    if (tree) *tree = nullptr;
    if (message) *message = nullptr;
    if (value) *value = nullptr;
    if (decimal_digits) *decimal_digits = 0;

    Calculator *c = shared();
    {
        std::lock_guard lock(request->mutex);
        if (request->cancelled) return nullptr;
        c->startControl(30000);
        request->active = c;
    }
    std::vector<Variable *> temporary;
    bool approximate_binding = false;
    for (const auto &[name, bound] : request->bindings) {
        temporary.push_back(c->addVariable(new KnownVariable("", name, bound->exact), false));
        approximate_binding |= bound->exact.isApproximate();
    }
    char *answer = evaluate(c, expression, form, flags, decimal_digits, tree, message, value, approximate_binding);
    for (Variable *variable : temporary) {
        if (variable) variable->destroy();
    }
    {
        std::lock_guard lock(request->mutex);
        request->active = nullptr;
        c->stopControl();
    }
    return answer;
}

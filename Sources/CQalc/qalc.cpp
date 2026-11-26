#include "qalc.h"
#include <libqalculate/qalculate.h>
#include <algorithm>
#include <cstring>
#include <mutex>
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

int qalc_is_function(const char *name) { return shared()->getActiveFunction(name) != nullptr; }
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
    bool factor = form & 16, expand = form & 32, preview = form & 64;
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
    if (factor) {   // the factorisation, where libqalculate's factor() would list the prime factors
        if (result.isInteger()) result.integerFactorize(); else result.factorize(eo);
    }
    if (expand) result.expand(eo, false);
    if (c->aborted()) return nullptr;
    int result_flags = result.isInteger() && !result.isApproximate() ? 2 : 0;

    std::string unit_error;
    c->beginTemporaryStopMessages();
    ParseOptions strict = eo.parse_options;
    strict.limit_implicit_multiplication = true;
    MathStructure whole_words;
    // Compare the source forms, even when the units cancel out of the answer.
    if (parsed.containsType(STRUCT_UNIT)) {
        c->parse(&whole_words, from, strict);
        if (const MathStructure *word = splitUnitWord(c, whole_words, parsed, eo.parse_options)) {
            unit_error = "Unknown name \"" + word->symbol() + "\"";
        }
    }
    if (unit_error.empty() && !units.empty()) {
        bool chain = false;
        for (std::string segment = units, rest; unit_error.empty() && !segment.empty(); segment = rest) {
            chain |= c->separateToExpression(segment, rest, eo, false);
            c->parse(&whole_words, segment, strict);
            if (const MathStructure *word = symbolic(whole_words)) unit_error = "Unknown name \"" + word->symbol() + "\"";
        }
        // A partial conversion is fine (60 km/h to m = 60000 m/h); nothing of the target in the answer is not (5 kg to m).
        if (unit_error.empty() && !chain && target.containsType(STRUCT_UNIT) && !result.contains(target)
            && incompatibleUnits(result, target, eo)) {
            unit_error = "Can't convert to incompatible units";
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
    const bool composite_modulus = compositeBinomialModulus(c, parsed, eo);
    c->endTemporaryStopMessages(false);
    if (c->aborted()) return nullptr;
    const MathStructure exact = value ? result : MathStructure();
    if (result.isInteger()) po.min_exp = EXP_NONE;   // every digit of 1000!, not 4023…E249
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
        result.integerFactorize();
    } else if (form == 5) {
        if (result.isNumber()) {   // libqalculate keeps integers exact even when approximating
            Number n(result.number());
            n.setToFloatingPoint();
            n.setApproximate();
            result.set(n);
        }
        po.base = BASE_DECIMAL;
        po.min_exp = EXP_SCIENTIFIC;
        po.show_ending_zeroes = false;
    }
    bool approx = false;
    po.is_approximate = &approx;
    MathStructure display(result);
    display.format(po);
    std::string answer = display.print(po);
    if (c->aborted()) return nullptr;
    std::string error, warning;
    for (CalculatorMessage *m = c->message(); m; m = c->nextMessage()) {
        if (m->type() == MESSAGE_ERROR && error.empty()) error = m->message();
        if (m->type() == MESSAGE_WARNING && warning.empty()) warning = m->message();
    }
    if (error.empty()) error = unit_error;
    if (warning.empty() && composite_modulus) warning = "Composite modulus";
    if (approx || result.isApproximate()) result_flags |= 1;
    std::string json;
    if (tree) {
        write(json, display, po);
    }
    if (decimal_digits && (result_flags & 2) && form == 0) {
        std::string decimal = answer;
        if (po.base != BASE_DECIMAL) {
            PrintOptions plain;
            plain.min_exp = EXP_NONE;
            decimal = result.number().print(plain);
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

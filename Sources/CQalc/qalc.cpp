#include "qalc.h"
#include <libqalculate/qalculate.h>
#include <cstring>

static Calculator *shared() {
    static Calculator *c = [] {
        auto c = new Calculator();
        c->loadGlobalDefinitions();
        c->loadLocalDefinitions();
        return c;
    }();
    return c;
}

static void quote(std::string &out, const std::string &s) {
    out += '"';
    for (char ch : s) {
        if (ch == '"' || ch == '\\') out += '\\';
        out += ch;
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
        case STRUCT_NUMBER: leaf("n", m.number().print(po)); break;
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

char *qalc_eval(const char *expression, int form, int *flags, char **tree) {
    Calculator *c = shared();
    c->clearMessages();
    std::string input = c->unlocalizeExpression(expression);

    // Exact first: 2√2 + 1/3, 10/21, π/2. If that leaves a function unevaluated (sin(1)), give the number instead.
    EvaluationOptions eo;
    eo.approximation = APPROXIMATION_EXACT;
    MathStructure result;
    if (!c->calculate(&result, input, 2000, eo)) return nullptr;
    if (result.containsType(STRUCT_FUNCTION)) {
        eo.approximation = APPROXIMATION_TRY_EXACT;
        if (!c->calculate(&result, input, 2000, eo)) return nullptr;
    }
    *flags = result.isInteger() ? 2 : 0;

    PrintOptions po;
    po.use_unicode_signs = true;
    po.number_fraction_format = FRACTION_FRACTIONAL;
    po.interval_display = INTERVAL_DISPLAY_SIGNIFICANT_DIGITS;
    if (form == 1) {
        // Decimal: rationals stay exact with the repeating period marked (0.¯476190); anything else is approximated.
        if (!result.isNumber()) {
            eo.approximation = APPROXIMATION_APPROXIMATE;
            if (!c->calculate(&result, input, 2000, eo)) return nullptr;
        }
        po.number_fraction_format = FRACTION_DECIMAL;
        po.indicate_infinite_series = REPEATING_DECIMALS_OVERLINE;
    } else if (form == 2 || form == 3) {
        po.base = form == 2 ? BASE_HEXADECIMAL : BASE_BINARY;
        po.base_display = BASE_DISPLAY_NORMAL;   // 0x168, 1 0110 1000
    } else if (form == 4) {
        result.integerFactorize();
    }
    bool approx = false;
    po.is_approximate = &approx;
    std::string answer = c->print(result, 2000, po);
    if (approx) *flags |= 1;
    if (answer.empty()) return nullptr;

    if (tree) {
        MathStructure display(result);
        display.format(po);
        std::string json;
        write(json, display, po);
        *tree = strdup(json.c_str());
    }
    return strdup(answer.c_str());
}

void qalc_abort(void) { shared()->abort(); }

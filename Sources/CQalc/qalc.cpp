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

char *qalc_eval(const char *expression, int *approximate) {
    Calculator *c = shared();
    c->clearMessages();
    std::string input = c->unlocalizeExpression(expression);

    // Exact first: 2√2 + 1/3, 10/21, 1.5. If that leaves a function unevaluated (sin(1)), give the number instead.
    EvaluationOptions eo;
    eo.approximation = APPROXIMATION_EXACT;
    MathStructure result;
    if (!c->calculate(&result, input, 2000, eo)) return nullptr;
    if (result.containsType(STRUCT_FUNCTION)) {
        eo.approximation = APPROXIMATION_TRY_EXACT;
        if (!c->calculate(&result, input, 2000, eo)) return nullptr;
    }

    PrintOptions po;
    po.use_unicode_signs = true;
    po.number_fraction_format = FRACTION_DECIMAL_EXACT;
    bool approx = false;
    po.is_approximate = &approx;
    std::string answer = c->print(result, 2000, po);
    *approximate = approx ? 1 : 0;
    return answer.empty() ? nullptr : strdup(answer.c_str());
}

void qalc_abort(void) { shared()->abort(); }

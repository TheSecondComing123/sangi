#pragma once

#include <string>
#include <vector>

namespace polynomial {
enum class Form { automatic, combined = 9, factored, expanded, apart, division,
                  gcd, lcm, quotient, remainder, divrem, zeros };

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

struct Result {
    std::string display, value, note, error, rootVariable;
    std::vector<Condition> conditions;
    unsigned forms = 0;
    unsigned equivalentForms = 0, deferredForms = 0;
    int realZeros = -1, distinctZeros = -1;
    Form form = Form::automatic;
};

Result evaluate(const std::vector<Expression> &arguments, const std::vector<std::string> &variables, Form form,
                Form preferred = Form::automatic);
}

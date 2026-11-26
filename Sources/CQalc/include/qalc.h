#ifdef __cplusplus
extern "C" {
#endif

typedef struct QalcRequest QalcRequest;
typedef struct QalcValue QalcValue;
QalcRequest *qalc_request_create(void);
void qalc_request_destroy(QalcRequest *request);
void qalc_value_destroy(QalcValue *value);
/// The caller keeps the value alive through qalc_eval. Names must be unused calculator names.
void qalc_request_bind(QalcRequest *request, const char *name, const QalcValue *value);
/// Cancels only this request, including if it has not started yet.
void qalc_cancel(QalcRequest *request);

/// Evaluates an expression and returns the answer as plain text, or NULL for no answer.
/// The caller frees the answer and any non-NULL tree (JSON) and message strings.
/// form: 0 exact, 1 decimal, 2 hex, 3 binary, 4 prime factors, 5 scientific; plus 16 to factor the result, 32 to expand it.
/// Form 8 displays a base requested in the expression.
/// Add 64 to preview a full unit conversion, 128 to request the canonical value for the bar,
/// and 256 to distinguish a Factors target from a factor verb.
/// flags: 1 approximate, 2 integer, 4 error, 8 stopped, 16 has units, 32 real,
/// 64 can be factored, 128 has a distinct Decimal form.
/// decimal_digits: the base-10 digit count for an exact integer in form 0.
char *qalc_eval(QalcRequest *request, const char *expression, int form, int *flags, int *decimal_digits,
                char **tree, char **message, QalcValue **value);

int qalc_function_arity(const char *name);
int qalc_is_function(const char *name);
/// 1 for a unit (including prefixed names), 2 for a known constant, 0 otherwise.
int qalc_value_kind(const char *name);

#ifdef __cplusplus
}
#endif

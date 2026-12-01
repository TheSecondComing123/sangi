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
/// Continue a timed-out factorization. The caller retains the checkpoint through qalc_eval.
void qalc_request_resume(QalcRequest *request, const QalcValue *checkpoint);
/// Cancels only this request, including if it has not started yet.
void qalc_cancel(QalcRequest *request);
int qalc_request_cancelled(QalcRequest *request);
/// Formats the retained value directly. Keep it alive through qalc_eval.
void qalc_request_format(QalcRequest *request, const QalcValue *value);
void qalc_request_percent_start(QalcRequest *request, const char *expression);

/// Evaluates an expression and returns the answer as plain text, or NULL for no answer.
/// The caller frees the answer and any non-NULL tree (JSON), message and note strings.
/// form: 0 exact, 1 decimal, 2 hex, 3 binary, 4 prime factors, 5 scientific; plus 16 to factor the result, 32 to expand it.
/// Form 8 displays a base requested in the expression.
/// Forms 9–13 show combined, factored, expanded, partial fractions, and polynomial division.
/// Add 64 to preview a full unit conversion, 128 to request the canonical value for the bar,
/// 256 to distinguish a Factors target from a factor verb, 512 for complex roots,
/// 1024 to sample a plot, and 2048 to factor beyond integers.
/// Add 4096 for degrees and 8192 to validate XOR operands. max_decimals applies only to form 1.
/// flags: 1 approximate, 2 integer, 4 error, 8 stopped, 16 has units, 32 real,
/// 64 can be factored, 128 has a distinct Decimal form, 256 has an algebra checkpoint.
/// 512 marks exact polynomial algebra. Bits 10–14 list available forms 9–13, and bits
/// 15–17 hold the displayed algebra form minus 8 (zero for an ordinary exact result).
/// decimal_digits: the base-10 digit count for an exact integer in form 0.
char *qalc_eval(QalcRequest *request, const char *expression, int form, int max_decimals, int *flags, int *decimal_digits,
                char **tree, char **message, char **note, QalcValue **value);

/// Converts a decimal integer to a Python-compatible hexadecimal literal. Caller frees it.
char *qalc_decimal_hex(const char *digits);

/// Returns 0 when locked, the owner PID when occupied, or -1 on failure.
int qalc_lock_instance(int descriptor);

int qalc_function_arity(const char *name);
int qalc_is_function(const char *name);
/// 1 for a unit (including prefixed names), 2 for a known constant, 0 otherwise.
int qalc_value_kind(const char *name);

#ifdef __cplusplus
}
#endif

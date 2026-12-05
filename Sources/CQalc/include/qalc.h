#ifdef __cplusplus
extern "C" {
#endif

typedef struct QalcRequest QalcRequest;
typedef struct QalcValue QalcValue;
typedef struct QalcFlintHold QalcFlintHold;
typedef struct QalcFactorProbe QalcFactorProbe;

// Configure once from the executable entry point, before any evaluation.
void qalc_factor_worker_configure(const char *path);
int qalc_factor_worker_main(void);

// Offscreen and unit-test observation/fault injection. Requests attach probes in debug builds only.
enum { QALC_FACTOR_HOLD = 1, QALC_FACTOR_WRONG_ID, QALC_FACTOR_OVERLONG, QALC_FACTOR_TRUNCATE };
int qalc_factor_worker_children(void);
QalcFactorProbe *qalc_factor_probe_create(const char *path, unsigned fault, unsigned stage);
void qalc_factor_probe_destroy(QalcFactorProbe *probe);
void qalc_factor_probe_expire(QalcFactorProbe *probe);
int qalc_factor_probe_entered(const QalcFactorProbe *probe);
int qalc_factor_probe_pid(const QalcFactorProbe *probe);
void qalc_request_factor_probe(QalcRequest *request, QalcFactorProbe *probe);

typedef enum {
    QALC_FORM_EXACT, QALC_FORM_DECIMAL, QALC_FORM_HEX, QALC_FORM_BINARY,
    QALC_FORM_FACTORED, QALC_FORM_SCIENTIFIC, QALC_FORM_BASE, QALC_FORM_COMBINED,
    QALC_FORM_EXPANDED, QALC_FORM_PARTIAL_FRACTIONS, QALC_FORM_LONG_DIVISION,
    QALC_FORM_OCTAL, QALC_FORM_ROMAN, QALC_FORM_MIXED, QALC_FORM_PERCENT, QALC_FORM_ENGINEERING,
    QALC_FORM_RADIANS, QALC_FORM_DEGREES, QALC_FORM_TURNS,
    QALC_FORM_RECTANGULAR, QALC_FORM_POLAR, QALC_FORM_EXPONENTIAL, QALC_FORM_AUGMENTED_RREF, QALC_FORM_COEFFICIENTS,
    QALC_FORM_VERTEX, QALC_FORM_HORNER, QALC_FORM_COLLECTED, QALC_FORM_INTERVALS, QALC_FORM_INEQUALITY,
    QALC_FORM_BINARY_WIDTH, QALC_FORM_EXPANDED_TRIG, QALC_FORM_POWER_REDUCED,
    QALC_FORM_EXPANDED_LOGS, QALC_FORM_CONDENSED, QALC_FORM_DENESTED, QALC_FORM_SERIES, QALC_FORM_DMS, QALC_FORM_MIXED_UNITS,
    QALC_FORM_CONTINUED_FRACTION
} QalcFormID;

typedef enum {
    QALC_MODE_FACTOR = 1 << 0, QALC_MODE_EXPAND = 1 << 1, QALC_MODE_CANONICAL = 1 << 2,
    QALC_MODE_TYPED_FACTORS = 1 << 3, QALC_MODE_COMPLEX_ROOTS = 1 << 4,
    QALC_MODE_PLOT = 1 << 5, QALC_MODE_FACTOR_FIELD = 1 << 6, QALC_MODE_VALIDATE_XOR = 1 << 7,
    QALC_MODE_COMPARE = 1 << 8, QALC_MODE_SIMPLIFY = 1 << 9,
    QALC_MODE_RATIONALIZE = 1 << 10, QALC_MODE_NONREAL_FIELD = 1 << 11
} QalcMode;

typedef enum {
    QALC_PARAMETER_NONE, QALC_PARAMETER_BASE, QALC_PARAMETER_PLACES,
    QALC_PARAMETER_SIGNIFICANT_FIGURES, QALC_PARAMETER_CODE_LANGUAGE, QALC_PARAMETER_NEAREST,
    QALC_PARAMETER_EXACT_DECIMAL, QALC_PARAMETER_POLYNOMIAL_VARIABLE,
    QALC_PARAMETER_SIGNED_WIDTH, QALC_PARAMETER_UNSIGNED_WIDTH, QALC_PARAMETER_MIXED_UNITS
} QalcParameterKind;

typedef struct {
    QalcParameterKind kind;
    int value;
    const char *literal; // borrowed for the call, used by NEAREST
} QalcFormParameter;

typedef struct {
    unsigned int mode;
    QalcFormID form_id;
    QalcFormParameter parameter;
    int degrees;
    int unit_preview;
    int max_decimals;
} QalcEvalOptions;

typedef QalcEvalOptions QalcFormatOptions;

typedef enum {
    QALC_STATUS_OK, QALC_STATUS_ERROR, QALC_STATUS_STOPPED, QALC_STATUS_TIMEOUT,
    QALC_STATUS_BUSY, QALC_STATUS_UNDEFINED, QALC_STATUS_SEARCH_MISS, QALC_STATUS_UNSUPPORTED,
    QALC_STATUS_SIZE_LIMIT, QALC_STATUS_UNDECIDABLE, QALC_STATUS_SYMBOLIC_BOUND, QALC_STATUS_DIVERGENT,
    QALC_STATUS_UNCERTIFIED_BRACKET, QALC_STATUS_PRIME_SEARCH_BUDGET, QALC_STATUS_PROBABLE_PRIME,
    QALC_STATUS_LIMIT_DNE
} QalcStatusCode;

/// Zero-initialize before first use. The result owns every non-null pointer.
typedef struct {
    QalcValue *value;
    QalcValue *checkpoint;
    char *text;
    char *tree_json;
    char *metadata_json;
    char *message;
    QalcStatusCode status_code;
} QalcEvalResult;

void qalc_evaluate(QalcRequest *request, const char *expression, const QalcEvalOptions *options, QalcEvalResult *result);
/// Formats a retained value. A checkpoint, if any, is owned by result.
void qalc_format(QalcRequest *request, const QalcValue *value, const QalcFormatOptions *options, QalcEvalResult *result);
void qalc_eval_result_clear(QalcEvalResult *result);

/// Engine owns the serial Calculator lane, including reads and value destruction.
void qalc_calculator_enter(int preview);
void qalc_calculator_leave(void);
/// Returns zero when the request was cancelled before acquiring the lane.
int qalc_request_enter(QalcRequest *request);
QalcRequest *qalc_request_create(void);
void qalc_request_preview(QalcRequest *request, int preview);
QalcStatusCode qalc_request_status(QalcRequest *request);
/// The caller frees the result. Returns NULL when there are no conditions.
char *qalc_request_conditions(const QalcRequest *request);
void qalc_request_approximate(QalcRequest *request);
/// Marks an authored catalog lookup, supplying unconverted decimal magnitude and standard uncertainty.
void qalc_request_measure(QalcRequest *request, const char *id, const char *nominal, const char *uncertainty);
void qalc_request_add_guard(QalcRequest *request, const char *expression, const char *text, const char *symbol, const char *excluded,
                            int show_explicitly);
/// Opt-in barriers for tests and --bench. Normal requests never attach one.
QalcFlintHold *qalc_flint_hold_create(int count);
void qalc_flint_hold_destroy(QalcFlintHold *hold);
void qalc_flint_hold_release(QalcFlintHold *hold);
void qalc_flint_hold_expire(QalcFlintHold *hold);
int qalc_flint_hold_wait(QalcFlintHold *hold, int finished);
unsigned long long qalc_flint_hold_matrix_power_multiplications(const QalcFlintHold *hold);
void qalc_request_hold(QalcRequest *request, const QalcFlintHold *hold);
unsigned long long qalc_flint_started(void);
unsigned long long qalc_flint_max_nanoseconds(void);
void qalc_flint_reset_max_nanoseconds(void);
void qalc_request_destroy(QalcRequest *request);
void qalc_value_destroy(QalcValue *value);
/// Bounded structural clipboard encoding; caller frees the string.
char *qalc_value_snapshot(const QalcValue *value);
QalcValue *qalc_value_restore(const char *snapshot, QalcRequest *request);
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

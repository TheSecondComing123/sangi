#ifdef __cplusplus
extern "C" {
#endif

/// Evaluates an expression and returns the answer as plain text (caller frees), or NULL for no answer.
/// Sets *approximate to 1 when the answer is not exact. If tree is not NULL, sets *tree to the answer's
/// display structure as JSON (caller frees), e.g. ["+",["*",["n","2"],["f","√",["n","2"]]],["/",["n","1"],["n","3"]]].
/// form: 0 exact, 1 decimal, 2 hex, 3 binary, 4 prime factors. flags: 1 approximate, 2 the exact answer is an integer.
char *qalc_eval(const char *expression, int form, int *flags, char **tree);

/// Stops the evaluation in progress, if any.
void qalc_abort(void);

#ifdef __cplusplus
}
#endif

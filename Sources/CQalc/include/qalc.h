#ifdef __cplusplus
extern "C" {
#endif

/// Evaluates an expression and returns the answer as plain text (caller frees), or NULL for no answer.
/// Sets *approximate to 1 when the answer is not exact. If tree is not NULL, sets *tree to the answer's
/// display structure as JSON (caller frees), e.g. ["+",["*",["n","2"],["f","√",["n","2"]]],["/",["n","1"],["n","3"]]].
char *qalc_eval(const char *expression, int *approximate, char **tree);

/// Stops the evaluation in progress, if any.
void qalc_abort(void);

#ifdef __cplusplus
}
#endif

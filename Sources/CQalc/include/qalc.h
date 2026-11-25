#ifdef __cplusplus
extern "C" {
#endif

/// Evaluates an expression and returns the printed answer (caller frees), or NULL for no answer.
/// Sets *approximate to 1 when the answer is not exact.
char *qalc_eval(const char *expression, int *approximate);

/// Stops the evaluation in progress, if any.
void qalc_abort(void);

#ifdef __cplusplus
}
#endif

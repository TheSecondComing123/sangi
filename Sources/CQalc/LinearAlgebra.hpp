#pragma once

#include <gmpxx.h>
#include <atomic>
#include <cstddef>
#include <functional>
#include <vector>

namespace linear {

enum class Operation {
    determinant, inverse, modularInverse, rref, rank, nullspace, characteristic,
    characteristicPolynomial, trace, conjugateTranspose
};

struct Matrix {
    std::size_t rows = 0, columns = 0;
    std::vector<mpq_class> entries;
};

struct Result {
    enum class Status { ok, singular, noInverse, verificationFailed, tooLarge, stopped };
    Status status = Status::ok;
    Matrix matrix;
    mpq_class scalar;
    std::vector<mpq_class> coefficients; // Characteristic polynomial, ascending.
};

struct AffineSolution {
    enum class Status { ok, inconsistent, tooLarge, invalidEchelon };
    Status status = Status::ok;
    Matrix echelon;
    std::vector<mpq_class> particular;
    Matrix directions; // One basis vector per row, in free-column order.
};

AffineSolution solveAffine(const Matrix &a, const std::vector<mpq_class> &b);
// Reconstruct a retained result from its reduced augmented matrix.
AffineSolution affineFromEchelon(Matrix echelon);

// Upper bound for the sum of the bit sizes of the rows after clearing their denominators.
std::size_t liftedBits(const Matrix &matrix, const std::vector<mpq_class> *rhs = nullptr);
std::size_t characteristicBits(const Matrix &matrix, std::size_t limit);
Result compute(Operation operation, const Matrix &matrix, const mpz_class &modulus);
Result powerMod(const Matrix &matrix, const mpz_class &exponent, const mpz_class &modulus,
                const std::function<bool()> &stopped, std::atomic<unsigned long long> *multiplyCount);

} // namespace linear

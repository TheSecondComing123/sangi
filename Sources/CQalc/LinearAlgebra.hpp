#pragma once

#include <gmpxx.h>
#include <cstddef>
#include <vector>

namespace linear {

enum class Operation { determinant, inverse, modularInverse, rref, rank, nullspace, characteristic };

struct Matrix {
    std::size_t rows = 0, columns = 0;
    std::vector<mpq_class> entries;
};

struct Result {
    enum class Status { ok, singular, noInverse, verificationFailed, tooLarge };
    Status status = Status::ok;
    Matrix matrix;
    mpq_class scalar;
    std::vector<mpq_class> coefficients; // Characteristic polynomial, ascending.
};

// Upper bound for the sum of the bit sizes of the rows after clearing their denominators.
std::size_t liftedBits(const Matrix &matrix);
Result compute(Operation operation, const Matrix &matrix, const mpz_class &modulus);

} // namespace linear

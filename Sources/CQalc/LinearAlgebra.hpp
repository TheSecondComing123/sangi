#pragma once

#include <gmpxx.h>
#include <atomic>
#include <cstddef>
#include <functional>
#include <optional>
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

inline constexpr std::size_t spectrumDegreeLimit = 16;
inline constexpr std::size_t spectrumBitLimit = 4096;

struct Spectrum {
    struct Factor {
        std::vector<mpq_class> coefficients; // Monic, ascending.
        std::size_t multiplicity;
    };
    struct Interval {
        mpz_class lower, upper;
        long exponent = 0; // Endpoints are scaled by 2^exponent.
    };
    struct Root {
        Interval real, imaginary;
        std::size_t multiplicity;
        // Exact rational roots from linear factors need no decimal rounding.
        std::optional<mpq_class> rational;
    };
    std::vector<mpq_class> coefficients;
    std::vector<Factor> symbolic;
    std::vector<Root> enclosed;
};

Spectrum spectrum(const Matrix &matrix, const std::function<bool()> &stopped);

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

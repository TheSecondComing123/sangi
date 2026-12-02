#include "LinearAlgebra.hpp"
#include <flint/fmpq.h>
#include <flint/fmpq_mat.h>
#include <flint/fmpq_poly.h>
#include <flint/fmpz.h>
#include <flint/fmpz_mod.h>
#include <flint/fmpz_mod_mat.h>
#include <algorithm>

namespace linear {
namespace {

struct RationalMatrix {
    fmpq_mat_t value;
    RationalMatrix(slong rows, slong columns) { fmpq_mat_init(value, rows, columns); }
    RationalMatrix(const RationalMatrix &) = delete;
    ~RationalMatrix() { fmpq_mat_clear(value); }

    fmpq *at(slong row, slong column) { return fmpq_mat_entry(value, row, column); }
};

mpq_class rational(const fmpq *value) {
    mpq_class result;
    fmpq_get_mpq(result.get_mpq_t(), value);
    return result;
}

bool readMatrix(RationalMatrix &native, Matrix &result) {
    result.rows = native.value->r;
    result.columns = native.value->c;
    result.entries.reserve(result.rows * result.columns);
    std::size_t bytes = 0;
    for (slong row = 0; row < native.value->r; ++row) {
        for (slong column = 0; column < native.value->c; ++column) {
            auto entry = rational(native.at(row, column));
            bytes += mpz_sizeinbase(mpq_numref(entry.get_mpq_t()), 10) + 3;
            if (entry.get_den() != 1) bytes += mpz_sizeinbase(mpq_denref(entry.get_mpq_t()), 10) + 7;
            if (bytes > 20'000) return false;
            result.entries.push_back(std::move(entry));
        }
    }
    return true;
}

Result::Status reduceInverse(RationalMatrix &inverse, const Matrix &input, const mpz_class &modulus,
                             Matrix &output, bool forDisplay) {
    const auto size = input.rows;
    output = {size, size, {}};
    output.entries.reserve(size * size);
    const auto mod = modulus.get_mpz_t();
    mpz_class numerator, denominator, residue;
    std::size_t bytes = 0;
    for (std::size_t row = 0; row < size; ++row) {
        for (std::size_t column = 0; column < size; ++column) {
            const auto *entry = inverse.at(row, column);
            fmpz_get_mpz(numerator.get_mpz_t(), fmpq_numref(entry));
            fmpz_get_mpz(denominator.get_mpz_t(), fmpq_denref(entry));
            if (!mpz_invert(residue.get_mpz_t(), denominator.get_mpz_t(), mod))
                return Result::Status::noInverse;
            residue *= numerator;
            mpz_mod(residue.get_mpz_t(), residue.get_mpz_t(), mod);
            bytes += mpz_sizeinbase(residue.get_mpz_t(), 10) + 3;
            if (forDisplay && bytes > 20'000) return Result::Status::tooLarge;
            output.entries.emplace_back(residue);
        }
    }
    // A right inverse of a square matrix over Z/mZ is also its left inverse.
    for (std::size_t row = 0; row < size; ++row) {
        for (std::size_t column = 0; column < size; ++column) {
            mpz_class product = 0;
            for (std::size_t k = 0; k < size; ++k) {
                mpz_addmul(product.get_mpz_t(), mpq_numref(input.entries[row * size + k].get_mpq_t()),
                           mpq_numref(output.entries[k * size + column].get_mpq_t()));
            }
            mpz_mod(product.get_mpz_t(), product.get_mpz_t(), mod);
            if (product != (row == column && modulus != 1 ? 1 : 0)) return Result::Status::verificationFailed;
        }
    }
    return Result::Status::ok;
}

void load(RationalMatrix &destination, const Matrix &source) {
    for (slong row = 0; row < destination.value->r; ++row)
        for (slong column = 0; column < destination.value->c; ++column)
            fmpq_set_mpq(destination.at(row, column), source.entries[row * source.columns + column].get_mpq_t());
}

Result::Status invertModular(RationalMatrix &input, const Matrix &original, const mpz_class &modulus,
                              Matrix &output, bool forDisplay) {
    RationalMatrix inverse(input.value->r, input.value->c);
    // An integer matrix is a unit modulo m exactly when its rational inverse
    // exists and every reduced denominator is a unit modulo m.
    if (modulus != 1 && !fmpq_mat_inv(inverse.value, input.value)) return Result::Status::noInverse;
    // The zero ring has 0 = 1. Its zero inverse is checked against the zero identity.
    return reduceInverse(inverse, original, modulus, output, forDisplay);
}

struct Modulus {
    fmpz_mod_ctx_t value;
    explicit Modulus(const mpz_class &modulus) {
        fmpz_t native;
        fmpz_init(native);
        fmpz_set_mpz(native, modulus.get_mpz_t());
        fmpz_mod_ctx_init(value, native);
        fmpz_clear(native);
    }
    Modulus(const Modulus &) = delete;
    ~Modulus() { fmpz_mod_ctx_clear(value); }
};

struct ModularMatrix {
    fmpz_mod_mat_t value;
    const Modulus &modulus;
    ModularMatrix(slong size, const Modulus &modulus) : modulus(modulus) {
        fmpz_mod_mat_init(value, size, size, modulus.value);
    }
    ModularMatrix(const ModularMatrix &) = delete;
    ~ModularMatrix() { fmpz_mod_mat_clear(value, modulus.value); }
};

} // namespace

std::size_t liftedBits(const Matrix &matrix, const std::vector<mpq_class> *rhs) {
    std::size_t total = 0;
    for (std::size_t row = 0; row < matrix.rows; ++row) {
        mpz_class denominator = 1;
        std::size_t numeratorBits = 0;
        if (rhs) {
            const auto &value = (*rhs)[row];
            denominator = value.get_den();
            numeratorBits = mpz_sizeinbase(mpq_numref(value.get_mpq_t()), 2);
        }
        for (std::size_t column = 0; column < matrix.columns; ++column) {
            const auto value = matrix.entries[row * matrix.columns + column].get_mpq_t();
            mpz_lcm(denominator.get_mpz_t(), denominator.get_mpz_t(), mpq_denref(value));
            numeratorBits = std::max(numeratorBits, mpz_sizeinbase(mpq_numref(value), 2));
        }
        total += numeratorBits + mpz_sizeinbase(denominator.get_mpz_t(), 2);
    }
    return total;
}

std::size_t characteristicBits(const Matrix &matrix, std::size_t limit) {
    // FLINT clears the denominators across the entire matrix before computing its characteristic polynomial.
    mpz_class denominator = 1;
    std::size_t numeratorBits = 0, bits = 0;
    for (const auto &entry : matrix.entries) {
        const auto q = entry.get_mpq_t();
        mpz_lcm(denominator.get_mpz_t(), denominator.get_mpz_t(), mpq_denref(q));
        numeratorBits = std::max(numeratorBits, mpz_sizeinbase(mpq_numref(q), 2));
        bits = matrix.rows * (numeratorBits + mpz_sizeinbase(denominator.get_mpz_t(), 2));
        if (bits > limit) break;
    }
    return bits;
}

Result compute(Operation operation, const Matrix &matrix, const mpz_class &modulus) {
    const slong rows = matrix.rows, columns = matrix.columns;
    RationalMatrix input(rows, columns);
    load(input, matrix);

    Result result;
    switch (operation) {
    case Operation::determinant: {
        fmpq_t determinant;
        fmpq_init(determinant);
        fmpq_mat_det(determinant, input.value);
        result.scalar = rational(determinant);
        fmpq_clear(determinant);
        break;
    }
    case Operation::characteristic:
    case Operation::characteristicPolynomial: {
        fmpq_poly_t polynomial;
        fmpq_t coefficient;
        fmpq_poly_init(polynomial);
        fmpq_init(coefficient);
        fmpq_mat_charpoly(polynomial, input.value);
        std::size_t bytes = 0;
        for (slong i = 0; i <= rows; ++i) {
            fmpq_poly_get_coeff_fmpq(coefficient, polynomial, i);
            result.coefficients.push_back(rational(coefficient));
            if (operation == Operation::characteristicPolynomial) {
                const auto q = result.coefficients.back().get_mpq_t();
                bytes += mpz_sizeinbase(mpq_numref(q), 10) + mpz_sizeinbase(mpq_denref(q), 10) + 16;
                if (bytes > 20'000) {
                    result.status = Result::Status::tooLarge;
                    break;
                }
            }
        }
        fmpq_clear(coefficient);
        fmpq_poly_clear(polynomial);
        break;
    }
    case Operation::trace:
    case Operation::conjugateTranspose:
        // These scalar-entry operations are handled by the calculator bridge.
        result.status = Result::Status::verificationFailed;
        break;
    case Operation::modularInverse: {
        result.status = invertModular(input, matrix, modulus, result.matrix, true);
        break;
    }
    case Operation::inverse: {
        RationalMatrix inverse(rows, columns);
        if (!fmpq_mat_inv(inverse.value, input.value)) {
            result.status = Result::Status::singular;
        } else if (!readMatrix(inverse, result.matrix)) {
            result.status = Result::Status::tooLarge;
        }
        break;
    }
    case Operation::rank:
    case Operation::rref:
    case Operation::nullspace: {
        RationalMatrix echelon(rows, columns);
        const slong rank = fmpq_mat_rref(echelon.value, input.value);
        if (operation == Operation::rank) {
            result.scalar = rank;
        } else if (operation == Operation::rref) {
            if (!readMatrix(echelon, result.matrix)) result.status = Result::Status::tooLarge;
        } else {
            std::vector<slong> pivotRows(columns, -1);
            for (slong row = 0, column = 0; row < rank; ++row, ++column) {
                while (fmpq_is_zero(echelon.at(row, column))) ++column;
                pivotRows[column] = row;
            }
            RationalMatrix basis(columns - rank, columns);
            for (slong free = 0, row = 0; free < columns; ++free) {
                if (pivotRows[free] != -1) continue;
                fmpq_one(basis.at(row, free));
                for (slong column = 0; column < columns; ++column)
                    if (pivotRows[column] != -1)
                        fmpq_neg(basis.at(row, column), echelon.at(pivotRows[column], free));
                ++row;
            }
            if (!readMatrix(basis, result.matrix)) result.status = Result::Status::tooLarge;
        }
        break;
    }
    }
    return result;
}

Result powerMod(const Matrix &matrix, const mpz_class &exponent, const mpz_class &modulus,
                const std::function<bool()> &stopped, std::atomic<unsigned long long> *multiplyCount) {
    using Status = Result::Status;
    if (stopped()) return {Status::stopped};
    const slong size = matrix.rows;
    Matrix inverse;
    if (exponent < 0) {
        RationalMatrix input(size, size);
        load(input, matrix);
        const auto status = invertModular(input, matrix, modulus, inverse, false);
        if (status != Status::ok) return {status};
    }
    const auto &entries = exponent < 0 ? inverse.entries : matrix.entries;
    const Modulus mod(modulus);
    ModularMatrix base(size, mod), power(size, mod), scratch(size, mod);
    fmpz_mod_mat_one(power.value, mod.value);
    for (slong row = 0; row < size; ++row) {
        for (slong column = 0; column < size; ++column) {
            auto *entry = fmpz_mod_mat_entry(base.value, row, column);
            fmpz_set_mpz(entry, mpq_numref(entries[row * size + column].get_mpq_t()));
            fmpz_mod_set_fmpz(entry, entry, mod.value);
        }
    }
    const auto multiply = [&](ModularMatrix &left, const ModularMatrix &right) {
        if (stopped()) return false;
        fmpz_mod_mat_mul(scratch.value, left.value, right.value, mod.value);
        if (multiplyCount) ++*multiplyCount;
        fmpz_mod_mat_swap(left.value, scratch.value, mod.value);
        return true;
    };
    mpz_class magnitude = abs(exponent);
    while (magnitude != 0) {
        if (mpz_odd_p(magnitude.get_mpz_t()) && !multiply(power, base)) return {Status::stopped};
        magnitude >>= 1;
        if (magnitude != 0 && !multiply(base, base)) return {Status::stopped};
    }
    if (stopped()) return {Status::stopped};
    Result result;
    result.matrix = {matrix.rows, matrix.columns, {}};
    result.matrix.entries.reserve(entries.size());
    std::size_t bytes = 0;
    mpz_class entry;
    for (slong row = 0; row < size; ++row) {
        for (slong column = 0; column < size; ++column) {
            fmpz_get_mpz(entry.get_mpz_t(), fmpz_mod_mat_entry(power.value, row, column));
            bytes += mpz_sizeinbase(entry.get_mpz_t(), 10) + 3;
            if (bytes > 20'000) return {Status::tooLarge};
            result.matrix.entries.emplace_back(entry);
        }
    }
    return result;
}

AffineSolution affineFromEchelon(Matrix echelon) {
    using Status = AffineSolution::Status;
    const auto columns = echelon.columns;
    if (!echelon.rows || columns < 2 || echelon.entries.size() != echelon.rows * columns)
        return {Status::invalidEchelon};
    const auto variables = columns - 1;
    std::vector<std::size_t> pivotRows(variables, echelon.rows);
    std::size_t nextPivot = 0;
    bool sawZeroRow = false, inconsistent = false;
    for (std::size_t row = 0; row < echelon.rows; ++row) {
        const auto start = echelon.entries.begin() + row * columns;
        const auto pivot = std::find_if(start, start + columns, [](const auto &q) { return q != 0; });
        if (pivot == start + columns) { sawZeroRow = true; continue; }
        const auto column = static_cast<std::size_t>(pivot - start);
        if (sawZeroRow || column < nextPivot || *pivot != 1) return {Status::invalidEchelon};
        for (std::size_t r = 0; r < echelon.rows; ++r)
            if (r != row && echelon.entries[r * columns + column] != 0) return {Status::invalidEchelon};
        nextPivot = column + 1;
        if (column == variables) inconsistent = true;
        else pivotRows[column] = row;
    }
    if (inconsistent) return {Status::inconsistent};

    AffineSolution result;
    result.particular.resize(variables);
    result.directions.columns = variables;
    for (std::size_t column = 0; column < variables; ++column)
        if (pivotRows[column] != echelon.rows)
            result.particular[column] = echelon.entries[pivotRows[column] * columns + variables];
    for (std::size_t free = 0; free < variables; ++free) {
        if (pivotRows[free] != echelon.rows) continue;
        ++result.directions.rows;
        for (std::size_t column = 0; column < variables; ++column) {
            if (pivotRows[column] != echelon.rows)
                result.directions.entries.emplace_back(-echelon.entries[pivotRows[column] * columns + free]);
            else result.directions.entries.emplace_back(column == free ? 1 : 0);
        }
    }
    result.echelon = std::move(echelon);
    return result;
}

AffineSolution solveAffine(const Matrix &a, const std::vector<mpq_class> &b) {
    Matrix augmented{a.rows, a.columns + 1, {}};
    augmented.entries.reserve(augmented.rows * augmented.columns);
    for (std::size_t row = 0; row < a.rows; ++row) {
        const auto start = a.entries.begin() + row * a.columns;
        augmented.entries.insert(augmented.entries.end(), start, start + a.columns);
        augmented.entries.push_back(b[row]);
    }
    auto reduced = compute(Operation::rref, augmented, {});
    if (reduced.status != Result::Status::ok) return {AffineSolution::Status::tooLarge};
    return affineFromEchelon(std::move(reduced.matrix));
}

} // namespace linear

/// Tax logic used to demonstrate test-file selection: this file has its
/// own test file (`test/tax_test.dart`) that imports nothing from
/// `pricing.dart`, and vice versa. Mutants here must only run the tax
/// tests, never the pricing tests.
library;

/// 10% consumption tax inside the prefecture, 8% outside.
double salesTax(double amount, bool inPrefecture) {
  if (inPrefecture) {
    return amount * 0.1;
  }
  return amount * 0.08;
}

/// Any positive amount is taxable.
bool isTaxable(double amount) {
  return amount > 0;
}

/// Students and seniors are tax exempt; either flag is enough, and the
/// tests cover the mixed cases, so the `||` -> `&&` mutant is killed.
bool taxExempt(bool isStudent, bool isSenior) {
  return isStudent || isSenior;
}

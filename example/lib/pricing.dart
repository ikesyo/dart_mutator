/// Pricing logic used as the mutation-testing demo target.
///
/// The tests in `test/pricing_test.dart` are deliberately thorough for
/// most functions, but leave the boundary of [freeShipping] and the
/// mixed-input cases of [promoEligible] unchecked, so those two mutants
/// survive.
library;

/// 10% off for members spending strictly over 100.
double applyDiscount(double price, bool isMember) {
  if (isMember && price > 100) {
    return price * 0.9;
  }
  return price;
}

/// Loyalty points: the amount plus a flat bonus.
int bonusPoints(int amount) {
  return amount + 10;
}

/// Free shipping at exactly 5000 or more.
///
/// The boundary value 5000 itself is *not* tested, so the mutant
/// `>=` -> `>` survives.
bool freeShipping(int total) {
  return total >= 5000;
}

/// Both conditions must hold to use a coupon.
bool canUseCoupon(bool isLoggedIn, bool hasCoupon) {
  return isLoggedIn && hasCoupon;
}

/// Eligible for a promotion when either flag is set.
///
/// Only (true, true) and (false, false) are tested, so the mutant
/// `||` -> `&&` survives.
bool promoEligible(bool hasAccount, bool hasGuestPass) {
  return hasAccount || hasGuestPass;
}

/// Whether the feature flag literal is on.
bool featureEnabled() {
  return true;
}

/// Total for [quantity] items at [unitPrice] each.
double bulkTotal(double unitPrice, int quantity) {
  var subtotal = unitPrice * quantity;
  if (quantity < 5) {
    return subtotal;
  }
  return subtotal - 5;
}

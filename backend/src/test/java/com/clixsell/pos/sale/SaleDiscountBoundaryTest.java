package com.clixsell.pos.sale;

import com.clixsell.pos.common.ValidationException;
import com.clixsell.pos.product.Product;
import com.clixsell.pos.product.ProductRequest;
import com.clixsell.pos.store.Store;
import com.clixsell.pos.store.StoreRequest;
import com.clixsell.pos.supplier.Supplier;
import com.clixsell.pos.user.Role;
import com.clixsell.pos.user.User;
import org.junit.jupiter.api.Test;
import org.springframework.test.util.ReflectionTestUtils;

import java.math.BigDecimal;
import java.math.RoundingMode;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * BUG-2 regression: a percentage discount EQUAL to the store's maximum is accepted, anything above it is
 * refused — even when it rounds to the same amount — and amount discounts, tax and totals are unchanged.
 * All with BigDecimal (no floating-point arithmetic in the checks).
 */
class SaleDiscountBoundaryTest {

    private static Store store(double tax, double maxPercent) {
        Store s = Store.create(new StoreRequest("Shini", null, null, tax, maxPercent));
        ReflectionTestUtils.setField(s, "storeId", 1L);
        return s;
    }

    private static Sale saleOf(Store store, double price, int qty) {
        Product p = Product.create(new ProductRequest("Edge", "10000001", "dairy", price, qty, 1,
                "Co", null, null), new Supplier("Co", store), store);
        ReflectionTestUtils.setField(p, "productId", 1L);
        Sale sale = Sale.start(store, User.create(Role.CASHIER, store, "shini.ahmad", "Ahmad", "hash"));
        sale.addItem(p, qty);
        return sale;
    }

    private static void refused(Sale sale, DiscountType type, double value) {
        assertThatThrownBy(() -> sale.calculateTotal(type, value))
                .as("%s %s on %s", type, value, sale.getSubtotal())
                .isInstanceOf(ValidationException.class);
    }

    @Test
    void percentEqualToTheMaximum_isAccepted_evenWhenTheExactAmountHasMoreThanTwoDecimals() {
        Sale sale = saleOf(store(16, 10), 12.34, 1);
        sale.calculateTotal(DiscountType.PERCENT, 10.0);          // 1.234 → recorded 1.23
        assertThat(sale.getDiscount()).isEqualTo(1.23);
        assertThat(sale.getTax()).isEqualTo(1.78);                // 11.11 × 16% = 1.7776
        assertThat(sale.getTotal()).isEqualTo(12.89);
        sale.calculateTotal(DiscountType.AMOUNT, 1.23);           // the same amount typed as money
        assertThat(sale.getDiscount()).isEqualTo(1.23);
        assertThat(sale.getTotal()).isEqualTo(12.89);
    }

    @Test
    void aboveTheMaximum_isRefused_evenWhenItRoundsToTheSameAmount() {
        Sale sale = saleOf(store(16, 10), 12.34, 1);
        refused(sale, DiscountType.PERCENT, 10.001);              // 1.234123… → would also record 1.23
        refused(sale, DiscountType.PERCENT, 10.0000001);
        refused(sale, DiscountType.PERCENT, 10.01);
        refused(sale, DiscountType.PERCENT, 11.0);
        refused(sale, DiscountType.AMOUNT, 1.24);
        refused(sale, DiscountType.AMOUNT, 1.2341);               // rounds to 1.23, still above
        sale.calculateTotal(DiscountType.PERCENT, 9.999);         // just below: accepted
        assertThat(sale.getDiscount()).isEqualTo(1.23);
    }

    @Test
    void whenTheMaximumRoundsUp_theRoundedAmountIsTheLimitForAmountsAsBefore() {
        Sale sale = saleOf(store(16, 10), 12.35, 1);              // max = 1.235
        sale.calculateTotal(DiscountType.PERCENT, 10.0);          // recorded 1.24 (half-up)
        assertThat(sale.getDiscount()).isEqualTo(1.24);
        assertThat(sale.getTotal()).isEqualTo(12.89);             // 11.11 + 1.78
        sale.calculateTotal(DiscountType.AMOUNT, 1.24);           // unchanged behaviour: accepted
        assertThat(sale.getDiscount()).isEqualTo(1.24);
        refused(sale, DiscountType.AMOUNT, 1.25);
        refused(sale, DiscountType.PERCENT, 10.0001);
    }

    @Test
    void zeroNegativeAndInvalidDiscounts() {
        Sale sale = saleOf(store(16, 10), 12.34, 1);
        sale.calculateTotal(DiscountType.PERCENT, 0.0);
        assertThat(sale.getDiscount()).isZero();
        assertThat(sale.getTotal()).isEqualTo(14.31);             // 12.34 + 1.9744 → 1.97
        sale.calculateTotal(DiscountType.AMOUNT, 0.0);
        assertThat(sale.getDiscount()).isZero();
        sale.calculateTotal(null, null);
        assertThat(sale.getDiscount()).isZero();
        refused(sale, DiscountType.PERCENT, -1.0);
        refused(sale, DiscountType.AMOUNT, -0.01);
        refused(sale, DiscountType.PERCENT, 100.01);
        refused(sale, DiscountType.PERCENT, Double.NaN);
        refused(sale, DiscountType.AMOUNT, Double.POSITIVE_INFINITY);
    }

    @Test
    void smallPrices() {
        Sale sale = saleOf(store(16, 10), 0.10, 1);
        sale.calculateTotal(DiscountType.PERCENT, 10.0);          // 0.01 exactly
        assertThat(sale.getDiscount()).isEqualTo(0.01);
        assertThat(sale.getTotal()).isEqualTo(0.10);              // 0.09 + 0.0144 → 0.01
        refused(sale, DiscountType.AMOUNT, 0.02);
        refused(sale, DiscountType.PERCENT, 10.5);
    }

    @Test
    void largeInvoiceTotals() {
        Sale sale = saleOf(store(16, 10), 999_999.99, 10);       // subtotal 9,999,999.90
        sale.calculateTotal(DiscountType.PERCENT, 10.0);
        assertThat(sale.getSubtotal()).isEqualTo(9_999_999.90);
        assertThat(sale.getDiscount()).isEqualTo(999_999.99);
        assertThat(sale.getTax()).isEqualTo(1_439_999.99);        // 8,999,999.91 × 16% = 1,439,999.9856
        assertThat(sale.getTotal()).isEqualTo(10_439_999.90);
        sale.calculateTotal(DiscountType.AMOUNT, 999_999.99);
        assertThat(sale.getDiscount()).isEqualTo(999_999.99);
        refused(sale, DiscountType.AMOUNT, 1_000_000.00);
        refused(sale, DiscountType.PERCENT, 10.0000001);
    }

    @Test
    void otherTaxRateAndMaximum() {
        Sale sale = saleOf(store(17, 20), 12.34, 1);
        sale.calculateTotal(DiscountType.PERCENT, 20.0);          // 2.468 → 2.47
        assertThat(sale.getDiscount()).isEqualTo(2.47);
        assertThat(sale.getTax()).isEqualTo(1.68);                // 9.87 × 17% = 1.6779
        assertThat(sale.getTotal()).isEqualTo(11.55);
        refused(sale, DiscountType.PERCENT, 20.001);
        refused(sale, DiscountType.AMOUNT, 2.48);
        Sale none = saleOf(store(0, 0), 12.34, 1);                // a store that allows no discount
        none.calculateTotal(DiscountType.PERCENT, 0.0);
        refused(none, DiscountType.PERCENT, 0.001);
        refused(none, DiscountType.AMOUNT, 0.01);
    }

    /** Every subtotal from 0.01 to 2,000.00 and several maximums: the limit is exact on both sides. */
    @Test
    void sweep_everySubtotal_atTheLimitAccepted_aboveRefused() {
        double[] maximums = {5, 7.5, 10, 12.5, 33.33};
        for (long cents = 1; cents <= 200_000; cents++) {
            BigDecimal sub = BigDecimal.valueOf(cents, 2);
            for (double max : maximums) {
                BigDecimal atMax = Sale.discountAmount(sub, DiscountType.PERCENT, max);
                assertThat(Sale.discountTooHigh(sub, DiscountType.PERCENT, atMax, max)).as("%s%% of %s", max, sub).isFalse();
                BigDecimal above = Sale.discountAmount(sub, DiscountType.PERCENT, new BigDecimal(Double.toString(max))
                        .add(new BigDecimal("0.001")).doubleValue());
                assertThat(Sale.discountTooHigh(sub, DiscountType.PERCENT, above, max)).as("above %s%% of %s", max, sub).isTrue();
                BigDecimal maxMoney = sub.multiply(new BigDecimal(Double.toString(max))).divide(BigDecimal.valueOf(100))
                        .setScale(2, RoundingMode.HALF_UP);
                assertThat(Sale.discountTooHigh(sub, DiscountType.AMOUNT, maxMoney, max)).isFalse();
                assertThat(Sale.discountTooHigh(sub, DiscountType.AMOUNT, maxMoney.add(new BigDecimal("0.01")), max)).isTrue();
            }
        }
    }
}

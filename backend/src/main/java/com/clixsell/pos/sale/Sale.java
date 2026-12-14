package com.clixsell.pos.sale;

import com.clixsell.pos.common.ConflictException;
import com.clixsell.pos.common.LocalDateTimeTextConverter;
import com.clixsell.pos.common.ValidationException;
import com.clixsell.pos.product.Product;
import com.clixsell.pos.store.Store;
import com.clixsell.pos.user.User;
import jakarta.persistence.CascadeType;
import jakarta.persistence.Column;
import jakarta.persistence.Convert;
import jakarta.persistence.Entity;
import jakarta.persistence.EnumType;
import jakarta.persistence.Enumerated;
import jakarta.persistence.FetchType;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.JoinColumn;
import jakarta.persistence.ManyToOne;
import jakarta.persistence.OneToMany;
import jakarta.persistence.OneToOne;
import jakarta.persistence.OrderBy;
import jakarta.persistence.Table;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * An invoice / sale and its business logic (report: Sale class, SALES table,
 * Figures 3.12, 3.14 and 3.17).
 *
 * <ul>
 *   <li>{@link #addItem} – add a product (same product again = higher quantity)</li>
 *   <li>{@link #calculateTotal} – subtotal → discount (limited per store) → tax → total</li>
 *   <li>{@link #suspend} / {@link #cancel} – pause or cancel the invoice</li>
 *   <li>{@link #completeSale} – check stock, take it out of inventory, record the
 *       payment and issue the QR receipt</li>
 * </ul>
 * Every sale belongs to one store and is made by one cashier (store_id, cashier_id).
 */
@Entity
@Table(name = "sales")
public class Sale {

    public static final int MAX_LINES = 200;

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    @Column(name = "sale_id")
    private Long saleId;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "store_id", nullable = false, updatable = false)
    private Store store;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "cashier_id", nullable = false)
    private User cashier;

    @Column(name = "invoice_number", nullable = false, updatable = false)
    private String invoiceNumber;

    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    private SaleStatus status;

    @Column(nullable = false)
    private double subtotal;

    @Column(nullable = false)
    private double discount;

    @Column(name = "tax_rate", nullable = false)
    private double taxRate;

    @Column(nullable = false)
    private double tax;

    @Column(nullable = false)
    private double total;

    @Column(name = "created_at", nullable = false)
    @Convert(converter = LocalDateTimeTextConverter.class)
    private LocalDateTime createdAt;

    @Column(name = "updated_at", nullable = false)
    @Convert(converter = LocalDateTimeTextConverter.class)
    private LocalDateTime updatedAt;

    @Column(name = "completed_at")
    @Convert(converter = LocalDateTimeTextConverter.class)
    private LocalDateTime completedAt;

    /** V7: the cash shift a COMPLETED sale belongs to (null = no shift; never set on other states). */
    @Column(name = "shift_id")
    private Long shiftId;

    /**
     * V7, D4: cash rounding in agorot (payable − total; 0 = none). The invoice total itself is never
     * changed; the payment records total + rounding. Fixed once the sale is completed.
     */
    /** Offline & Sync M1: the checkout's request id (V7 column, unique per store); null = none sent. */
    @Column(name = "client_request_id")
    private String clientRequestId;

    @Column(name = "rounding_minor", nullable = false)
    private long roundingMinor = 0;

    /** V10: the currency of the cash handed over (ILS, or one foreign currency for the whole invoice). */
    @Column(name = "cash_currency", nullable = false)
    private String cashCurrency = "ILS";

    @OneToMany(mappedBy = "sale", cascade = CascadeType.ALL, orphanRemoval = true)
    @OrderBy("saleItemId")
    private List<SaleItem> items = new ArrayList<>();

    @OneToMany(mappedBy = "sale", cascade = CascadeType.ALL, orphanRemoval = true)
    private List<Payment> payments = new ArrayList<>();

    @OneToOne(mappedBy = "sale", cascade = CascadeType.ALL, orphanRemoval = true)
    private Receipt receipt;

    protected Sale() {
    }

    /**
     * Starts a new invoice of {@code store} made by {@code cashier}. It takes the
     * store's next invoice number, so call it only when the invoice is saved.
     */
    public static Sale start(Store store, User cashier) {
        Sale sale = new Sale();
        sale.store = store;
        sale.cashier = cashier;
        sale.invoiceNumber = store.takeNextInvoiceNumber();
        sale.createdAt = now();
        sale.updatedAt = sale.createdAt;
        sale.taxRate = store.getTaxRate();
        return sale;
    }

    // ── Items ─────────────────────────────────────────────────────────────

    /** Removes every line (used before the lines are sent again). */
    public void clearItems() {
        requireOpen();
        items.clear();
    }

    /**
     * Adds {@code quantity} units of {@code product} at its current selling
     * price. A product already on the invoice gets a higher quantity instead
     * of a second line.
     */
    public void addItem(Product product, int quantity) {
        addItem(product, quantity, null);
    }

    /** Adds pieces ({@code pkg} null) or packages of a product; the same product AND unit merge. */
    public void addItem(Product product, int quantity, PackageSnapshot pkg) {
        requireOpen();
        SaleItem.validateQuantity(quantity);
        if (!product.belongsTo(store.getStoreId())) {
            throw new IllegalArgumentException("Product of another store");
        }
        Long pkgId = pkg == null ? null : pkg.packageId();
        for (SaleItem item : items) {
            if (item.getProduct() != null && Objects.equals(item.getProduct().getProductId(), product.getProductId())
                    && Objects.equals(item.getPackageId(), pkgId)) {
                item.updateQuantity(item.getQuantity() + quantity);
                return;
            }
        }
        if (items.size() >= MAX_LINES) {
            throw new ValidationException(Map.of("items", "An invoice can have at most " + MAX_LINES + " products"));
        }
        items.add(SaleItem.of(this, product, quantity, pkg));
    }

    // ── Totals ────────────────────────────────────────────────────────────

    /**
     * Calculates the invoice (SR10):
     * subtotal = Σ line totals; discount (amount or % of subtotal, at most the
     * store's maximum %); tax = (subtotal − discount) × store tax rate;
     * total = subtotal − discount + tax. All rounded to 2 decimals.
     *
     * @throws ValidationException for an invalid or too large discount
     */
    public void calculateTotal(DiscountType discountType, Double discountValue) {
        requireOpen();
        BigDecimal sub = BigDecimal.ZERO;
        for (SaleItem item : items) {
            sub = sub.add(Money.of(item.getLineTotal()));
        }
        subtotal = Money.round(sub);

        BigDecimal disc = discountAmount(Money.of(subtotal), discountType, discountValue);
        if (discountTooHigh(Money.of(subtotal), discountType, disc, store.getMaxDiscountPercent())) {
            throw new ValidationException(Map.of("discountValue",
                    "Discount cannot be more than " + trim(store.getMaxDiscountPercent()) + "% of the subtotal"));
        }
        discount = Money.round(disc);

        taxRate = store.getTaxRate();
        BigDecimal taxable = Money.of(subtotal).subtract(Money.of(discount));
        tax = Money.round(taxable.multiply(Money.of(taxRate)).divide(BigDecimal.valueOf(100)));
        total = Money.round(taxable.add(Money.of(tax)));
        updatedAt = now();
    }

    /**
     * Whether a discount is above the store's maximum. Both sides are compared EXACTLY as calculated
     * (BigDecimal, before rounding to agorot), so a percentage equal to the maximum is always accepted and
     * one above it is always refused, even when both round to the same amount (10% of 12.34 = 1.234 is
     * accepted; 10.001% = 1.2341 is refused). An amount discount is money the cashier typed: it may be at most
     * the maximum rounded half-up to agorot, the same amount a maximum percentage records (the POS app
     * offers the same limit).
     */
    static boolean discountTooHigh(BigDecimal subtotal, DiscountType type, BigDecimal discount, double maxPercent) {
        BigDecimal max = subtotal.multiply(Money.of(maxPercent)).divide(BigDecimal.valueOf(100));
        if (type == DiscountType.PERCENT) return discount.compareTo(max) > 0;
        return discount.compareTo(max.setScale(2, java.math.RoundingMode.HALF_UP)) > 0;
    }

    static BigDecimal discountAmount(BigDecimal subtotal, DiscountType type, Double value) {
        if (value == null || value == 0) return BigDecimal.ZERO;
        if (value.isNaN() || value.isInfinite() || value < 0) {
            throw new ValidationException(Map.of("discountValue", "Discount must be 0 or more"));
        }
        if (type == DiscountType.PERCENT) {
            if (value > 100) {
                throw new ValidationException(Map.of("discountValue", "Discount cannot be more than 100%"));
            }
            return subtotal.multiply(Money.of(value)).divide(BigDecimal.valueOf(100));
        }
        return Money.of(value);
    }

    // ── Invoice life ──────────────────────────────────────────────────────

    /** Pauses the invoice so it can be resumed later (SR9). Stock is not reserved. */
    public void suspend() {
        requireOpen();
        requireItems();
        status = SaleStatus.SUSPENDED;
        updatedAt = now();
    }

    /** Cancels a suspended invoice. It is kept, marked CANCELED, for the record. */
    public void cancel() {
        if (status != SaleStatus.SUSPENDED) {
            throw new ConflictException("SALE_NOT_SUSPENDED", null, "Only a suspended invoice can be canceled");
        }
        status = SaleStatus.CANCELED;
        updatedAt = now();
    }

    /**
     * Completes the sale (Figure 3.17, steps 9–15): every product must have
     * enough stock; then the stock is reduced, the payment recorded and the
     * QR receipt issued. If any product is short, nothing changes.
     *
     * @throws InsufficientStockException listing the products that are short
     */
    /** Completes the sale in a cash shift (see {@link #completeSale(PaymentMethod)}). */
    public void completeSale(PaymentMethod method, Long shiftId) {
        completeSale(method, shiftId, 0);
    }

    /** Completes the sale; a CASH payment is rounded to {@code cashRoundingStep} agorot (D4, 0 = none). */
    public void completeSale(PaymentMethod method, Long shiftId, int cashRoundingStep) {
        prepareCashRounding(method, cashRoundingStep);
        completeSale(method);
        this.shiftId = shiftId;
    }

    /**
     * Sets the cash rounding BEFORE completion, so a resumed invoice can be written with it before
     * its payment is inserted (the database checks payment = total + rounding).
     */
    public void prepareCashRounding(PaymentMethod method, int cashRoundingStep) {
        requireOpen();
        this.roundingMinor = method == PaymentMethod.CASH ? cashRounding(totalMinor(), cashRoundingStep) : 0;
    }

    /** Nearest multiple of the step, an exact midpoint UP (19.95 → 20.00 at 0.10); minus the total. */
    public static long cashRounding(long totalMinor, int step) {
        if (step <= 0) return 0;
        long q = totalMinor / step, r = totalMinor % step;
        return (2 * r >= step ? q + 1 : q) * step - totalMinor;
    }

    /** The invoice total in agorot. */
    public long totalMinor() {
        return BigDecimal.valueOf(total).movePointRight(2).setScale(0, RoundingMode.HALF_UP).longValueExact();
    }

    /** What the customer pays: total + cash rounding, in agorot. */
    public long payableMinor() {
        return totalMinor() + roundingMinor;
    }

    public String getCashCurrency() {
        return cashCurrency;
    }

    /**
     * V10: a completed CASH sale paid with foreign cash. Its payment records the converted ILS value handed over and the
     * ILS change (converted − amount due); the payment amount itself stays the amount due.
     */
    public void recordForeignCash(String currency, long convertedIlsMinor, long changeIlsMinor) {
        if (getPaymentMethod() != PaymentMethod.CASH || payments.size() != 1 || convertedIlsMinor - changeIlsMinor != payableMinor()) {
            throw new IllegalStateException("Foreign cash needs one CASH payment of the amount due");
        }
        this.cashCurrency = currency;
        payments.get(0).recordTender(convertedIlsMinor, changeIlsMinor);
    }

    public long getRoundingMinor() {
        return roundingMinor;
    }

    public Long getShiftId() {
        return shiftId;
    }

    public void completeSale(PaymentMethod method) {
        requireOpen();
        requireItems();
        if (method == null) {
            throw new ValidationException(Map.of("paymentMethod", "Choose a payment method"));
        }
        Map<String, String> shortages = new LinkedHashMap<>();
        // pieces and packages of one product share its stock (in base units)
        Map<Long, Integer> needed = new LinkedHashMap<>();
        for (SaleItem item : items) {
            Product p = item.getProduct();
            if (p == null) {
                shortages.put(item.getProductName(), "This product is no longer available");
            } else {
                needed.merge(p.getProductId(), item.getBaseUnits(), Integer::sum);
            }
        }
        for (SaleItem item : items) {
            Product p = item.getProduct();
            if (p != null && p.getQuantity() < needed.get(p.getProductId())) {
                shortages.put(item.getProductName(), "Only " + p.getQuantity() + " left in stock");
            }
        }
        if (!shortages.isEmpty()) {
            throw new InsufficientStockException(shortages);
        }
        for (SaleItem item : items) {
            item.getProduct().updateStock(-item.getBaseUnits());
            item.recordUnitCost(); // sale-time cost snapshot for profit
        }
        LocalDateTime now = now();
        status = SaleStatus.COMPLETED;
        completedAt = now;
        updatedAt = now;
        payments.add(new Payment(this, method, BigDecimal.valueOf(payableMinor(), 2).doubleValue(), now));
        receipt = Receipt.issue(this, now);
    }

    private void requireOpen() {
        if (status == SaleStatus.COMPLETED || status == SaleStatus.CANCELED) {
            throw new ConflictException("SALE_CLOSED", null, "This invoice is already " + status.name().toLowerCase());
        }
    }

    private void requireItems() {
        if (items.isEmpty()) {
            throw new ValidationException(Map.of("items", "Add at least one product to the invoice"));
        }
    }

    private static String trim(double d) {
        return d == Math.rint(d) ? String.valueOf((long) d) : String.valueOf(d);
    }

    private static LocalDateTime now() {
        return LocalDateTime.now().withNano(0);
    }

    // ── Getters ───────────────────────────────────────────────────────────

    public boolean belongsTo(long storeId) {
        return store.getStoreId() != null && store.getStoreId() == storeId;
    }

    /** The payment method of a completed sale, or null. */
    public String getClientRequestId() { return clientRequestId; }

    /** Set once, when the sale is completed with a request id. */
    void setClientRequestId(String id) {
        if (clientRequestId != null && !clientRequestId.equals(id)) {
            throw new IllegalStateException("The request id of a sale never changes");
        }
        clientRequestId = id;
    }

    public PaymentMethod getPaymentMethod() {
        return payments.isEmpty() ? null : payments.get(0).getMethod();
    }

    public Long getSaleId() { return saleId; }
    public Store getStore() { return store; }
    public User getCashier() { return cashier; }
    public String getInvoiceNumber() { return invoiceNumber; }
    public SaleStatus getStatus() { return status; }
    public double getSubtotal() { return subtotal; }
    public double getDiscount() { return discount; }
    public double getTaxRate() { return taxRate; }
    public double getTax() { return tax; }
    public double getTotal() { return total; }
    public LocalDateTime getCreatedAt() { return createdAt; }
    public LocalDateTime getUpdatedAt() { return updatedAt; }
    public LocalDateTime getCompletedAt() { return completedAt; }
    public List<SaleItem> getItems() { return Collections.unmodifiableList(items); }
    public Receipt getReceipt() { return receipt; }
}

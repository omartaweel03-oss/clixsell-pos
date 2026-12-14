package com.clixsell.pos.sale;

import com.clixsell.pos.cheque.ChequeService;
import com.clixsell.pos.packaging.PackageController;
import com.clixsell.pos.shift.ShiftService;
import com.clixsell.pos.activity.ActivityEventType;
import com.clixsell.pos.activity.ActivityLogService;
import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.common.ConflictException;
import com.clixsell.pos.common.NotFoundException;
import com.clixsell.pos.common.ValidationException;
import com.clixsell.pos.product.Product;
import com.clixsell.pos.product.ProductRepository;
import com.clixsell.pos.store.Store;
import com.clixsell.pos.store.StoreRepository;
import com.clixsell.pos.user.User;
import com.clixsell.pos.user.UserRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * POS operations for the logged-in cashier's store (Figure 3.17).
 *
 * <p>Each operation is one database transaction: completing a sale checks the
 * stock, reduces it and saves the sale, its lines, payment and receipt
 * together, or saves nothing at all. The store always comes from the logged-in
 * user, so one store can never see or change another store's invoices.
 *
 * <p>For Guardian Mode the activity log records, with the LOGGED-IN user (not
 * the cashier who started the invoice): a completed sale that has a discount
 * (the user who completed it set the final discount) and a canceled invoice.
 */
@Service
@Transactional
public class SaleService {

    private final SaleRepository sales;
    private final ProductRepository products;
    private final StoreRepository stores;
    private final UserRepository users;
    private final ActivityLogService activity;
    private final ShiftService shifts;
    private final PackageController.PackageService packages;
    private final ChequeService cheques;
    private final org.springframework.context.ApplicationEventPublisher events;
    private final com.clixsell.pos.fx.FxCheckout fx;

    public SaleService(SaleRepository sales, ProductRepository products, StoreRepository stores,
                       UserRepository users, ActivityLogService activity, ShiftService shifts,
                       PackageController.PackageService packages, ChequeService cheques,
                       org.springframework.context.ApplicationEventPublisher events,
                       com.clixsell.pos.fx.FxCheckout fx) {
        this.fx = fx;
        this.sales = sales;
        this.products = products;
        this.stores = stores;
        this.users = users;
        this.activity = activity;
        this.shifts = shifts;
        this.packages = packages;
        this.cheques = cheques;
        this.events = events;
    }

    /** Offline & Sync M1: the id of one checkout (as other request keys in the system). */
    private static final java.util.regex.Pattern REQUEST_ID = java.util.regex.Pattern.compile("[A-Za-z0-9_-]{8,100}");

    /** A completed checkout and whether it was completed by THIS request (false = an earlier one, replayed). */
    public record Outcome(SaleResponse sale, boolean replayed) {
    }

    /** Completes the current invoice (new or resumed): stock, payment and receipt. */
    public SaleResponse complete(CurrentUser user, SaleRequest request) {
        return completeOnce(user, request).sale();
    }

    /**
     * Completes a checkout at most once per request id (Offline & Sync M1). A request whose id already
     * completed a sale in this store gets THAT sale back — nothing is sold, paid, deducted or recorded
     * again — provided it describes the same sale; the id with other sale data is refused (409
     * REQUEST_KEY_USED). Requests run one after another on the single database connection, so two
     * simultaneous requests with one id cannot both complete; the V7 unique index (store_id,
     * client_request_id) is the last line of defence. Without an id the behaviour is unchanged.
     */
    public Outcome completeOnce(CurrentUser user, SaleRequest request) {
        String key = request == null ? null : request.clientRequestId();
        if (key != null) {
            if (!REQUEST_ID.matcher(key).matches()) {
                throw new ValidationException(Map.of("clientRequestId", "A request id has 8–100 letters, digits, - or _"));
            }
            java.util.Optional<Sale> done = sales.findByStore_StoreIdAndClientRequestId(user.requireStoreId(), key);
            if (done.isPresent()) return new Outcome(replay(done.get(), request), true);
        }
        return new Outcome(completeNew(user, request, key), false);
    }

    /** The sale an earlier request with this id completed — only if this request describes the same sale. */
    private SaleResponse replay(Sale s, SaleRequest r) {
        if (!sameSale(s, r)) {
            throw new ConflictException("REQUEST_KEY_USED", "clientRequestId",
                    "This request id was already used for a different sale (invoice " + s.getInvoiceNumber() + ")");
        }
        SaleResponse response = view(s);
        if (response.fx() != null) {
            // the locked conversion of the first request; today's rate is not looked at again
            if (r.cashReceived() != null) {
                throw new ValidationException(Map.of("cashReceived", "This sale was paid in " + s.getCashCurrency()));
            }
            return response;
        }
        BigDecimal change = replayedChange(r, s);
        return change == null ? response : response.withCash(r.cashReceived().doubleValue(), change.doubleValue());
    }

    /**
     * The amount handed over is not stored (Milestone B: it is never revenue, the payment is recorded at the
     * amount due), so a replay checks it with EXACTLY the rules of a first checkout — cash sales only, at most
     * 2 decimals, enough to cover — against the amount due AS RECORDED (cash rounding included), and works the
     * change out again. Nothing is written: the payment, stock and drawer stay as the first request left them.
     */
    static BigDecimal replayedChange(SaleRequest r, Sale s) {
        BigDecimal received = r.cashReceived();
        if (received == null) return null;
        if (r.paymentMethod() != PaymentMethod.CASH) {
            throw new ValidationException(Map.of("cashReceived", "The amount received is only for cash payments"));
        }
        if (received.signum() <= 0 || received.stripTrailingZeros().scale() > 2) {
            throw new ValidationException(Map.of("cashReceived", "Enter the amount received, with at most 2 decimals"));
        }
        BigDecimal due = BigDecimal.valueOf(s.payableMinor(), 2);
        if (received.compareTo(due) < 0) {
            throw new ValidationException(Map.of("cashReceived", "The amount received is "
                    + received.setScale(2, RoundingMode.HALF_UP).toPlainString() + "; still to pay: "
                    + due.subtract(received).setScale(2, RoundingMode.HALF_UP).toPlainString()));
        }
        return received.subtract(due).setScale(2, RoundingMode.HALF_UP);
    }

    /** Same lines (product, unit, quantity — merged as the invoice merges them), payment, discount, cheque. */
    private boolean sameSale(Sale s, SaleRequest r) {
        if (s.getStatus() != SaleStatus.COMPLETED) return false;
        if (r.saleId() != null && !r.saleId().equals(s.getSaleId())) return false;
        if (r.paymentMethod() != s.getPaymentMethod()) return false;
        String currency = r.cashCurrency() == null ? "ILS" : r.cashCurrency();
        if (!currency.equals(s.getCashCurrency())) return false;
        if (com.clixsell.pos.fx.FxCheckout.isForeign(currency)
                && !com.clixsell.pos.fx.FxCheckout.sameTender(fx.locked(s.getSaleId()), currency, r.cashReceivedForeign())) return false;
        if (r.items() == null || r.items().isEmpty()) return false;
        Map<String, Integer> asked = new java.util.TreeMap<>();
        for (SaleRequest.Line l : r.items()) {
            if (l == null || l.productId() == null || l.quantity() == null) return false;
            asked.merge(l.productId() + "/" + l.packageId(), l.quantity(), Integer::sum);
        }
        Map<String, Integer> sold = new java.util.TreeMap<>();
        for (SaleItem i : s.getItems()) {
            sold.merge((i.getProduct() == null ? null : i.getProduct().getProductId()) + "/" + i.getPackageId(),
                    i.getQuantity(), Integer::sum);
        }
        if (!asked.equals(sold)) return false;
        BigDecimal discount;
        try {
            discount = Sale.discountAmount(Money.of(s.getSubtotal()), r.discountType(), r.discountValue());
        } catch (ValidationException e) {
            return false;
        }
        // The invoice records the discount rounded half-up to agorot (Sale.calculateTotal → Money.round), so
        // the request's discount is compared at that same precision: 2% of 12.34 = 0.2468 is recorded as 0.25.
        // Any request whose recorded discount would differ by even one agora is still a different sale.
        if (Money.cents(discount) != Money.cents(Money.of(s.getDiscount()))) return false;
        if (s.getPaymentMethod() == PaymentMethod.CHEQUE) {
            if (r.cheque() == null) return false;
            String[] c = cheques.numberAndBank(s.getStore().getStoreId(), s.getSaleId());
            String number = r.cheque().number() == null ? "" : r.cheque().number().strip();
            String bank = r.cheque().bank() == null ? "" : r.cheque().bank().strip();
            return c != null && c[0].equals(number) && c[1].equals(bank);
        }
        return r.cheque() == null;
    }

    private SaleResponse completeNew(CurrentUser user, SaleRequest request, String key) {
        Sale sale = openSale(user, request);
        int step = sale.getStore().getCashRoundingMinor();
        boolean foreign = foreignCash(request);
        BigDecimal change = foreign ? null : cashChange(request, sale, step);
        // feature 9: a cheque sale needs its cheque (checked before anything changes)
        SaleRequest.Cheque cheque = null;
        if (request.paymentMethod() == PaymentMethod.CHEQUE) {
            cheque = cheques.validate(sale.getStore().getStoreId(), request.cheque(), sale.totalMinor());
        } else if (request.cheque() != null) {
            throw new ValidationException(Map.of("cheque", "Cheque details are only for a cheque payment"));
        }
        sale.prepareCashRounding(request.paymentMethod(), step);
        if (request.saleId() != null) {
            // A resumed invoice already exists: Hibernate writes INSERTs (the payment) before UPDATEs
            // (the recalculated total), so the payment would briefly sit next to the OLD total. Write
            // the new total first; V7 checks every payment against the invoice it pays.
            sales.saveAndFlush(sale);
        }
        // the completing user's open cash shift (refused before any change when the store requires one)
        Long shiftId = shifts.shiftForTill(user, true);
        // V10 foreign cash: every check (rate, shift currency, amount, payable and available ILS change) before the sale is written
        com.clixsell.pos.fx.FxCheckout.Quote quote = !foreign ? null : fx.quote(sale.getStore().getStoreId(), shiftId,
                request.cashCurrency(), request.cashReceivedForeign(), request.appliedRateId(), sale.payableMinor());
        sale.completeSale(request.paymentMethod(), shiftId, step);
        if (quote != null) sale.recordForeignCash(quote.currency(), quote.convertedIlsMinor(), quote.changeIlsMinor());
        if (key != null) sale.setClientRequestId(key);
        Sale saved = sales.save(sale);
        if (quote != null) {
            sales.flush(); // the sale and its payment exist; the locked conversion points to them (checked again at COMMIT)
            fx.record(saved.getSaleId(), saved.getStore().getStoreId(), shiftId, quote);
        }
        if (cheque != null) {
            sales.flush(); // the sale and its payment exist; the cheque points to them
            cheques.record(saved.getStore().getStoreId(), saved.getSaleId(), user.userId(), cheque);
        }
        if (saved.getDiscount() > 0) {
            // The discount is calculated again from THIS request (openSale → calculateTotal),
            // so the user completing the sale is the one who applied the final discount.
            Map<String, Object> d = new LinkedHashMap<>();
            d.put("invoiceNumber", saved.getInvoiceNumber());
            d.put("subtotal", saved.getSubtotal());
            d.put("discount", saved.getDiscount());
            d.put("percent", BigDecimal.valueOf(saved.getDiscount() * 100 / saved.getSubtotal())
                    .setScale(2, RoundingMode.HALF_UP).doubleValue());
            d.put("maxPercentAtSale", saved.getStore().getMaxDiscountPercent());
            d.put("total", saved.getTotal());
            d.put("startedByUserId", saved.getCashier().getUserId());
            d.put("resumed", request.saleId() != null);
            activity.record(user, ActivityEventType.DISCOUNT_APPLIED, "SALE", saved.getSaleId(),
                    saved.getInvoiceNumber(), d);
        }
        // loyalty readiness (requirement 8): an integration point only; no listener exists yet
        events.publishEvent(new SaleCompletedEvent(saved.getStore().getStoreId(), saved.getSaleId(), user.userId(),
                saved.getPaymentMethod().name(), saved.totalMinor(), saved.payableMinor()));
        SaleResponse response = SaleResponse.from(saved);
        if (quote != null) return response.withFx(quote);
        return change == null ? response
                : response.withCash(request.cashReceived().doubleValue(), change.doubleValue());
    }

    /**
     * Cash amount received (optional, CASH only): must cover the total the server calculated, with at
     * most 2 decimals. Returns the change to give back, or null when no amount was sent. The payment
     * itself is still recorded at the invoice total, so change is never revenue.
     */
    static BigDecimal cashChange(SaleRequest request, Sale sale) {
        return cashChange(request, sale, 0);
    }

    /** As above, against the amount due after cash rounding (D4). */
    static BigDecimal cashChange(SaleRequest request, Sale sale, int roundingStep) {
        BigDecimal received = request.cashReceived();
        if (received == null) return null;
        if (request.paymentMethod() != PaymentMethod.CASH) {
            throw new ValidationException(Map.of("cashReceived", "The amount received is only for cash payments"));
        }
        if (received.signum() <= 0 || received.stripTrailingZeros().scale() > 2) {
            throw new ValidationException(Map.of("cashReceived", "Enter the amount received, with at most 2 decimals"));
        }
        BigDecimal total = BigDecimal.valueOf(sale.totalMinor() + Sale.cashRounding(sale.totalMinor(), roundingStep), 2);
        if (received.compareTo(total) < 0) {
            throw new ValidationException(Map.of("cashReceived", "The amount received is "
                    + received.setScale(2, RoundingMode.HALF_UP).toPlainString() + "; still to pay: "
                    + total.subtract(received).setScale(2, RoundingMode.HALF_UP).toPlainString()));
        }
        return received.subtract(total).setScale(2, RoundingMode.HALF_UP);
    }

    /**
     * V10: whether the request pays with foreign cash; checks the fields that go with it. Change is always ILS; the whole
     * invoice is paid in one currency (mixed tender is not offered).
     */
    static boolean foreignCash(SaleRequest r) {
        String c = r.cashCurrency();
        if (c == null || c.equals("ILS")) {
            if (r.cashReceivedForeign() != null || r.appliedRateId() != null) {
                throw new ValidationException(Map.of("cashReceivedForeign", "A foreign amount and rate go with cashCurrency USD, EUR or JOD"));
            }
            return false;
        }
        if (!com.clixsell.pos.fx.FxService.FOREIGN.contains(c)) {
            throw new ValidationException(Map.of("cashCurrency", "Cash is ILS, USD, EUR or JOD"));
        }
        if (r.paymentMethod() != PaymentMethod.CASH) {
            throw new ValidationException(Map.of("cashCurrency", "Foreign currency is accepted as cash only"));
        }
        if (r.cashReceived() != null) {
            throw new ValidationException(Map.of("cashReceived", "Send the " + c + " amount in cashReceivedForeign"));
        }
        return true;
    }

    /** The invoice as the API shows it, with the locked foreign-cash conversion of a foreign-cash sale. */
    SaleResponse view(Sale s) {
        SaleResponse r = SaleResponse.from(s);
        return "ILS".equals(s.getCashCurrency()) || s.getSaleId() == null ? r : r.withFx(fx.locked(s.getSaleId()));
    }

    /** Suspends the current invoice (SR9). A resumed invoice keeps its number. */
    public SaleResponse suspend(CurrentUser user, SaleRequest request) {
        Sale sale = openSale(user, request);
        sale.suspend();
        return SaleResponse.from(sales.save(sale));
    }

    @Transactional(readOnly = true)
    public List<SaleResponse> listSuspended(long storeId) {
        return sales.findAllByStore_StoreIdAndStatusOrderBySaleIdDesc(storeId, SaleStatus.SUSPENDED).stream()
                .map(SaleResponse::from).toList();
    }

    @Transactional(readOnly = true)
    public SaleResponse get(long storeId, long saleId) {
        return view(find(storeId, saleId));
    }

    /**
     * Cancels a suspended invoice of the logged-in user's store; it stays in the
     * database marked CANCELED. The log records the user who canceled it.
     */
    public SaleResponse cancelSuspended(CurrentUser user, long saleId) {
        Sale sale = find(user.requireStoreId(), saleId);
        sale.cancel();
        Map<String, Object> d = new LinkedHashMap<>();
        d.put("invoiceNumber", sale.getInvoiceNumber());
        d.put("total", sale.getTotal());
        d.put("startedByUserId", sale.getCashier().getUserId());
        activity.record(user, ActivityEventType.INVOICE_CANCELED, "SALE", sale.getSaleId(), sale.getInvoiceNumber(), d);
        return SaleResponse.from(sale);
    }

    /** A completed sale of the store by invoice number or receipt QR code (for returns). */
    @Transactional(readOnly = true)
    public SaleResponse lookup(long storeId, String code) {
        String c = code == null ? "" : code.trim();
        return sales.findCompletedByCode(storeId, c).map(this::view)
                .orElseThrow(() -> new NotFoundException("SALE_NOT_FOUND",
                        "No completed invoice or receipt '" + c + "' in this store"));
    }

    Sale find(long storeId, long saleId) {
        return sales.findBySaleIdAndStore_StoreId(saleId, storeId)
                .orElseThrow(() -> new NotFoundException("SALE_NOT_FOUND", "Invoice " + saleId + " was not found"));
    }

    /** The invoice to work on: a resumed suspended one, or a new one; filled from the request. */
    private Sale openSale(CurrentUser user, SaleRequest request) {
        long storeId = user.requireStoreId();
        if (request == null || request.items() == null || request.items().isEmpty()) {
            throw new ValidationException(Map.of("items", "Add at least one product to the invoice"));
        }
        Sale sale;
        if (request.saleId() != null) {
            sale = find(storeId, request.saleId());
            if (sale.getStatus() != SaleStatus.SUSPENDED) {
                throw new ConflictException("SALE_NOT_SUSPENDED", null,
                        "Invoice " + sale.getInvoiceNumber() + " is no longer suspended");
            }
            sale.clearItems();
        } else {
            Store store = stores.findById(storeId).orElseThrow();
            User cashier = users.findById(user.userId()).orElseThrow();
            sale = Sale.start(store, cashier);
        }
        for (SaleRequest.Line line : request.items()) {
            if (line == null || line.productId() == null) {
                throw new ValidationException(Map.of("items", "Every line needs a product"));
            }
            Product product = products.findByProductIdAndStore_StoreId(line.productId(), storeId)
                    .orElseThrow(() -> new NotFoundException("PRODUCT_NOT_FOUND",
                            "Product " + line.productId() + " is not available in this store"));
            PackageSnapshot pkg = line.packageId() == null ? null
                    : packages.forSale(storeId, line.productId(), line.packageId());
            sale.addItem(product, line.quantity() == null ? 0 : line.quantity(), pkg);
        }
        sale.calculateTotal(request.discountType(), request.discountValue());
        return sale;
    }
}

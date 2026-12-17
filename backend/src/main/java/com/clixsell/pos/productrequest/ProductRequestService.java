package com.clixsell.pos.productrequest;

import com.clixsell.pos.ai.AiException;
import com.clixsell.pos.ai.ImageGuard;
import com.clixsell.pos.ai.Recognition;
import com.clixsell.pos.ai.StoreCatalog;
import com.clixsell.pos.ai.match.ProductMatcher;
import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.fx.FxService;
import com.clixsell.pos.product.BarcodeForms;
import com.clixsell.pos.product.DuplicateBarcodeException;
import com.clixsell.pos.product.Product;
import com.clixsell.pos.product.ProductRequest;
import com.clixsell.pos.product.ProductService;
import com.clixsell.pos.productrequest.ProductRequestPolicy.Actor;
import com.clixsell.pos.productrequest.ProductRequestPolicy.Decision;
import com.clixsell.pos.productrequest.ProductRequestPolicy.Target;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.stereotype.Service;
import org.springframework.transaction.support.TransactionTemplate;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.Clock;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.function.Consumer;

/**
 * Product requests (schema V11). Every operation takes the store and the actor from the SESSION; the body never
 * names a store, an owner, a status or an id. Authorization is checked first, for every operation, also when the
 * feature is switched off; then the feature switch; then the work.
 *
 * <p>Approval is ONE transaction: the product is created through {@link ProductService#createProduct} (the normal
 * validation, barcode uniqueness and opening stock; the existing database trigger writes its PRODUCT_UPSERT outbox
 * entry), the request moves PENDING to APPROVED with a version check, and the APPROVED event is written. Any error
 * anywhere rolls all of it back. AI never creates stock, decides a price or makes an identifier authoritative: the
 * manager enters every commercial value.
 */
@Service
public class ProductRequestService {

    public static final int MAX_PENDING_PER_REQUESTER = 10;
    public static final int MAX_NEW_PER_REQUESTER_PER_DAY = 20;
    public static final int MAX_PAGE_SIZE = 50;
    static final DateTimeFormatter TS = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss");

    private final JdbcTemplate jdbc;
    private final ProductService products;
    private final FxService fx;
    private final StoreCatalog catalog;
    private final TransactionTemplate tx;
    Clock clock = Clock.systemDefaultZone(); // same local time as the other store records
    private final boolean enabled;

    /** Test-only fault injection points ("after-product", "after-request-update", "after-event"); null in production. */
    volatile Consumer<String> faultHook;

    public ProductRequestService(JdbcTemplate jdbc, ProductService products, FxService fx, StoreCatalog catalog,
                                 org.springframework.transaction.PlatformTransactionManager txManager,
                                 @Value("${clixsell.product-requests.enabled:false}") boolean enabled) {
        this.jdbc = jdbc;
        this.products = products;
        this.fx = fx;
        this.catalog = catalog;
        this.tx = new TransactionTemplate(txManager);
        this.enabled = enabled;
    }

    public boolean enabled() {
        return enabled;
    }

    // ── types ──────────────────────────────────────────────────────────────────────────────

    public record Summary(long requestId, String status, long version, String source, String suggestedName, String suggestedNameEn,
                          String suggestedBrand, String suggestedSize, String barcode, boolean hasImage, long requestedBy,
                          String requestedByName, String createdAt, String decidedAt, String decisionNote, Long createdProductId) {
    }

    public record Event(String action, long actorId, String actorName, String createdAt, String details) {
    }

    public record ProductInfo(long productId, String name, String barcode, double sellingPrice, int quantity) {
    }

    public record Similar(long productId, String name, String barcode, int score, String level, List<String> reasons, List<String> conflicts) {
    }

    public record Detail(Summary request, String suggestedCategory, String suggestedFlavor, String note, String businessDate,
                         String decidedByName, List<Event> events, ProductInfo product, boolean productStillExists,
                         List<Similar> similarProducts, List<ProductInfo> sameBarcodeProducts) {
    }

    public record SubmitResult(Summary request, boolean replayed) {
    }

    public record Page(List<Summary> items, int page, int size, long total) {
    }

    public record Counts(long pending, boolean enabled) {
    }

    /** What the manager decides on approval (every commercial value is the manager's). */
    public record Approval(long version, String name, String barcode, boolean generateBarcode, String category, Double sellingPrice,
                           Double costPrice, Integer openingQuantity, Integer minStock, String supplierName, boolean useRequestPhoto) {
    }

    public record Image(byte[] bytes, String mime) {
    }

    // ── helpers ────────────────────────────────────────────────────────────────────────────

    private static Actor actor(CurrentUser u) {
        return new Actor(u.userId(), u.role(), u.storeId());
    }

    private static void allow(Decision d) {
        switch (d) {
            case ALLOW -> { }
            case FORBIDDEN -> throw ProductRequestException.forbidden();
            case NOT_FOUND -> throw ProductRequestException.notFound();
            case CONFLICT -> throw new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_REQUEST_ALREADY_DECIDED",
                    "This request has already been decided");
        }
    }

    private void requireEnabled() {
        if (!enabled) {
            throw new ProductRequestException(HttpStatus.SERVICE_UNAVAILABLE, "PRODUCT_REQUESTS_DISABLED",
                    "Product requests are not enabled on this store server");
        }
    }

    private String now() {
        return LocalDateTime.now(clock).truncatedTo(ChronoUnit.SECONDS).format(TS);
    }

    private void fault(String point) {
        Consumer<String> h = faultHook;
        if (h != null) h.accept(point);
    }

    static String sha256(byte[] b) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(b));
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    /** Fingerprint of the NORMALIZED business content, for "same request again" versus "id reused for other data". */
    static String fingerprint(ProductRequestDraft d, String imageSha) {
        StringBuilder b = new StringBuilder();
        for (String s : new String[]{d.name(), d.nameEn(), d.brand(), d.category(), d.size(), d.flavor(), d.barcode(), d.note(),
                d.source().name(), imageSha}) {
            b.append(s == null ? "\u0000" : s.toLowerCase(Locale.ROOT)).append('\u001f');
        }
        return sha256(b.toString().getBytes(StandardCharsets.UTF_8));
    }

    private static final String SUMMARY_COLS = "r.request_id, r.status, r.version, r.source, r.suggested_name, r.suggested_name_en, "
            + "r.suggested_brand, r.suggested_size, r.barcode, (r.image IS NOT NULL) AS has_image, r.requested_by, u.full_name, "
            + "r.created_at, r.decided_at, r.decision_note, r.created_product_id";

    private static final RowMapper<Summary> SUMMARY = (rs, i) -> new Summary(rs.getLong(1), rs.getString(2), rs.getLong(3),
            rs.getString(4), rs.getString(5), rs.getString(6), rs.getString(7), rs.getString(8), rs.getString(9), rs.getInt(10) == 1,
            rs.getLong(11), rs.getString(12), rs.getString(13), rs.getString(14), rs.getString(15),
            rs.getObject(16) == null ? null : rs.getLong(16));

    private record Row(long requestId, long storeId, long requestedBy, String status, long version, String fingerprint) {
    }

    private Optional<Row> row(long requestId) {
        return jdbc.query("SELECT request_id, store_id, requested_by, status, version, fingerprint FROM product_requests WHERE request_id = ?",
                (rs, i) -> new Row(rs.getLong(1), rs.getLong(2), rs.getLong(3), rs.getString(4), rs.getLong(5), rs.getString(6)),
                requestId).stream().findFirst();
    }

    private Target target(Row r) {
        return new Target(r.storeId(), r.requestedBy(), ProductRequestStatus.valueOf(r.status()));
    }

    private Summary summary(long requestId) {
        return jdbc.queryForObject("SELECT " + SUMMARY_COLS + " FROM product_requests r JOIN users u ON u.user_id = r.requested_by "
                + "WHERE r.request_id = ?", SUMMARY, requestId);
    }

    private static String json(Map<String, Object> m) {
        StringBuilder b = new StringBuilder("{");
        boolean first = true;
        for (var e : m.entrySet()) {
            if (!first) b.append(',');
            first = false;
            b.append('"').append(e.getKey()).append("\":");
            Object v = e.getValue();
            if (v == null) b.append("null");
            else if (v instanceof Number || v instanceof Boolean) b.append(v);
            else b.append('"').append(v.toString().replace("\\", "\\\\").replace("\"", "\\\"").replaceAll("[\\p{Cntrl}]", " ")).append('"');
        }
        return b.append('}').toString();
    }

    private void event(long requestId, long storeId, long actorId, String action, Map<String, Object> details) {
        jdbc.update("INSERT INTO product_request_events (request_id, store_id, actor_id, action, details, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                requestId, storeId, actorId, action, details == null || details.isEmpty() ? null : json(details), now());
    }

    // ── submit ─────────────────────────────────────────────────────────────────────────────

    /**
     * Submit (cashier or store admin). An identical retry with the same clientRequestId returns the SAME request and
     * writes nothing (also after a decision); the same id with different content is refused (409).
     */
    public SubmitResult submit(CurrentUser user, ProductRequestDraft raw, byte[] photo) {
        allow(ProductRequestPolicy.submit(actor(user)));
        requireEnabled();
        if (photo != null && photo.length > V11Limits.IMAGE_MAX_BYTES) {   // size first, before any decoding
            throw new ProductRequestException(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The photo is larger than 1.5 MB");
        }
        ProductRequestValidator.Result v = ProductRequestValidator.validate(raw);
        if (!v.ok()) {
            throw new ProductRequestException(HttpStatus.BAD_REQUEST, "PRODUCT_REQUEST_INVALID", "The request is not valid",
                    Map.of("errors", v.errors()));
        }
        ProductRequestDraft d = v.draft();
        String imageSha = photo == null || photo.length == 0 ? null : sha256(photo);
        String fp = fingerprint(d, imageSha);
        long storeId = user.requireStoreId();

        Optional<SubmitResult> replay = replay(storeId, user.userId(), d.clientRequestId(), fp);
        if (replay.isPresent()) return replay.get();

        byte[] clean = null;
        if (imageSha != null) {
            try {
                clean = ImageGuard.prepare(photo, V11Limits.IMAGE_MAX_BYTES);
            } catch (AiException e) {
                throw new ProductRequestException(e.status(), e.code(), e.getMessage());
            }
            if (clean.length > V11Limits.IMAGE_MAX_BYTES) {
                throw new ProductRequestException(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The photo is too large");
            }
        }
        byte[] image = clean;
        try {
            Long id = tx.execute(s -> insertNew(user, storeId, d, fp, image));
            return new SubmitResult(summary(id), false);
        } catch (org.springframework.dao.DataAccessException e) {
            // a parallel submission with the same key won the race: answer like a retry (or refuse a reused id).
            // The SQLite driver's UNIQUE failure can reach us as UncategorizedSQLException (seen in the packaged
            // jar under 4 parallel identical submits), not only as DataIntegrityViolationException.
            if (!isConstraintViolation(e)) throw e;
            Optional<SubmitResult> again = replay(storeId, user.userId(), d.clientRequestId(), fp);
            if (again.isPresent()) return again.get();
            if (d.barcode() != null && pendingForBarcode(storeId, d.barcode()).isPresent()) throw pendingBarcode();
            throw e;
        } catch (ProductRequestException e) {
            // rapid taps: a parallel copy of THIS request committed between the replay check and the insert, and its
            // barcode now looks "already pending" (or a limit looks reached). It is the same request: answer as a retry.
            Optional<SubmitResult> again = replay(storeId, user.userId(), d.clientRequestId(), fp);
            if (again.isPresent()) return again.get();
            throw e;
        }
    }

    /** A UNIQUE/CHECK/FK refusal by SQLite, whatever Spring type wraps it (never a trigger rule: those keep their code). */
    static boolean isConstraintViolation(Throwable e) {
        if (e instanceof DataIntegrityViolationException) return true;
        for (Throwable t = e; t != null; t = t.getCause()) {
            if (t instanceof org.sqlite.SQLiteException se) {
                String code = se.getResultCode() == null ? "" : se.getResultCode().name();
                return code.startsWith("SQLITE_CONSTRAINT") && !code.equals("SQLITE_CONSTRAINT_TRIGGER");
            }
            if (t.getCause() == t) break;
        }
        return false;
    }

    private Optional<SubmitResult> replay(long storeId, long userId, String clientId, String fp) {
        List<Row> existing = jdbc.query("SELECT request_id, store_id, requested_by, status, version, fingerprint FROM product_requests "
                        + "WHERE store_id = ? AND requested_by = ? AND client_request_id = ?",
                (rs, i) -> new Row(rs.getLong(1), rs.getLong(2), rs.getLong(3), rs.getString(4), rs.getLong(5), rs.getString(6)),
                storeId, userId, clientId);
        if (existing.isEmpty()) return Optional.empty();
        if (!existing.get(0).fingerprint().equals(fp)) {
            throw new ProductRequestException(HttpStatus.CONFLICT, "CLIENT_REQUEST_ID_REUSED",
                    "This request id was already used for a different request");
        }
        return Optional.of(new SubmitResult(summary(existing.get(0).requestId()), true));
    }

    private ProductRequestException pendingBarcode() {
        return new ProductRequestException(HttpStatus.CONFLICT, "REQUEST_ALREADY_PENDING_FOR_BARCODE",
                "A request for this barcode is already waiting for the manager");
    }

    private Optional<Long> pendingForBarcode(long storeId, String barcode) {
        for (String form : BarcodeForms.candidates(barcode, null)) {
            List<Long> ids = jdbc.queryForList("SELECT request_id FROM product_requests WHERE store_id = ? AND status = 'PENDING' AND barcode = ?",
                    Long.class, storeId, form);
            if (!ids.isEmpty()) return Optional.of(ids.get(0));
        }
        return Optional.empty();
    }

    private Optional<Product> productForBarcode(long storeId, String barcode) {
        return products.findByBarcode(storeId, barcode, null).map(ProductService.BarcodeMatch::product);
    }

    private Long insertNew(CurrentUser user, long storeId, ProductRequestDraft d, String fp, byte[] image) {
        if (d.barcode() != null) {
            Optional<Product> p = productForBarcode(storeId, d.barcode());
            if (p.isPresent()) {
                throw new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_ALREADY_EXISTS",
                        "A product with this barcode is already in the store", Map.of("productId", p.get().getProductId(),
                        "productName", p.get().getName()));
            }
            if (pendingForBarcode(storeId, d.barcode()).isPresent()) throw pendingBarcode();
        }
        long pending = jdbc.queryForObject("SELECT COUNT(*) FROM product_requests WHERE store_id = ? AND requested_by = ? AND status = 'PENDING'",
                Long.class, storeId, user.userId());
        if (pending >= MAX_PENDING_PER_REQUESTER) {
            throw new ProductRequestException(HttpStatus.TOO_MANY_REQUESTS, "TOO_MANY_PENDING_REQUESTS",
                    "You already have " + MAX_PENDING_PER_REQUESTER + " requests waiting for the manager");
        }
        String day = fx.businessDate(storeId).toString();
        long today = jdbc.queryForObject("SELECT COUNT(*) FROM product_requests WHERE store_id = ? AND requested_by = ? AND business_date = ?",
                Long.class, storeId, user.userId(), day);
        if (today >= MAX_NEW_PER_REQUESTER_PER_DAY) {
            throw new ProductRequestException(HttpStatus.TOO_MANY_REQUESTS, "DAILY_REQUEST_LIMIT",
                    "The daily limit of " + MAX_NEW_PER_REQUESTER_PER_DAY + " requests has been reached");
        }
        String now = now();
        jdbc.update("INSERT INTO product_requests (store_id, requested_by, client_request_id, fingerprint, source, suggested_name, "
                        + "suggested_name_en, suggested_brand, suggested_category, suggested_size, suggested_flavor, barcode, note, image, "
                        + "image_mime, business_date, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                storeId, user.userId(), d.clientRequestId(), fp, d.source().name(), d.name(), d.nameEn(), d.brand(), d.category(),
                d.size(), d.flavor(), d.barcode(), d.note(), image, image == null ? null : "image/jpeg", day, now, now);
        long id = jdbc.queryForObject("SELECT request_id FROM product_requests WHERE store_id = ? AND requested_by = ? AND client_request_id = ?",
                Long.class, storeId, user.userId(), d.clientRequestId());
        Map<String, Object> det = new LinkedHashMap<>();
        det.put("source", d.source().name());
        det.put("hasPhoto", image != null);
        det.put("hasBarcode", d.barcode() != null);
        event(id, storeId, user.userId(), "SUBMITTED", det);
        return id;
    }

    // ── read ───────────────────────────────────────────────────────────────────────────────

    public Page mine(CurrentUser user, String status, int page, int size) {
        allow(ProductRequestPolicy.listOwn(actor(user)));
        return list(user.requireStoreId(), user.userId(), status, null, page, size);
    }

    public Page store(CurrentUser user, String status, String q, int page, int size) {
        allow(ProductRequestPolicy.listStore(actor(user)));
        return list(user.requireStoreId(), null, status, q, page, size);
    }

    private Page list(long storeId, Long requester, String status, String q, int page, int size) {
        if (page < 0) throw new ProductRequestException(HttpStatus.BAD_REQUEST, "INVALID_PAGE", "page must be 0 or more");
        if (size < 1 || size > MAX_PAGE_SIZE) {
            throw new ProductRequestException(HttpStatus.BAD_REQUEST, "INVALID_PAGE_SIZE", "size must be 1 to " + MAX_PAGE_SIZE);
        }
        StringBuilder where = new StringBuilder(" WHERE r.store_id = ?");
        List<Object> args = new ArrayList<>(List.of(storeId));
        if (requester != null) {
            where.append(" AND r.requested_by = ?");
            args.add(requester);
        }
        if (status != null && !status.isBlank()) {
            try {
                ProductRequestStatus.valueOf(status);
            } catch (IllegalArgumentException e) {
                throw new ProductRequestException(HttpStatus.BAD_REQUEST, "INVALID_STATUS", "Unknown status");
            }
            where.append(" AND r.status = ?");
            args.add(status);
        }
        if (q != null && !q.isBlank()) {
            String s = q.strip();
            if (s.length() > 60) throw new ProductRequestException(HttpStatus.BAD_REQUEST, "INVALID_QUERY", "The search text is too long");
            String like = "%" + s.toLowerCase(Locale.ROOT).replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%";
            where.append(" AND (lower(r.suggested_name) LIKE ? ESCAPE '\\' OR lower(coalesce(r.suggested_name_en, '')) LIKE ? ESCAPE '\\'"
                    + " OR lower(coalesce(r.suggested_brand, '')) LIKE ? ESCAPE '\\' OR coalesce(r.barcode, '') LIKE ? ESCAPE '\\')");
            args.add(like);
            args.add(like);
            args.add(like);
            args.add(like);
        }
        long total = jdbc.queryForObject("SELECT COUNT(*) FROM product_requests r" + where, Long.class, args.toArray());
        List<Object> pageArgs = new ArrayList<>(args);
        pageArgs.add(size);
        pageArgs.add((long) page * size);
        // the list never reads the photo bytes (only whether one exists)
        List<Summary> items = jdbc.query("SELECT " + SUMMARY_COLS + " FROM product_requests r JOIN users u ON u.user_id = r.requested_by"
                + where + " ORDER BY r.created_at DESC, r.request_id DESC LIMIT ? OFFSET ?", SUMMARY, pageArgs.toArray());
        return new Page(items, page, size, total);
    }

    public Counts pendingCount(CurrentUser user) {
        Actor a = actor(user);
        if (ProductRequestPolicy.listStore(a) == Decision.ALLOW) {
            return new Counts(jdbc.queryForObject("SELECT COUNT(*) FROM product_requests WHERE store_id = ? AND status = 'PENDING'",
                    Long.class, user.requireStoreId()), enabled);
        }
        allow(ProductRequestPolicy.listOwn(a));
        return new Counts(jdbc.queryForObject("SELECT COUNT(*) FROM product_requests WHERE store_id = ? AND requested_by = ? AND status = 'PENDING'",
                Long.class, user.requireStoreId(), user.userId()), enabled);
    }

    private Row visible(CurrentUser user, long id) {
        Actor a = actor(user);
        if (a.storeId() == null) throw ProductRequestException.forbidden();
        Row r = row(id).orElseThrow(ProductRequestException::notFound);
        allow(ProductRequestPolicy.view(a, target(r)));
        return r;
    }

    public Detail detail(CurrentUser user, long id) {
        Row r = visible(user, id);
        Summary s = summary(id);
        Map<String, Object> m = jdbc.queryForMap("SELECT r.suggested_category, r.suggested_flavor, r.note, r.business_date, d.full_name AS decided_by_name "
                + "FROM product_requests r LEFT JOIN users d ON d.user_id = r.decided_by WHERE r.request_id = ?", id);
        List<Event> events = jdbc.query("SELECT e.action, e.actor_id, u.full_name, e.created_at, e.details FROM product_request_events e "
                        + "JOIN users u ON u.user_id = e.actor_id WHERE e.request_id = ? ORDER BY e.event_id",
                (rs, i) -> new Event(rs.getString(1), rs.getLong(2), rs.getString(3), rs.getString(4), rs.getString(5)), id);
        ProductInfo product = null;
        boolean exists = false;
        if (s.createdProductId() != null) {
            product = productInfo(r.storeId(), s.createdProductId());
            exists = product != null;
        }
        List<Similar> similar = List.of();
        List<ProductInfo> sameBarcode = List.of();
        if (user.role() == com.clixsell.pos.user.Role.STORE_ADMIN && "PENDING".equals(s.status())) {
            similar = similar(r.storeId(), s, (String) m.get("suggested_category"), (String) m.get("suggested_flavor"));
            if (s.barcode() != null) {
                sameBarcode = productForBarcode(r.storeId(), s.barcode()).map(p -> List.of(new ProductInfo(p.getProductId(), p.getName(),
                        p.getBarcode(), p.getSellingPrice(), p.getQuantity()))).orElse(List.of());
            }
        }
        return new Detail(s, (String) m.get("suggested_category"), (String) m.get("suggested_flavor"), (String) m.get("note"),
                (String) m.get("business_date"), (String) m.get("decided_by_name"), events, product, exists, similar, sameBarcode);
    }

    private ProductInfo productInfo(long storeId, long productId) {
        return jdbc.query("SELECT product_id, name, barcode, selling_price, quantity FROM products WHERE product_id = ? AND store_id = ?",
                (rs, i) -> new ProductInfo(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getDouble(4), rs.getInt(5)),
                productId, storeId).stream().findFirst().orElse(null);
    }

    /** Products of the store that look like the request (names, sizes, barcodes): a WARNING for the manager, never a decision. */
    private List<Similar> similar(long storeId, Summary s, String category, String flavor) {
        Double sizeValue = null;
        String sizeUnit = null;
        if (s.suggestedSize() != null) {
            var ps = com.clixsell.pos.ai.match.ProductText.parse(s.suggestedSize()).size();
            if (ps != null) {
                sizeValue = ps.value();
                sizeUnit = ps.unit();
            }
        }
        Recognition rec = new Recognition(true, s.suggestedName(), s.suggestedNameEn(), s.suggestedBrand(), category, sizeValue, sizeUnit,
                flavor, s.barcode(), null, List.of(), "MANUAL");
        var m = ProductMatcher.match(rec, catalog.products(storeId));
        List<Similar> out = new ArrayList<>();
        for (var c : m.candidates()) {
            out.add(new Similar(c.product().productId(), c.product().name(), c.product().barcode(), c.score(), c.level().name(),
                    c.reasons(), c.conflicts()));
        }
        return out;
    }

    /**
     * Privacy expiry of request photos (the V11 schema allows exactly this change on a final request): the photo of a
     * request is removed in the same transaction as the manager's decision (if the manager chose "use the request
     * photo", the product keeps its own copy, as decided). A CANCELED request's photo cannot be removed by the cashier
     * (the database only lets a Store Admin record IMAGE_PURGED), so it is no longer served and is removed in the next
     * decision transaction of a manager of that store. Nothing else of the request changes; each removal is an event.
     */
    private void purgePhotos(long storeId, long managerId, long decidedId, String now) {
        List<Long> ids = jdbc.queryForList("SELECT request_id FROM product_requests WHERE store_id = ? AND image IS NOT NULL "
                + "AND (request_id = ? OR status = 'CANCELED') ORDER BY request_id", Long.class, storeId, decidedId);
        for (Long rid : ids) {
            int n = jdbc.update("UPDATE product_requests SET image = NULL, image_mime = NULL, image_purged_at = ? "
                    + "WHERE request_id = ? AND store_id = ? AND status <> 'PENDING' AND image IS NOT NULL", now, rid, storeId);
            if (n == 1) event(rid, storeId, managerId, "IMAGE_PURGED", Map.<String, Object>of("reason", rid == decidedId ? "decided" : "canceled"));
        }
    }

    public Image image(CurrentUser user, long id) {
        visible(user, id);
        // only a PENDING request's photo is served: a decided or canceled request's photo is (being) removed
        List<Image> img = jdbc.query("SELECT image, image_mime FROM product_requests WHERE request_id = ? AND image IS NOT NULL "
                + "AND status = 'PENDING'",
                (rs, i) -> new Image(rs.getBytes(1), rs.getString(2)), id);
        if (img.isEmpty()) throw new ProductRequestException(HttpStatus.NOT_FOUND, "PRODUCT_REQUEST_IMAGE_NOT_FOUND", "This request has no photo");
        return img.get(0);
    }

    // ── decisions ──────────────────────────────────────────────────────────────────────────

    private static ProductRequestException stale() {
        return new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_REQUEST_CHANGED",
                "The request was changed by someone else; reload it");
    }

    public Summary cancel(CurrentUser user, long id, long version) {
        Row r = row(id).orElseThrow(ProductRequestException::notFound);
        allowFor(user, r, () -> ProductRequestPolicy.cancel(actor(user), target(r)));
        requireEnabled();
        tx.executeWithoutResult(s -> {
            String now = now();
            int n = jdbc.update("UPDATE product_requests SET status = 'CANCELED', decided_by = ?, decided_at = ?, version = version + 1, "
                    + "updated_at = ? WHERE request_id = ? AND status = 'PENDING' AND version = ?", user.userId(), now, now, id, version);
            if (n != 1) throw stillPendingOr(id);
            event(id, r.storeId(), user.userId(), "CANCELED", Map.of());
        });
        return summary(id);
    }

    public Summary reject(CurrentUser user, long id, long version, String reason) {
        Row r = row(id).orElseThrow(ProductRequestException::notFound);
        allowFor(user, r, () -> ProductRequestPolicy.decide(actor(user), target(r), ProductRequestStatus.REJECTED));
        requireEnabled();
        String why = reason == null ? null : com.clixsell.pos.ai.RecognitionParser.clean(reason, 301);
        if (why == null || why.length() < 3 || why.length() > 300) {
            throw new ProductRequestException(HttpStatus.BAD_REQUEST, "REJECTION_REASON_REQUIRED",
                    "Write a reason of 3 to 300 characters so the cashier knows what to do");
        }
        tx.executeWithoutResult(s -> {
            String now = now();
            int n = jdbc.update("UPDATE product_requests SET status = 'REJECTED', decided_by = ?, decided_at = ?, decision_note = ?, "
                    + "version = version + 1, updated_at = ? WHERE request_id = ? AND status = 'PENDING' AND version = ?",
                    user.userId(), now, why, now, id, version);
            if (n != 1) throw stillPendingOr(id);
            event(id, r.storeId(), user.userId(), "REJECTED", Map.of());
            purgePhotos(r.storeId(), user.userId(), id, now);
        });
        return summary(id);
    }

    /** Approve: create the product through the normal product service and close the request, in ONE transaction. */
    public Summary approve(CurrentUser user, long id, Approval a) {
        Row r = row(id).orElseThrow(ProductRequestException::notFound);
        allowFor(user, r, () -> ProductRequestPolicy.decide(actor(user), target(r), ProductRequestStatus.APPROVED));
        requireEnabled();
        if (a == null) throw new ProductRequestException(HttpStatus.BAD_REQUEST, "APPROVAL_INVALID", "Approval data is required");
        if (r.version() != a.version()) throw stale();
        if (a.openingQuantity() != null && a.openingQuantity() < 0) {
            throw new ProductRequestException(HttpStatus.BAD_REQUEST, "APPROVAL_INVALID", "The opening quantity cannot be negative");
        }
        long storeId = r.storeId();
        try {
            tx.executeWithoutResult(s -> {
                String barcode = a.barcode() == null ? null : a.barcode().strip();
                boolean generated = false;
                if (barcode == null || barcode.isEmpty()) {
                    if (!a.generateBarcode()) {
                        throw new ProductRequestException(HttpStatus.BAD_REQUEST, "BARCODE_REQUIRED",
                                "Enter the product's barcode or generate one");
                    }
                    barcode = products.generateUniqueBarcode(storeId);
                    generated = true;
                } else {
                    if (!BarcodeForms.isProductBarcode(barcode)) {
                        throw new ProductRequestException(HttpStatus.BAD_REQUEST, "BARCODE_INVALID", "The barcode must be 8 to 14 digits");
                    }
                    // an equivalent form (UPC-A / EAN-13 with a leading zero) of a product that appeared since the request
                    Optional<Product> existing = productForBarcode(storeId, barcode);
                    if (existing.isPresent()) {
                        throw new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_ALREADY_EXISTS",
                                "A product with this barcode is already in the store; reject the request and point the cashier to it",
                                Map.of("productId", existing.get().getProductId(), "productName", existing.get().getName()));
                    }
                }
                byte[] photo = null;
                if (a.useRequestPhoto()) {
                    List<byte[]> img = jdbc.query("SELECT image FROM product_requests WHERE request_id = ? AND image IS NOT NULL",
                            (rs, i) -> rs.getBytes(1), id);
                    if (!img.isEmpty()) photo = img.get(0);
                }
                Product p = products.createProduct(storeId, new ProductRequest(a.name(), barcode, a.category(), a.sellingPrice(),
                        a.openingQuantity() == null ? 0 : a.openingQuantity(), a.minStock() == null ? 0 : a.minStock(), a.supplierName(),
                        photo, photo == null ? null : "request-" + id + ".jpg", a.costPrice()));
                fault("after-product");
                String now = now();
                int n = jdbc.update("UPDATE product_requests SET status = 'APPROVED', decided_by = ?, decided_at = ?, created_product_id = ?, "
                                + "version = version + 1, updated_at = ? WHERE request_id = ? AND status = 'PENDING' AND version = ?",
                        user.userId(), now, p.getProductId(), now, id, a.version());
                if (n != 1) throw stillPendingOr(id);
                fault("after-request-update");
                Map<String, Object> det = new LinkedHashMap<>();
                det.put("productId", p.getProductId());
                det.put("barcodeGenerated", generated);
                det.put("openingQuantity", p.getQuantity());
                event(id, storeId, user.userId(), "APPROVED", det);
                fault("after-event");
                purgePhotos(storeId, user.userId(), id, now);
            });
        } catch (DuplicateBarcodeException e) {
            throw new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_ALREADY_EXISTS", "A product with this barcode is already in the store");
        } catch (org.springframework.dao.DataAccessException e) {
            // e.g. a parallel approval created the same barcode first: nothing of this attempt was kept
            if (!isConstraintViolation(e)) throw e;
            throw new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_REQUEST_CHANGED", "The request or the barcode changed; reload it");
        }
        return summary(id);
    }

    /** Re-checks permissions (403/404 are decided BEFORE the feature switch and before any data is touched). */
    private void allowFor(CurrentUser user, Row r, java.util.function.Supplier<Decision> d) {
        if (actor(user).storeId() == null) throw ProductRequestException.forbidden();
        allow(d.get());
    }

    private ProductRequestException stillPendingOr(long id) {
        Row now = row(id).orElseThrow(ProductRequestException::notFound);
        if (!"PENDING".equals(now.status())) {
            return new ProductRequestException(HttpStatus.CONFLICT, "PRODUCT_REQUEST_ALREADY_DECIDED",
                    "This request has already been " + now.status().toLowerCase(Locale.ROOT), Map.of("status", now.status()));
        }
        return stale();
    }

    /** For an E2E/owner diagnostic: a short, non-secret description of the switch. */
    public Map<String, Object> status(CurrentUser user) {
        if (actor(user).storeId() == null) throw ProductRequestException.forbidden();
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("enabled", enabled);
        m.put("maxPendingPerRequester", MAX_PENDING_PER_REQUESTER);
        m.put("maxNewPerRequesterPerDay", MAX_NEW_PER_REQUESTER_PER_DAY);
        m.put("maxImageBytes", V11Limits.IMAGE_MAX_BYTES);
        m.put("canReview", user.role() == com.clixsell.pos.user.Role.STORE_ADMIN);
        return m;
    }

    /** Limits shared with the V11 schema. */
    static final class V11Limits {
        static final int IMAGE_MAX_BYTES = db.migration.V11__product_requests.IMAGE_MAX_BYTES;

        private V11Limits() {
        }
    }
}

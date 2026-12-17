package com.clixsell.pos.productrequest;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.common.StrictJson;
import com.clixsell.pos.common.ValidationException;
import jakarta.servlet.http.HttpServletRequest;
import org.springframework.http.CacheControl;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.multipart.MultipartFile;
import org.springframework.web.multipart.MultipartHttpServletRequest;

import java.io.IOException;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;

/**
 * Product requests (V11). Store Admin and Cashier only (SecurityConfig); the store and the actor always come from the
 * session. Off by default: {@code clixsell.product-requests.enabled=false}. Switching it off hides and refuses the
 * feature, but it does NOT undo or prevent the V11 database migration, which Flyway applies at start-up regardless.
 *
 * <pre>
 * GET  /api/product-requests/status          → { enabled, limits, canReview }
 * POST /api/product-requests                 multipart: clientRequestId, name, nameEn?, brand?, category?, size?, flavor?,
 *                                            barcode?, note?, source (PHOTO_AI | BARCODE_SCAN | MANUAL), image? (JPEG/PNG ≤ 1.5 MB)
 *                                            → 201 new / 200 identical retry { request, replayed }
 * GET  /api/product-requests/mine            ?status&page&size   (own requests)
 * GET  /api/product-requests                 ?status&q&page&size (Store Admin: the store's requests)
 * GET  /api/product-requests/pending-count   → { pending, enabled } (Store Admin: store; Cashier: own)
 * GET  /api/product-requests/{id}            detail, events, created product, similar products (Store Admin, pending)
 * GET  /api/product-requests/{id}/image      image/jpeg, no-store
 * POST /api/product-requests/{id}/cancel     { version }                         (requester, pending)
 * POST /api/product-requests/{id}/approve    { version, name, barcode?, generateBarcode, category, sellingPrice, costPrice?,
 *                                              openingQuantity?, minStock?, supplierName, useRequestPhoto }   (Store Admin)
 * POST /api/product-requests/{id}/reject     { version, reason }                 (Store Admin)
 * </pre>
 * Any other field (price, stock, status, store, owner, ids, audit fields) in a cashier's submission is refused (400).
 */
@RestController
@RequestMapping("/api/product-requests")
public class ProductRequestController {

    static final Set<String> SUBMIT_FIELDS = Set.of("clientRequestId", "name", "nameEn", "brand", "category", "size", "flavor",
            "barcode", "note", "source");
    static final Set<String> APPROVE_FIELDS = Set.of("version", "name", "barcode", "generateBarcode", "category", "sellingPrice",
            "costPrice", "openingQuantity", "minStock", "supplierName", "useRequestPhoto");

    private final ProductRequestService service;

    public ProductRequestController(ProductRequestService service) {
        this.service = service;
    }

    @GetMapping("/status")
    public Map<String, Object> status(@AuthenticationPrincipal CurrentUser user) {
        return service.status(user);
    }

    @PostMapping(consumes = MediaType.MULTIPART_FORM_DATA_VALUE)
    public ResponseEntity<ProductRequestService.SubmitResult> submit(@AuthenticationPrincipal CurrentUser user, HttpServletRequest http,
                                                                     @RequestParam(value = "image", required = false) MultipartFile image)
            throws IOException {
        for (String name : http.getParameterMap().keySet()) {
            if (!SUBMIT_FIELDS.contains(name)) {
                throw new ProductRequestException(HttpStatus.BAD_REQUEST, "UNKNOWN_FIELD", "Field not allowed: " + safe(name),
                        Map.of("field", safe(name)));
            }
        }
        MultipartHttpServletRequest mp = org.springframework.web.util.WebUtils.getNativeRequest(http, MultipartHttpServletRequest.class);
        if (mp != null) {   // unwrapped: security filters wrap the request
            for (String f : mp.getFileMap().keySet()) {
                if (!"image".equals(f)) throw new ProductRequestException(HttpStatus.BAD_REQUEST, "UNKNOWN_FIELD", "File not allowed: " + safe(f));
            }
        }
        for (String name : SUBMIT_FIELDS) {
            String[] v = http.getParameterValues(name);
            if (v != null && v.length > 1) throw new ProductRequestException(HttpStatus.BAD_REQUEST, "DUPLICATE_FIELD", "Field sent twice: " + name);
        }
        ProductRequestDraft.Source source;
        try {
            String s = http.getParameter("source");
            source = s == null ? null : ProductRequestDraft.Source.valueOf(s);
        } catch (IllegalArgumentException e) {
            throw new ProductRequestException(HttpStatus.BAD_REQUEST, "PRODUCT_REQUEST_INVALID", "Unknown source",
                    Map.of("errors", java.util.List.of("source:invalid")));
        }
        if (image != null && image.getSize() > ProductRequestService.V11Limits.IMAGE_MAX_BYTES) {
            throw new ProductRequestException(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The photo is larger than 1.5 MB");
        }
        ProductRequestDraft d = new ProductRequestDraft(http.getParameter("clientRequestId"), http.getParameter("name"),
                http.getParameter("nameEn"), http.getParameter("brand"), http.getParameter("category"), http.getParameter("size"),
                http.getParameter("flavor"), http.getParameter("barcode"), http.getParameter("note"), source);
        byte[] bytes = image == null || image.isEmpty() ? null : image.getBytes();
        ProductRequestService.SubmitResult r = service.submit(user, d, bytes);
        return ResponseEntity.status(r.replayed() ? HttpStatus.OK : HttpStatus.CREATED).body(r);
    }

    @GetMapping("/mine")
    public ProductRequestService.Page mine(@AuthenticationPrincipal CurrentUser user,
                                           @RequestParam(value = "status", required = false) String status,
                                           @RequestParam(value = "page", defaultValue = "0") int page,
                                           @RequestParam(value = "size", defaultValue = "20") int size) {
        return service.mine(user, status, page, size);
    }

    @GetMapping
    public ProductRequestService.Page store(@AuthenticationPrincipal CurrentUser user,
                                            @RequestParam(value = "status", required = false) String status,
                                            @RequestParam(value = "q", required = false) String q,
                                            @RequestParam(value = "page", defaultValue = "0") int page,
                                            @RequestParam(value = "size", defaultValue = "20") int size) {
        return service.store(user, status, q, page, size);
    }

    @GetMapping("/pending-count")
    public ProductRequestService.Counts pendingCount(@AuthenticationPrincipal CurrentUser user) {
        return service.pendingCount(user);
    }

    @GetMapping("/{id}")
    public ProductRequestService.Detail detail(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        return service.detail(user, id);
    }

    @GetMapping("/{id}/image")
    public ResponseEntity<byte[]> image(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        ProductRequestService.Image img = service.image(user, id);
        return ResponseEntity.ok().cacheControl(CacheControl.noStore()).contentType(MediaType.IMAGE_JPEG)
                .header("X-Content-Type-Options", "nosniff").body(img.bytes());
    }

    @PostMapping("/{id}/cancel")
    public ProductRequestService.Summary cancel(@AuthenticationPrincipal CurrentUser user, @PathVariable long id,
                                                @RequestBody(required = false) Map<String, Object> body) {
        StrictJson.requireOnly(body, Set.of("version"));
        return service.cancel(user, id, version(body));
    }

    @PostMapping("/{id}/reject")
    public ProductRequestService.Summary reject(@AuthenticationPrincipal CurrentUser user, @PathVariable long id,
                                                @RequestBody(required = false) Map<String, Object> body) {
        StrictJson.requireOnly(body, Set.of("version", "reason"));
        return service.reject(user, id, version(body), StrictJson.text(body, "reason"));
    }

    @PostMapping("/{id}/approve")
    public ProductRequestService.Summary approve(@AuthenticationPrincipal CurrentUser user, @PathVariable long id,
                                                 @RequestBody(required = false) Map<String, Object> body) {
        StrictJson.requireOnly(body, APPROVE_FIELDS);
        ProductRequestService.Approval a = new ProductRequestService.Approval(version(body), StrictJson.text(body, "name"),
                StrictJson.text(body, "barcode"), bool(body, "generateBarcode"), StrictJson.text(body, "category"),
                number(body, "sellingPrice"), number(body, "costPrice"), integer(body, "openingQuantity"), integer(body, "minStock"),
                StrictJson.text(body, "supplierName"), bool(body, "useRequestPhoto"));
        return service.approve(user, id, a);
    }

    private static long version(Map<String, Object> body) {
        Object v = body == null ? null : body.get("version");
        if (!(v instanceof Number n) || n.longValue() < 0 || n.doubleValue() != n.longValue()) {
            throw new ValidationException(Map.of("version", "The request version is required"));
        }
        return n.longValue();
    }

    private static boolean bool(Map<String, Object> body, String f) {
        Object v = body.get(f);
        if (v == null) return false;
        if (!(v instanceof Boolean b)) throw new ValidationException(Map.of(f, "Must be true or false"));
        return b;
    }

    private static Double number(Map<String, Object> body, String f) {
        Object v = body.get(f);
        if (v == null) return null;
        if (!(v instanceof Number n)) throw new ValidationException(Map.of(f, "Must be a number"));
        return n.doubleValue();
    }

    private static Integer integer(Map<String, Object> body, String f) {
        Object v = body.get(f);
        if (v == null) return null;
        if (!(v instanceof Number n) || n.doubleValue() != n.intValue()) throw new ValidationException(Map.of(f, "Must be a whole number"));
        return n.intValue();
    }

    private static String safe(String s) {
        String t = s.replaceAll("[^A-Za-z0-9_.-]", "?");
        return t.length() > 40 ? t.substring(0, 40) : t;
    }

    @ExceptionHandler(ProductRequestException.class)
    public ResponseEntity<Map<String, Object>> refused(ProductRequestException e) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("status", e.status().value());
        body.put("code", e.code());
        body.put("message", e.getMessage());
        if (!e.details().isEmpty()) body.put("details", e.details());
        return ResponseEntity.status(e.status()).body(body);
    }
}

package com.clixsell.pos.product;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.common.NotFoundException;
import com.clixsell.pos.common.ValidationException;
import com.clixsell.pos.user.Role;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.net.URI;
import java.util.List;
import java.util.Map;

/**
 * Product REST API used by the Flutter Product Screen.
 *
 * <pre>
 * GET    /api/products                    list all products       → SELECT
 * GET    /api/products/{id}               one product             → SELECT
 * POST   /api/products                    insert a product        → INSERT  (201)
 * PUT    /api/products/{id}               update a product        → UPDATE  (200)
 * DELETE /api/products/{id}               delete a product        → DELETE  (204)
 * GET    /api/products/generate-barcode   a new unique barcode
 * </pre>
 *
 * Only logged-in Store Admins (all operations) and Cashiers (read only) may
 * call it; see SecurityConfig. Every operation works on the logged-in user's
 * own store: the store is never taken from the request.
 *
 * Errors are returned as JSON by {@link com.clixsell.pos.common.ApiExceptionHandler}.
 */
@RestController
@RequestMapping("/api/products")
public class ProductController {

    private final ProductService service;
    private final StockHistoryService history;

    public ProductController(ProductService service, StockHistoryService history) {
        this.service = service;
        this.history = history;
    }

    /** M5.1: the product's stock movements (manual changes with reasons, sales, returns), newest first. */
    @GetMapping("/{id}/stock-history")
    public StockHistoryService.History stockHistory(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        return history.of(user.requireStoreId(), id);
    }

    @GetMapping
    public List<ProductResponse> list(@AuthenticationPrincipal CurrentUser user) {
        return service.listProducts(user.requireStoreId()).stream()
                .map(p -> ProductResponse.from(p, seesCost(user))).toList();
    }

    @GetMapping("/{id}")
    public ProductResponse get(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        return ProductResponse.from(service.getProduct(user.requireStoreId(), id), seesCost(user));
    }

    @PostMapping
    public ResponseEntity<ProductResponse> create(@AuthenticationPrincipal CurrentUser user,
                                                  @RequestBody ProductRequest request) {
        Product saved = service.createProduct(user.requireStoreId(), request);
        return ResponseEntity
                .created(URI.create("/api/products/" + saved.getProductId()))
                .body(ProductResponse.from(saved, true));
    }

    @PutMapping("/{id}")
    public ProductResponse update(@AuthenticationPrincipal CurrentUser user, @PathVariable long id,
                                  @RequestBody ProductRequest request) {
        return ProductResponse.from(service.updateProduct(user, id, request), true);
    }

    @DeleteMapping("/{id}")
    public ResponseEntity<Void> delete(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        service.deleteProduct(user, id);
        return ResponseEntity.noContent().build();
    }

    /**
     * Camera barcode lookup (AI Product Identification, Phase 1). Read only. The store comes from the
     * session; Cashiers get no cost price. 400 when the value cannot be a ClixSell product barcode
     * (8–14 digits), 404 PRODUCT_NOT_FOUND when this store has no product with it.
     */
    @GetMapping("/by-barcode")
    public BarcodeLookupResponse byBarcode(@AuthenticationPrincipal CurrentUser user,
                                           @RequestParam(value = "code", required = false) String code,
                                           @RequestParam(value = "format", required = false) String format) {
        long storeId = user.requireStoreId();
        // Same as Product.validate, which trims a barcode before checking and storing it.
        code = code == null ? null : code.trim();
        if (format != null && !BarcodeForms.FORMATS.contains(format)) {
            throw new ValidationException(Map.of("format", "Unsupported barcode format"));
        }
        if (!BarcodeForms.isProductBarcode(code)) {
            throw new ValidationException(Map.of("code", "A product barcode has 8 to 14 digits"));
        }
        ProductService.BarcodeMatch m = service.findByBarcode(storeId, code, format)
                .orElseThrow(() -> new NotFoundException("PRODUCT_NOT_FOUND",
                        "No product with this barcode in your store"));
        return new BarcodeLookupResponse(code, m.matchedBarcode(), m.exact() ? "EXACT" : "GTIN_EQUIVALENT",
                ProductResponse.from(m.product(), seesCost(user)));
    }

    /** scannedCode = what the camera read; matchedBarcode = the product's stored barcode. */
    public record BarcodeLookupResponse(String scannedCode, String matchedBarcode, String matchType,
                                        ProductResponse product) {
    }

    @GetMapping("/generate-barcode")
    public Map<String, String> generateBarcode(@AuthenticationPrincipal CurrentUser user) {
        return Map.of("barcode", service.generateUniqueBarcode(user.requireStoreId()));
    }

    /** Purchase costs are for Store Admins (managers) only. */
    private static boolean seesCost(CurrentUser user) {
        return user.role() == Role.STORE_ADMIN;
    }
}

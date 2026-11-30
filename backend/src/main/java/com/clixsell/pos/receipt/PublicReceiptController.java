package com.clixsell.pos.receipt;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.common.NotFoundException;
import com.clixsell.pos.sale.Sale;
import com.clixsell.pos.sale.SaleItem;
import com.clixsell.pos.sale.SaleRepository;
import com.clixsell.pos.sale.SaleStatus;
import jakarta.servlet.http.HttpServletRequest;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.format.DateTimeFormatter;
import java.util.Base64;
import java.util.Map;

/**
 * A6: the customer's read-only receipt page, and browser printing.
 * <ul>
 *   <li>{@code GET /api/sales/{id}/receipt-link} (Store Admin / Cashier of the sale's store): the page's path.</li>
 *   <li>{@code GET /r/{token}} (public, no login): one completed sale only. Shows the store's public name, address
 *       and phone, the invoice number and time, the lines, totals and payment method — no cashier, no customer,
 *       no ids of other records. A malformed, wrong or unknown link gets the same 404 page; at most 30 requests per
 *       5 minutes per client (429). Not cached, not indexed, no referrer, no frames, no script except the fixed
 *       print call (?print=1) allowed by its hash.</li>
 * </ul>
 */
@RestController
public class PublicReceiptController {

    static final String PRINT_SCRIPT = "window.addEventListener('load',function(){window.print();});";
    static final String PRINT_HASH = sha256b64(PRINT_SCRIPT);
    private static final DateTimeFormatter TIME = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm");

    private final SaleRepository sales;
    private final ReceiptLinks links;
    private final PublicRateLimiter limiter;

    public PublicReceiptController(SaleRepository sales, ReceiptLinks links, PublicRateLimiter limiter) {
        this.sales = sales;
        this.links = links;
        this.limiter = limiter;
    }

    @GetMapping("/api/sales/{id}/receipt-link")
    @Transactional(readOnly = true)
    public Map<String, String> link(@AuthenticationPrincipal CurrentUser user, @PathVariable long id) {
        Sale s = sales.findById(id).filter(x -> x.getStore().getStoreId().equals(user.requireStoreId()))
                .filter(x -> x.getStatus() == SaleStatus.COMPLETED && x.getReceipt() != null)
                .orElseThrow(() -> new NotFoundException("SALE_NOT_FOUND", "Completed sale " + id + " was not found"));
        return Map.of("path", "/r/" + links.token(s.getSaleId(), s.getReceipt().getQrCodeValue()));
    }

    @GetMapping(value = "/r/{token}", produces = MediaType.TEXT_HTML_VALUE)
    @Transactional(readOnly = true)
    public ResponseEntity<String> page(@PathVariable String token, @RequestParam(name = "print", required = false) String print,
                                       HttpServletRequest request) {
        if (!limiter.allow(request.getRemoteAddr())) {
            return html(HttpStatus.TOO_MANY_REQUESTS, shell("Too many requests / طلبات كثيرة",
                    "<p>Please try again in a few minutes. / يرجى المحاولة بعد دقائق.</p>", false));
        }
        ReceiptLinks.Parsed p = ReceiptLinks.parse(token);
        Sale s = p == null ? null : sales.findById(p.saleId()).orElse(null);
        if (s == null || s.getStatus() != SaleStatus.COMPLETED || s.getReceipt() == null || !links.matches(p, s.getReceipt().getQrCodeValue())) {
            return html(HttpStatus.NOT_FOUND, shell("Receipt not found / الإيصال غير موجود",
                    "<p>This receipt link is not valid. / رابط الإيصال غير صالح.</p>", false));
        }
        return html(HttpStatus.OK, shell(esc(s.getStore().getName()) + " — " + esc(s.getInvoiceNumber()), body(s), "1".equals(print)));
    }

    private static String body(Sale s) {
        StringBuilder b = new StringBuilder();
        b.append("<header><h1>").append(esc(s.getStore().getName())).append("</h1>");
        if (s.getStore().getAddress() != null) b.append("<div>").append(esc(s.getStore().getAddress())).append("</div>");
        if (s.getStore().getPhone() != null) b.append("<div dir=\"ltr\">").append(esc(s.getStore().getPhone())).append("</div>");
        b.append("</header><p class=\"meta\"><span>Invoice / الفاتورة: <b dir=\"ltr\">").append(esc(s.getInvoiceNumber()))
                .append("</b></span><span dir=\"ltr\">").append(esc(s.getCompletedAt() == null ? "" : TIME.format(s.getCompletedAt())))
                .append("</span></p><table><thead><tr><th>Item / الصنف</th><th>Qty / الكمية</th><th>Price / السعر</th><th>Total / المجموع</th></tr></thead><tbody>");
        for (SaleItem i : s.getItems()) {
            b.append("<tr><td>").append(esc(i.getProductName()));
            if (i.getPackageName() != null) b.append(" <small>(").append(esc(i.getPackageName())).append(")</small>");
            if (i.getReturnedQuantity() > 0) {
                b.append("<div class=\"ret\">Returned / مُرجع: ").append(i.getReturnedQuantity()).append("</div>");
            }
            b.append("</td><td>").append(i.getQuantity()).append("</td><td>").append(money(i.getUnitPrice())).append("</td><td>")
                    .append(money(i.getLineTotal())).append("</td></tr>");
        }
        b.append("</tbody></table><dl>");
        row(b, "Subtotal / المجموع الفرعي", money(s.getSubtotal()));
        if (s.getDiscount() != 0) row(b, "Discount / الخصم", "-" + money(s.getDiscount()));
        row(b, "Tax / الضريبة (" + money(s.getTaxRate()) + "%)", money(s.getTax()));
        row(b, "Total / الإجمالي", money(s.getTotal()));
        if (s.getRoundingMinor() != 0) {
            row(b, "Rounding / التقريب", BigDecimal.valueOf(s.getRoundingMinor(), 2).toPlainString());
            row(b, "Paid / المدفوع", BigDecimal.valueOf(s.payableMinor(), 2).toPlainString());
        }
        row(b, "Payment / الدفع", esc(String.valueOf(s.getPaymentMethod())));
        b.append("</dl><footer>Thank you / شكراً لزيارتكم · ClixSell</footer>");
        return b.toString();
    }

    private static void row(StringBuilder b, String k, String v) {
        b.append("<div><dt>").append(k).append("</dt><dd dir=\"ltr\">").append(v).append("</dd></div>");
    }

    private static String shell(String title, String body, boolean print) {
        return "<!DOCTYPE html><html lang=\"ar\" dir=\"auto\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                + "<meta name=\"robots\" content=\"noindex,nofollow\"><title>" + title + "</title><style>"
                + "body{font-family:system-ui,'Noto Sans Arabic',sans-serif;max-width:420px;margin:16px auto;padding:0 12px;color:#1c2340}"
                + "h1{font-size:20px;margin:0 0 4px}header{text-align:center;margin-bottom:12px}.meta{display:flex;justify-content:space-between;gap:8px;font-size:13px}"
                + "table{width:100%;border-collapse:collapse;font-size:14px}th,td{padding:6px 4px;border-bottom:1px solid #e4e7f0;text-align:start}"
                + "td:not(:first-child),th:not(:first-child){text-align:end;white-space:nowrap}.ret{color:#e5484d;font-size:12px}"
                + "dl{margin:12px 0}dl div{display:flex;justify-content:space-between;padding:3px 0}dt{color:#6b7393}dd{margin:0;font-weight:600}"
                + "footer{text-align:center;color:#6b7393;font-size:12px;margin-top:16px}@media print{body{margin:0;max-width:none}}</style>"
                + (print ? "<script>" + PRINT_SCRIPT + "</script>" : "") + "</head><body>" + body + "</body></html>";
    }

    private static ResponseEntity<String> html(HttpStatus status, String page) {
        return ResponseEntity.status(status).contentType(new MediaType("text", "html", StandardCharsets.UTF_8))
                .header(HttpHeaders.CACHE_CONTROL, "no-store")
                .header("X-Robots-Tag", "noindex, nofollow")
                .header("Referrer-Policy", "no-referrer")
                .header("X-Content-Type-Options", "nosniff")
                .header("X-Frame-Options", "DENY")
                .header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-" + PRINT_HASH
                        + "'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
                .body(page);
    }

    static String money(double v) {
        return BigDecimal.valueOf(v).setScale(2, RoundingMode.HALF_UP).toPlainString();
    }

    /** HTML-escapes text from the database (product and store names are typed by people). */
    static String esc(String s) {
        if (s == null) return "";
        StringBuilder b = new StringBuilder(s.length());
        for (char c : s.toCharArray()) {
            switch (c) {
                case '<' -> b.append("&lt;");
                case '>' -> b.append("&gt;");
                case '&' -> b.append("&amp;");
                case '"' -> b.append("&quot;");
                case '\'' -> b.append("&#39;");
                default -> b.append(c);
            }
        }
        return b.toString();
    }

    private static String sha256b64(String s) {
        try {
            return Base64.getEncoder().encodeToString(MessageDigest.getInstance("SHA-256").digest(s.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }
}

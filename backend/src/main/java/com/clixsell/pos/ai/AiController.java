package com.clixsell.pos.ai;

import com.clixsell.pos.auth.CurrentUser;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.multipart.MultipartFile;

import java.io.IOException;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Photo product identification for the Android companion (Store Admin and Cashier; see SecurityConfig).
 *
 * <pre>
 * GET  /api/ai/status     → { available, state: READY | NOT_CONFIGURED | DISABLED | KEY_REFUSED |
 *                              TEMPORARILY_UNAVAILABLE, model, maxImageBytes }   (never the key)
 * POST /api/ai/identify   multipart: image (JPEG/PNG), clientRequestId (optional, for safe retries)
 *                         → { requestId, outcome: MATCHED | AMBIGUOUS | NO_MATCH | INSUFFICIENT_INFO |
 *                              NOT_A_PRODUCT, recognition, candidates[≤5], model, elapsedMs }
 * </pre>
 * The store always comes from the session. Read only.
 */
@RestController
@RequestMapping("/api/ai")
public class AiController {

    private final AiIdentifyService service;

    public AiController(AiIdentifyService service) {
        this.service = service;
    }

    @GetMapping("/status")
    public AiIdentifyService.Status status(@AuthenticationPrincipal CurrentUser user) {
        user.requireStoreId();
        return service.status();
    }

    @PostMapping("/identify")
    public AiIdentifyService.IdentifyResponse identify(@AuthenticationPrincipal CurrentUser user,
                                                       @RequestParam(value = "image", required = false) MultipartFile image,
                                                       @RequestParam(value = "clientRequestId", required = false) String clientRequestId)
            throws IOException {
        user.requireStoreId();
        byte[] bytes = image == null ? null : image.getBytes();
        return service.identify(user, bytes, clientRequestId);
    }

    @ExceptionHandler(AiException.class)
    public ResponseEntity<Map<String, Object>> refused(AiException e) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("status", e.status().value());
        body.put("code", e.code());
        body.put("message", e.getMessage());
        return ResponseEntity.status(e.status()).body(body);
    }
}

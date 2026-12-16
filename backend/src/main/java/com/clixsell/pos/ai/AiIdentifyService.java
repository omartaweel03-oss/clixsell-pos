package com.clixsell.pos.ai;

import com.clixsell.pos.ai.AiProvider.AiProviderException;
import com.clixsell.pos.ai.match.ProductMatcher;
import com.clixsell.pos.auth.CurrentUser;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Service;

import java.time.LocalDate;
import java.time.ZoneId;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.function.LongSupplier;

/**
 * Photo product identification: image check → limits → AI description → match against THIS store's products.
 * Read only: it never creates, changes or prices a product, and never touches an invoice. The cashier picks a
 * candidate on the phone, which then uses the normal confirmation and invoice transfer (with all its checks).
 *
 * <p>Protections (all in memory, bounded, no database): per-user and per-store request limits, a daily store
 * limit, one answer per clientRequestId (a retry returns the same answer without a second AI call; a
 * concurrent duplicate is refused), and a circuit breaker that stops calling an unavailable provider for 60 s.
 */
@Service
public class AiIdentifyService {

    static final int MAX_REMEMBERED = 500;
    static final long REMEMBER_MS = 10 * 60_000L;
    static final int BREAKER_FAILURES = 5;
    static final long BREAKER_OPEN_MS = 60_000L;

    public record RecognitionView(String name, String nameEn, String brand, String size, String flavor, String certainty) {
    }

    public record CandidateView(long productId, String name, String barcode, String category, double sellingPrice,
                                int quantity, int score, String level, List<String> reasons, List<String> conflicts) {
    }

    /** The answer to the phone. Prices and stock come from the database; the score ranks, it is not a probability. */
    public record IdentifyResponse(String requestId, String outcome, RecognitionView recognition,
                                   List<CandidateView> candidates, String model, long elapsedMs) {
    }

    public record Status(boolean available, String state, String model, int maxImageBytes) {
    }

    private final AiSettings settings;
    private final AiProvider provider;
    private final StoreCatalog catalog;
    private LongSupplier clock = System::currentTimeMillis;

    private final Map<Long, ArrayDeque<Long>> userCalls = new HashMap<>();
    private final Map<Long, ArrayDeque<Long>> storeCalls = new HashMap<>();
    private final Map<Long, int[]> storeDay = new HashMap<>();
    private final Map<Long, LocalDate> storeDayDate = new HashMap<>();
    private final LinkedHashMap<String, Remembered> answers = new LinkedHashMap<>();
    private final Set<String> inFlight = new HashSet<>();
    private int consecutiveFailures;
    private long breakerOpenUntil;
    private boolean keyRefused;

    private record Remembered(IdentifyResponse response, long at) {
    }

    public AiIdentifyService(AiSettings settings, AiProvider provider, StoreCatalog catalog) {
        this.settings = settings;
        this.provider = provider;
        this.catalog = catalog;
    }

    void setClock(LongSupplier clock) { this.clock = clock; }

    synchronized void clearForTests() {
        userCalls.clear(); storeCalls.clear(); storeDay.clear(); storeDayDate.clear(); answers.clear(); inFlight.clear();
        consecutiveFailures = 0; breakerOpenUntil = 0; keyRefused = false; clock = System::currentTimeMillis;
    }

    public synchronized Status status() {
        String state;
        if (!settings.enabled()) state = "DISABLED";
        else if (!settings.configured()) state = "NOT_CONFIGURED";
        else if (keyRefused) state = "KEY_REFUSED";
        else if (clock.getAsLong() < breakerOpenUntil) state = "TEMPORARILY_UNAVAILABLE";
        else state = "READY";
        return new Status(state.equals("READY"), state, settings.configured() ? settings.model() : null,
                settings.maxImageBytes());
    }

    public IdentifyResponse identify(CurrentUser user, byte[] image, String clientRequestId) {
        long storeId = user.requireStoreId();
        long t0 = clock.getAsLong();
        if (!settings.enabled()) throw new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_DISABLED", "Photo identification is turned off");
        if (!settings.configured()) throw new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_NOT_CONFIGURED", "Photo identification is not set up on this server");
        String key = null;
        if (clientRequestId != null && !clientRequestId.isBlank()) {
            if (!clientRequestId.matches("[A-Za-z0-9_-]{8,64}")) {
                throw new AiException(HttpStatus.BAD_REQUEST, "BAD_REQUEST_ID", "Invalid request id");
            }
            key = user.userId() + ":" + clientRequestId;
        }
        synchronized (this) {
            if (key != null) {
                Remembered r = answers.get(key);
                if (r != null && t0 - r.at() < REMEMBER_MS) return r.response(); // same request again: same answer
                if (inFlight.contains(key)) throw new AiException(HttpStatus.CONFLICT, "AI_DUPLICATE_IN_PROGRESS", "This photo is already being identified");
            }
        }
        byte[] jpeg = ImageGuard.prepare(image, settings.maxImageBytes()); // outside the lock: CPU work
        synchronized (this) {
            if (keyRefused) throw new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_KEY_REFUSED", "The AI key was refused; ask the administrator");
            if (t0 < breakerOpenUntil) throw new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_UNAVAILABLE", "Photo identification is temporarily unavailable");
            if (key != null) { // checked again: a duplicate may have started while this image was being prepared
                Remembered r = answers.get(key);
                if (r != null && t0 - r.at() < REMEMBER_MS) return r.response();
                if (inFlight.contains(key)) throw new AiException(HttpStatus.CONFLICT, "AI_DUPLICATE_IN_PROGRESS", "This photo is already being identified");
            }
            takeQuota(user.userId(), storeId, t0);
            if (key != null) inFlight.add(key);
        }
        try {
            Recognition rec;
            try {
                rec = provider.recognize(jpeg);
                synchronized (this) { consecutiveFailures = 0; }
            } catch (AiProviderException e) {
                throw failed(e);
            }
            IdentifyResponse resp = build(rec, storeId, clock.getAsLong() - t0);
            synchronized (this) {
                if (key != null) {
                    answers.put(key, new Remembered(resp, clock.getAsLong()));
                    while (answers.size() > MAX_REMEMBERED) answers.remove(answers.keySet().iterator().next());
                }
            }
            return resp;
        } finally {
            if (key != null) synchronized (this) { inFlight.remove(key); }
        }
    }

    private IdentifyResponse build(Recognition rec, long storeId, long elapsed) {
        String id = "ai-" + UUID.randomUUID();
        RecognitionView view = new RecognitionView(rec.name(), rec.nameEn(), rec.brand(),
                rec.sizeValue() == null ? null : trim(rec.sizeValue()) + " " + rec.sizeUnit(), rec.flavor(), rec.certainty());
        if (!rec.product()) return new IdentifyResponse(id, "NOT_A_PRODUCT", view, List.of(), provider.name(), elapsed);
        ProductMatcher.Result m = ProductMatcher.match(rec, catalog.products(storeId));
        List<CandidateView> cands = new ArrayList<>();
        for (ProductMatcher.Candidate c : m.candidates()) {
            var p = c.product();
            cands.add(new CandidateView(p.productId(), p.name(), p.barcode(), p.category(), p.sellingPrice(), p.quantity(),
                    c.score(), c.level().name(), c.reasons(), c.conflicts()));
        }
        return new IdentifyResponse(id, m.outcome().name(), view, List.copyOf(cands), provider.name(), elapsed);
    }

    private void takeQuota(long userId, long storeId, long now) {
        ArrayDeque<Long> u = userCalls.computeIfAbsent(userId, k -> new ArrayDeque<>());
        ArrayDeque<Long> s = storeCalls.computeIfAbsent(storeId, k -> new ArrayDeque<>());
        while (!u.isEmpty() && now - u.peekFirst() >= 60_000) u.pollFirst();
        while (!s.isEmpty() && now - s.peekFirst() >= 60_000) s.pollFirst();
        LocalDate today = java.time.Instant.ofEpochMilli(now).atZone(ZoneId.systemDefault()).toLocalDate();
        if (!today.equals(storeDayDate.get(storeId))) {
            storeDayDate.put(storeId, today);
            storeDay.put(storeId, new int[]{0});
        }
        int[] day = storeDay.get(storeId);
        if (u.size() >= settings.userPerMinute() || s.size() >= settings.storePerMinute()) {
            throw new AiException(HttpStatus.TOO_MANY_REQUESTS, "AI_RATE_LIMITED", "Too many photos in a short time; wait a moment or use the barcode");
        }
        if (day[0] >= settings.storePerDay()) {
            throw new AiException(HttpStatus.TOO_MANY_REQUESTS, "AI_DAILY_LIMIT", "Today's photo identification limit for this store is reached");
        }
        u.addLast(now);
        s.addLast(now);
        day[0]++;
        if (userCalls.size() > 10_000) userCalls.clear(); // bounded memory
        if (storeCalls.size() > 10_000) storeCalls.clear();
    }

    private AiException failed(AiProviderException e) {
        synchronized (this) {
            switch (e.failure()) {
                case UNAVAILABLE, TIMEOUT, RATE_LIMITED, BAD_RESPONSE -> {
                    if (++consecutiveFailures >= BREAKER_FAILURES) {
                        breakerOpenUntil = clock.getAsLong() + BREAKER_OPEN_MS;
                        consecutiveFailures = 0;
                    }
                }
                case AUTH_FAILED -> keyRefused = true;
                default -> { }
            }
        }
        return switch (e.failure()) {
            case NOT_CONFIGURED -> new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_NOT_CONFIGURED", "Photo identification is not set up on this server");
            case AUTH_FAILED -> new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_KEY_REFUSED", "The AI key was refused; ask the administrator");
            case RATE_LIMITED -> new AiException(HttpStatus.TOO_MANY_REQUESTS, "AI_BUSY", "The AI service is busy; try again or use the barcode");
            case UNAVAILABLE -> new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_UNAVAILABLE", "The AI service cannot be reached (internet?)");
            case TIMEOUT -> new AiException(HttpStatus.GATEWAY_TIMEOUT, "AI_TIMEOUT", "The AI service did not answer in time");
            case MODEL_NOT_FOUND -> new AiException(HttpStatus.SERVICE_UNAVAILABLE, "AI_MODEL_UNAVAILABLE", "The configured AI model is not available");
            case BAD_RESPONSE -> new AiException(HttpStatus.BAD_GATEWAY, "AI_BAD_RESPONSE", "The AI answer could not be used; take the photo again");
            case REFUSED -> new AiException(HttpStatus.UNPROCESSABLE_ENTITY, "AI_IMAGE_REFUSED", "The AI service refused this photo");
        };
    }

    private static String trim(double v) {
        return v == Math.rint(v) ? String.valueOf((long) v) : String.valueOf(v);
    }
}

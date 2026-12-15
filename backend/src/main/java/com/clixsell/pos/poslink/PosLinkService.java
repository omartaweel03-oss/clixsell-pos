package com.clixsell.pos.poslink;

import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.auth.SessionEndedEvent;
import com.clixsell.pos.auth.UserSessionRepository;
import com.clixsell.pos.common.ConflictException;
import com.clixsell.pos.common.NotFoundException;
import com.clixsell.pos.common.ValidationException;
import org.springframework.context.event.EventListener;
import org.springframework.stereotype.Service;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDateTime;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Mobile ↔ Desktop POS link (graduation Android companion): a phone scans a product and sends it to the
 * invoice that is open on the desktop POS of the SAME cashier account.
 *
 * <p><b>In memory only</b> (no database table, no migration): a backend restart ends every link and the phone
 * must pair again. Everything is bounded (number of links, queued items, kept results) and cleaned up on
 * every call.
 *
 * <p><b>Pairing.</b> The desktop asks for a pairing; it gets a random id and a 128-bit random secret, shown
 * as a QR code ({@code CLIXSELL-PAIR:1:<id>:<secret>}). The QR holds NO login token. The phone, logged in to
 * the same server as the same user of the same store, sends the code: single use, valid for
 * {@link #PAIRING_TTL}, at most {@link #MAX_FAILED_ATTEMPTS} wrong secrets. Pairing two different accounts
 * is designed but disabled ({@link #ALLOW_OTHER_ACCOUNT}). The link is bound to the two login sessions
 * (their token hashes, never logged) and ends when either side disconnects, logs out or its session ends.
 *
 * <p><b>Invoice targeting.</b> The desktop reports the id of the invoice (cart) that is open and whether it
 * accepts items (not while a payment is being taken). Each item the phone sends names the cart id it was
 * meant for: a different cart id is refused (STALE_CART), never redirected to another invoice; a cart that
 * does not accept items refuses it (CART_BUSY). The desktop checks the cart id again before adding.
 *
 * <p><b>Duplicates.</b> Each item has a client id chosen by the phone. Sending it again returns the same
 * item; the desktop remembers (with the saved invoice) which client ids it already added, so an item
 * delivered twice (lost acknowledgement, desktop restart) is acknowledged without being added again. When
 * no acknowledgement arrives the phone is told UNCONFIRMED (check the desktop screen) — never "failed".
 */
@Service
public class PosLinkService {

    public static final String QR_PREFIX = "CLIXSELL-PAIR:1:";
    static final Duration PAIRING_TTL = Duration.ofSeconds(120);
    static final int MAX_FAILED_ATTEMPTS = 5;
    static final int MAX_LINKS = 500;
    static final int MAX_OPEN_PER_USER = 4;
    static final int MAX_PENDING_PER_LINK = 10;
    static final int MAX_KEPT_PER_LINK = 100;
    static final Duration DESKTOP_ONLINE = Duration.ofSeconds(20);
    static final Duration DESKTOP_GONE = Duration.ofMinutes(5);
    static final Duration PHONE_GONE = Duration.ofMinutes(30);
    static final Duration UNCONFIRMED_AFTER = Duration.ofSeconds(30);
    static final Duration KEEP_CLOSED = Duration.ofMinutes(10);
    static final int MAX_QUANTITY = 99;
    /** Pairing a phone of ANOTHER account with this desktop: designed, disabled until the owner approves. */
    static final boolean ALLOW_OTHER_ACCOUNT = false;

    private static final Pattern ID = Pattern.compile("[A-Za-z0-9_-]{16,64}");

    public enum State { PENDING, CONNECTED, CLOSED }

    /** Outcomes the desktop reports for one item. */
    public enum Outcome { ADDED, STOCK_LIMIT, OUT_OF_STOCK, STALE_CART, CART_BUSY, NOT_FOUND, PACKAGE_INVALID }

    /** What the phone sees for one item. */
    public enum TransferStatus { QUEUED, DELIVERING, UNCONFIRMED, DONE }

    private final UserSessionRepository sessions;
    private final ProductCheck products;
    private final SecureRandom random = new SecureRandom();
    private final Map<String, Link> links = new LinkedHashMap<>();
    private Clock clock = Clock.systemUTC();

    public PosLinkService(UserSessionRepository sessions, ProductCheck products) {
        this.sessions = sessions;
        this.products = products;
    }

    void setClock(Clock clock) {
        this.clock = clock;
    }

    // ── Desktop ──────────────────────────────────────────────────────────────

    /** A new pairing for this desktop session; an open link of the same desktop session is closed first. */
    public synchronized PairingCreated createPairing(CurrentUser user, String session) {
        long storeId = user.requireStoreId();
        Instant now = now();
        cleanup(now);
        for (Link l : links.values()) {
            if (l.state != State.CLOSED && session.equals(l.desktopSession)) close(l, "REPLACED", now);
        }
        long open = links.values().stream().filter(l -> l.state != State.CLOSED && l.userId == user.userId()).count();
        if (open >= MAX_OPEN_PER_USER) {
            throw new ConflictException("TOO_MANY_LINKS", null, "Too many open mobile connections for this account");
        }
        if (links.values().stream().filter(l -> l.state != State.CLOSED).count() >= MAX_LINKS) {
            throw new ConflictException("TOO_MANY_LINKS", null, "Too many open mobile connections");
        }
        dropClosedIfFull();
        String id = randomId();
        String secret = randomId();
        Link l = new Link(id, sha256(secret), storeId, user.userId(), user.fullName(), session, now);
        links.put(id, l);
        return new PairingCreated(id, QR_PREFIX + id + ":" + secret, l.expiresAt.toString(),
                PAIRING_TTL.toSeconds());
    }

    /**
     * The desktop's regular call (about every 1–2 seconds): it reports the open invoice and whether it accepts
     * items, and gets the items queued for exactly that invoice. Items queued for another invoice are refused
     * (STALE_CART); while the invoice does not accept items, queued items are refused (CART_BUSY).
     */
    public synchronized DesktopPoll desktopPoll(CurrentUser user, String session, String pairingId, String cartId,
                                                boolean accepting) {
        Instant now = now();
        cleanup(now);
        Link l = member(user, pairingId);
        if (!session.equals(l.desktopSession)) throw notMember();
        if (cartId != null && !ID.matcher(cartId).matches()) {
            throw new ValidationException(Map.of("cartId", "Invalid invoice id"));
        }
        if (l.state != State.CLOSED) checkOtherSession(l, l.phoneSession, now);
        List<DeliveredItem> items = new ArrayList<>();
        if (l.state != State.CLOSED) {
            l.desktopSeenAt = now;
            l.cartId = cartId;
            l.accepting = accepting && cartId != null;
            for (Transfer t : l.transfers.values()) {
                if (t.outcome != null) continue;
                if (!t.cartId.equals(cartId)) {
                    // Never handed over: refused. Handed over but not acknowledged: the desktop MAY have
                    // added it before the invoice changed, so it stays unsettled (UNCONFIRMED) until the
                    // desktop's acknowledgement arrives; it is never delivered to the new invoice.
                    if (t.firstDeliveredAt == null) finish(t, Outcome.STALE_CART);
                } else if (!l.accepting) {
                    if (t.firstDeliveredAt == null) finish(t, Outcome.CART_BUSY);
                } else {
                    if (t.firstDeliveredAt == null) t.firstDeliveredAt = now;
                    t.deliveries++;
                    items.add(new DeliveredItem(t.clientItemId, t.cartId, t.productId, t.packageId, t.quantity));
                }
            }
        }
        return new DesktopPoll(l.state.name(), l.state == State.CONNECTED, l.closeReason, items);
    }

    /** The desktop's result for items it received. Unknown or already finished client ids are ignored. */
    public synchronized void desktopAck(CurrentUser user, String session, String pairingId, List<AckItem> results) {
        Instant now = now();
        cleanup(now);
        Link l = member(user, pairingId);
        if (!session.equals(l.desktopSession)) throw notMember();
        if (results == null) return;
        if (results.size() > MAX_KEPT_PER_LINK) throw new ValidationException(Map.of("results", "Too many results"));
        for (AckItem a : results) {
            if (a == null || a.clientItemId() == null || a.outcome() == null) continue;
            Transfer t = l.transfers.get(a.clientItemId());
            if (t != null && t.outcome == null && t.firstDeliveredAt != null) finish(t, a.outcome());
        }
    }

    // ── Phone ────────────────────────────────────────────────────────────────

    /** The phone sends the scanned pairing code. */
    public synchronized LinkState pair(CurrentUser user, String session, String code) {
        long storeId = user.requireStoreId();
        Instant now = now();
        cleanup(now);
        String[] parts = parseCode(code);
        Link l = links.get(parts[0]);
        // Another store's pairing is reported exactly like an unknown one.
        if (l == null || l.storeId != storeId) {
            throw new NotFoundException("PAIRING_NOT_FOUND", "This connection code is not valid");
        }
        if (l.state == State.CLOSED) {
            throw new ConflictException("PAIRING_EXPIRED", null, "This connection code has expired; show a new one");
        }
        if (l.state == State.CONNECTED) {
            throw new ConflictException("PAIRING_USED", null, "This connection code was already used");
        }
        if (!MessageDigest.isEqual(l.secretHash, sha256(parts[1]))) {
            l.failedAttempts++;
            if (l.failedAttempts >= MAX_FAILED_ATTEMPTS) close(l, "TOO_MANY_ATTEMPTS", now);
            throw new ConflictException("PAIRING_INVALID", null, "This connection code is not valid");
        }
        if (l.userId != user.userId() && !ALLOW_OTHER_ACCOUNT) {
            throw new ConflictException("DIFFERENT_ACCOUNT", null,
                    "Log in on the phone with the same account as the desktop POS");
        }
        if (session.equals(l.desktopSession)) {
            throw new ConflictException("SAME_SESSION", null, "Log in on the phone separately");
        }
        for (Link other : links.values()) {
            if (other != l && other.state != State.CLOSED && session.equals(other.phoneSession)) {
                close(other, "REPLACED", now);
            }
        }
        l.state = State.CONNECTED;
        l.phoneSession = session;
        l.phoneSeenAt = now;
        return state(l, now);
    }

    public synchronized LinkState phoneState(CurrentUser user, String session, String pairingId) {
        Instant now = now();
        cleanup(now);
        Link l = phoneLink(user, session, pairingId, now);
        return state(l, now);
    }

    /** The phone sends one confirmed product for the invoice {@code cartId}. Same client id → same item. */
    public TransferView send(CurrentUser user, String session, TransferRequest r) {
        long storeId = user.requireStoreId();
        if (r == null) throw new ValidationException(Map.of("body", "Missing"));
        if (r.clientItemId() == null || !ID.matcher(r.clientItemId()).matches()) {
            throw new ValidationException(Map.of("clientItemId", "Invalid item id"));
        }
        if (r.cartId() == null || !ID.matcher(r.cartId()).matches()) {
            throw new ValidationException(Map.of("cartId", "Invalid invoice id"));
        }
        if (r.productId() == null || r.productId() <= 0) {
            throw new ValidationException(Map.of("productId", "Invalid product"));
        }
        if (r.quantity() == null || r.quantity() < 1 || r.quantity() > MAX_QUANTITY) {
            throw new ValidationException(Map.of("quantity", "Quantity must be 1 to " + MAX_QUANTITY));
        }
        synchronized (this) {
            Instant now = now();
            cleanup(now);
            Link l = phoneLink(user, session, r.pairingId(), now);
            Transfer existing = l.transfers.get(r.clientItemId());
            if (existing != null) {
                if (!existing.sameAs(r)) {
                    throw new ConflictException("ITEM_ID_REUSED", "clientItemId", "This item id was used for another item");
                }
                return view(existing, now);
            }
        }
        // The database checks run outside the lock (store-owned product, active package, some stock).
        ProductCheck.Result check = products.check(storeId, r.productId(), r.packageId());
        if (check == ProductCheck.Result.NOT_FOUND) {
            throw new NotFoundException("PRODUCT_NOT_FOUND", "No such product in your store");
        }
        if (check == ProductCheck.Result.PACKAGE_INVALID) {
            throw new ConflictException("PACKAGE_INVALID", "packageId", "This package cannot be sold");
        }
        if (check == ProductCheck.Result.OUT_OF_STOCK) {
            throw new ConflictException("OUT_OF_STOCK", null, "This product is out of stock");
        }
        synchronized (this) {
            Instant now = now();
            cleanup(now);
            Link l = phoneLink(user, session, r.pairingId(), now);
            Transfer existing = l.transfers.get(r.clientItemId());
            if (existing != null) {
                if (!existing.sameAs(r)) {
                    throw new ConflictException("ITEM_ID_REUSED", "clientItemId", "This item id was used for another item");
                }
                return view(existing, now);
            }
            if (!desktopOnline(l, now)) {
                throw new ConflictException("DESKTOP_OFFLINE", null, "The desktop POS is not reachable");
            }
            if (l.cartId == null || !l.cartId.equals(r.cartId())) {
                throw new ConflictException("STALE_CART", "cartId",
                        "The invoice on the desktop has changed; nothing was added");
            }
            if (!l.accepting) {
                throw new ConflictException("CART_BUSY", null, "The desktop is taking a payment; try again after it");
            }
            long pending = l.transfers.values().stream().filter(t -> t.outcome == null).count();
            if (pending >= MAX_PENDING_PER_LINK) {
                throw new ConflictException("QUEUE_FULL", null, "Too many items are waiting for the desktop");
            }
            trimKept(l);
            Transfer t = new Transfer(r.clientItemId(), r.cartId(), r.productId(), r.packageId(), r.quantity(), now);
            l.transfers.put(t.clientItemId, t);
            return view(t, now);
        }
    }

    public synchronized TransferView transferStatus(CurrentUser user, String session, String pairingId,
                                                    String clientItemId) {
        Instant now = now();
        cleanup(now);
        // Also after the link ended, so the phone can still learn the last item's result.
        Link l = member(user, pairingId);
        if (!session.equals(l.phoneSession)) throw notMember();
        Transfer t = clientItemId == null ? null : l.transfers.get(clientItemId);
        if (t == null) throw new NotFoundException("ITEM_NOT_FOUND", "No such item");
        return view(t, now);
    }

    // ── Either side ──────────────────────────────────────────────────────────

    public synchronized void disconnect(CurrentUser user, String session, String pairingId) {
        Instant now = now();
        cleanup(now);
        Link l = member(user, pairingId);
        if (!session.equals(l.desktopSession) && !session.equals(l.phoneSession)) throw notMember();
        if (l.state != State.CLOSED) {
            close(l, session.equals(l.desktopSession) ? "DESKTOP_DISCONNECTED" : "PHONE_DISCONNECTED", now);
        }
    }

    /** Logout: every link of that session ends at once. */
    @EventListener
    public synchronized void onSessionEnded(SessionEndedEvent e) {
        Instant now = now();
        for (Link l : links.values()) {
            if (l.state == State.CLOSED) continue;
            if (e.tokenHash().equals(l.desktopSession) || e.tokenHash().equals(l.phoneSession)) {
                close(l, "LOGGED_OUT", now);
            }
        }
    }

    /** Number of links kept in memory (tests: memory stays bounded and is cleaned). */
    synchronized int size() {
        return links.size();
    }

    /** Tests only: start from no links (the database is emptied between tests, user ids are reused). */
    synchronized void clearForTests() {
        links.clear();
    }

    synchronized void cleanupNow() {
        cleanup(now());
    }

    // ── Internals ────────────────────────────────────────────────────────────

    private Link member(CurrentUser user, String pairingId) {
        long storeId = user.requireStoreId();
        Link l = pairingId == null ? null : links.get(pairingId);
        if (l == null || l.storeId != storeId) {
            throw new NotFoundException("PAIRING_NOT_FOUND", "This mobile connection does not exist (it may have ended)");
        }
        return l;
    }

    private Link phoneLink(CurrentUser user, String session, String pairingId, Instant now) {
        Link l = member(user, pairingId);
        if (!session.equals(l.phoneSession)) throw notMember();
        if (l.state != State.CLOSED) checkOtherSession(l, l.desktopSession, now);
        if (l.state == State.CLOSED) {
            throw new ConflictException("LINK_CLOSED", null, "The connection to the desktop has ended ("
                    + l.closeReason + ")");
        }
        l.phoneSeenAt = now;
        return l;
    }

    private static ConflictException notMember() {
        return new ConflictException("NOT_LINK_MEMBER", null, "This device is not part of this connection");
    }

    /** The other side's login must still be valid (not logged out, not expired, password not changed). */
    private void checkOtherSession(Link l, String otherSession, Instant now) {
        if (otherSession == null) return;
        LocalDateTime local = LocalDateTime.ofInstant(now, ZoneId.systemDefault());
        boolean valid = sessions.findByTokenHash(otherSession).filter(s -> !s.isExpired(local)).isPresent();
        if (!valid) close(l, "SESSION_ENDED", now);
    }

    private void cleanup(Instant now) {
        Iterator<Link> it = links.values().iterator();
        while (it.hasNext()) {
            Link l = it.next();
            if (l.state == State.PENDING && now.isAfter(l.expiresAt)) close(l, "EXPIRED", l.expiresAt);
            if (l.state == State.CONNECTED) {
                if (l.desktopSeenAt != null && now.isAfter(l.desktopSeenAt.plus(DESKTOP_GONE))) {
                    close(l, "DESKTOP_GONE", now);
                } else if (l.desktopSeenAt == null && now.isAfter(l.createdAt.plus(DESKTOP_GONE))) {
                    close(l, "DESKTOP_GONE", now);
                } else if (l.phoneSeenAt != null && now.isAfter(l.phoneSeenAt.plus(PHONE_GONE))) {
                    close(l, "PHONE_GONE", now);
                }
            }
            if (l.state == State.CLOSED && now.isAfter(l.closedAt.plus(KEEP_CLOSED))) it.remove();
        }
    }

    private void dropClosedIfFull() {
        if (links.size() < MAX_LINKS * 2) return;
        links.values().removeIf(l -> l.state == State.CLOSED);
    }

    private void close(Link l, String reason, Instant now) {
        l.state = State.CLOSED;
        l.closeReason = reason;
        l.closedAt = now;
        l.accepting = false;
        // Items never handed to the desktop are refused; delivered ones keep their last known state.
        for (Transfer t : l.transfers.values()) {
            if (t.outcome == null && t.firstDeliveredAt == null) finish(t, Outcome.CART_BUSY);
        }
    }

    private static void finish(Transfer t, Outcome o) {
        t.outcome = o;
    }

    private void trimKept(Link l) {
        Iterator<Transfer> it = l.transfers.values().iterator();
        while (l.transfers.size() >= MAX_KEPT_PER_LINK && it.hasNext()) {
            if (it.next().outcome != null) it.remove();
        }
    }

    private boolean desktopOnline(Link l, Instant now) {
        return l.desktopSeenAt != null && !now.isAfter(l.desktopSeenAt.plus(DESKTOP_ONLINE));
    }

    private LinkState state(Link l, Instant now) {
        return new LinkState(l.id, l.state.name(), l.closeReason, l.desktopName, desktopOnline(l, now),
                l.state == State.CONNECTED ? l.cartId : null, l.state == State.CONNECTED && l.accepting);
    }

    private TransferView view(Transfer t, Instant now) {
        TransferStatus s;
        if (t.outcome != null) s = TransferStatus.DONE;
        else if (t.firstDeliveredAt == null) s = TransferStatus.QUEUED;
        else if (now.isAfter(t.firstDeliveredAt.plus(UNCONFIRMED_AFTER))) s = TransferStatus.UNCONFIRMED;
        else s = TransferStatus.DELIVERING;
        return new TransferView(t.clientItemId, t.cartId, t.productId, t.packageId, t.quantity, s.name(),
                t.outcome == null ? null : t.outcome.name());
    }

    private static String[] parseCode(String code) {
        if (code == null || !code.startsWith(QR_PREFIX)) {
            throw new ValidationException(Map.of("code", "Not a ClixSell connection code"));
        }
        String[] parts = code.substring(QR_PREFIX.length()).split(":", -1);
        if (parts.length != 2 || !ID.matcher(parts[0]).matches() || !ID.matcher(parts[1]).matches()) {
            throw new ValidationException(Map.of("code", "Not a ClixSell connection code"));
        }
        return parts;
    }

    private String randomId() {
        byte[] b = new byte[16];
        random.nextBytes(b);
        return Base64.getUrlEncoder().withoutPadding().encodeToString(b);
    }

    private static byte[] sha256(String s) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(s.getBytes(StandardCharsets.UTF_8));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    private Instant now() {
        return clock.instant();
    }

    // ── Data ─────────────────────────────────────────────────────────────────

    private static final class Link {
        final String id;
        final byte[] secretHash;
        final long storeId;
        final long userId;
        final String desktopName;
        final String desktopSession;
        final Instant createdAt;
        final Instant expiresAt;
        final Map<String, Transfer> transfers = new LinkedHashMap<>();
        State state = State.PENDING;
        String phoneSession;
        int failedAttempts;
        Instant desktopSeenAt;
        Instant phoneSeenAt;
        Instant closedAt;
        String closeReason;
        String cartId;
        boolean accepting;

        Link(String id, byte[] secretHash, long storeId, long userId, String desktopName, String desktopSession,
             Instant now) {
            this.id = id;
            this.secretHash = secretHash;
            this.storeId = storeId;
            this.userId = userId;
            this.desktopName = desktopName;
            this.desktopSession = desktopSession;
            this.createdAt = now;
            this.expiresAt = now.plus(PAIRING_TTL);
        }
    }

    private static final class Transfer {
        final String clientItemId;
        final String cartId;
        final long productId;
        final Long packageId;
        final int quantity;
        final Instant createdAt;
        Instant firstDeliveredAt;
        int deliveries;
        Outcome outcome;

        Transfer(String clientItemId, String cartId, long productId, Long packageId, int quantity, Instant now) {
            this.clientItemId = clientItemId;
            this.cartId = cartId;
            this.productId = productId;
            this.packageId = packageId;
            this.quantity = quantity;
            this.createdAt = now;
        }

        boolean sameAs(TransferRequest r) {
            return cartId.equals(r.cartId()) && productId == r.productId()
                    && java.util.Objects.equals(packageId, r.packageId()) && quantity == r.quantity();
        }
    }

    public record PairingCreated(String pairingId, String qrCode, String expiresAt, long expiresInSeconds) {
    }

    public record DeliveredItem(String clientItemId, String cartId, long productId, Long packageId, int quantity) {
    }

    public record DesktopPoll(String state, boolean phoneConnected, String closeReason, List<DeliveredItem> items) {
    }

    public record AckItem(String clientItemId, Outcome outcome) {
    }

    public record LinkState(String pairingId, String state, String closeReason, String desktopName,
                            boolean desktopOnline, String cartId, boolean accepting) {
    }

    public record TransferRequest(String pairingId, String clientItemId, String cartId, Long productId, Long packageId,
                                  Integer quantity) {
    }

    public record TransferView(String clientItemId, String cartId, long productId, Long packageId, int quantity,
                               String status, String outcome) {
    }
}

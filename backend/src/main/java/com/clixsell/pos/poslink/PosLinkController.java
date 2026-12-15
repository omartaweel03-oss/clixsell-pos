package com.clixsell.pos.poslink;

import com.clixsell.pos.auth.AuthService;
import com.clixsell.pos.auth.CurrentUser;
import com.clixsell.pos.auth.TokenAuthenticationFilter;
import jakarta.servlet.http.HttpServletRequest;
import org.springframework.core.env.Environment;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Mobile ↔ Desktop POS link (Store Admin and Cashier; see {@link PosLinkService}).
 * <pre>
 * POST   /api/pos-link/pairings                 desktop: new QR code (120 s, single use)
 * POST   /api/pos-link/desktop/poll             desktop: {pairingId, cartId, accepting} → state + items for that invoice
 * POST   /api/pos-link/desktop/ack              desktop: {pairingId, results:[{clientItemId, outcome}]}
 * POST   /api/pos-link/pair                     phone:   {code} → link state
 * GET    /api/pos-link/phone/state?pairingId=   phone:   link state, open invoice id, accepting
 * POST   /api/pos-link/phone/transfers          phone:   {pairingId, clientItemId, cartId, productId, packageId?, quantity}
 * GET    /api/pos-link/phone/transfers/{clientItemId}?pairingId=   phone: item result
 * DELETE /api/pos-link/pairings/{id}            either side: disconnect
 * </pre>
 * The login token is never stored or logged here; only its hash identifies the session.
 */
@RestController
@RequestMapping("/api/pos-link")
public class PosLinkController {

    private final PosLinkService service;
    private final Environment env;

    public PosLinkController(PosLinkService service, Environment env) {
        this.service = service;
        this.env = env;
    }

    public record PollRequest(String pairingId, String cartId, Boolean accepting) {
    }

    public record AckRequest(String pairingId, List<PosLinkService.AckItem> results) {
    }

    public record PairRequest(String code) {
    }

    public record Created(String pairingId, String qrCode, String expiresAt, long expiresInSeconds,
                          List<String> serverAddresses) {
    }

    @PostMapping("/pairings")
    public Created create(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request) {
        PosLinkService.PairingCreated c = service.createPairing(user, session(request));
        return new Created(c.pairingId(), c.qrCode(), c.expiresAt(), c.expiresInSeconds(), serverAddresses());
    }

    @PostMapping("/desktop/poll")
    public PosLinkService.DesktopPoll poll(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                           @RequestBody PollRequest body) {
        return service.desktopPoll(user, session(request), body == null ? null : body.pairingId(),
                body == null ? null : body.cartId(), body != null && Boolean.TRUE.equals(body.accepting()));
    }

    @PostMapping("/desktop/ack")
    public ResponseEntity<Void> ack(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                    @RequestBody AckRequest body) {
        service.desktopAck(user, session(request), body == null ? null : body.pairingId(),
                body == null ? null : body.results());
        return ResponseEntity.noContent().build();
    }

    @PostMapping("/pair")
    public PosLinkService.LinkState pair(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                         @RequestBody PairRequest body) {
        return service.pair(user, session(request), body == null ? null : body.code());
    }

    @GetMapping("/phone/state")
    public PosLinkService.LinkState state(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                          @RequestParam(value = "pairingId", required = false) String pairingId) {
        return service.phoneState(user, session(request), pairingId);
    }

    @PostMapping("/phone/transfers")
    public PosLinkService.TransferView send(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                            @RequestBody PosLinkService.TransferRequest body) {
        return service.send(user, session(request), body);
    }

    @GetMapping("/phone/transfers/{clientItemId}")
    public PosLinkService.TransferView transfer(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                                @PathVariable String clientItemId,
                                                @RequestParam(value = "pairingId", required = false) String pairingId) {
        return service.transferStatus(user, session(request), pairingId, clientItemId);
    }

    @DeleteMapping("/pairings/{id}")
    public ResponseEntity<Void> disconnect(@AuthenticationPrincipal CurrentUser user, HttpServletRequest request,
                                           @PathVariable String id) {
        service.disconnect(user, session(request), id);
        return ResponseEntity.noContent().build();
    }

    private static String session(HttpServletRequest request) {
        // The security filter already accepted this token; only its hash is used.
        return AuthService.sessionKey(TokenAuthenticationFilter.bearerToken(request));
    }

    /**
     * The computer's private-network IPv4 addresses with the server port, e.g. http://192.168.1.20:8080/api,
     * shown on the desktop so the owner can type it on the phone. Only site-local (private) addresses.
     */
    private List<String> serverAddresses() {
        String port = env.getProperty("local.server.port", env.getProperty("server.port", "8080"));
        List<String> out = new ArrayList<>();
        try {
            for (NetworkInterface ni : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!ni.isUp() || ni.isLoopback() || ni.isVirtual()) continue;
                for (InetAddress a : Collections.list(ni.getInetAddresses())) {
                    if (a instanceof Inet4Address && a.isSiteLocalAddress() && out.size() < 4) {
                        out.add("http://" + a.getHostAddress() + ":" + port + "/api");
                    }
                }
            }
        } catch (Exception e) {
            // No address list: the phone screen explains how to find it.
        }
        return out;
    }
}

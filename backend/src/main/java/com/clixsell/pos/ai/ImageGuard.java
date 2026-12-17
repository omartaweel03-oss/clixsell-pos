package com.clixsell.pos.ai;

import org.springframework.http.HttpStatus;

import javax.imageio.IIOImage;
import javax.imageio.ImageIO;
import javax.imageio.ImageReader;
import javax.imageio.ImageWriteParam;
import javax.imageio.ImageWriter;
import javax.imageio.stream.ImageInputStream;
import javax.imageio.stream.ImageOutputStream;
import java.awt.Graphics2D;
import java.awt.RenderingHints;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.util.Iterator;

/**
 * Checks an uploaded product photo by its CONTENT (magic bytes and a real decode, never the file name or the
 * declared type), enforces size and dimension limits before decoding the pixels (no decompression bombs), and
 * re-encodes it as a fresh JPEG of at most {@link #MAX_SIDE} px: this drops every metadata block (EXIF,
 * GPS location, camera serials) before the image leaves the store server. Nothing is written to disk.
 */
public final class ImageGuard {

    static final int MIN_SIDE = 64;
    static final int MAX_INPUT_SIDE = 6000;
    static final long MAX_PIXELS = 30_000_000L;
    static final int MAX_SIDE = 1024;

    private ImageGuard() {
    }

    public static byte[] prepare(byte[] data, int maxBytes) {
        if (data == null || data.length == 0) {
            throw new AiException(HttpStatus.BAD_REQUEST, "IMAGE_MISSING", "No photo was sent");
        }
        if (data.length > maxBytes) {
            throw new AiException(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The photo is too large");
        }
        String format = sniff(data);
        if (format == null) {
            throw new AiException(HttpStatus.UNSUPPORTED_MEDIA_TYPE, "IMAGE_UNSUPPORTED", "Only JPEG or PNG photos are accepted");
        }
        BufferedImage img;
        try (ImageInputStream in = ImageIO.createImageInputStream(new ByteArrayInputStream(data))) {
            Iterator<ImageReader> readers = ImageIO.getImageReadersByFormatName(format);
            if (in == null || !readers.hasNext()) throw new IOException("no reader");
            ImageReader reader = readers.next();
            try {
                reader.setInput(in, true, true); // ignore metadata
                int w = reader.getWidth(0), h = reader.getHeight(0);
                if (w < MIN_SIDE || h < MIN_SIDE) {
                    throw new AiException(HttpStatus.BAD_REQUEST, "IMAGE_TOO_SMALL", "The photo is too small");
                }
                if (w > MAX_INPUT_SIDE || h > MAX_INPUT_SIDE || (long) w * h > MAX_PIXELS) {
                    throw new AiException(HttpStatus.PAYLOAD_TOO_LARGE, "IMAGE_TOO_LARGE", "The photo has too many pixels");
                }
                img = reader.read(0);
            } finally {
                reader.dispose();
            }
        } catch (AiException e) {
            throw e;
        } catch (IOException | RuntimeException e) {
            throw new AiException(HttpStatus.BAD_REQUEST, "IMAGE_INVALID", "The photo could not be read");
        }
        if (img == null) throw new AiException(HttpStatus.BAD_REQUEST, "IMAGE_INVALID", "The photo could not be read");
        // metadata is ignored and dropped, but the camera's ORIENTATION is applied first, so a portrait photo is not
        // stored lying on its side (the EXIF block itself never reaches the output)
        if ("jpeg".equals(format)) img = orient(img, exifOrientation(data));
        return toJpeg(scale(img));
    }

    /** JPEG (FF D8 FF) or PNG (89 50 4E 47 0D 0A 1A 0A) by content; anything else is refused. */
    static String sniff(byte[] d) {
        if (d.length >= 3 && (d[0] & 0xFF) == 0xFF && (d[1] & 0xFF) == 0xD8 && (d[2] & 0xFF) == 0xFF) return "jpeg";
        if (d.length >= 8 && (d[0] & 0xFF) == 0x89 && d[1] == 'P' && d[2] == 'N' && d[3] == 'G'
                && d[4] == 0x0D && d[5] == 0x0A && d[6] == 0x1A && d[7] == 0x0A) return "png";
        return null;
    }

    private static BufferedImage scale(BufferedImage src) {
        int w = src.getWidth(), h = src.getHeight();
        double f = Math.min(1.0, (double) MAX_SIDE / Math.max(w, h));
        int nw = Math.max(1, (int) Math.round(w * f)), nh = Math.max(1, (int) Math.round(h * f));
        BufferedImage out = new BufferedImage(nw, nh, BufferedImage.TYPE_INT_RGB);
        Graphics2D g = out.createGraphics();
        try {
            g.setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BILINEAR);
            g.setColor(java.awt.Color.WHITE); // transparent PNG areas become white, not black
            g.fillRect(0, 0, nw, nh);
            g.drawImage(src, 0, 0, nw, nh, null);
        } finally {
            g.dispose();
        }
        return out;
    }

    private static byte[] toJpeg(BufferedImage img) {
        Iterator<ImageWriter> writers = ImageIO.getImageWritersByFormatName("jpeg");
        if (!writers.hasNext()) throw new IllegalStateException("No JPEG writer");
        ImageWriter writer = writers.next();
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (ImageOutputStream out = ImageIO.createImageOutputStream(bytes)) {
            writer.setOutput(out);
            ImageWriteParam p = writer.getDefaultWriteParam();
            p.setCompressionMode(ImageWriteParam.MODE_EXPLICIT);
            p.setCompressionQuality(0.85f);
            writer.write(null, new IIOImage(img, null, null), p); // no metadata written
        } catch (IOException e) {
            throw new IllegalStateException("JPEG encoding failed", e);
        } finally {
            writer.dispose();
        }
        return bytes.toByteArray();
    }

    /** EXIF orientation (1-8) of a JPEG, read from the APP1 block without decoding anything else; 1 when absent or unreadable. */
    static int exifOrientation(byte[] d) {
        try {
            int i = 2;
            while (i + 4 <= d.length && (d[i] & 0xFF) == 0xFF) {
                int marker = d[i + 1] & 0xFF;
                if (marker == 0xDA || marker == 0xD9) break;                 // start of scan / end: no more headers
                int len = ((d[i + 2] & 0xFF) << 8) | (d[i + 3] & 0xFF);
                if (len < 2 || i + 2 + len > d.length) break;
                if (marker == 0xE1 && len >= 16 && d[i + 4] == 'E' && d[i + 5] == 'x' && d[i + 6] == 'i' && d[i + 7] == 'f'
                        && d[i + 8] == 0 && d[i + 9] == 0) {
                    int t = i + 10, end = i + 2 + len;
                    boolean le = d[t] == 'I' && d[t + 1] == 'I';
                    if (!le && !(d[t] == 'M' && d[t + 1] == 'M')) return 1;
                    long ifd = u32(d, t + 4, le);
                    int p = (int) (t + ifd);
                    if (ifd < 8 || p + 2 > end) return 1;
                    int n = u16(d, p, le);
                    for (int k = 0; k < n && k < 64; k++) {
                        int e = p + 2 + k * 12;
                        if (e + 12 > end) return 1;
                        if (u16(d, e, le) == 0x0112) {
                            int v = u16(d, e + 8, le);
                            return v >= 1 && v <= 8 ? v : 1;
                        }
                    }
                    return 1;
                }
                i += 2 + len;
            }
        } catch (RuntimeException e) {
            return 1;
        }
        return 1;
    }

    private static int u16(byte[] d, int o, boolean le) {
        return le ? (d[o] & 0xFF) | (d[o + 1] & 0xFF) << 8 : (d[o] & 0xFF) << 8 | (d[o + 1] & 0xFF);
    }

    private static long u32(byte[] d, int o, boolean le) {
        return le ? (u16(d, o, true) | ((long) u16(d, o + 2, true) << 16)) : (((long) u16(d, o, false) << 16) | u16(d, o + 2, false));
    }

    /** Applies an EXIF orientation (2-8: mirrors and quarter turns) so the pixels are upright. */
    static BufferedImage orient(BufferedImage src, int o) {
        if (o <= 1 || o > 8) return src;
        int w = src.getWidth(), h = src.getHeight();
        boolean swap = o >= 5;
        java.awt.geom.AffineTransform t = new java.awt.geom.AffineTransform();
        switch (o) {
            case 2 -> { t.translate(w, 0); t.scale(-1, 1); }
            case 3 -> { t.translate(w, h); t.rotate(Math.PI); }
            case 4 -> { t.translate(0, h); t.scale(1, -1); }
            case 5 -> { t.rotate(-Math.PI / 2); t.scale(-1, 1); }
            case 6 -> { t.translate(h, 0); t.rotate(Math.PI / 2); }
            case 7 -> { t.scale(-1, 1); t.translate(-h, 0); t.translate(0, w); t.rotate(3 * Math.PI / 2); }
            case 8 -> { t.translate(0, w); t.rotate(3 * Math.PI / 2); }
            default -> { return src; }
        }
        BufferedImage out = new BufferedImage(swap ? h : w, swap ? w : h, BufferedImage.TYPE_INT_RGB);
        Graphics2D g = out.createGraphics();
        try {
            g.setColor(java.awt.Color.WHITE);
            g.fillRect(0, 0, out.getWidth(), out.getHeight());
            g.drawImage(src, t, null);
        } finally {
            g.dispose();
        }
        return out;
    }
}

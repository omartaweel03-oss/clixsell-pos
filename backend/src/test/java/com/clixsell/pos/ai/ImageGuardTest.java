package com.clixsell.pos.ai;

import org.junit.jupiter.api.Test;

import javax.imageio.ImageIO;
import java.awt.Color;
import java.awt.Graphics2D;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

class ImageGuardTest {

    static byte[] image(int w, int h, String format) throws Exception {
        BufferedImage img = new BufferedImage(w, h, BufferedImage.TYPE_INT_RGB);
        Graphics2D g = img.createGraphics();
        g.setColor(Color.ORANGE);
        g.fillRect(0, 0, w, h);
        g.dispose();
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        ImageIO.write(img, format, out);
        return out.toByteArray();
    }

    /** A JPEG with an APP1 "Exif" block (with fake GPS text) inserted after SOI. */
    static byte[] jpegWithExif() throws Exception {
        byte[] jpeg = image(800, 600, "jpeg");
        byte[] payload = "Exif\0\0GPSLatitude 32.2211 GPSLongitude 35.2544".getBytes(StandardCharsets.ISO_8859_1);
        int len = payload.length + 2;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(jpeg, 0, 2);
        out.write(new byte[]{(byte) 0xFF, (byte) 0xE1, (byte) (len >> 8), (byte) len});
        out.write(payload);
        out.write(jpeg, 2, jpeg.length - 2);
        return out.toByteArray();
    }

    static boolean contains(byte[] hay, String needle) {
        byte[] n = needle.getBytes(StandardCharsets.ISO_8859_1);
        outer:
        for (int i = 0; i <= hay.length - n.length; i++) {
            for (int j = 0; j < n.length; j++) if (hay[i + j] != n[j]) continue outer;
            return true;
        }
        return false;
    }

    @Test
    void aPhotoIsReencodedWithoutMetadataAndScaledDown() throws Exception {
        byte[] in = jpegWithExif();
        assertThat(contains(in, "GPSLatitude")).isTrue();
        byte[] out = ImageGuard.prepare(in, 2_000_000);
        assertThat(contains(out, "Exif")).isFalse();
        assertThat(contains(out, "GPSLatitude")).isFalse();
        BufferedImage big = ImageIO.read(new ByteArrayInputStream(ImageGuard.prepare(image(3000, 1500, "png"), 2_000_000)));
        assertThat(big.getWidth()).isEqualTo(1024);
        assertThat(big.getHeight()).isEqualTo(512);
        assertThat(ImageGuard.sniff(ImageGuard.prepare(image(200, 200, "png"), 2_000_000))).isEqualTo("jpeg");
    }

    @Test
    void contentNotTheNameDecides() throws Exception {
        assertCode(null, "IMAGE_MISSING");
        assertCode(new byte[0], "IMAGE_MISSING");
        assertCode("hello, I am a text file".getBytes(StandardCharsets.UTF_8), "IMAGE_UNSUPPORTED");
        assertCode("RIFF\0\0\0\0WEBPVP8 ".getBytes(StandardCharsets.ISO_8859_1), "IMAGE_UNSUPPORTED");
        assertCode("GIF89a......".getBytes(StandardCharsets.ISO_8859_1), "IMAGE_UNSUPPORTED");
        byte[] good = image(300, 300, "jpeg");
        assertCode(Arrays.copyOf(good, 40), "IMAGE_INVALID"); // corrupted / cut off
        byte[] garbage = Arrays.copyOf(new byte[]{(byte) 0xFF, (byte) 0xD8, (byte) 0xFF}, 5000);
        assertCode(garbage, "IMAGE_INVALID");
    }

    @Test
    void sizeAndPixelLimitsAreEnforcedBeforeDecoding() throws Exception {
        assertCode(image(40, 40, "png"), "IMAGE_TOO_SMALL");
        assertCode(image(7000, 70, "png"), "IMAGE_TOO_LARGE");
        assertThatThrownBy(() -> ImageGuard.prepare(image(400, 400, "png"), 100))
                .isInstanceOfSatisfying(AiException.class, e -> assertThat(e.code()).isEqualTo("IMAGE_TOO_LARGE"));
    }

    static void assertCode(byte[] data, String code) {
        assertThatThrownBy(() -> ImageGuard.prepare(data, 2_000_000))
                .isInstanceOfSatisfying(AiException.class, e -> assertThat(e.code()).isEqualTo(code));
    }
}

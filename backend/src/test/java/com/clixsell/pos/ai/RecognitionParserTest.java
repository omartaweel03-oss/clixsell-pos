package com.clixsell.pos.ai;

import org.junit.jupiter.api.Test;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

class RecognitionParserTest {

    @Test
    void validAnswerIsCleanedAndRangeChecked() {
        Recognition r = RecognitionParser.parse("""
                {"isProduct":true,"productName":"  Shower\\u0000 Gel  ","brand":"Dove","sizeValue":500,"sizeUnit":"ml",
                 "barcodeDigits":"2009-1000-00505","certainty":"medium","otherText":["sensitive","x\\u200Ey"],"extra":"ignored"}""");
        assertThat(r.name()).isEqualTo("Shower Gel");
        assertThat(r.barcodeDigits()).isEqualTo("2009100000505");
        assertThat(r.certainty()).isEqualTo("MEDIUM");
        assertThat(r.otherText()).containsExactly("sensitive", "x y");
        assertThat(r.sizeValue()).isEqualTo(500.0);
    }

    @Test
    void badValuesAreDroppedNotTrusted() {
        Recognition r = RecognitionParser.parse("""
                {"isProduct":true,"productName":"Milk","sizeValue":-5,"sizeUnit":"ml","barcodeDigits":"12ab",
                 "certainty":"SURE","brand":"%s"}""".formatted("B".repeat(500)));
        assertThat(r.sizeValue()).isNull();
        assertThat(r.sizeUnit()).isNull();
        assertThat(r.barcodeDigits()).isNull();
        assertThat(r.certainty()).isEqualTo("LOW");
        assertThat(r.brand()).hasSize(60);
        Recognition u = RecognitionParser.parse("{\"isProduct\":true,\"productName\":\"x\",\"sizeValue\":5,\"sizeUnit\":\"gallons\"}");
        assertThat(u.sizeValue()).isNull();
        assertThat(RecognitionParser.parse("{\"isProduct\":true,\"sizeValue\":1,\"sizeUnit\":\"L\"}").sizeUnit()).isEqualTo("l");
    }

    @Test
    void codeFencesAreToleratedButShapeIsRequired() {
        assertThat(RecognitionParser.parse("```json\n{\"isProduct\":false}\n```").product()).isFalse();
        for (String bad : new String[]{"", "null", "[]", "{\"productName\":\"x\"}", "{\"isProduct\":\"yes\"}", "{oops"}) {
            assertThatThrownBy(() -> RecognitionParser.parse(bad)).as(bad).isInstanceOf(IllegalArgumentException.class);
        }
    }

    @Test
    void unknownOrNullStringsMeanUnreadable() {
        Recognition r = RecognitionParser.parse("{\"isProduct\":true,\"productName\":\"unknown\",\"brand\":\"null\"}");
        assertThat(r.name()).isNull();
        assertThat(r.brand()).isNull();
        assertThat(r.hasIdentity()).isFalse();
    }
}

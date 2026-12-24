package com.bilpark.backend.contract;

import tools.jackson.databind.JsonNode;

import java.util.ArrayList;
import java.util.List;
import java.util.regex.Pattern;

import static org.junit.jupiter.api.Assertions.fail;

/**
 * "path:type" satırlarıyla JSON biçimi denetimi. Yalnızca yazılan alanlara bakar: fazladan alan serbesttir,
 * eksik, adı ya da türü değişmiş alan testi düşürür.
 *
 * <p>Yol: {@code a.b} iç içe nesne, {@code list[].a} dizinin her öğesi ({@code [].a}: kök dizi).
 * Dizi boş olamaz (boş dizide denetim kendiliğinden geçerdi).
 *
 * <p>Türler (Dart tarafında nasıl okunduğuna göre):
 * <ul>
 *   <li>{@code str}: {@code as String?} / {@code is String}</li>
 *   <li>{@code num}: {@code as num?} / {@code is num} (tam ya da ondalıklı)</li>
 *   <li>{@code int}: doğrudan {@code int?} parametresine geçen değer (ondalıklı gelirse uygulama çöker)</li>
 *   <li>{@code bool}, {@code obj}, {@code arr}</li>
 *   <li>{@code time}: saat dilimi eki OLMAYAN yerel zaman (2026-12-23T10:15:00). Uygulama yerel saat sayar
 *       ve listeyi metin olarak sıralar; 'Z' ya da +03:00 eki davranışı değiştirir.</li>
 *   <li>{@code date}: yyyy-MM-dd, {@code hhmm}: HH:mm</li>
 * </ul>
 * Sondaki {@code ?}: değer null olabilir, ama alan yine de gövdede bulunmalıdır.
 */
final class JsonShape {

    private static final Pattern TIME = Pattern.compile("\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}(:\\d{2}(\\.\\d+)?)?");
    private static final Pattern DATE = Pattern.compile("\\d{4}-\\d{2}-\\d{2}");
    private static final Pattern HHMM = Pattern.compile("\\d{2}:\\d{2}");

    private JsonShape() {}

    static void assertShape(String where, JsonNode node, String... specs) {
        List<String> problems = new ArrayList<>();
        for (String spec : specs) {
            int colon = spec.lastIndexOf(':');
            String path = spec.substring(0, colon);
            String type = spec.substring(colon + 1);
            boolean nullable = type.endsWith("?");
            check(node, path, nullable ? type.substring(0, type.length() - 1) : type, nullable, "", problems);
        }
        if (!problems.isEmpty()) {
            fail("ESKİ UYGULAMA SÖZLEŞMESİ BOZULDU [" + where + "]\n  - " + String.join("\n  - ", problems)
                    + "\n  gövde: " + node);
        }
    }

    private static void check(JsonNode node, String path, String type, boolean nullable, String seen,
                              List<String> problems) {
        int dot = path.indexOf('.');
        String head = dot < 0 ? path : path.substring(0, dot);
        String rest = dot < 0 ? null : path.substring(dot + 1);
        boolean each = head.endsWith("[]");
        String name = each ? head.substring(0, head.length() - 2) : head;
        String at = seen.isEmpty() ? head : seen + "." + head;

        JsonNode value = node;
        if (!name.isEmpty()) {
            if (node == null || !node.isObject()) {
                problems.add(at + ": üst değer nesne değil");
                return;
            }
            value = node.get(name);
            if (value == null) {
                problems.add(at + ": alan yok");
                return;
            }
        }
        if (each) {
            if (!value.isArray() || value.isEmpty()) {
                problems.add(at + ": dolu bir dizi olmalı, gelen " + value);
                return;
            }
            for (JsonNode item : value) {
                if (rest == null) verify(item, type, nullable, at, problems);
                else check(item, rest, type, nullable, at, problems);
            }
        } else if (rest != null) {
            check(value, rest, type, nullable, at, problems);
        } else {
            verify(value, type, nullable, at, problems);
        }
    }

    private static void verify(JsonNode v, String type, boolean nullable, String at, List<String> problems) {
        if (v.isNull()) {
            if (!nullable) problems.add(at + ": null geldi, " + type + " bekleniyor");
            return;
        }
        boolean ok = switch (type) {
            case "str" -> v.isString();
            case "num" -> v.isNumber();
            case "int" -> v.isIntegralNumber();
            case "bool" -> v.isBoolean();
            case "obj" -> v.isObject();
            case "arr" -> v.isArray();
            case "time" -> v.isString() && TIME.matcher(v.asString()).matches();
            case "date" -> v.isString() && DATE.matcher(v.asString()).matches();
            case "hhmm" -> v.isString() && HHMM.matcher(v.asString()).matches();
            default -> throw new IllegalArgumentException("bilinmeyen tür: " + type);
        };
        if (!ok) problems.add(at + ": " + type + " bekleniyor, gelen " + v);
    }
}

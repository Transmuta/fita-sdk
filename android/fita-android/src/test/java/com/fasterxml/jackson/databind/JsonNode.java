package com.fasterxml.jackson.databind;

import java.util.Collections;
import java.util.Iterator;

/** A stand-in for Jackson's JsonNode, by name only: it is walked by its values, without the field names. */
public class JsonNode implements Iterable<JsonNode> {
    private final String json;

    /** A node that is written as {@code json}. */
    public JsonNode(String json) {
        this.json = json;
    }

    @Override
    public Iterator<JsonNode> iterator() {
        return Collections.singletonList(new JsonNode("\"s3cret\"")).iterator();
    }

    @Override
    public String toString() {
        return json;
    }
}

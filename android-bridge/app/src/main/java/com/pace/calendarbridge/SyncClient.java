package com.pace.calendarbridge;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

final class SyncClient {
    static final String ENDPOINT = "http://127.0.0.1:8765/sync";

    static final class Response {
        final List<SyncEvent> events = new ArrayList<>();
        int outlookUpdated;
    }

    Response sync(String token, String sourceId, List<SyncEvent> events) throws Exception {
        JSONArray items = new JSONArray();
        for (SyncEvent event : events) {
            items.put(event.toJson());
        }
        byte[] payload = new JSONObject().put("source_id", sourceId).put("events", items)
                .toString().getBytes(StandardCharsets.UTF_8);
        HttpURLConnection connection = (HttpURLConnection) new URL(ENDPOINT).openConnection();
        try {
            connection.setRequestMethod("POST");
            connection.setInstanceFollowRedirects(false);
            connection.setConnectTimeout(15000);
            connection.setReadTimeout(30000);
            connection.setDoOutput(true);
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            connection.setRequestProperty("Authorization", "Bearer " + token);
            connection.setFixedLengthStreamingMode(payload.length);
            try (OutputStream output = connection.getOutputStream()) {
                output.write(payload);
            }
            int status = connection.getResponseCode();
            if (status != 200) {
                throw new IOException("服务拒绝同步（HTTP " + status + "）");
            }
            String body;
            try (InputStream input = connection.getInputStream();
                 ByteArrayOutputStream bytes = new ByteArrayOutputStream()) {
                byte[] buffer = new byte[8192];
                int length;
                while ((length = input.read(buffer)) != -1) {
                    bytes.write(buffer, 0, length);
                }
                body = bytes.toString(StandardCharsets.UTF_8.name());
            }
            return parseResponse(body);
        } finally {
            connection.disconnect();
        }
    }

    static Response parseResponse(String body) throws JSONException {
        JSONObject json = new JSONObject(body);
        Object updated = json.get("outlook_updated");
        if (!(updated instanceof Integer) || (Integer) updated < 0) {
            throw new IllegalArgumentException("服务返回的同步条数无效");
        }
        Response response = new Response();
        response.outlookUpdated = (Integer) updated;
        JSONArray events = json.getJSONArray("events");
        Set<String> identifiers = new HashSet<>();
        for (int index = 0; index < events.length(); index++) {
            SyncEvent event = SyncEvent.fromJson(events.getJSONObject(index));
            if (!identifiers.add(event.id)) {
                throw new IllegalArgumentException("服务返回了重复日程标识");
            }
            response.events.add(event);
        }
        return response;
    }
}

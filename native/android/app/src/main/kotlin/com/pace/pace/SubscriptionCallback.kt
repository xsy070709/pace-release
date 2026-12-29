package com.pace.pace

import java.io.IOException
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URLDecoder

/** Receives one callback for the current attempt. Invalid local requests do not end it. */
internal fun awaitSubscriptionCallback(
    server: ServerSocket,
    state: String,
    remainingMillis: () -> Long
): Map<String, String> {
    while (true) {
        val remaining = remainingMillis()
        if (remaining <= 0) throw SocketTimeoutException()
        server.soTimeout = remaining.coerceAtMost(Int.MAX_VALUE.toLong()).toInt().coerceAtLeast(1)
        val socket = server.accept()
        socket.use {
            val callback = try {
                readSubscriptionCallback(it, server.localPort, state, remainingMillis)
            } catch (_: IOException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
            val body = if (callback != null) "登录回调已收到，请返回步调。" else "无效的登录回调。"
            val bytes = body.toByteArray(Charsets.UTF_8)
            val status = if (callback != null) "200 OK" else "400 Bad Request"
            try {
                it.getOutputStream().write(("HTTP/1.1 $status\r\n" +
                    "Content-Type: text/plain; charset=utf-8\r\n" +
                    "Cache-Control: no-store\r\nContent-Length: ${bytes.size}\r\n" +
                    "Connection: close\r\n\r\n").toByteArray(Charsets.US_ASCII))
                it.getOutputStream().write(bytes)
            } catch (_: IOException) {
                // A browser can close after sending the callback; the callback remains usable.
            }
            if (callback != null) return callback
        }
    }
}

private fun readSubscriptionCallback(
    socket: Socket,
    port: Int,
    state: String,
    remainingMillis: () -> Long
): Map<String, String>? {
    val deadline = System.nanoTime() + 3_000_000_000L
    val input = socket.getInputStream().buffered()
    var total = 0
    var previousTimeout = 0
    fun line(): String {
        val text = StringBuilder()
        while (true) {
            val connectionRemaining = (deadline - System.nanoTime()) / 1_000_000
            val wait = minOf(connectionRemaining, remainingMillis())
            if (wait <= 0) throw SocketTimeoutException()
            val timeout = wait.coerceAtMost(Int.MAX_VALUE.toLong()).toInt().coerceAtLeast(1)
            if (timeout != previousTimeout) {
                socket.soTimeout = timeout
                previousTimeout = timeout
            }
            val byte = input.read()
            if (byte < 0) throw IOException("Incomplete request")
            if (++total > 16_384) throw IOException("Request too large")
            if (byte == 10) return text.toString().removeSuffix("\r")
            if (byte > 127 || (byte < 32 && byte != 13 && byte != 9)) throw IOException("Invalid request")
            text.append(byte.toChar())
        }
    }

    val request = line().split(' ')
    if (request.size != 3 || request[0] != "GET" || request[2] !in listOf("HTTP/1.0", "HTTP/1.1")) return null
    val target = request[1]
    if (!target.startsWith("/") || target.startsWith("//")) return null
    val uri = try { URI(target) } catch (_: Exception) { return null }
    if (uri.isAbsolute || uri.rawPath != "/auth/callback" || uri.rawFragment != null) return null
    var host: String? = null
    while (true) {
        val header = line()
        if (header.isEmpty()) break
        val colon = header.indexOf(':')
        if (colon <= 0) return null
        if (header.substring(0, colon).equals("Host", ignoreCase = true)) {
            if (host != null) return null
            host = header.substring(colon + 1).trim()
        }
    }
    if (host != "127.0.0.1:$port") return null
    val params = mutableMapOf<String, String>()
    for (part in uri.rawQuery.orEmpty().split('&')) {
        if ('=' !in part) return null
        val key = URLDecoder.decode(part.substringBefore('='), "UTF-8")
        val value = URLDecoder.decode(part.substringAfter('='), "UTF-8")
        if (params.put(key, value) != null) return null
    }
    if (params["state"] != state) return null
    val code = params["code"]
    val error = params["error"]
    if ((code.isNullOrBlank() && error.isNullOrBlank()) || (code != null && error != null)) return null
    return params
}

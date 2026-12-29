package com.pace.pace

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class SubscriptionCallbackTest {
    private fun withListener(
        timeoutMs: Long = 8_000,
        listener: ServerSocket = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1")),
        block: (ServerSocket, () -> Long) -> Unit
    ) {
        listener.use { server ->
            val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
            block(server) { TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime()) }
        }
    }

    private fun request(server: ServerSocket, target: String, host: String = "127.0.0.1:${server.localPort}"): String {
        return Socket("127.0.0.1", server.localPort).use { socket ->
            socket.soTimeout = 5_000
            socket.getOutputStream().write("GET $target HTTP/1.1\r\nHost: $host\r\n\r\n".toByteArray())
            socket.getInputStream().bufferedReader(Charsets.UTF_8).readText()
        }
    }

    @Test fun badRequestsDoNotConsumeTheAttempt() = withListener { server, remaining ->
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Map<String, String>> { awaitSubscriptionCallback(server, "fresh", remaining) }
            val good = "/auth/callback?state=fresh&code=synthetic"
            assertTrue(request(server, good, "127.0.0.1:1").startsWith("HTTP/1.1 400"))
            assertTrue(request(server, "/auth/callback?state=stale&code=synthetic").startsWith("HTTP/1.1 400"))
            assertTrue(request(server, "/auth/callback?state=fresh&state=fresh&code=synthetic").startsWith("HTTP/1.1 400"))
            assertTrue(request(server, "/auth/callback?state=fresh&code=one&code=two").startsWith("HTTP/1.1 400"))
            assertTrue(request(server, "/other?state=fresh&code=synthetic").startsWith("HTTP/1.1 400"))
            assertTrue(request(server, "/auth/callback?state=fresh&code=%ZZ").startsWith("HTTP/1.1 400"))
            val response = request(server, good)
            assertTrue(response.startsWith("HTTP/1.1 200"))
            assertTrue(response.contains("返回步调"))
            assertTrue(response.contains("Cache-Control: no-store"))
            assertFalse(response.contains("synthetic"))
            assertEquals("synthetic", result.get(1, TimeUnit.SECONDS)["code"])
        } finally {
            server.close()
            executor.shutdownNow()
        }
    }

    @Test fun idleConnectionDoesNotPreventLaterCallback() = withListener { server, remaining ->
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Map<String, String>> { awaitSubscriptionCallback(server, "fresh", remaining) }
            Socket("127.0.0.1", server.localPort).use { idle ->
                idle.soTimeout = 5_000
                assertTrue(idle.getInputStream().bufferedReader().readLine().startsWith("HTTP/1.1 400"))
            }
            assertTrue(request(server, "/auth/callback?state=fresh&code=synthetic").startsWith("HTTP/1.1 200"))
            assertEquals("synthetic", result.get(1, TimeUnit.SECONDS)["code"])
        } finally {
            server.close()
            executor.shutdownNow()
        }
    }

    @Test fun oauthErrorIsReturnedAfterStateValidation() = withListener { server, remaining ->
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Map<String, String>> { awaitSubscriptionCallback(server, "fresh", remaining) }
            assertTrue(request(server, "/auth/callback?state=stale&error=access_denied").startsWith("HTTP/1.1 400"))
            request(server, "/auth/callback?state=fresh&error=access_denied")
            assertEquals("access_denied", result.get(1, TimeUnit.SECONDS)["error"])
        } finally {
            server.close()
            executor.shutdownNow()
        }
    }

    @Test fun idleConnectionRespectsOverallTimeout() = withListener(250) { server, remaining ->
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Boolean> {
                try { awaitSubscriptionCallback(server, "fresh", remaining); false }
                catch (_: SocketTimeoutException) { true }
            }
            Socket("127.0.0.1", server.localPort).use { assertTrue(result.get(2, TimeUnit.SECONDS)) }
        } finally {
            server.close()
            executor.shutdownNow()
        }
    }

    @Test fun interruptedBrowserStillDeliversCallback() {
        // SO_LINGER(0) can discard the request bytes before accept/read.
        // Keep real loopback input. Fail only the reply, after validation.
        var attempted = false
        val listener = object : ServerSocket(0, 4, InetAddress.getByName("127.0.0.1")) {
            override fun accept(): Socket {
                val peer = object : Socket() {
                    override fun getOutputStream(): OutputStream = object : OutputStream() {
                        override fun write(value: Int) {
                            attempted = true
                            throw IOException("Browser stopped reading")
                        }
                    }
                }
                implAccept(peer)
                return peer
            }
        }
        withListener(listener = listener) { server, remaining ->
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<Map<String, String>> { awaitSubscriptionCallback(server, "fresh", remaining) }
                Socket("127.0.0.1", server.localPort).use { client ->
                    val request = "GET /auth/callback?state=fresh&code=synthetic HTTP/1.1\r\n" +
                        "Host: 127.0.0.1:${server.localPort}\r\n\r\n"
                    client.getOutputStream().write(request.toByteArray())
                    client.shutdownOutput()
                    assertEquals("synthetic", result.get(2, TimeUnit.SECONDS)["code"])
                    assertTrue("Reply failure was not exercised", attempted)
                }
            } finally {
                server.close()
                executor.shutdownNow()
            }
        }
    }

    @Test fun incompleteBrowserRequestDoesNotConsumeTheAttempt() = withListener { server, remaining ->
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Map<String, String>> { awaitSubscriptionCallback(server, "fresh", remaining) }
            Socket("127.0.0.1", server.localPort).use { client ->
                client.soTimeout = 5_000
                // A plausible request line and Host still need a complete header.
                val partial = "GET /auth/callback?state=fresh&code=partial HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:${server.localPort}\r\n"
                client.getOutputStream().write(partial.toByteArray())
                client.shutdownOutput()
                assertTrue(client.getInputStream().bufferedReader().readLine().startsWith("HTTP/1.1 400"))
            }
            assertTrue(request(server, "/auth/callback?state=fresh&code=retry").startsWith("HTTP/1.1 200"))
            assertEquals("retry", result.get(2, TimeUnit.SECONDS)["code"])
        } finally {
            server.close()
            executor.shutdownNow()
        }
    }
}

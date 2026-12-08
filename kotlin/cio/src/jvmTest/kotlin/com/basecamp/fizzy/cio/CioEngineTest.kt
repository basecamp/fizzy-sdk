package com.basecamp.fizzy.cio

import com.basecamp.fizzy.FizzyClient
import com.basecamp.fizzy.generated.boards
import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import java.net.InetAddress
import java.net.InetSocketAddress
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * fizzy-sdk-cio's whole job: a client built with no engine and no HttpClient
 * finds CIO and reaches the network, as it did when fizzy-sdk bundled CIO.
 */
class CioEngineTest {
    @Test
    fun aClientWithNoEngineGivenReachesTheNetworkThroughCio() = runBlocking {
        val server = HttpServer.create(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 0)
        val paths = mutableListOf<String>()
        server.createContext("/") { exchange ->
            paths += exchange.requestURI.path
            val body = "[]".toByteArray()
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val client = FizzyClient {
                accessToken("token")
                baseUrl = "http://127.0.0.1:${server.address.port}"
            }
            try {
                assertEquals(0, client.forAccount("12345").boards.list().size)
                assertEquals(listOf("/12345/boards.json"), paths)
            } finally {
                client.close()
            }
        } finally {
            server.stop(0)
        }
    }
}

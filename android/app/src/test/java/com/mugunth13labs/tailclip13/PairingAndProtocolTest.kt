package com.mugunth13labs.tailclip13

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingAndProtocolTest {

    private val validTokenUpper = "0123456789ABCDEF".repeat(4)
    private val validTokenLower = validTokenUpper.lowercase()

    @Test
    fun parsePairingUri_validFullUriWithEncodedName() {
        val uri = "tailclip13://pair?host=100.64.0.12&port=9914&token=$validTokenUpper&name=MacBook%20Pro%20M3"
        val result = TailClipConfig.parsePairingUri(uri)
        assertTrue(result.isSuccess)
        val payload = result.getOrThrow()
        assertEquals("100.64.0.12", payload.host)
        assertEquals(9914, payload.port)
        assertEquals(validTokenLower, payload.token)
        assertEquals("MacBook Pro M3", payload.macName)
    }

    @Test
    fun parsePairingUri_defaultsPortAndNameWhenOmitted() {
        val uri = "tailclip13://pair?host=macbook.tailnet.ts.net&token=$validTokenLower"
        val result = TailClipConfig.parsePairingUri(uri)
        assertTrue(result.isSuccess)
        val payload = result.getOrThrow()
        assertEquals("macbook.tailnet.ts.net", payload.host)
        assertEquals(9913, payload.port)
        assertEquals(validTokenLower, payload.token)
        assertEquals("macbook.tailnet.ts.net", payload.macName)
    }

    @Test
    fun parsePairingUri_decodesUtf8Name() {
        val encodedName = TailClipConfig.percentEncodeUtf8("Mugunth’s MacBook")
        val uri = "tailclip13://pair?host=100.100.100.100&port=9913&token=$validTokenLower&name=$encodedName"
        val payload = TailClipConfig.parsePairingUri(uri).getOrThrow()
        assertEquals("Mugunth’s MacBook", payload.macName)
    }

    @Test
    fun parsePairingUri_rejectsInvalidInputs() {
        val cases = listOf(
            "https://pair?host=100.64.0.1&token=$validTokenLower",
            "tailclip13://other?host=100.64.0.1&token=$validTokenLower",
            "tailclip13://pair?token=$validTokenLower",
            "tailclip13://pair?host=100.64.0.1&port=0&token=$validTokenLower",
            "tailclip13://pair?host=100.64.0.1&port=65536&token=$validTokenLower",
            "tailclip13://pair?host=100.64.0.1&port=abc&token=$validTokenLower",
            "tailclip13://pair?host=100.64.0.1&token=${validTokenLower.dropLast(1)}",
            "tailclip13://pair?host=100.64.0.1&token=${"z".repeat(64)}"
        )
        for (uri in cases) {
            assertTrue("Expected failure for $uri", TailClipConfig.parsePairingUri(uri).isFailure)
        }
    }

    @Test
    fun validateManualPairing_normalizesAndValidates() {
        val ok = TailClipConfig.validateManualPairing(
            host = " 100.64.1.2 ",
            portText = "",
            token = " $validTokenUpper ",
            macName = ""
        )
        assertTrue(ok.isSuccess)
        val payload = ok.getOrThrow()
        assertEquals("100.64.1.2", payload.host)
        assertEquals(9913, payload.port)
        assertEquals(validTokenLower, payload.token)
        assertEquals("100.64.1.2", payload.macName)

        val bad = TailClipConfig.validateManualPairing(
            host = "100.64.1.2",
            portText = "99999",
            token = validTokenLower,
            macName = "Mac"
        )
        assertTrue(bad.isFailure)
    }

    @Test
    fun headerPercentEncoding_escapesSpacesAndUtf8AndRoundTrips() {
        val original = "Pixel 9 Pro — résumé (1)\n.png"
        val encoded = SyncClient.encodeHeaderValue(original)
        assertFalse(encoded.contains(" "))
        assertFalse(encoded.contains("\n"))
        assertTrue(encoded.all { it.code in 0x20..0x7E })
        assertEquals(original, TailClipConfig.decodePercentUtf8(encoded))
    }

    @Test
    fun buildDeviceInfoJson_matchesProtocolSchema() {
        val raw = SyncClient.buildDeviceInfoJson(12345678900L)
        val json = JSONObject(raw)
        assertEquals("device_info", json.getString("type"))
        assertEquals(12345678900L, json.getLong("free_bytes"))
    }

    @Test
    fun buildTransferRejectedJson_matchesProtocolSchema() {
        val raw = SyncClient.buildTransferRejectedJson(
            id = "offer-123",
            reason = "insufficient_space",
            availableBytes = 1_000_000L,
            requiredBytes = 60_000_000L
        )
        val json = JSONObject(raw)
        assertEquals("transfer_rejected", json.getString("type"))
        assertEquals("offer-123", json.getString("id"))
        assertEquals("insufficient_space", json.getString("reason"))
        assertEquals(1_000_000L, json.getLong("available_bytes"))
        assertEquals(60_000_000L, json.getLong("required_bytes"))
    }

    @Test
    fun parseServerMessage_parsesTextImageAndFile() {
        val textMsg = SyncClient.parseServerMessage(
            """{"type":"text","text":"hello from mac","sha256":"${"a".repeat(64)}"}"""
        )
        assertTrue(textMsg is ServerMessage.Text)
        assertEquals("hello from mac", (textMsg as ServerMessage.Text).text)
        assertEquals("a".repeat(64), textMsg.sha256)

        val imageMsg = SyncClient.parseServerMessage(
            """{"type":"image","id":"uuid-1","filename":"screenshot.png","mime":"image/png","size":412800}"""
        )
        assertTrue(imageMsg is ServerMessage.Offer)
        imageMsg as ServerMessage.Offer
        assertEquals(OfferKind.IMAGE, imageMsg.kind)
        assertEquals("uuid-1", imageMsg.id)
        assertEquals("screenshot.png", imageMsg.filename)
        assertEquals("image/png", imageMsg.mime)
        assertEquals(412800L, imageMsg.size)

        val fileMsg = SyncClient.parseServerMessage(
            """{"type":"file","id":"uuid-2","filename":"report.pdf","mime":"application/pdf","size":5242880}"""
        )
        assertTrue(fileMsg is ServerMessage.Offer)
        fileMsg as ServerMessage.Offer
        assertEquals(OfferKind.FILE, fileMsg.kind)
        assertEquals("uuid-2", fileMsg.id)
        assertEquals("report.pdf", fileMsg.filename)
        assertEquals("application/pdf", fileMsg.mime)
        assertEquals(5242880L, fileMsg.size)

        assertNull(SyncClient.parseServerMessage("""{"type":"unknown"}"""))
        assertNull(SyncClient.parseServerMessage("not-json"))
    }

    @Test
    fun storagePreflightAnd507ErrorParsing() {
        val headroom = 52_428_800L
        assertFalse(SyncClient.hasSufficientStorage(headroom + 99L, 100L))
        assertTrue(SyncClient.hasSufficientStorage(headroom + 100L, 100L))
        assertFalse(SyncClient.hasSufficientStorage(1_000_000L, Long.MAX_VALUE))

        val err = SyncClient.parseInsufficientSpaceError(
            """{"error":"insufficient_space","available_bytes":1000000,"required_bytes":60000000}"""
        )
        assertNotNull(err)
        assertEquals("insufficient_space", err!!.error)
        assertEquals(1_000_000L, err.availableBytes)
        assertEquals(60_000_000L, err.requiredBytes)
    }

    @Test
    fun urlBuildersAndFilenameSanitizer() {
        assertEquals("ws://100.64.0.1:9913/ws", SyncClient.buildWsUrl("100.64.0.1", 9913))
        assertEquals("http://mac.tail.ts.net:9913", SyncClient.buildHttpBaseUrl("mac.tail.ts.net", 9913))
        assertEquals("ws://[::1]:9913/ws", SyncClient.buildWsUrl("::1", 9913))

        assertEquals("a_b_c.txt", MediaSaver.sanitizeFilename("a/b\\c.txt", "fallback.bin"))
        assertEquals("fallback.bin", MediaSaver.sanitizeFilename("..", "fallback.bin"))
        assertEquals("fallback.bin", MediaSaver.sanitizeFilename("   ", "fallback.bin"))
    }

    @Test
    fun configSnapshot_onboardingCompletedDefaultsFalseAndPreservesPairing() {
        val defaultSnapshot = ConfigSnapshot()
        assertFalse(defaultSnapshot.onboardingCompleted)
        assertFalse(defaultSnapshot.isPaired)

        val pairedSnapshot = ConfigSnapshot(
            host = "100.64.0.12",
            port = 9913,
            token = validTokenLower,
            macName = "MacBook"
        )
        assertFalse(pairedSnapshot.onboardingCompleted)
        assertTrue(pairedSnapshot.isPaired)

        val completed = pairedSnapshot.copy(onboardingCompleted = true)
        assertTrue(completed.onboardingCompleted)
        assertTrue(completed.isPaired)
    }

    @Test
    fun onboardingStepHelpers_clampAndComputeProgress() {
        assertEquals(1, OnboardingActivity.clampStep(0))
        assertEquals(1, OnboardingActivity.clampStep(1))
        assertEquals(2, OnboardingActivity.clampStep(2))
        assertEquals(3, OnboardingActivity.clampStep(3))
        assertEquals(3, OnboardingActivity.clampStep(99))

        assertEquals(33, OnboardingActivity.progressPercentForStep(1))
        assertEquals(66, OnboardingActivity.progressPercentForStep(2))
        assertEquals(100, OnboardingActivity.progressPercentForStep(3))
    }
}

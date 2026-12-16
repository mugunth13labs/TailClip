package com.mugunth13labs.tailclip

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
        val uri = "tailclip://pair?host=100.64.0.12&port=9914&token=$validTokenUpper&name=MacBook%20Pro%20M3"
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
        val uri = "tailclip://pair?host=macbook.tailnet.ts.net&token=$validTokenLower"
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
        val uri = "tailclip://pair?host=100.100.100.100&port=9913&token=$validTokenLower&name=$encodedName"
        val payload = TailClipConfig.parsePairingUri(uri).getOrThrow()
        assertEquals("Mugunth’s MacBook", payload.macName)
    }

    @Test
    fun parsePairingUri_rejectsInvalidInputs() {
        val cases = listOf(
            "https://pair?host=100.64.0.1&token=$validTokenLower",
            "tailclip" + "13://pair?host=100.64.0.1&token=$validTokenLower",
            "tailclip://other?host=100.64.0.1&token=$validTokenLower",
            "tailclip://pair?token=$validTokenLower",
            "tailclip://pair?host=100.64.0.1&port=0&token=$validTokenLower",
            "tailclip://pair?host=100.64.0.1&port=65536&token=$validTokenLower",
            "tailclip://pair?host=100.64.0.1&port=abc&token=$validTokenLower",
            "tailclip://pair?host=100.64.0.1&token=${validTokenLower.dropLast(1)}",
            "tailclip://pair?host=100.64.0.1&token=${"z".repeat(64)}"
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
    fun maskToken_formatsTokensSafely() {
        assertEquals("", TailClipConfig.maskToken(""))
        assertEquals("", TailClipConfig.maskToken("   "))
        assertEquals("••••••", TailClipConfig.maskToken("short123"))
        assertEquals("012345••••••bcdef", TailClipConfig.maskToken(validTokenLower))
        assertEquals("012345••••••bcdef", TailClipConfig.maskToken("  $validTokenLower  "))
    }

    @Test
    fun transferTracker_multiFileDownloadBatchAggregation() {
        TransferTracker.clearTransferBatch()
        assertNull(TransferTracker.state.value.transferBatch)

        TransferTracker.startTransfer("f1", TransferDirection.DOWNLOAD, "image1.png", 100L, "image/png", trackInBatch = true)
        assertNotNull(TransferTracker.state.value.transferBatch)
        assertEquals(1, TransferTracker.state.value.transferBatch?.totalCount)
        assertEquals(SavedFolderTarget.PICTURES, TransferTracker.state.value.transferBatch?.folderTarget)

        TransferTracker.updateProgress("f1", 50L, 100L)
        assertEquals(50, TransferTracker.state.value.transferBatch?.percent)

        TransferTracker.finishTransfer("f1", TransferDirection.DOWNLOAD, "image1.png", true, "Saved")
        assertEquals(1, TransferTracker.state.value.transferBatch?.completedCount)
        assertTrue(TransferTracker.state.value.transferBatch?.isActive == false)

        TransferTracker.clearTransferBatch()
        assertNull(TransferTracker.state.value.transferBatch)
    }

    @Test
    fun transferTracker_folderTargetLogic() {
        TransferTracker.clearTransferBatch()
        // All images -> PICTURES
        TransferTracker.startTransfer("img1", TransferDirection.DOWNLOAD, "a.jpg", 100L, "image/jpeg", trackInBatch = true)
        TransferTracker.startTransfer("img2", TransferDirection.DOWNLOAD, "b.png", 100L, "image/png", trackInBatch = true)
        assertEquals(SavedFolderTarget.PICTURES, TransferTracker.state.value.transferBatch?.folderTarget)
        TransferTracker.finishTransfer("img1", TransferDirection.DOWNLOAD, "a.jpg", true, "Saved")
        TransferTracker.finishTransfer("img2", TransferDirection.DOWNLOAD, "b.png", true, "Saved")
        TransferTracker.clearTransferBatch()

        // Mixed (image + file) -> DOWNLOADS
        TransferTracker.startTransfer("img1", TransferDirection.DOWNLOAD, "a.jpg", 100L, "image/jpeg", trackInBatch = true)
        TransferTracker.startTransfer("file1", TransferDirection.DOWNLOAD, "doc.pdf", 100L, "application/pdf", trackInBatch = true)
        assertEquals(SavedFolderTarget.DOWNLOADS, TransferTracker.state.value.transferBatch?.folderTarget)
        TransferTracker.clearTransferBatch()
    }

    @Test
    fun transferTracker_trackInBatchFalseDoesNotCreateOrOverwriteBatch() {
        TransferTracker.clearTransferBatch()
        assertNull(TransferTracker.state.value.transferBatch)

        // text upload with trackInBatch = false
        TransferTracker.startTransfer("txt1", TransferDirection.UPLOAD, "Clipboard text", 10L, "text/plain", trackInBatch = false)
        assertNull(TransferTracker.state.value.transferBatch)
        assertNotNull(TransferTracker.state.value.activeTransfer)

        TransferTracker.finishTransfer("txt1", TransferDirection.UPLOAD, "Clipboard text", true, "Sent")
        assertNull(TransferTracker.state.value.transferBatch)
    }

    @Test
    fun transferTracker_clearTransferBatchClearsBatch() {
        TransferTracker.clearTransferBatch()
        TransferTracker.startTransfer("f1", TransferDirection.DOWNLOAD, "file.zip", 1000L, "application/zip", trackInBatch = true)
        assertNotNull(TransferTracker.state.value.transferBatch)

        TransferTracker.clearTransferBatch()
        assertNull(TransferTracker.state.value.transferBatch)
    }

    @Test
    fun transferTracker_subsequentTransferStartsFreshBatch() {
        TransferTracker.clearTransferBatch()

        TransferTracker.startTransfer("f1", TransferDirection.DOWNLOAD, "first.pdf", 100L, "application/pdf", trackInBatch = true)
        val firstBatchId = TransferTracker.state.value.transferBatch!!.batchId
        assertTrue(TransferTracker.state.value.transferBatch!!.isActive)

        TransferTracker.finishTransfer("f1", TransferDirection.DOWNLOAD, "first.pdf", true, "Saved")
        assertFalse(TransferTracker.state.value.transferBatch!!.isActive)
        assertEquals(1, TransferTracker.state.value.transferBatch!!.completedCount)

        // Next file arrives without clearing the completed batch: must start a fresh active batch
        TransferTracker.startTransfer("f2", TransferDirection.DOWNLOAD, "second.pdf", 200L, "application/pdf", trackInBatch = true)
        val secondBatch = TransferTracker.state.value.transferBatch!!
        assertTrue(secondBatch.batchId > firstBatchId)
        assertTrue(secondBatch.isActive)
        assertEquals(1, secondBatch.totalCount)
        assertEquals(0, secondBatch.completedCount)
        assertEquals("second.pdf", secondBatch.currentFilename)

        TransferTracker.finishTransfer("f2", TransferDirection.DOWNLOAD, "second.pdf", true, "Saved")
        val finishedSecond = TransferTracker.state.value.transferBatch!!
        assertFalse(finishedSecond.isActive)
        assertEquals(1, finishedSecond.completedCount)
        assertEquals(1, finishedSecond.totalCount)

        TransferTracker.clearTransferBatch()
    }

    @Test
    fun transferTracker_concurrentMultiFileDownloadGrowsTotalCount() {
        TransferTracker.clearTransferBatch()

        TransferTracker.startTransfer("d1", TransferDirection.DOWNLOAD, "a.pdf", 100L, "application/pdf", trackInBatch = true)
        TransferTracker.startTransfer("d2", TransferDirection.DOWNLOAD, "b.pdf", 200L, "application/pdf", trackInBatch = true)
        TransferTracker.startTransfer("d3", TransferDirection.DOWNLOAD, "c.pdf", 300L, "application/pdf", trackInBatch = true)

        val midBatch = TransferTracker.state.value.transferBatch!!
        assertEquals(3, midBatch.totalCount)
        assertTrue(midBatch.isActive)

        TransferTracker.finishTransfer("d1", TransferDirection.DOWNLOAD, "a.pdf", true, "Saved")
        assertTrue(TransferTracker.state.value.transferBatch!!.isActive)
        assertEquals(1, TransferTracker.state.value.transferBatch!!.completedCount)

        TransferTracker.finishTransfer("d2", TransferDirection.DOWNLOAD, "b.pdf", true, "Saved")
        assertTrue(TransferTracker.state.value.transferBatch!!.isActive)
        assertEquals(2, TransferTracker.state.value.transferBatch!!.completedCount)

        TransferTracker.finishTransfer("d3", TransferDirection.DOWNLOAD, "c.pdf", true, "Saved")
        val doneBatch = TransferTracker.state.value.transferBatch!!
        assertFalse(doneBatch.isActive)
        assertEquals(3, doneBatch.completedCount)
        assertEquals(3, doneBatch.totalCount)

        TransferTracker.clearTransferBatch()
    }

    @Test
    fun transferTracker_cancelledTransferCountedAsCancelledNotFailed() {
        TransferTracker.clearTransferBatch()

        TransferTracker.startTransfer("c1", TransferDirection.DOWNLOAD, "big.zip", 1000L, "application/zip", trackInBatch = true)
        TransferTracker.cancelTransfer("c1")
        TransferTracker.finishTransfer("c1", TransferDirection.DOWNLOAD, "big.zip", false, "Cancelled")

        val batch = TransferTracker.state.value.transferBatch!!
        assertFalse(batch.isActive)
        assertEquals(1, batch.cancelledCount)
        assertEquals(0, batch.failedCount)
        assertEquals(0, batch.completedCount)

        TransferTracker.clearTransferBatch()
    }

    @Test
    fun transferTracker_explicitFolderTargetOverridesMimeHeuristic() {
        TransferTracker.clearTransferBatch()

        // Image file delivered as OfferKind.FILE is saved in Downloads/TailClip
        TransferTracker.startTransfer(
            id = "f1",
            direction = TransferDirection.DOWNLOAD,
            filename = "photo.png",
            totalBytes = 500L,
            mime = "image/png",
            trackInBatch = true,
            folderTarget = SavedFolderTarget.DOWNLOADS
        )
        assertEquals(SavedFolderTarget.DOWNLOADS, TransferTracker.state.value.transferBatch!!.folderTarget)

        TransferTracker.clearTransferBatch()
    }
}

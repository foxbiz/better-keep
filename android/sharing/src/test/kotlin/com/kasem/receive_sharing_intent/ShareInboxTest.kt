package com.kasem.receive_sharing_intent

import android.content.*
import android.database.MatrixCursor
import android.net.Uri
import android.os.Looper
import android.os.SystemClock
import android.provider.OpenableColumns
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowContentResolver
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class ShareInboxTest {
    private val context = RuntimeEnvironment.getApplication()
    private val resolver = shadowOf(context.contentResolver)
    private val inbox = ShareInbox(context).also { it.setOwner(ShareOwner("one", "a")) }
    private val uri = Uri.parse("content://test/1")
    private val launch = Intent(Intent.ACTION_VIEW).setDataAndType(uri, "image/png")
    private val replies = Replies()
    private val events = Replies()

    // Reader limits are process-wide, so no test may leave a reader behind.
    private val stagingBudget = ShareStore.maxBytes
    private val gates = mutableListOf<CountDownLatch>()
    private fun gate() = CountDownLatch(1).also(gates::add)

    @After fun close() {
        inbox.close()
        gates.forEach(CountDownLatch::countDown)
        awaitTrue { liveReaders() == 0 && threads("share-cleanup") == 0 }
        ShareStore.maxBytes = stagingBudget
    }

    @Test fun slowLaunchWithDeniedMetadataDoesNotBlockOrDuplicateStream() {
        val entered = CountDownLatch(1)
        val release = gate()
        var mainThread = false
        registerProvider {
            mainThread = Looper.myLooper() == Looper.getMainLooper()
            entered.countDown()
            check(release.await(5, TimeUnit.SECONDS))
            throw SecurityException("metadata denied")
        }
        resolver.registerInputStreamSupplier(uri) {
            mainThread = mainThread || Looper.myLooper() == Looper.getMainLooper()
            "image".byteInputStream()
        }
        inbox.receive(Arrival(launch, true))
        inbox.readInitial(replies)
        assertTrue(entered.await(5, TimeUnit.SECONDS))
        assertTrue(replies.values.isEmpty())
        inbox.receive(Arrival(text("next"), false))
        release.countDown()
        replies.awaitCount(1)
        assertFalse(mainThread)
        val image = JSONArray(replies.values.single()).getJSONObject(0)
        assertEquals("image", image.getString("type"))
        assertEquals("image", File(image.getString("path")).readText())
        inbox.listen(events)
        assertTrue(events.values.isEmpty())
        inbox.reset()
        events.awaitCount(1)
        assertEquals("next", JSONArray(events.values.single()).getJSONObject(0).getString("path"))
        inbox.readInitial(replies)
        assertNull(replies.values.last())
    }

    @Test fun deniedStreamRejectsWholeBatchAndNextDeliveryStillWorks() {
        registerProvider { "same.png" }
        val other = Uri.parse("content://test/2")
        resolver.registerInputStream(uri, "first".byteInputStream())
        resolver.registerInputStreamSupplier(other) { throw SecurityException("private URI") }
        val batch = Intent(Intent.ACTION_SEND_MULTIPLE).setType("image/*")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(uri, other))
        inbox.receive(Arrival(batch, true))
        inbox.readInitial(replies)
        replies.awaitCount(1)
        assertEquals("share_unavailable", replies.values.single())
        assertTrue(stagedBatches().isEmpty())

        inbox.receive(Arrival(batch, false))
        inbox.listen(events)
        events.awaitCount(1)
        assertEquals("share_unavailable", events.values.single())
        resolver.registerInputStream(uri, "one".byteInputStream())
        resolver.registerInputStream(other, "two".byteInputStream())
        inbox.receive(Arrival(batch, false))
        events.awaitCount(2)
        val files = JSONArray(events.values.last())
        assertEquals(listOf("one", "two"), (0..1).map {
            File(files.getJSONObject(it).getString("path")).readText()
        })
    }

    @Test fun unresponsiveProviderFailsAndLaterSharesStillWork() {
        val entered = CountDownLatch(1)
        val release = gate()
        registerProvider {
            entered.countDown()
            release.awaitUninterruptibly()
            "late.png"
        }
        resolver.registerInputStream(uri, "late".byteInputStream())
        inbox.listen(events)
        inbox.receive(Arrival(launch, true))
        inbox.readInitial(replies)
        assertTrue(entered.await(5, TimeUnit.SECONDS))
        inbox.receive(Arrival(text("first"), false))
        inbox.receive(Arrival(text("second"), false))

        stall()
        replies.awaitCount(1)
        assertEquals("share_unavailable", replies.values.single())
        events.awaitCount(2)
        assertEquals(listOf("first", "second"), events.values.map {
            JSONArray(it).getJSONObject(0).getString("path")
        })

        release.countDown()
        awaitTrue { partialCopies().isEmpty() }
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, replies.values.size)
        assertEquals(2, events.values.size)
        inbox.receive(Arrival(text("third"), false))
        events.awaitCount(3)
    }

    @Test fun stalledStreamIsAbandonedAndItsLateBytesAreDiscarded() {
        registerProvider { "stalled.png" }
        val reading = CountDownLatch(1)
        val release = gate()
        val closed = CountDownLatch(1)
        resolver.registerInputStreamSupplier(uri) {
            object : ByteArrayInputStream("late".toByteArray()) {
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    reading.countDown()
                    release.awaitUninterruptibly()
                    return super.read(b, off, len)
                }
                override fun close() = closed.countDown()
            }
        }
        inbox.listen(events)
        inbox.receive(Arrival(launch, false))
        assertTrue(reading.await(5, TimeUnit.SECONDS))
        assertEquals(1, stagedBatches().size)
        stall()
        events.awaitCount(1)
        assertEquals("share_unavailable", events.values.single())

        release.countDown()
        assertTrue(closed.await(5, TimeUnit.SECONDS))
        awaitTrue { stagedBatches().isEmpty() }
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, events.values.size)
    }

    @Test fun slowProviderThatKeepsSendingDataIsNotAbandoned() {
        registerProvider { "slow.png" }
        val requested = Semaphore(0)
        val available = Semaphore(0)
        resolver.registerInputStreamSupplier(uri) {
            object : InputStream() {
                private var sent = 0
                override fun read() = throw UnsupportedOperationException()
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    requested.release()
                    available.acquire()
                    if (sent == 4) return -1
                    b[off] = "slow"[sent++].code.toByte()
                    return 1
                }
            }
        }
        inbox.listen(events)
        inbox.receive(Arrival(launch, false))
        repeat(5) {
            assertTrue(requested.tryAcquire(5, TimeUnit.SECONDS))
            shadowOf(Looper.getMainLooper()).idleFor(40, TimeUnit.SECONDS)
            assertTrue(events.values.isEmpty())
            available.release()
        }
        events.awaitCount(1)
        val image = JSONArray(events.values.single()).getJSONObject(0)
        assertEquals("slow", File(image.getString("path")).readText())
    }

    @Test fun providerThatOnlyTricklesDataIsAbandonedAtTheDeadline() {
        registerProvider { "trickle.png" }
        val available = Semaphore(0)
        resolver.registerInputStreamSupplier(uri) {
            object : InputStream() {
                override fun read() = throw UnsupportedOperationException()
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    available.acquireUninterruptibly()
                    b[off] = 1
                    return 1
                }
            }
        }
        inbox.listen(events)
        inbox.receive(Arrival(launch, false))
        inbox.receive(Arrival(text("after"), false))
        repeat(29) {
            available.release()
            settle()
            shadowOf(Looper.getMainLooper()).idleFor(10, TimeUnit.SECONDS)
        }
        assertTrue(events.values.isEmpty())
        available.release()
        settle()
        shadowOf(Looper.getMainLooper()).idleFor(10, TimeUnit.SECONDS)
        events.awaitCount(2)
        assertEquals(listOf("timeout"), events.reasons)
        assertEquals("after", pathOf(events.values.last()))
        available.release()
        awaitTrue { liveReaders() == 0 && partialCopies().isEmpty() }
    }

    @Test fun batchWithTooManyFilesIsRejectedBeforeReading() {
        registerProvider { "many.png" }
        resolver.registerInputStreamSupplier(uri) { "x".byteInputStream() }
        fun batch(count: Int) = Intent(Intent.ACTION_SEND_MULTIPLE).setType("image/*")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(List(count) { uri }))
        inbox.listen(events)
        inbox.receive(Arrival(batch(101), false))
        events.awaitCount(1)
        assertEquals(listOf("too_large"), events.reasons)
        assertTrue(stagedBatches().isEmpty())
        inbox.receive(Arrival(batch(100), false))
        events.awaitCount(2)
        assertEquals(100, JSONArray(events.values.last()).length())
    }

    @Test fun stagedBytesAreBoundedUntilDartReleasesThem() {
        ShareStore.maxBytes = 5
        val healthy = registerHealthy("healthy")
        inbox.listen(events)
        repeat(3) { inbox.receive(Arrival(share(healthy), false)) }
        events.awaitCount(3)
        assertEquals(listOf("queue_full"), events.reasons)
        assertEquals("share_unavailable", events.values.last())
        assertEquals(2, stagedBatches().size)

        complete(events.values.first())
        inbox.receive(Arrival(share(healthy), false))
        events.awaitCount(4)
        assertEquals("ok", File(pathOf(events.values.last())).readText())

        val batch = Intent(Intent.ACTION_SEND_MULTIPLE).setType("image/*")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(healthy, healthy, healthy))
        listOf(1, 3).forEach { complete(events.values[it]) }
        inbox.receive(Arrival(batch, false))
        events.awaitCount(5)
        assertEquals(listOf("queue_full", "too_large"), events.reasons)
        assertTrue(stagedBatches().isEmpty())
    }

    @Test fun closingKeepsUnfinishedSharesForTheNextInboxOnly() {
        val healthy = registerHealthy("healthy")
        val closing = ShareInbox(context)
        val lost = Replies()
        closing.listen(lost)
        closing.receive(Arrival(share(healthy), false))
        lost.awaitCount(1)
        inbox.listen(events)
        assertTrue("still handled by the other inbox", events.values.isEmpty())

        closing.close()
        assertNull(inbox.run { readInitial(replies); replies.values.single() })
        events.awaitCount(1)
        assertEquals(idOf(lost.values.single()), idOf(events.values.single()))
        assertEquals("ok", File(pathOf(events.values.single())).readText())
        complete(events.values.single())
        assertNull(inbox.begin(idOf(events.values.single())))
    }

    @Test fun damagedShareIsReportedOnceAndRemoved() {
        val id = idOf(receivedText("damaged"))
        File(context.noBackupFilesDir, "shares/$id/share.json").writeText("{")
        inbox.retry(id)
        inbox.readInitial(replies)
        assertEquals("share_unavailable", events.values.last())
        awaitTrue { stagedBatches().isEmpty() }
        val count = events.values.size
        inbox.readInitial(replies)
        assertEquals(count, events.values.size)
    }

    @Test fun onlyFinishedSharesMakeRoomForNewOnes() {
        inbox.listen(events)
        repeat(17) { inbox.receive(Arrival(text("$it"), false)) }
        assertEquals(listOf("queue_full"), events.reasons)
        inbox.retry(idOf(events.values.first()))
        inbox.receive(Arrival(text("full"), false))
        assertEquals(2, events.reasons.size)
        complete(events.values.first())
        inbox.receive(Arrival(text("room"), false))
        assertEquals("room", pathOf(events.values.last()))
    }

    private fun receivedText(value: String): String? {
        inbox.listen(events)
        inbox.receive(Arrival(text(value), false))
        return events.values.last()
    }

    private fun received(intent: Intent): JSONObject {
        val count = events.values.size
        inbox.listen(events)
        inbox.receive(Arrival(intent, false))
        events.awaitCount(count + 1)
        return JSONArray(events.values.last()).getJSONObject(0)
    }

    private fun registerTyped(type: String?, name: String? = "photo") {
        registerProvider("test", { type }) { name }
        resolver.registerInputStreamSupplier(uri) { "data".byteInputStream() }
    }

    @Test fun genericProviderTypeDoesNotHideTheSendersType() {
        for (generic in listOf("application/octet-stream", "*/*", null)) {
            registerTyped(generic)
            val image = received(share(uri).setType("image/jpeg"))
            assertEquals("image", image.getString("type"))
            assertEquals("image/jpeg", image.getString("mimeType"))
            assertEquals("image", received(share(uri).setType("image/*")).getString("type"))
        }
        registerTyped("application/octet-stream")
        val unknown = received(share(uri).setType("*/*"))
        assertEquals("application/octet-stream", unknown.getString("mimeType"))
    }

    @Test fun specificProviderTypeWinsAndIsNormalized() {
        registerTyped("Image/PNG; charset=binary")
        val image = received(share(uri).setType("image/jpeg"))
        assertEquals("image", image.getString("type"))
        assertEquals("image/png", image.getString("mimeType"))
        registerTyped("text/markdown; charset=utf-8", null)
        val markdown = received(share(uri).setType("text/plain"))
        assertEquals("file", markdown.getString("type"))
        assertEquals("shared.md", File(markdown.getString("path")).name)
    }

    @Test fun textWithAnEmptyStreamIsStillText() {
        val empty = text("words").putExtra(Intent.EXTRA_STREAM, null as Uri?)
        val shared = received(empty)
        assertEquals("text", shared.getString("type"))
        assertEquals("words", shared.getString("path"))
        inbox.receive(Arrival(Intent(Intent.ACTION_SEND).setType("image/png")
            .putExtra(Intent.EXTRA_STREAM, null as Uri?), false))
        events.awaitCount(2)
        assertEquals("share_unavailable", events.values.last())
    }

    @Test fun longNamesKeepTheirExtensionWithinTheFileSystemLimit() {
        for (stem in listOf("\u6587".repeat(120), "\uD83D\uDCC4".repeat(90), "a".repeat(5_000))) {
            registerTyped("application/octet-stream", "$stem.md")
            val name = File(received(share(uri).setType("*/*")).getString("path")).name
            assertTrue(name, name.endsWith(".md") && name.length > 20)
            assertTrue(name.toByteArray().size <= 200)
            assertFalse(name.contains('?'))
            assertTrue(stem.startsWith(name.removeSuffix(".md")))
        }
        registerTyped("image/png", "../../escape.png")
        assertEquals("shared", File(received(share(uri)).getString("path")).name)
    }

    @Test fun oneStuckProviderIsLimitedReportedAndRecovers() {
        val release = gate()
        registerStuck("test", release)
        val healthy = registerHealthy("healthy")
        inbox.listen(events)
        repeat(10) { inbox.receive(Arrival(launch, false)) }
        inbox.receive(Arrival(share(healthy), false))
        inbox.receive(Arrival(text("after"), false))
        repeat(5) { stall() }
        events.awaitCount(12)
        assertTrue("live readers: ${liveReaders()}", liveReaders() <= 2)
        assertEquals(List(10) { "share_unavailable" }, events.values.take(10))
        assertEquals(List(2) { "timeout" } + List(8) { "providers_stalled" }, events.reasons)
        assertEquals("ok", File(pathOf(events.values[10])).readText())
        assertEquals("after", pathOf(events.values[11]))

        release.countDown()
        awaitTrue { liveReaders() == 0 && partialCopies().isEmpty() }
        inbox.receive(Arrival(launch, false))
        events.awaitCount(13)
        assertEquals("late", File(pathOf(events.values[12])).readText())
    }

    @Test fun manyStuckProvidersShareOneLimitAndTextStillWorks() {
        val release = gate()
        inbox.listen(events)
        repeat(10) {
            registerStuck("stuck$it", release)
            inbox.receive(Arrival(share(Uri.parse("content://stuck$it/1")), false))
        }
        inbox.receive(Arrival(text("after"), false))
        repeat(5) { stall() }
        events.awaitCount(11)
        assertTrue("live readers: ${liveReaders()}", liveReaders() <= 4)
        assertEquals(List(10) { "share_unavailable" }, events.values.take(10))
        assertEquals(List(4) { "timeout" } + List(6) { "providers_stalled" }, events.reasons)
        assertEquals("after", pathOf(events.values[10]))
        release.countDown()
        awaitTrue { liveReaders() == 0 }
    }

    @Test fun limitSurvivesRecreatingTheInbox() {
        val release = gate()
        registerStuck("test", release)
        repeat(10) {
            val closing = ShareInbox(context)
            closing.receive(Arrival(launch, true))
            closing.close()
        }
        assertTrue("live readers: ${liveReaders()}", liveReaders() <= 2)
        inbox.receive(Arrival(launch, true))
        inbox.readInitial(replies)
        stall()
        replies.awaitCount(1)
        assertEquals("share_unavailable", replies.values.single())
        release.countDown()
        awaitTrue { liveReaders() == 0 && stagedBatches().isEmpty() }
    }

    @Test fun fullQueueReportsEveryShareItCannotHold() {
        val release = gate()
        registerStuck("test", release)
        inbox.receive(Arrival(launch, false))
        repeat(40) { inbox.receive(Arrival(text("$it"), false)) }
        inbox.listen(events)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("queue_full"), events.reasons)
        assertEquals(24, events.details.single())
        inbox.receive(Arrival(text("rejected"), false))
        assertEquals(listOf("queue_full", "queue_full"), events.reasons)
        assertEquals(1, events.details.last())
        stall()
        events.awaitCount(19)
        assertEquals("timeout", events.reasons.last())
        assertEquals((0..15).map { "$it" }, events.values.drop(3).map(::pathOf))
        release.countDown()
        awaitTrue { liveReaders() == 0 }
    }

    @Test fun overflowErrorsStayBoundedWithoutAListener() {
        repeat(1_000) { inbox.receive(Arrival(text("$it"), false)) }
        assertTrue("held: ${held()}", held() <= 16)
        inbox.listen(events)
        assertEquals((0..15).map { "$it" }, events.values.take(16).map(::pathOf))
        assertEquals(listOf("queue_full"), events.reasons)
        assertEquals(17, events.values.size)
        assertEquals(984, events.details.single())
        complete(events.values.first())
        inbox.receive(Arrival(text("later"), false))
        assertEquals("later", pathOf(events.values.last()))
        assertEquals(1, events.reasons.size)
    }

    @Test fun overflowErrorsStayBoundedWhileInitialMediaIsUnresolved() {
        registerStuck("test", gate())
        inbox.listen(events)
        inbox.receive(Arrival(launch, true))
        inbox.readInitial(replies)
        repeat(1_000) { inbox.receive(Arrival(text("$it"), false)) }
        assertTrue("held: ${held()}", held() <= 16)
        assertTrue(events.values.isEmpty())
        stall()
        assertEquals(listOf("timeout"), replies.reasons)
        assertEquals(listOf("queue_full"), events.reasons)
        assertEquals(984, events.details.single())
        // The rejection is not held back behind shares that are still waiting.
        assertEquals("share_unavailable", events.values.first())
        assertEquals((0..15).map { "$it" }, events.values.drop(1).map(::pathOf))
    }

    private fun held() = stagedBatches().size - partialCopies().size

    @Test fun resumingAfterAFreezeDoesNotTimeOutAHealthyProvider() {
        val entered = CountDownLatch(1)
        val release = gate()
        registerProvider {
            entered.countDown()
            release.awaitUninterruptibly()
            "frozen.png"
        }
        resolver.registerInputStream(uri, "healthy".byteInputStream())
        inbox.listen(events)
        inbox.receive(Arrival(launch, false))
        assertTrue(entered.await(5, TimeUnit.SECONDS))
        SystemClock.setCurrentTimeMillis(SystemClock.uptimeMillis() + 600_000)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(events.values.isEmpty())
        release.countDown()
        events.awaitCount(1)
        assertEquals("healthy", File(pathOf(events.values.single())).readText())
    }

    // Reader threads run in real time while the looper clock is simulated. Let them
    // reach the provider before advancing, and deliver their results afterwards.
    private fun stall() {
        settle()
        shadowOf(Looper.getMainLooper()).idleFor(71, TimeUnit.SECONDS)
        settle()
    }

    private fun settle() = repeat(20) {
        Thread.sleep(5)
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun liveReaders() = threads("share-reader")

    private fun threads(name: String) =
        Thread.getAllStackTraces().keys.count { it.name == name }

    private fun pathOf(json: String?) = JSONArray(json).getJSONObject(0).getString("path")

    private fun share(uri: Uri) = Intent(Intent.ACTION_SEND).setType("image/png")
        .putExtra(Intent.EXTRA_STREAM, uri)

    private fun registerHealthy(authority: String): Uri {
        val uri = Uri.parse("content://$authority/1")
        registerProvider(authority) { "ok.png" }
        resolver.registerInputStreamSupplier(uri) { "ok".byteInputStream() }
        return uri
    }

    private fun registerStuck(authority: String, release: CountDownLatch) {
        registerProvider(authority) {
            release.awaitUninterruptibly()
            "stuck.png"
        }
        resolver.registerInputStreamSupplier(Uri.parse("content://$authority/1")) {
            "late".byteInputStream()
        }
    }

    private fun text(value: String) = Intent(Intent.ACTION_SEND).setType("text/plain")
        .putExtra(Intent.EXTRA_TEXT, value)

    private fun stagedBatches() = File(context.noBackupFilesDir, "shares")
        .listFiles().orEmpty().filterNot { it.name.endsWith(".done") }

    private fun partialCopies() = stagedBatches().filter { it.name.endsWith(".part") }

    private fun idOf(json: String?) = JSONArray(json).getJSONObject(0).getString("message")

    private fun complete(json: String?) {
        inbox.complete(idOf(json))
        awaitTrue { stagedBatches().none { it.name == idOf(json) } }
    }

    private fun awaitTrue(condition: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!condition() && System.nanoTime() < deadline) Thread.sleep(5)
        assertTrue(condition())
    }

    // A binder call into another process does not react to Thread.interrupt().
    private fun CountDownLatch.awaitUninterruptibly() {
        while (true) {
            try {
                return await()
            } catch (_: InterruptedException) {
            }
        }
    }

    private fun registerProvider(
        authority: String = "test",
        type: () -> String? = { "image/png" },
        displayName: () -> String?,
    ) {
        ShadowContentResolver.registerProviderInternal(authority, object : ContentProvider() {
            override fun onCreate() = true
            override fun getType(uri: Uri) = type()
            override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                               selectionArgs: Array<out String>?, sortOrder: String?): MatrixCursor {
                val name = displayName()
                return MatrixCursor(arrayOf(OpenableColumns.DISPLAY_NAME)).apply {
                    addRow(arrayOf(name))
                }
            }
            override fun insert(uri: Uri, values: ContentValues?) = null
            override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0
            override fun update(uri: Uri, values: ContentValues?, selection: String?,
                                selectionArgs: Array<out String>?) = 0
        })
    }

    private class Replies : MethodChannel.Result, EventChannel.EventSink {
        val values = mutableListOf<String?>()
        override fun success(result: Any?) {
            assertSame(Looper.getMainLooper(), Looper.myLooper())
            values.add(result as String?)
        }
        val reasons = mutableListOf<String?>()
        val details = mutableListOf<Any?>()
        override fun error(code: String, message: String?, details: Any?) {
            reasons.add(message)
            this.details.add(details)
            success(code)
        }
        override fun notImplemented() = fail()
        override fun endOfStream() = fail()

        fun awaitCount(count: Int) {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (values.size < count && System.nanoTime() < deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.yield()
            }
            assertEquals(count, values.size)
        }
    }
}

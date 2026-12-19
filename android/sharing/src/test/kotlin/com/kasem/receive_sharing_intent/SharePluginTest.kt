package com.kasem.receive_sharing_intent

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Looper
import android.os.Parcel
import io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import org.json.JSONArray
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

// Drives the plugin through its channel codec and the embedding's lifecycle
// callbacks, in the order FlutterActivity.onCreate makes them.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class SharePluginTest {
    private val context = RuntimeEnvironment.getApplication()
    private val uri = Uri.parse("content://launch/1")
    private val image = Intent(Intent.ACTION_SEND).setType("image/png")
        .putExtra(Intent.EXTRA_STREAM, uri)
    private val hosts = mutableListOf<Host>()

    @After fun close() {
        hosts.forEach(Host::destroy)
        ShareStore.forgetMemory()
        awaitTrue {
            Thread.getAllStackTraces().keys.none { it.name.startsWith("share-") }
        }
    }

    @Test fun launchTextSurvivesDeathAtEveryStepAndIsFinishedOnce() {
        val first = Host(text("once"))
        val id = first.initialId()
        val beforeReset = kill(first)

        val second = Host(text("once"), beforeReset)
        assertNull(second.initial())
        assertEquals(listOf("once"), second.events())
        assertEquals(listOf(id), second.ids())
        second.call("begin", id)
        val beforeComplete = kill(second)

        val third = Host(text("once"), beforeComplete)
        assertEquals(listOf(id), third.ids())
        third.call("complete", id)
        val finished = kill(third)

        // Even the state saved before the share was finished must not revive it.
        for (state in listOf(beforeReset, beforeComplete, finished)) {
            val later = Host(text("once"), state)
            assertNull(later.initial())
            assertTrue(later.ids().isEmpty())
            kill(later)
        }
    }

    @Test fun sharesReceivedWhileRunningSurviveDeathInOrder() {
        registerImage()
        val first = Host(Intent(Intent.ACTION_MAIN))
        first.share(text("first"))
        first.share(image)
        awaitTrue { stored().size == 2 }
        first.share(text("last"))
        // No state was saved, as in a crash.
        crash(first)

        val second = Host(Intent(Intent.ACTION_MAIN))
        assertEquals(listOf("first", "shared", "last"),
            second.events().map { File(it).name })
        assertEquals("image", File(second.events()[1]).readText())
        second.ids().forEach { second.call("complete", it) }
        crash(second)
        assertTrue(Host(Intent(Intent.ACTION_MAIN)).ids().isEmpty())
    }

    @Test fun imageStillBeingReadIsReadAgainUnderTheSameId() {
        val release = CountDownLatch(1)
        val reading = CountDownLatch(1)
        var blocked = true
        shadowOf(context.contentResolver).registerInputStreamSupplier(uri) {
            if (blocked) {
                reading.countDown()
                release.awaitUninterruptibly()
            }
            "image".byteInputStream()
        }
        val first = Host(Intent(Intent.ACTION_MAIN))
        first.share(image)
        assertTrue(reading.await(5, TimeUnit.SECONDS))
        val state = first.save()
        // The old copy finishes after the state was saved and before death.
        release.countDown()
        awaitTrue { stored().size == 1 }
        val id = stored().single()
        blocked = false
        crash(first)

        val second = Host(Intent(Intent.ACTION_MAIN), state)
        assertEquals(listOf(id), second.ids())
        second.call("complete", id)
        crash(second)
        assertTrue(Host(Intent(Intent.ACTION_MAIN), state).ids().isEmpty())

        // Without the finished copy, the saved state alone restores the share.
        File(context.noBackupFilesDir, "shares").deleteRecursively()
        ShareStore.forgetMemory()
        val third = Host(Intent(Intent.ACTION_MAIN), state)
        awaitTrue { third.ids() == listOf(id) }
        assertEquals("image", File(third.events().single()).readText())
    }

    @Test fun deathWhileFinishingNeverRepeatsTheShare() {
        val first = Host(Intent(Intent.ACTION_MAIN))
        first.share(text("done"))
        val id = first.ids().single()
        val directory = File(context.noBackupFilesDir, "shares/$id")
        val copy = File(context.cacheDir, "copy").also { directory.copyRecursively(it) }
        first.call("complete", id)
        awaitTrue { !directory.exists() }
        // The receipt was written, but the directory was not deleted yet.
        copy.copyRecursively(directory)
        crash(first)

        val second = Host(Intent(Intent.ACTION_MAIN))
        assertTrue(second.ids().isEmpty())
        awaitTrue { !directory.exists() }
    }

    @Test fun failedImportIsOfferedAgainOnTheNextCheckWithItsAttempts() {
        val first = Host(Intent(Intent.ACTION_MAIN))
        first.share(text("retry"))
        val id = first.ids().single()
        assertEquals(1, first.call("begin", id))
        first.initial()
        assertEquals("a share being imported is not repeated", 1, first.ids().size)
        first.call("retry", id)
        first.initial()
        assertEquals(listOf(id, id), first.ids())
        assertEquals(2, first.call("begin", id))
        crash(first)
        val second = Host(Intent(Intent.ACTION_MAIN))
        assertEquals(listOf(id), second.ids())
        assertEquals(3, second.call("begin", id))
        assertNull(second.call("begin", "../$id"))
    }

    @Test fun unseenFailureIsReadAgainAfterDeath() {
        shadowOf(context.contentResolver).registerInputStreamSupplier(uri) {
            throw SecurityException("denied")
        }
        val first = Host(image, listen = false)
        awaitTrue { readers() == 0 }
        val state = kill(first)
        registerImage()
        assertEquals("image", Host(image, state).initial()!!.getJSONObject(0).getString("type"))
    }

    @Test fun stateSavedBeforeTheLaunchShareIsQueuedDoesNotDropIt() {
        val first = Host(text("early"), idle = false)
        val state = first.save()
        crash(first, discardQueue = true)
        // Another process may have replaced the library since, so it is kept
        // and offered, not assumed to belong to the one that is open now.
        val second = Host(text("early"), state)
        assertNull(second.initial())
        second.call("adopt", second.call("unowned"))
        assertEquals(listOf("early"), second.events())
    }

    @Test fun savedStateStaysSmall() {
        val many = Intent(Intent.ACTION_SEND_MULTIPLE).setType("image/*")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM,
                ArrayList(List(90) { Uri.parse("content://launch/${"x".repeat(1_000)}/$it") }))
        val release = CountDownLatch(1)
        shadowOf(context.contentResolver).registerInputStreamSupplier(uri) {
            release.awaitUninterruptibly()
            "image".byteInputStream()
        }
        val host = Host(Intent(Intent.ACTION_MAIN))
        host.share(image)
        repeat(10) { host.share(many) }
        val parcel = Parcel.obtain().apply { writeBundle(host.save()) }
        assertTrue("${parcel.dataSize()}", parcel.dataSize() in 1..220_000)
        parcel.recycle()
        release.countDown()
    }

    @Test fun launchFromRecentsDoesNotRepeatAnOldShare() {
        val old = text("old").addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        val host = Host(old)
        assertNull(host.initial())
        host.share(text("new"))
        assertEquals(listOf("new"), host.events())
    }

    @Test fun launchShareIsTakenBeforeStreamSharesAreSent() {
        registerImage()
        val host = Host(image)
        host.share(text("second"))
        assertEquals("image", host.initial()!!.getJSONObject(0).getString("type"))
        assertTrue(host.events().isEmpty())
        host.call("reset")
        assertEquals(listOf("reply", "event"), host.order.takeLast(2))
        assertEquals(listOf("second"), host.events())
    }

    @Test fun engineWithoutAShareHandlerLeavesStoredSharesAlone() {
        val first = Host(Intent(Intent.ACTION_MAIN))
        first.share(text("kept"))
        crash(first)
        Host(Intent(Intent.ACTION_MAIN), listen = false)
        assertEquals(listOf("kept"), Host(Intent(Intent.ACTION_MAIN)).events())
    }

    private fun main() = Intent(Intent.ACTION_MAIN)

    private fun names(host: Host) = host.events().map { File(it).name }

    @Test fun signedOutSharesReturnOnlyToTheirAccount() {
        registerImage()
        val a = Host(main())
        a.share(text("secret"))
        a.share(image)
        awaitTrue { a.ids().size == 2 }
        val before = snapshot()

        a.owner("two", null)
        assertEquals(0, a.call("begin", a.ids().first()))
        a.share(text("signed out"))
        assertEquals(listOf("secret", "shared", "signed out"), names(a))
        a.call("complete", a.ids().last())
        crash(a)

        for ((library, account) in listOf("two" to null, "two" to "b", "three" to "b")) {
            val other = Host(main(), library = library, account = account)
            assertTrue("$library $account", other.ids().isEmpty())
            assertEquals(emptyList<String>(), other.call("unowned"))
            crash(other)
        }
        assertEquals(before, snapshot())

        val again = Host(main(), library = "four", account = "a")
        assertEquals(listOf("secret", "shared"), names(again))
        assertEquals(1, again.call("begin", again.ids().first()))
    }

    @Test fun returningInTheSameProcessBringsHeldSharesBack() {
        val host = Host(main())
        host.share(text("a1"))
        host.owner("two", "b")
        host.share(text("b1"))
        assertEquals(listOf("a1", "b1"), host.events())
        assertEquals(0, host.call("begin", host.ids().first()))
        host.owner("three", "a")
        assertEquals(listOf("a1", "b1", "a1"), host.events())
    }

    @Test fun copyThatEndsAfterSignOutStillBelongsToTheOldAccount() {
        val release = CountDownLatch(1)
        val reading = CountDownLatch(1)
        shadowOf(context.contentResolver).registerInputStreamSupplier(uri) {
            reading.countDown()
            release.awaitUninterruptibly()
            "image".byteInputStream()
        }
        val host = Host(main())
        host.share(image)
        assertTrue(reading.await(5, TimeUnit.SECONDS))
        val state = host.save()
        host.owner("two", "b")
        release.countDown()
        awaitTrue { stored().size == 1 }
        repeat(20) { Thread.sleep(5); host.events() }
        assertTrue(host.ids().isEmpty())
        crash(host)

        // The same from the saved state alone.
        File(context.noBackupFilesDir, "shares").deleteRecursively()
        ShareStore.forgetMemory()
        val b = Host(main(), state, library = "two", account = "b")
        awaitTrue { stored().size == 1 && readers() == 0 }
        assertTrue(b.ids().isEmpty())
        crash(b)
        assertEquals(1, Host(main(), library = "three", account = "a").ids().size)
    }

    @Test fun signedOutShareFollowsItsLibraryToTheAccountThatOpensIt() {
        val host = Host(main(), library = "two", account = null)
        host.share(text("local"))
        host.owner("two", "b")
        crash(host)
        assertTrue(Host(main(), library = "three", account = "a").also(::crash).ids().isEmpty())
        assertEquals(listOf("local"), Host(main(), library = "four", account = "b").events())
    }

    @Test fun launchShareWaitsUntilItsLibraryIsNamed() {
        val host = Host(text("cold"), library = null)
        assertNull(host.initial())
        assertTrue(host.events().isEmpty())
        host.owner("one", "a")
        assertEquals("cold", host.initial()!!.getJSONObject(0).getString("path"))
        crash(host)
        assertTrue(Host(main(), library = "two", account = "b").ids().isEmpty())
    }

    @Test fun sharesWithoutAProvableOwnerNeedTheUsersDecision() {
        // Killed before Dart started.
        val first = Host(text("unnamed"), library = null)
        crash(first)
        // Signed out without ever signing in, then replaced.
        val second = Host(main(), library = "two", account = null)
        second.share(text("abandoned"))
        crash(second)
        // Written before owners existed, or damaged.
        val third = Host(main(), library = "two", account = "x")
        third.share(text("old"))
        third.share(text("damaged"))
        val (old, damaged) = third.ids().takeLast(2)
        crash(third)
        File(context.noBackupFilesDir, "shares/$old/owner").delete()
        File(context.noBackupFilesDir, "shares/$damaged/owner").writeText("{")
        val before = snapshot()

        val host = Host(main(), library = "three", account = "b")
        assertTrue(host.ids().isEmpty())
        val unowned = host.call("unowned") as List<*>
        // "abandoned" was claimed by account x when it opened that library.
        assertEquals(setOf(old, damaged), unowned.toSet() - stored("unnamed"))
        assertEquals(3, unowned.size)
        assertEquals(before, snapshot())

        host.call("adopt", unowned + "../x")
        assertEquals(setOf("unnamed", "old", "damaged"), host.events().toSet())
        assertEquals(emptyList<String>(), host.call("unowned"))
        crash(host)
        assertTrue(Host(main(), library = "four", account = "c").ids().isEmpty())
    }

    @Test fun libraryReplacedBeforeItWasNamedLeavesTheLaunchShareUnowned() {
        val host = Host(text("ambiguous"), library = null)
        host.call("seal")
        host.owner("new", null)
        assertNull(host.initial())
        assertEquals(1, (host.call("unowned") as List<*>).size)
        host.share(text("later"))
        assertEquals(listOf("later"), host.events())
    }

    @Test fun launchImageStillCopiedWhenItsLibraryIsReplacedIsUnownedToo() {
        val release = CountDownLatch(1)
        val reading = CountDownLatch(1)
        shadowOf(context.contentResolver).registerInputStreamSupplier(uri) {
            reading.countDown()
            release.awaitUninterruptibly()
            "image".byteInputStream()
        }
        val host = Host(image, library = null)
        assertTrue(reading.await(5, TimeUnit.SECONDS))
        host.call("seal")
        host.owner("new", "b")
        release.countDown()
        awaitTrue { stored().size == 1 }
        assertNull(host.initial())
        assertEquals(stored().toList(), host.call("unowned"))
    }

    @Test fun heldSharesDoNotUseUpTheNextAccountsLimits() {
        ShareStore.maxBytes = 5
        try {
            registerImage()
            val a = Host(main())
            a.share(image)
            awaitTrue { a.ids().size == 1 }
            repeat(15) { a.share(text("$it")) }
            assertEquals(16, a.ids().size)
            a.owner("two", "b")
            repeat(15) { a.share(text("b$it")) }
            a.share(image)
            awaitTrue { a.ids().size == 32 }
            assertEquals(32, stored().size)
        } finally {
            ShareStore.maxBytes = 500L * 1024 * 1024
        }
    }

    @Test fun launchShareIsNotRefusedForAnotherAccountsShares() {
        ShareStore.maxBytes = 5
        try {
            registerImage()
            val a = Host(main())
            a.share(image)
            awaitTrue { a.ids().size == 1 }
            crash(a)
            val b = Host(image, library = null)
            awaitTrue { stored().size == 2 }
            b.owner("two", "b")
            assertNotNull(b.initial())
        } finally {
            ShareStore.maxBytes = 500L * 1024 * 1024
        }
    }

    @Test fun signOutDuringAnImportDoesNotUseUpAnAttempt() {
        val host = Host(main())
        host.share(text("busy"))
        val id = host.ids().single()
        repeat(5) {
            assertEquals(1, host.call("begin", id))
            host.owner("other$it", "b")
            host.call("interrupt", id)
            host.owner("back$it", "a")
            assertEquals(id, host.ids().last())
        }
    }

    private fun snapshot() = File(context.noBackupFilesDir, "shares").walk()
        .filter { it.isFile && !it.path.contains(".done") }
        .associate { it.path to it.readBytes().toList() }

    // The id of the stored text share with this content.
    private fun stored(text: String) = stored().filter {
        File(context.noBackupFilesDir, "shares/$it/share.json").readText().contains("\"$text\"")
    }.toSet()

    @Test fun startupRemovesOnlyIncompleteCopies() {
        val root = File(context.noBackupFilesDir, "shares")
        val partial = File(root, "old.part/0").apply { mkdirs() }
        File(partial, "old.png").writeText("old")
        val unrelated = File(context.noBackupFilesDir, "other").apply { writeText("keep") }
        Host(Intent(Intent.ACTION_MAIN))
        awaitTrue { !partial.parentFile!!.exists() }
        assertTrue(unrelated.exists())
    }

    // Android saves state when the app leaves the foreground and kills it later.
    private fun kill(host: Host) = host.save().also { crash(host) }

    // Nothing runs on process death: no callback, no cleanup, memory is gone.
    private fun crash(host: Host, discardQueue: Boolean = false) {
        if (discardQueue) host.forgetArrivals()
        hosts.remove(host)
        ShareStore.forgetMemory()
    }

    private fun stored() = File(context.noBackupFilesDir, "shares").listFiles().orEmpty()
        .map { it.name }.filterNot { it.endsWith(".part") || it.endsWith(".done") }

    private fun readers() =
        Thread.getAllStackTraces().keys.count { it.name == "share-reader" }

    private fun CountDownLatch.awaitUninterruptibly() {
        while (true) {
            try {
                return await()
            } catch (_: InterruptedException) {
            }
        }
    }

    private fun registerImage() = shadowOf(context.contentResolver)
        .registerInputStreamSupplier(uri) { "image".byteInputStream() }

    private fun text(value: String) = Intent(Intent.ACTION_SEND).setType("text/plain")
        .putExtra(Intent.EXTRA_TEXT, value)

    private fun awaitTrue(condition: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!condition() && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(5)
        }
        assertTrue(condition())
    }

    private inner class Host(
        intent: Intent, state: Bundle? = null, idle: Boolean = true, listen: Boolean = true,
        library: String? = "one", account: String? = "a",
    ) {
        private val plugin = ReceiveSharingIntentPlugin()
        private val codec = StandardMethodCodec.INSTANCE
        private val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
        private val sent = mutableListOf<String>()
        val order = mutableListOf<String>()
        private var newIntent: PluginRegistry.NewIntentListener? = null
        private var saver: ActivityPluginBinding.OnSaveInstanceStateListener? = null
        private var destroyed = false
        private val activity = Robolectric.buildActivity(Activity::class.java, intent).get()

        private val messenger = object : BinaryMessenger {
            override fun send(channel: String, message: ByteBuffer?) = send(channel, message, null)
            override fun send(channel: String, message: ByteBuffer?, reply: BinaryMessenger.BinaryReply?) {
                message!!.flip()
                order.add("event")
                sent.add(codec.decodeEnvelope(message) as String)
            }
            override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                if (handler == null) handlers.remove(channel) else handlers[channel] = handler
            }
        }

        private val binding = Proxy.newProxyInstance(javaClass.classLoader,
            arrayOf(ActivityPluginBinding::class.java)) { _, method, args ->
            when (method.name) {
                "getActivity" -> activity
                "addOnNewIntentListener" -> {
                    newIntent = args[0] as PluginRegistry.NewIntentListener
                    null
                }
                "addOnSaveStateListener" -> {
                    saver = args[0] as ActivityPluginBinding.OnSaveInstanceStateListener
                    null
                }
                else -> null
            }
        } as ActivityPluginBinding

        init {
            hosts.add(this)
            plugin.onAttachedToEngine(FlutterPluginBinding::class.java.constructors.single()
                .newInstance(context, null, messenger, null, null, null, null) as FlutterPluginBinding)
            plugin.onAttachedToActivity(binding)
            saver?.onRestoreInstanceState(state)
            if (idle) shadowOf(Looper.getMainLooper()).idle()
            if (library != null) owner(library, account)
            if (listen) send("receive_sharing_intent/events-media", "listen")
        }

        private fun send(
            channel: String, method: String, argument: Any? = null, replied: (Any?) -> Unit = {},
        ) {
            val message = codec.encodeMethodCall(MethodCall(method, argument))
            message.flip()
            handlers.getValue(channel).onMessage(message) { reply ->
                reply!!.flip()
                order.add("reply")
                replied(codec.decodeEnvelope(reply))
            }
        }

        fun call(method: String, argument: Any? = null): Any? {
            var answer: Any? = null
            send("receive_sharing_intent/messages", method, argument) { answer = it }
            return answer
        }

        fun owner(library: String, account: String?) =
            call("owner", mapOf("library" to library, "account" to account))

        fun initialId() = initial()!!.getJSONObject(0).getString("message")

        fun ids(): List<String> {
            shadowOf(Looper.getMainLooper()).idle()
            return sent.map { JSONArray(it).getJSONObject(0).getString("message") }
        }

        fun forgetArrivals() {
            ReceiveSharingIntentPlugin::class.java.getDeclaredField("arrivals").run {
                isAccessible = true
                set(plugin, emptyList<Arrival>())
            }
        }

        fun initial(): JSONArray? {
            var done = false
            var json: String? = null
            send("receive_sharing_intent/messages", "getInitialMedia") {
                json = it as String?
                done = true
            }
            awaitTrue { done }
            return json?.let(::JSONArray)
        }

        fun events(): List<String> {
            shadowOf(Looper.getMainLooper()).idle()
            return sent.map { JSONArray(it).getJSONObject(0).getString("path") }
        }

        fun share(intent: Intent) {
            newIntent!!.onNewIntent(intent)
            shadowOf(Looper.getMainLooper()).idle()
        }

        fun save() = Bundle().also { saver?.onSaveInstanceState(it) }

        fun destroy() {
            if (destroyed) return
            destroyed = true
            plugin.onDetachedFromActivity()
            plugin.onDetachedFromEngine(FlutterPluginBinding::class.java.constructors.single()
                .newInstance(context, null, messenger, null, null, null, null) as FlutterPluginBinding)
        }
    }
}

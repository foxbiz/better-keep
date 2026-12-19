package com.kasem.receive_sharing_intent

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Parcel
import android.os.Parcelable
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry.NewIntentListener
import org.json.JSONException
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** Android implementation of receive_sharing_intent's mobile channel contract. */
class ReceiveSharingIntentPlugin : FlutterPlugin, ActivityAware, NewIntentListener,
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler,
    ActivityPluginBinding.OnSaveInstanceStateListener {
    private lateinit var messages: MethodChannel
    private lateinit var events: EventChannel
    private lateinit var inbox: ShareInbox
    private var activity: ActivityPluginBinding? = null
    private var arrivals = emptyList<Arrival>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        inbox = ShareInbox(binding.applicationContext)
        inbox.sweep()
        messages = MethodChannel(binding.binaryMessenger, "receive_sharing_intent/messages")
        events = EventChannel(binding.binaryMessenger, "receive_sharing_intent/events-media")
        messages.setMethodCallHandler(this)
        events.setStreamHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        messages.setMethodCallHandler(null)
        events.setStreamHandler(null)
        inbox.close()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        onReattachedToActivityForConfigChanges(binding)
        // Android starts a recreated activity with its original intent, even after
        // the process died, and Recents repeats the intent of a finished one.
        // FlutterActivity restores saved state later in this same onCreate call.
        val intent = binding.activity.intent
        val repeated = (intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        arrivals = if (intent == null || repeated) emptyList() else listOf(Arrival(intent, true))
        Handler(Looper.getMainLooper()).post {
            val received = arrivals
            arrivals = emptyList()
            received.forEach(inbox::receive)
        }
    }

    // Once there is saved state it names every share that was not yet on disk,
    // including the launch share, so the repeated intent must be ignored.
    @Suppress("DEPRECATION") // Also works on Android < 33.
    override fun onRestoreInstanceState(bundle: Bundle?) {
        val saved = bundle?.getParcelableArrayList<Bundle>(UNREAD) ?: return
        arrivals = saved.mapNotNull(Arrival::restore)
    }

    // Android kills an app whose saved state is too large, so a share that would
    // exceed the limit is left out.
    override fun onSaveInstanceState(bundle: Bundle) {
        var room = MAX_STATE_BYTES
        val saved = (arrivals + inbox.unread()).map(Arrival::save).filter {
            val parcel = Parcel.obtain()
            parcel.writeBundle(it)
            val size = parcel.dataSize()
            parcel.recycle()
            (size <= room).also { fits -> if (fits) room -= size }
        }
        bundle.putParcelableArrayList(UNREAD, ArrayList(saved))
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding
        binding.addOnNewIntentListener(this)
        binding.addOnSaveStateListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity?.removeOnNewIntentListener(this)
        activity?.removeOnSaveStateListener(this)
        activity = null
    }

    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()

    override fun onNewIntent(intent: Intent): Boolean {
        inbox.receive(Arrival(intent, false))
        return false // app_links and other listeners still see the intent.
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getInitialMedia" -> inbox.readInitial(result)
            "reset" -> {
                result.success(null)
                inbox.reset()
            }
            "begin" -> answer(result) { inbox.begin(call.arguments as String) }
            "complete" -> answer(result) { inbox.complete(call.arguments as String) }
            "owner" -> answer(result) {
                inbox.setOwner(ShareOwner(
                    checkNotNull(call.argument<String>("library")), call.argument("account")))
            }
            "seal" -> answer(result) { inbox.seal() }
            "interrupt" -> answer(result) { inbox.interrupt(call.arguments as String) }
            "unowned" -> result.success(inbox.unowned())
            "adopt" -> answer(result) {
                inbox.adopt((call.arguments as List<*>).filterIsInstance<String>())
            }
            "retry" -> answer(result) { inbox.retry(call.arguments as String) }
            else -> result.notImplemented()
        }
    }

    private fun answer(result: MethodChannel.Result, action: () -> Any?) = try {
        result.success(action().takeIf { it is Int })
    } catch (_: Exception) {
        result.error("share_storage", null, null)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) = inbox.listen(events)
    override fun onCancel(arguments: Any?) = inbox.listen(null)
}

private const val MAX_STATE_BYTES = 200_000
private const val UNREAD = "com.kasem.receive_sharing_intent.unread"

// The id stays the same when a share is read again after process death.
internal class Arrival(
    val intent: Intent,
    val initial: Boolean,
    val id: String = UUID.randomUUID().toString(),
    val restored: Boolean = false,
    // Fixed on arrival. Reading may end after the library has changed.
    var owner: ShareOwner? = null,
) {
    // Text is on disk as soon as it arrives. Keep only what reading streams needs.
    @Suppress("DEPRECATION")
    fun save() = Bundle().also {
        val slim = Intent(intent.action).setDataAndType(intent.data, intent.type)
        for (key in listOf(Intent.EXTRA_STREAM, Intent.EXTRA_MIME_TYPES)) {
            when (val value = intent.extras?.get(key)) {
                is Parcelable -> slim.putExtra(key, value)
                is ArrayList<*> -> slim.putParcelableArrayListExtra(
                    key, ArrayList(value.filterIsInstance<Uri>()))
                is Array<*> -> slim.putExtra(
                    key, value.filterIsInstance<String>().toTypedArray())
            }
        }
        // Only a share that has not been received at all still needs its text.
        intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.let { text ->
            slim.putExtra(Intent.EXTRA_TEXT, text)
        }
        it.putString("id", id)
        it.putBoolean("initial", initial)
        it.putString("library", owner?.library)
        it.putString("account", owner?.account)
        it.putParcelable("intent", slim)
    }

    companion object {
        @Suppress("DEPRECATION")
        fun restore(saved: Bundle): Arrival? {
            val intent = saved.getParcelable<Intent>("intent") ?: return null
            val id = saved.getString("id") ?: return null
            val owner = saved.getString("library")?.let { ShareOwner(it, saved.getString("account")) }
            return Arrival(intent, saved.getBoolean("initial"), id, restored = true, owner)
        }
    }
}

// A provider may make no progress for this many consecutive checks. Counting
// checks instead of elapsed time keeps a frozen app from timing out on resume.
private const val CHECK_MILLIS = 10_000L
private const val STALLED_CHECKS = 6

// Later shares wait for the active one, so steady but tiny progress must end too.
private const val MAX_CHECKS = 30

// A blocked provider call cannot be cancelled, so an abandoned reader keeps its
// thread until the provider answers. These limits cover the whole process because
// such readers outlive the inbox and engine that started them.
private const val MAX_READERS = 4
private const val MAX_READERS_PER_PROVIDER = 2

// Shares waiting to be read or delivered. Further shares are only counted, then
// reported as one queue_full error whose details hold the number rejected.
private const val MAX_HELD = 16
private const val MAX_FILES = 100

internal class ShareRejected(message: String) : Exception(message)

internal object ReaderSlots {
    private val live = mutableListOf<Set<String?>>()

    @Synchronized
    fun acquire(providers: Set<String?>): Boolean {
        if (live.size >= MAX_READERS ||
            providers.any { provider ->
                live.count { provider in it } >= MAX_READERS_PER_PROVIDER
            }
        ) return false
        live.add(providers)
        return true
    }

    @Synchronized
    fun release(providers: Set<String?>) {
        live.removeAt(live.indexOfFirst { it === providers })
    }
}

// Exactly one side settles a read: the reader when it has copied everything, or
// the main looper by abandoning it. An abandoned reader discards its files.
internal class ShareRead(val arrival: Arrival) {
    private val settled = AtomicBoolean()
    @Volatile var steps = 0
        private set

    fun settle() = settled.compareAndSet(false, true)

    fun progress() {
        check(!settled.get()) { "abandoned" }
        steps++
    }
}

// Only reader threads touch providers, one share at a time. All delivery state
// and Flutter replies stay on the main looper, including when Dart subscribes
// while the launch URI loads. A share is delivered only from the store, which
// keeps it until Dart completes it. Until the inbox closes, every accepted share
// ends in one result or error.
internal class ShareInbox(private val context: Context) {
    // A share on its way to Dart: an id in the store, or the error to report.
    private class Outcome(val arrival: Arrival?, val id: Result<String>)

    private val store = ShareStore.of(context)
    private val main = Handler(Looper.getMainLooper())
    private val waiting = ArrayDeque<ShareRead>()
    private var active: ShareRead? = null
    private var activeThread: Thread? = null
    private var closed = false
    private var loading = false
    private var initialMedia: Outcome? = null
    private val readers = mutableListOf<MethodChannel.Result>()
    private val pending = ArrayDeque<Outcome>()
    private var overflow = 0
    private var listener: EventChannel.EventSink? = null

    fun receive(arrival: Arrival) {
        val intent = arrival.intent
        when (intent.action) {
            Intent.ACTION_VIEW -> if (intent.data?.scheme != "content") return
            Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> if (intent.type == null) return
            else -> return
        }
        if (closed || store.isKnown(arrival.id)) return
        if (!arrival.restored) arrival.owner = store.current
        val unread = waiting.count { !store.isKnown(it.arrival.id) }
        val errors = pending.count { it.id.isFailure }
        if (!arrival.initial && unread + errors + store.unfinished() >= MAX_HELD) {
            overflow++
            flush()
            return
        }
        if (arrival.initial) loading = true
        // Text has no provider to wait for, so it is safe before this returns.
        if (runCatching { shareStreams(intent) == null }.getOrDefault(false)) {
            val outcome = accept(arrival)
            if (outcome.isFailure) return deliver(Outcome(arrival, outcome))
        }
        waiting.addLast(ShareRead(arrival))
        startNext()
    }

    private fun accept(arrival: Arrival): Result<String> = try {
        val partial = store.createPartial()
        try {
            val text = readSharedText(arrival.intent)
            if (!store.commit(partial, arrival, text, this)) store.discard(partial)
            Result.success(arrival.id)
        } catch (error: Exception) {
            store.discard(partial)
            throw error
        }
    } catch (error: Exception) {
        Result.failure(error)
    }

    private fun startNext() {
        while (active == null) {
            val read = waiting.removeFirstOrNull() ?: return
            val ready = try {
                if (store.isKnown(read.arrival.id)) {
                    Result.success(read.arrival.id)
                } else {
                    val streams = checkNotNull(shareStreams(read.arrival.intent))
                    if (streams.size > MAX_FILES) throw ShareRejected("too_large")
                    val providers = streams.mapTo(mutableSetOf()) { it.authority }
                    if (ReaderSlots.acquire(providers)) {
                        start(read, streams, providers)
                        return
                    }
                    Result.failure(ShareRejected("providers_stalled"))
                }
            } catch (error: Exception) {
                Result.failure(error)
            }
            deliver(Outcome(read.arrival, ready))
        }
    }

    private fun start(read: ShareRead, streams: List<Uri>, providers: Set<String?>) {
        active = read
        activeThread = thread(name = "share-reader", isDaemon = true) {
            val result = try {
                stage(read, streams)
            } finally {
                ReaderSlots.release(providers)
            }
            if (result != null) main.post { finish(read, result) }
        }
        watch(read, read.steps, 0, 1)
    }

    // Null means the main looper abandoned this read and reported it.
    private fun stage(read: ShareRead, streams: List<Uri>): Result<String>? {
        var partial: File? = null
        val media = try {
            partial = store.createPartial()
            Result.success(readShare(context, read, streams, store, partial))
        } catch (error: Exception) {
            Result.failure(error)
        }
        val current = read.settle()
        var committed = false
        val result = media.mapCatching {
            if (current) committed = store.commit(partial!!, read.arrival, it, this)
            read.arrival.id
        }
        if (!committed) partial?.let(store::discard)
        return result.takeIf { current }
    }

    private fun watch(read: ShareRead, seen: Int, stalled: Int, total: Int) {
        main.postDelayed({
            if (active !== read) return@postDelayed
            val steps = read.steps
            val checks = if (steps == seen) stalled + 1 else 0
            if (checks < STALLED_CHECKS && total < MAX_CHECKS) {
                watch(read, steps, checks, total + 1)
            } else if (read.settle()) {
                activeThread?.interrupt()
                finish(read, Result.failure(ShareRejected("timeout")))
            }
        }, CHECK_MILLIS)
    }

    private fun finish(read: ShareRead, id: Result<String>) {
        if (closed) return store.releaseAll(this)
        active = null
        activeThread = null
        deliver(Outcome(read.arrival, id))
        startNext()
    }

    private fun deliver(outcome: Outcome) {
        if (outcome.arrival?.initial == true && loading) {
            loading = false
            initialMedia = outcome
            replyToReaders()
        } else {
            pending.addLast(outcome)
            flush()
        }
    }

    // Only our own reasons leave the plugin; provider messages can hold URIs.
    private fun reason(error: Throwable?) = (error as? ShareRejected)?.message

    private fun load(outcome: Outcome) = outcome.id.mapCatching { id ->
        try {
            store.read(id)
        } catch (error: Exception) {
            // Only a damaged share is hopeless. Keep it after any other failure.
            if (error is JSONException) complete(id) else retry(id)
            throw error
        }
    }

    // Another library's share. Its store entry stays untouched.
    private fun held(outcome: Outcome): Boolean {
        val id = outcome.id.getOrNull() ?: return false
        if (store.mayDeliver(id)) return false
        if (store.current != null) store.release(id)
        return true
    }

    fun readInitial(result: MethodChannel.Result) {
        recover()
        readers.add(result)
        if (!loading) replyToReaders()
    }

    private fun replyToReaders() {
        if (readers.isEmpty()) return
        if (initialMedia?.let(::held) == true) {
            // Kept in the store, where a matching library finds it again.
            if (store.current != null) initialMedia = null
            readers.forEach { it.success(null) }
            readers.clear()
            return flush()
        }
        val media = initialMedia?.let(::load)
        for (reader in readers) {
            if (media?.isFailure == true) {
                reader.error("share_unavailable", reason(media.exceptionOrNull()), null)
            } else {
                reader.success(media?.getOrNull())
            }
        }
        readers.clear()
        // Dart resets only non-empty successful reads. Do not replay a failure.
        if (media?.isFailure == true) reset()
    }

    fun reset() {
        initialMedia = null
        flush()
    }

    fun listen(sink: EventChannel.EventSink?) {
        listener = sink
        if (sink != null) recover()
        flush()
    }

    // Shares an earlier process, engine or failed import left behind. Only an
    // engine whose Dart side asks for shares may take them.
    private fun recover() {
        store.claim(this).forEach { pending.addLast(Outcome(null, Result.success(it))) }
        flush()
    }

    private fun flush() {
        val sink = listener ?: return
        // Until Dart names its library, nobody can say whose shares these are.
        if (loading || initialMedia != null || store.current == null) return
        while (pending.isNotEmpty()) {
            val outcome = pending.removeFirst()
            if (held(outcome)) continue
            val media = load(outcome)
            val json = media.getOrNull()
            if (json == null) {
                sink.error("share_unavailable", reason(media.exceptionOrNull()), null)
            } else {
                sink.success(json)
            }
        }
        if (overflow > 0) {
            val rejected = overflow
            overflow = 0
            sink.error("share_unavailable", "queue_full", rejected)
        }
    }

    // Null means the share is already finished and must not be imported again.
    fun begin(id: String) = store.begin(id)

    fun complete(id: String) {
        store.complete(id)
        sweep()
    }

    fun setOwner(owner: ShareOwner) {
        if (store.current == owner) return
        store.setCurrent(owner)
        if (listener != null) recover()
    }

    fun seal() = store.seal()
    fun interrupt(id: String) = store.interrupt(id)
    fun unowned() = store.unowned()

    fun adopt(ids: List<String>) {
        store.adopt(ids)
        recover()
    }

    // Offered again the next time Dart checks for shares.
    fun retry(id: String) = store.release(id)

    // Shares that exist only as an intent, or whose error Dart has not seen.
    fun unread(): List<Arrival> =
        ((listOfNotNull(initialMedia) + pending).filter { it.id.isFailure }
            .mapNotNull { it.arrival } +
            (listOfNotNull(active) + waiting).map { it.arrival }
                .filter { !store.isKnown(it.id) })
            .onEach { it.owner = store.ownerOf(it) }

    fun sweep() {
        thread(name = "share-cleanup", isDaemon = true) { store.sweep() }
    }

    fun close() {
        closed = true
        active?.settle()
        activeThread?.interrupt()
        store.releaseAll(this)
        active = null
        activeThread = null
        waiting.clear()
        listener = null
        initialMedia = null
        pending.clear()
        readers.clear()
    }
}

package com.kasem.receive_sharing_intent

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID

private const val MANIFEST = "share.json"
private const val ATTEMPTS = "attempts"
private const val OWNER = "owner"
private const val PARTIAL = ".part"
private const val DONE = ".done"

// Only a saved activity state can name a finished share again, and it names at
// most the shares one inbox holds.
private const val MAX_RECEIPTS = 64

// Shares stay on disk until Dart has saved them, so one budget covers every
// share that was read but is not finished.
private const val MAX_STAGED_BYTES = 500L * 1024 * 1024

// The local library a share arrived in and, once known, that library's account.
// Sign-out replaces the library, so only the account can match a later one.
internal data class ShareOwner(val library: String, val account: String?) {
    fun mayEnter(current: ShareOwner) =
        if (account != null) account == current.account else library == current.library
}

// Accepted shares survive process death here until Dart acknowledges them:
//   <uuid>.part  being read; worthless once its reader is gone
//   <id>         complete, created by an atomic rename
//   <id>.done    receipt, written before <id> is deleted
// A share without a provable owner, or with another one, is kept but never
// delivered, and does not use up the current library's limits.
internal class ShareStore private constructor(private val root: File) {
    private val sizes = mutableMapOf<String, Long>()
    private val owners = mutableMapOf<String, ShareInbox>()
    private val stale = mutableListOf<File>()
    private var lastOrder = 0L

    // Dart names the open library. Nothing can change it before Dart first does,
    // so that answer also covers shares this process accepted earlier.
    private val stamps = mutableMapOf<String, ShareOwner>()
    private val unstamped = mutableSetOf<String>()
    private var first: ShareOwner? = null
    private var sealed = false
    @get:Synchronized
    var current: ShareOwner? = null
        private set

    init {
        root.mkdirs()
        val files = root.listFiles().orEmpty()
        val done = files.filter { it.name.endsWith(DONE) }
        val receipts = done.mapTo(mutableSetOf()) { it.name.removeSuffix(DONE) }
        for (file in files) {
            if (file.name.endsWith(DONE)) continue
            if (file.name.endsWith(PARTIAL) || file.name in receipts) stale.add(file)
            else {
                readOwner(file)?.let { stamps[file.name] = it }
                sizes[file.name] = file.walk().filter { it.isFile }.sumOf { it.length() }
            }
        }
        done.sortedByDescending { it.lastModified() }.drop(MAX_RECEIPTS).forEach { it.delete() }
    }

    // Nothing reuses these names, so they can be deleted without the lock.
    fun sweep() = synchronized(this) { stale.toList().also { stale.clear() } }
        .forEach { it.deleteRecursively() }

    fun createPartial(): File = File(root, "${UUID.randomUUID()}$PARTIAL").also {
        check(it.mkdirs())
        synchronized(this) { sizes[it.name] = 0 }
    }

    @Synchronized
    fun reserve(partial: File, bytes: Int) {
        val own = checkNotNull(sizes[partial.name]) + bytes
        if (own > maxBytes) throw ShareRejected("too_large")
        if (sizes.filterKeys(::counts).values.sum() + bytes > maxBytes) throw ShareRejected("queue_full")
        sizes[partial.name] = own
    }

    fun discard(partial: File) {
        partial.deleteRecursively()
        synchronized(this) { sizes.remove(partial.name) }
    }

    // False when this share was already accepted, for example by a reader that
    // finished after the activity state naming it was saved.
    @Synchronized
    fun commit(partial: File, arrival: Arrival, media: JSONArray, owner: ShareInbox): Boolean {
        val id = arrival.id
        if (isKnown(id)) return false
        val stamp = ownerOf(arrival)?.let(::withAccount)
        if (stamp != null) writeOwner(partial, stamp)
        lastOrder = maxOf(lastOrder + 1, System.currentTimeMillis())
        File(partial, MANIFEST).writeText(
            JSONObject().put("order", lastOrder).put("media", media).toString())
        check(partial.renameTo(File(root, id)))
        sizes[id] = sizes.remove(partial.name) ?: 0
        owners[id] = owner
        if (stamp != null) stamps[id] = stamp
        else if (!arrival.restored && !sealed) unstamped.add(id)
        return true
    }

    // Null when an earlier process accepted it without learning its owner.
    @Synchronized
    fun ownerOf(arrival: Arrival) =
        arrival.owner ?: first.takeIf { !arrival.restored && !sealed }

    @Synchronized
    fun setCurrent(owner: ShareOwner) {
        current = owner
        if (first == null) first = owner
        if (!sealed) unstamped.toList().forEach { stamp(it, owner) }
        unstamped.clear()
        // Notes of a library belong to the account that signs in to it. So do
        // shares that were accepted for it.
        for ((id, stamp) in stamps.toMap()) {
            withAccount(stamp).let { if (it != stamp) stamp(id, it) }
        }
    }

    // The library is about to change although Dart never named the old one.
    @Synchronized
    fun seal() {
        if (first != null) return
        sealed = true
        unstamped.clear()
    }

    private fun withAccount(stamp: ShareOwner) = current
        ?.takeIf { stamp.account == null && stamp.library == it.library } ?: stamp

    private fun stamp(id: String, owner: ShareOwner) {
        if (id !in sizes) return
        stamps[id] = owner
        // Without the file the next process asks instead of assuming.
        runCatching { writeOwner(File(root, id), owner) }
    }

    private fun writeOwner(directory: File, owner: ShareOwner) {
        val next = File(directory, "$OWNER.next")
        next.writeText(JSONObject().put("library", owner.library)
            .put("account", owner.account).toString())
        check(next.renameTo(File(directory, OWNER)))
    }

    private fun readOwner(directory: File) = runCatching {
        val json = JSONObject(File(directory, OWNER).readText())
        ShareOwner(json.getString("library"),
            if (json.has("account")) json.getString("account") else null)
    }.getOrNull()

    @Synchronized
    fun mayDeliver(id: String) =
        current?.let { stamps[id]?.mayEnter(it) } ?: false

    // Before Dart names the library, shares from earlier processes may belong to
    // anyone and must not push out a new one.
    private fun counts(name: String) = name.endsWith(PARTIAL) || name in unstamped ||
        if (current == null) name in owners else mayDeliver(name)

    // Shares no account can ever claim by itself. Only the user can say.
    @Synchronized
    fun unowned(): List<String> {
        val library = current?.library ?: return emptyList()
        return sizes.keys.filter { !it.endsWith(PARTIAL) && it !in unstamped }.filter { id ->
            stamps[id].let { it == null || it.account == null && it.library != library }
        }
    }

    @Synchronized
    fun adopt(ids: List<String>) {
        val owner = checkNotNull(current)
        unowned().filter { it in ids }.forEach { stamp(it, owner) }
    }

    @Synchronized
    fun isKnown(id: String) = File(root, id).exists() || File(root, id + DONE).exists()

    @Synchronized
    fun unfinished() = sizes.keys.count { !it.endsWith(PARTIAL) && counts(it) }

    // Deliverable shares no live inbox is handling, oldest first.
    @Synchronized
    fun claim(owner: ShareInbox): List<String> =
        sizes.keys.filter { !it.endsWith(PARTIAL) && it !in owners && mayDeliver(it) }
            .sortedBy { runCatching { manifest(it).getLong("order") }.getOrDefault(0) }
            .onEach { owners[it] = owner }

    fun read(id: String): String {
        val media = manifest(id).getJSONArray("media")
        for (index in 0 until media.length()) {
            val item = media.getJSONObject(index).put("message", id)
            if (item.getString("type") != "text") {
                item.put("path", File(File(root, id), item.getString("path")).path)
            }
        }
        return media.toString()
    }

    private fun manifest(id: String) = JSONObject(File(File(root, id), MANIFEST).readText())

    // The file's length is the count, so an interrupted update cannot corrupt it.
    @Synchronized
    fun begin(id: String): Int? {
        if (id !in sizes) return null
        if (!mayDeliver(id)) {
            release(id)
            return 0
        }
        val attempts = File(File(root, id), ATTEMPTS)
        attempts.appendBytes(byteArrayOf(1))
        return attempts.length().toInt()
    }

    @Synchronized
    fun complete(id: String) {
        if (id !in sizes) return
        check(File(root, id + DONE).run { exists() || createNewFile() })
        sizes.remove(id)
        owners.remove(id)
        stamps.remove(id)
        unstamped.remove(id)
        stale.add(File(root, id))
    }

    // A sign-out that stopped an import is no failed attempt.
    @Synchronized
    fun interrupt(id: String) {
        val attempts = File(File(root, id), ATTEMPTS)
        if (id in sizes && attempts.length() > 0) {
            RandomAccessFile(attempts, "rw").use { it.setLength(it.length() - 1) }
        }
        release(id)
    }

    @Synchronized
    fun release(id: String) {
        owners.remove(id)
    }

    @Synchronized
    fun releaseAll(owner: ShareInbox) {
        owners.values.removeAll { it === owner }
    }

    companion object {
        internal var maxBytes = MAX_STAGED_BYTES
        private val stores = mutableMapOf<File, ShareStore>()

        @Synchronized
        fun of(context: Context) =
            File(context.noBackupFilesDir, "shares").let { root ->
                stores.getOrPut(root) { ShareStore(root) }
            }

        // What process death does to this object.
        @Synchronized
        internal fun forgetMemory() = stores.clear()
    }
}

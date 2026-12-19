package com.kasem.receive_sharing_intent

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

// Match SharedImageNoteService's per-source limit before filling the cache.
private const val MAX_BYTES = 50 * 1024 * 1024

private const val MAX_NAME_BYTES = 200

// Null means the share carries literal text and needs no provider.
@Suppress("DEPRECATION") // Also works on Android < 33.
internal fun shareStreams(intent: Intent): List<Uri>? = when (intent.action) {
    Intent.ACTION_VIEW -> listOf(requireNotNull(intent.data))
    Intent.ACTION_SEND_MULTIPLE ->
        requireNotNull(intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)).toList()
    else -> {
        val stream = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        // Some apps add an empty stream to a text share.
        if (stream == null && !intent.hasExtra(Intent.EXTRA_TEXT)) {
            require(!intent.hasExtra(Intent.EXTRA_STREAM))
        }
        stream?.let(::listOf)
    }
}

// Providers that do not know a file report a generic type. The sender's type, even
// a wildcard such as image/*, then says more.
internal fun shareType(provided: String?, hint: String?): String? {
    val type = Intent.normalizeMimeType(provided)
    val sent = Intent.normalizeMimeType(hint)
    val generic = type == null || type == "application/octet-stream" || '*' in type
    return if (generic && sent != null && sent != "*/*") sent else type ?: sent
}

// Names are limited by encoded bytes, and the extension decides how text opens.
private fun shorten(name: String): String {
    val dot = name.lastIndexOf('.')
    val extension = if (dot > 0 && name.length - dot <= 12) name.substring(dot) else ""
    var stem = name.dropLast(extension.length).take(MAX_NAME_BYTES)
    while (stem.lastOrNull()?.isHighSurrogate() == true ||
        (stem + extension).toByteArray().size > MAX_NAME_BYTES
    ) stem = stem.dropLast(1)
    return stem + extension
}

internal fun readSharedText(intent: Intent): JSONArray {
    require(intent.type?.startsWith("text/") == true)
    val text = requireNotNull(intent.getCharSequenceExtra(Intent.EXTRA_TEXT))
    return JSONArray().put(JSONObject().put("type", "text")
        .put("path", text.toString()).put("mimeType", intent.type))
}

// Copies every stream into [batch]. Paths in the result are relative to it.
internal fun readShare(
    context: Context,
    read: ShareRead,
    streams: List<Uri>,
    store: ShareStore,
    batch: File,
): JSONArray {
    val intent = read.arrival.intent
    require(streams.isNotEmpty())
    val types = intent.getStringArrayExtra(Intent.EXTRA_MIME_TYPES)
    val media = JSONArray()
    streams.forEachIndexed { index, uri ->
        require(uri.scheme == "content" && !uri.authority.isNullOrEmpty())
        val resolver = context.contentResolver
        val hint = types?.getOrNull(index) ?: intent.type
        val mime = shareType(try {
            resolver.getType(uri)
        } catch (_: Exception) {
            null
        }, hint)
        read.progress()
        // Never convert document IDs to MediaStore paths or trust a
        // provider-supplied path. Metadata access can be denied separately.
        val name = try {
            val column = OpenableColumns.DISPLAY_NAME
            resolver.query(uri, arrayOf(column), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(it.getColumnIndexOrThrow(column)) else null
            }
        } catch (_: Exception) {
            null
        }
        read.progress()
        val safeName = name?.takeIf {
            it.isNotBlank() && it != "." && it != ".." &&
                it.none { c -> c == '/' || c == '\\' || c.isISOControl() }
        }?.let(::shorten) ?: if (mime == "text/markdown") "shared.md" else "shared"
        val dir = File(batch, index.toString())
        check(dir.mkdirs())
        val target = File(dir, safeName)
        requireNotNull(resolver.openInputStream(uri)).use { input ->
            read.progress()
            target.outputStream().use { output ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                var total = 0
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    total += count
                    if (total > MAX_BYTES) throw ShareRejected("too_large")
                    require(count > 0)
                    read.progress()
                    store.reserve(batch, count)
                    output.write(buffer, 0, count)
                }
            }
        }
        // A stream containing text is a file, not a literal note body.
        val type = if (mime?.startsWith("image/") == true) "image" else "file"
        media.put(JSONObject().put("type", type).put("path", "$index/$safeName").put("mimeType", mime))
    }
    return media
}

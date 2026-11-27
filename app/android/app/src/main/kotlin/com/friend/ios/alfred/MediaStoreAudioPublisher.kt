package com.friend.ios.alfred

import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import androidx.annotation.RequiresApi
import java.io.File
import java.io.InputStream

/** Publishes WAVs into the shared Recordings/OMI/ audio collection, owned by [ownerPackage]. */
@RequiresApi(31)
class MediaStoreAudioPublisher(private val resolver: ContentResolver, private val ownerPackage: String) {
    private val collection: Uri = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    fun publish(src: File, displayName: String): String = publish({ src.inputStream() }, displayName)

    fun publish(open: () -> InputStream, displayName: String): String {
        if (isPublished(displayName)) return "alreadyPublished"
        // A leftover pending row would make MediaStore rename ours to "<name> (1).wav".
        deleteIds(ids(PENDING + " AND " + NAME, displayName))
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.MIME_TYPE, "audio/x-wav")
            put(MediaStore.MediaColumns.RELATIVE_PATH, RELATIVE_PATH)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val row = resolver.insert(collection, values) ?: throw IllegalStateException("MediaStore insert returned null")
        try {
            val pfd = resolver.openFileDescriptor(row, "w") ?: throw IllegalStateException("openFileDescriptor returned null")
            ParcelFileDescriptor.AutoCloseOutputStream(pfd).use { out ->
                open().use { it.copyTo(out) }
                out.flush()
                out.fd.sync()
            }
            val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            if (resolver.update(row, done, null, null) != 1) throw IllegalStateException("MediaStore publish update failed")
        } catch (e: Throwable) {
            try { resolver.delete(row, null, null) } catch (_: Throwable) {}
            throw e
        }
        return "published"
    }

    fun isPublished(displayName: String): Boolean = ids(PUBLISHED + " AND " + NAME, displayName).isNotEmpty()

    fun deletePending(): Int = deleteIds(ids(PENDING))

    private fun ids(extraSelection: String, vararg extraArgs: String): List<Long> {
        val args = Bundle().apply {
            putString(ContentResolver.QUERY_ARG_SQL_SELECTION, "$OWNER AND $PATH AND $extraSelection")
            putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(ownerPackage, RELATIVE_PATH, *extraArgs))
            putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
        }
        val out = mutableListOf<Long>()
        resolver.query(collection, arrayOf(MediaStore.MediaColumns._ID), args, null)?.use {
            while (it.moveToNext()) out += it.getLong(0)
        }
        return out
    }

    private fun deleteIds(ids: List<Long>): Int =
        ids.sumOf { resolver.delete(ContentUris.withAppendedId(collection, it), null, null) }

    private companion object {
        const val RELATIVE_PATH = "Recordings/OMI/"
        const val OWNER = "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=?"
        const val PATH = "${MediaStore.MediaColumns.RELATIVE_PATH}=?"
        const val NAME = "${MediaStore.MediaColumns.DISPLAY_NAME}=?"
        const val PENDING = "${MediaStore.MediaColumns.IS_PENDING}=1"
        const val PUBLISHED = "${MediaStore.MediaColumns.IS_PENDING}=0"
    }
}

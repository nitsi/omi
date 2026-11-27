package com.friend.ios.alfred

import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import java.io.IOException
import java.io.InputStream
import java.util.UUID

class MediaStoreAudioPublisherTest {
    private lateinit var context: Context
    private lateinit var resolver: ContentResolver
    private lateinit var publisher: MediaStoreAudioPublisher
    private val stems = mutableListOf<String>()
    private val uri = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    @Before
    fun setUp() {
        assumeTrue(Build.VERSION.SDK_INT >= 31)
        context = InstrumentationRegistry.getInstrumentation().targetContext
        resolver = context.contentResolver
        publisher = MediaStoreAudioPublisher(resolver, context.packageName)
    }

    @After
    fun tearDown() {
        if (Build.VERSION.SDK_INT < 31) return
        for (stem in stems) rows(stem).forEach { (id, _) ->
            resolver.delete(android.content.ContentUris.withAppendedId(uri, id), null)
        }
    }

    private fun newName(): String {
        val stem = "omi_test_" + UUID.randomUUID().toString().replace("-", "")
        stems += stem
        return "$stem.wav"
    }

    private fun bytes(n: Int = 64 * 1024) = ByteArray(n) { (it % 251).toByte() }

    /** All our rows whose name starts with [stem] (catches " (1)" renames), pending included: id -> isPending. */
    private fun rows(stem: String): List<Pair<Long, Int>> {
        val args = Bundle().apply {
            putString(ContentResolver.QUERY_ARG_SQL_SELECTION,
                "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=? AND ${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?")
            putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(context.packageName, "$stem%"))
            putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
        }
        val out = mutableListOf<Pair<Long, Int>>()
        resolver.query(uri, arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.IS_PENDING), args, null)?.use {
            while (it.moveToNext()) out += it.getLong(0) to it.getInt(1)
        }
        return out
    }

    private fun stemOf(name: String) = name.removeSuffix(".wav")

    private fun insertPending(name: String) {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, "audio/x-wav")
            put(MediaStore.MediaColumns.RELATIVE_PATH, "Recordings/OMI/")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val row = resolver.insert(uri, values)!!
        resolver.openOutputStream(row)!!.use { it.write(bytes(16)) }
    }

    @Test
    fun publishCreatesOnePublishedRow() {
        val name = newName()
        assertEquals("published", publisher.publish({ bytes().inputStream() }, name))
        assertEquals(listOf(0), rows(stemOf(name)).map { it.second })
        assertTrue(publisher.isPublished(name))
    }

    @Test
    fun publishTwiceReturnsAlreadyPublishedAndNoDuplicate() {
        val name = newName()
        assertEquals("published", publisher.publish({ bytes().inputStream() }, name))
        assertEquals("alreadyPublished", publisher.publish({ bytes().inputStream() }, name))
        // LIKE "<stem>%" would also match "<stem> (1).wav".
        assertEquals(1, rows(stemOf(name)).size)
    }

    @Test
    fun distinctNamesArePublishedIndependently() {
        val a = newName()
        val b = newName()
        assertEquals("published", publisher.publish({ bytes().inputStream() }, a))
        assertFalse(publisher.isPublished(b))
        assertEquals("published", publisher.publish({ bytes().inputStream() }, b))
        assertEquals(listOf(0), rows(stemOf(b)).map { it.second })
    }

    @Test
    fun pendingRowIsReplacedByPublish() {
        val name = newName()
        insertPending(name)
        assertFalse(publisher.isPublished(name))
        assertEquals("published", publisher.publish({ bytes().inputStream() }, name))
        assertEquals(listOf(0), rows(stemOf(name)).map { it.second })
    }

    @Test
    fun deletePendingRemovesOnlyPending() {
        val published = newName()
        val pending = newName()
        publisher.publish({ bytes().inputStream() }, published)
        insertPending(pending)
        assertTrue(publisher.deletePending() >= 1)
        assertEquals(0, rows(stemOf(pending)).size)
        assertEquals(listOf(0), rows(stemOf(published)).map { it.second })
    }

    @Test
    fun failedCopyLeavesNoRow() {
        val name = newName()
        val failing = object : InputStream() {
            private var served = 0
            override fun read(): Int = throw IOException("unused")
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                if (served > 0) throw IOException("boom after first chunk")
                served = len
                return len
            }
        }
        try {
            publisher.publish({ failing }, name)
            fail("expected publish to throw")
        } catch (e: IOException) {
            assertEquals("boom after first chunk", e.message)
        }
        assertEquals(0, rows(stemOf(name)).size)
    }
}

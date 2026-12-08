package com.blimp.app

import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/**
 * Saves [bytes] as this file without risking it in a crash. Writing over a
 * file means the phone dying or the app being closed midway can leave it cut
 * short or empty, and a saved result like that is trusted from then on (a
 * wrong waveform, a missing hi-res badge). So the bytes go into a file beside
 * it, are made sure of on the storage, then swapped in, which happens all at
 * once. A crash can leave the new file behind, ending in `.tmp`; it does no
 * harm.
 */
fun File.writeSafely(bytes: ByteArray) {
    // One of its own per thread, so two saves of the same file at once don't
    // write into each other.
    val temp = File(parentFile, "$name.${Thread.currentThread().id}.tmp")
    try {
        FileOutputStream(temp).use { out ->
            out.write(bytes)
            out.fd.sync()
        }
        if (!temp.renameTo(this)) throw IOException("Couldn't save $name")
    } catch (e: Exception) {
        temp.delete()
        throw e
    }
}

/** [writeSafely] for text. */
fun File.writeTextSafely(text: String) = writeSafely(text.toByteArray())

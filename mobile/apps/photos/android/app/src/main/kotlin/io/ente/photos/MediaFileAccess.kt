package io.ente.photos

import android.content.ContentUris
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.media.MediaScannerConnection
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Executors

/** Offline fork: MediaStore access of the "Convert to JPG and MP4" tool. */
class MediaFileAccess(private val context: Context) : MethodChannel.MethodCallHandler {
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "list" ->
                executor.execute {
                    try {
                        val items = list(video = false) + list(video = true)
                        main.post { result.success(items) }
                    } catch (e: Throwable) {
                        main.post { result.error("list", e.toString(), null) }
                    }
                }
            "decode" ->
                executor.execute {
                    try {
                        val picture =
                            decode(
                                call.argument<String>("path")!!,
                                call.argument<Int>("side")!!,
                            )
                        main.post { result.success(picture) }
                    } catch (e: Throwable) {
                        main.post { result.error("decode", e.toString(), null) }
                    }
                }
            "scan" -> scan(call.argument<String>("path")!!, result)
            "freeBytes" ->
                try {
                    result.success(StatFs(call.argument<String>("folder")!!).availableBytes)
                } catch (e: Throwable) {
                    result.error("freeBytes", e.toString(), null)
                }
            else -> result.notImplemented()
        }
    }

    private fun list(video: Boolean): List<Map<String, Any>> {
        val uri =
            if (video) {
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            }
        val columns =
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DATA,
                MediaStore.MediaColumns.DATE_TAKEN,
                MediaStore.MediaColumns.DATE_MODIFIED,
            )
        val items = ArrayList<Map<String, Any>>()
        val cursor =
            context.contentResolver.query(uri, columns, null, null, null)
                ?: throw IllegalStateException("MediaStore gave no list")
        cursor.use {
            while (it.moveToNext()) {
                val path = it.getString(1) ?: continue
                val taken = it.getLong(2)
                items.add(
                    mapOf(
                        "id" to it.getLong(0).toString(),
                        "path" to path,
                        "video" to video,
                        "timeMs" to if (taken > 0) taken else it.getLong(3) * 1000,
                    ),
                )
            }
        }
        return items
    }

    /**
     * The upright picture in sRGB, scaled to [side] x [side], with the size of
     * the full picture. A cut file gives an error, not a partial picture.
     */
    private fun decode(path: String, side: Int): Map<String, Any> {
        var width = 0
        var height = 0
        val bitmap =
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(File(path))) { decoder, info, _ ->
                width = info.size.width
                height = info.size.height
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
                decoder.setTargetSize(side, side)
            }
        val argb =
            if (bitmap.config == Bitmap.Config.ARGB_8888) {
                bitmap
            } else {
                bitmap.copy(Bitmap.Config.ARGB_8888, false)
            }
        val bytes = ByteArray(argb.byteCount)
        argb.copyPixelsToBuffer(ByteBuffer.wrap(bytes))
        return mapOf("width" to width, "height" to height, "rgba" to bytes)
    }

    /** Reads the file into MediaStore again. The reply is its ID, or null. */
    private fun scan(path: String, result: MethodChannel.Result) {
        MediaScannerConnection.scanFile(context, arrayOf(path), null) { _, uri ->
            val id = uri?.let { runCatching { ContentUris.parseId(it) }.getOrNull() }
            main.post { result.success(id?.toString()) }
        }
    }

    companion object {
        fun register(context: Context, messenger: BinaryMessenger) {
            MethodChannel(messenger, "io.ente.photos/media_file_access")
                .setMethodCallHandler(MediaFileAccess(context.applicationContext))
        }
    }
}

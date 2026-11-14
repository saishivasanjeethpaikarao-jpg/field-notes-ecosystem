package ai.arena.fieldnotes.pdf

import android.content.Context
import java.io.File

/** Same path validation used by the app channel and the native regression tests. */
object NativePdfExport {
    @JvmStatic
    fun create(context: Context, path: String, text: String, photos: List<Map<String,String>>, fontPrefix: String = "flutter_assets/assets/fonts/"): String {
        val file = File(path).canonicalFile
        require(file.path.startsWith(context.cacheDir.canonicalPath + File.separator)) { "PDF_OUTPUT_PATH" }
        require(photos.size <= 100) { "PDF_PHOTO_LIMIT" }
        for (photo in photos) {
            val source = File(photo["path"] ?: error("PDF_PHOTO_MISSING")).canonicalFile
            val owned = source.path.startsWith(context.filesDir.canonicalPath + File.separator) ||
                source.path.startsWith(File(context.applicationInfo.dataDir, "app_flutter").canonicalPath + File.separator)
            require(owned && source.isFile && source.length() <= 25L * 1024 * 1024) { "PDF_PHOTO_UNAVAILABLE" }
        }
        require(file.parentFile?.isDirectory == true || file.parentFile?.mkdirs() == true) { "PDF_OUTPUT_FOLDER" }
        try {
            NativePdfWriter.writePdf(context, file, text, fontPrefix, photos)
            require(file.isFile && file.length() > 5) { "PDF_EMPTY" }
            return file.path
        } catch (e: Exception) {
            file.delete() // Never return an incomplete document.
            throw e
        }
    }
}

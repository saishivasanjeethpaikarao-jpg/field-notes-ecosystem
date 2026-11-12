package ai.arena.fieldnotes

import android.graphics.Color
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.text.Layout
import android.text.SpannableString
import android.text.StaticLayout
import android.text.TextPaint
import android.text.style.TypefaceSpan
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "ai.arena.fieldnotes/documents")
            .setMethodCallHandler { call, result ->
                if (call.method != "writePdf") { result.notImplemented(); return@setMethodCallHandler }
                try {
                    val path = call.argument<String>("path") ?: error("Missing output path")
                    val text = call.argument<String>("text") ?: error("Missing document text")
                    // Only app-owned temporary output is accepted, never arbitrary paths.
                    val file = File(path).canonicalFile
                    require(file.path.startsWith(cacheDir.canonicalPath + File.separator))
                    ai.arena.fieldnotes.pdf.NativePdfWriter.writePdf(this, file, text, "flutter_assets/assets/fonts/")
                    result.success(file.path)
                } catch (e: Exception) {
                    result.error("PDF_EXPORT", "Could not create PDF. Your notes are unchanged.", null)
                }
            }
    }

}

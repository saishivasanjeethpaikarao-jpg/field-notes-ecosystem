package ai.arena.fieldnotes

import android.location.Address
import android.os.Build
import android.location.Geocoder
import java.util.Locale
import java.util.concurrent.Executors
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
        MethodChannel(engine.dartExecutor.binaryMessenger, "ai.arena.fieldnotes/location")
            .setMethodCallHandler { call, result ->
                if (call.method != "placeName") { result.notImplemented(); return@setMethodCallHandler }
                val lat = call.argument<Double>("latitude")
                val lon = call.argument<Double>("longitude")
                if (lat == null || lon == null || !lat.isFinite() || !lon.isFinite() || lat !in -90.0..90.0 || lon !in -180.0..180.0 || !Geocoder.isPresent()) {
                    result.success(""); return@setMethodCallHandler
                }
                // System geocoder may use the phone's configured network provider.
                // No custom third-party endpoint and no GPS tracking.
                fun place(address: Address?): String = listOfNotNull(address?.subLocality, address?.locality, address?.subAdminArea, address?.adminArea)
                    .map { it.trim() }.filter { it.isNotEmpty() }.distinct().joinToString(", ")
                val geocoder = Geocoder(this, Locale.getDefault())
                if (Build.VERSION.SDK_INT >= 33) {
                    try { geocoder.getFromLocation(lat, lon, 1, object : Geocoder.GeocodeListener {
                        override fun onGeocode(addresses: MutableList<Address>) { runOnUiThread { result.success(place(addresses.firstOrNull())) } }
                        override fun onError(errorMessage: String?) { runOnUiThread { result.success("") } }
                    }) } catch (_: Exception) { result.success("") }
                } else {
                    val executor = Executors.newSingleThreadExecutor()
                    executor.execute {
                        val name = try {
                            @Suppress("DEPRECATION")
                            val address = geocoder.getFromLocation(lat, lon, 1)?.firstOrNull()
                            place(address)
                        } catch (_: Exception) { "" }
                        runOnUiThread { result.success(name) }
                        executor.shutdown()
                    }
                }
            }
        MethodChannel(engine.dartExecutor.binaryMessenger, "ai.arena.fieldnotes/documents")
            .setMethodCallHandler { call, result ->
                if (call.method != "writePdf") { result.notImplemented(); return@setMethodCallHandler }
                val path = call.argument<String>("path")
                val text = call.argument<String>("text")
                val photos = call.argument<List<Map<String,String>>>("photos") ?: emptyList()
                if (path == null || text == null) {
                    result.error("PDF_INPUT", "PDF document content is unavailable. Your notes are unchanged.", null)
                    return@setMethodCallHandler
                }
                // Long documents and photo pages must not block recording UI.
                val executor = Executors.newSingleThreadExecutor()
                executor.execute {
                    try {
                        val output = ai.arena.fieldnotes.pdf.NativePdfExport.create(this, path, text, photos)
                        runOnUiThread { result.success(output) }
                    } catch (e: Exception) {
                        val category = when {
                            e.message?.contains("PDF_PHOTO") == true -> "PDF_PHOTO_UNAVAILABLE"
                            e.message?.contains("PDF_OUTPUT") == true -> "PDF_OUTPUT_UNAVAILABLE"
                            e.message?.contains("Font asset") == true -> "PDF_FONT_UNAVAILABLE"
                            else -> "PDF_CREATE_FAILED"
                        }
                        runOnUiThread { result.error(category, "Could not create PDF ($category). Your notes are unchanged.", null) }
                    } finally { executor.shutdown() }
                }
            }
    }

}

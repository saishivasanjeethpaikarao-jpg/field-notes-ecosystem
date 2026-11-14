package ai.arena.fieldnotes.pdf

import android.graphics.BitmapFactory
import android.graphics.RectF
import android.graphics.Paint
import kotlin.math.min
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.text.Layout
import android.text.SpannableString
import android.text.StaticLayout
import android.text.TextPaint
import android.text.style.TypefaceSpan
import java.io.File

object NativePdfWriter {
    @JvmStatic
    @JvmOverloads
    fun writePdf(context: android.content.Context, file: File, text: String, fontPrefix: String, photos: List<Map<String,String>> = emptyList()) {
        val latin = Typeface.createFromAsset(context.assets, fontPrefix + "NotoSans-Regular.ttf")
        val telugu = Typeface.createFromAsset(context.assets, fontPrefix + "NotoSansTelugu-Regular.ttf")
        val hindi = Typeface.createFromAsset(context.assets, fontPrefix + "NotoSansDevanagari-Regular.ttf")
        val styled = SpannableString(text)
        // Android's text layout shapes complete script runs, including conjuncts.
        var start = 0
        while (start < text.length) {
            val kind = script(text[start])
            var end = start + 1
            while (end < text.length && script(text[end]) == kind) end++
            val face = if (kind == 1) telugu else if (kind == 2) hindi else latin
            styled.setSpan(FontSpan(face), start, end, 0)
            start = end
        }
        val paint = TextPaint(TextPaint.ANTI_ALIAS_FLAG).apply { textSize = 11f; color = Color.rgb(37,31,33); typeface = latin }
        val width = 499
        val layout = StaticLayout.Builder.obtain(styled, 0, styled.length, paint, width)
            .setAlignment(Layout.Alignment.ALIGN_NORMAL).setLineSpacing(4f, 1f).setIncludePad(true).build()
        val pdf = PdfDocument()
        try {
            var first = 0
            var pageNumber = 1
            while (first < layout.lineCount) {
                val top = layout.getLineTop(first)
                var last = first + 1
                while (last < layout.lineCount && layout.getLineBottom(last) - top <= 730) last++
                val bottom = layout.getLineBottom(last - 1)
                val page = pdf.startPage(PdfDocument.PageInfo.Builder(595, 842, pageNumber).create())
                page.canvas.save()
                page.canvas.translate(48f, 48f - top)
                page.canvas.clipRect(0, top, width, bottom)
                layout.draw(page.canvas)
                page.canvas.restore()
                page.canvas.drawText("Field Notes  |  $pageNumber", 48f, 813f, paint)
                pdf.finishPage(page)
                first = last
                pageNumber++
            }
            for (photo in photos) {
                val path = photo["path"] ?: error("Missing image")
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(path, bounds)
                require(bounds.outWidth in 1..2048 && bounds.outHeight in 1..2048)
                val bitmap = BitmapFactory.decodeFile(path) ?: error("Unreadable image")
                try {
                    val page = pdf.startPage(PdfDocument.PageInfo.Builder(595,842,pageNumber).create())
                    val title = (photo["label"] ?: "Field photo") + if (photo["caption"].isNullOrEmpty()) "" else "\n" + photo["caption"]
                    val header = StaticLayout.Builder.obtain(title,0,title.length,paint,width).setMaxLines(5).setEllipsize(android.text.TextUtils.TruncateAt.END).build()
                    page.canvas.save();page.canvas.translate(48f,48f);header.draw(page.canvas);page.canvas.restore()
                    val top = 64f + header.height
                    val scale = min(width.toFloat()/bitmap.width,(790f-top)/bitmap.height)
                    val left = 48f + (width-bitmap.width*scale)/2f
                    page.canvas.drawBitmap(bitmap,null,RectF(left,top,left+bitmap.width*scale,top+bitmap.height*scale),Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG))
                    page.canvas.drawText("Field Notes  |  $pageNumber",48f,813f,paint)
                    pdf.finishPage(page);pageNumber++
                } finally { bitmap.recycle() }
            }
            file.outputStream().use { pdf.writeTo(it) }
        } finally { pdf.close() }
    }
    private fun script(c: Char): Int = if (c.code in 0x0C00..0x0C7F) 1 else if (c.code in 0x0900..0x097F) 2 else 0
    private class FontSpan(private val face: Typeface) : android.text.style.MetricAffectingSpan() {
        override fun updateDrawState(paint: TextPaint) { paint.typeface = face }
        override fun updateMeasureState(paint: TextPaint) { paint.typeface = face }
    }
}

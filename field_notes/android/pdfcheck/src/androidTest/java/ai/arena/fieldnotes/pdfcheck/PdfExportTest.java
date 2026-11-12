package ai.arena.fieldnotes.pdfcheck;
import android.test.InstrumentationTestCase;
import android.graphics.pdf.PdfRenderer;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.os.ParcelFileDescriptor;
import java.io.File;
import java.io.FileOutputStream;
import ai.arena.fieldnotes.pdf.NativePdfWriter;

public class PdfExportTest extends InstrumentationTestCase {
    private String repeat(String s,int n) { StringBuilder b=new StringBuilder(); for(int i=0;i<n;i++) b.append(s); return b.toString(); }

    public void testMixedScriptPdfAndPagination() throws Exception {
        android.content.Context context = getInstrumentation().getTargetContext();
        String sample = "FIELD NOTES\n12 November 2026, 2:00 PM IST\n\nDraft summary (check against transcript)\nCheck irrigation.\n\nTranscript (edited)\nPerson 1: పంట ఆరోగ్యంగా ఉంది.\nPerson 2: फसल की जाँच करें।\nEnglish: Check crop & water.\n\nOriginal transcript (unchanged)\nPerson 1: పంట\nPerson 2: फसल\n\nAdded details\nGroundnut field - leaf spot check.\n";
        File pdf = new File(context.getFilesDir(), "native-mixed.pdf");
        NativePdfWriter.writePdf(context, pdf, sample, "fonts/");
        assertTrue(pdf.length() > 4000);
        ParcelFileDescriptor fd = ParcelFileDescriptor.open(pdf, ParcelFileDescriptor.MODE_READ_ONLY);
        PdfRenderer renderer = new PdfRenderer(fd);
        assertEquals(1, renderer.getPageCount());
        PdfRenderer.Page page = renderer.openPage(0);
        Bitmap bitmap = Bitmap.createBitmap(page.getWidth(), page.getHeight(), Bitmap.Config.ARGB_8888);
        bitmap.eraseColor(Color.WHITE);
        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY);
        try(FileOutputStream out = new FileOutputStream(new File(context.getFilesDir(), "native-mixed.png"))) { bitmap.compress(Bitmap.CompressFormat.PNG,100,out); }
        page.close();renderer.close();fd.close();bitmap.recycle();
        android.graphics.drawable.Drawable icon = context.getResources().getDrawable(context.getResources().getIdentifier("field_notes", "mipmap", context.getPackageName()), null);
        assertTrue(icon instanceof android.graphics.drawable.AdaptiveIconDrawable);
        Bitmap iconBitmap = Bitmap.createBitmap(432,432,Bitmap.Config.ARGB_8888);
        icon.setBounds(0,0,432,432);icon.draw(new android.graphics.Canvas(iconBitmap));
        try(FileOutputStream out = new FileOutputStream(new File(context.getFilesDir(),"native-launcher.png"))) { iconBitmap.compress(Bitmap.CompressFormat.PNG,100,out); }
        iconBitmap.recycle();
        File longPdf = new File(context.getFilesDir(), "native-long.pdf");
        NativePdfWriter.writePdf(context,longPdf,repeat(sample,12),"fonts/");
        fd=ParcelFileDescriptor.open(longPdf,ParcelFileDescriptor.MODE_READ_ONLY);
        renderer=new PdfRenderer(fd);assertTrue(renderer.getPageCount() >= 4);renderer.close();fd.close();
    }
}

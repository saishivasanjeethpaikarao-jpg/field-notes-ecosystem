package ai.arena.fieldnotes.pdfcheck;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import org.junit.Test;
import org.junit.runner.RunWith;
import static org.junit.Assert.*;
import android.graphics.pdf.PdfRenderer;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.os.ParcelFileDescriptor;
import java.io.File;
import java.io.FileOutputStream;
import ai.arena.fieldnotes.pdf.NativePdfWriter;
import ai.arena.fieldnotes.pdf.NativePdfExport;

@RunWith(AndroidJUnit4.class)
public class PdfExportTest {
    private String repeat(String s,int n) { StringBuilder b=new StringBuilder(); for(int i=0;i<n;i++) b.append(s); return b.toString(); }

    @Test
    public void testRealExportBoundaryCacheAndPhotos() throws Exception {
        android.content.Context c=InstrumentationRegistry.getInstrumentation().getTargetContext();
        File f=new File(c.getCacheDir(),"exports/channel-export.pdf");
        String result=NativePdfExport.create(c,f.getPath(),"NOTES\nFindings: Leaf spots reported, no diagnosis.\nపత్తి ఆకులు\nफसल की जाँच",java.util.Collections.emptyList(),"fonts/");
        assertEquals(f.getCanonicalPath(),result);assertTrue(f.length()>1000);
        ParcelFileDescriptor fd=ParcelFileDescriptor.open(f,ParcelFileDescriptor.MODE_READ_ONLY);
        PdfRenderer r=new PdfRenderer(fd);assertEquals(1,r.getPageCount());r.close();fd.close();
    }
    @Test
    public void testExportBoundaryRejectsOutsideCacheAndMissingPhoto() throws Exception {
        android.content.Context c=InstrumentationRegistry.getInstrumentation().getTargetContext();
        try { NativePdfExport.create(c,new File(c.getFilesDir(),"not-cache.pdf").getPath(),"test",java.util.Collections.emptyList(),"fonts/");fail("must reject"); }
        catch(IllegalArgumentException expected){assertEquals("PDF_OUTPUT_PATH",expected.getMessage());}
        java.util.Map<String,String> photo=new java.util.HashMap<>();photo.put("path",new File(c.getFilesDir(),"missing-photo.png").getPath());
        File f=new File(c.getCacheDir(),"missing-photo.pdf");
        try { NativePdfExport.create(c,f.getPath(),"test",java.util.Collections.singletonList(photo),"fonts/");fail("must reject"); }
        catch(IllegalArgumentException expected){assertEquals("PDF_PHOTO_UNAVAILABLE",expected.getMessage());}
        assertFalse(f.exists());
    }
    @Test
    public void testAttachedImagePage() throws Exception {
        android.content.Context context=InstrumentationRegistry.getInstrumentation().getTargetContext();
        Bitmap source=Bitmap.createBitmap(300,200,Bitmap.Config.ARGB_8888);source.eraseColor(Color.rgb(38,115,70));
        File photo=new File(context.getFilesDir(),"test-photo.png");try(FileOutputStream out=new FileOutputStream(photo)){source.compress(Bitmap.CompressFormat.PNG,100,out);}source.recycle();
        java.util.Map<String,String> image=new java.util.HashMap<>();image.put("path",photo.getPath());image.put("label","Field visit | Photo 1");image.put("caption","Sample photo");
        File pdf=new File(context.getFilesDir(),"native-photo.pdf");NativePdfWriter.writePdf(context,pdf,"FIELD NOTES\nPhoto attached below.","fonts/",java.util.Collections.singletonList(image));
        ParcelFileDescriptor fd=ParcelFileDescriptor.open(pdf,ParcelFileDescriptor.MODE_READ_ONLY);PdfRenderer renderer=new PdfRenderer(fd);assertEquals(2,renderer.getPageCount());
        PdfRenderer.Page page=renderer.openPage(1);Bitmap rendered=Bitmap.createBitmap(page.getWidth(),page.getHeight(),Bitmap.Config.ARGB_8888);rendered.eraseColor(Color.WHITE);page.render(rendered,null,null,PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY);
        int center=rendered.getPixel(297,400);assertTrue(Color.green(center)>Color.red(center)+40);
        try(FileOutputStream out=new FileOutputStream(new File(context.getFilesDir(),"native-photo.png"))){rendered.compress(Bitmap.CompressFormat.PNG,100,out);}rendered.recycle();page.close();renderer.close();fd.close();
    }
    @Test
    public void testMixedScriptPdfAndPagination() throws Exception {
        android.content.Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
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

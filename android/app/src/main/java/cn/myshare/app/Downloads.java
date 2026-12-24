package cn.myshare.app;

import android.content.*;
import android.net.Uri;
import android.os.Environment;
import android.os.StatFs;
import android.provider.DocumentsContract;
import android.provider.MediaStore;
import android.webkit.MimeTypeMap;
import cn.myshare.core.Wire;
import java.io.*;
import java.util.Locale;
import static android.provider.MediaStore.MediaColumns.*;

final class Downloads implements Wire.Sink {
    private static final String FOLDER="MyShare";
    static final String DIRECTORY=Environment.DIRECTORY_DOWNLOADS+"/"+FOLDER;

    static Uri directoryUri() {
        // The Android document provider resolves this ID on the primary shared volume.
        return DocumentsContract.buildDocumentUri("com.android.externalstorage.documents","primary:"+DIRECTORY);
    }

    static void prepareDirectory() {
        // Before the first transfer some Android versions restrict direct directory creation.
        // MediaStore still creates the target on receipt. Do not gate opening on File.exists().
        try {
            File parent=Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS);
            new File(parent,FOLDER).mkdirs();
        } catch(SecurityException ignored) {}
    }

    private final ContentResolver resolver;
    private Uri uri;
    private String mimeType="application/octet-stream";

    Downloads(ContentResolver resolver) { this.resolver=resolver; }

    Uri savedUri() { return uri; }
    String savedMime() { return mimeType; }

    public void checkSpace(long requiredBytes) throws IOException {
        try {
            File dir=Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS);
            if(dir!=null && dir.exists()) {
                long available=new StatFs(dir.getAbsolutePath()).getAvailableBytes();
                if(!Wire.hasEnoughSpace(available,requiredBytes)) {
                    throw new IOException("本机可用存储空间不足（需预留 1 GB 以上）");
                }
            }
        } catch(IllegalArgumentException ignored) {}
    }

    public OutputStream open(String name) throws IOException {
        int dot=name.lastIndexOf('.');
        String ext=(dot>0 && dot<name.length()-1)?name.substring(dot+1).toLowerCase(Locale.ROOT):"";
        String mime=ext.isEmpty()?null:MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
        mimeType=mime==null?"application/octet-stream":mime;
        ContentValues v=new ContentValues();
        v.put(DISPLAY_NAME,name);
        v.put(MIME_TYPE,mimeType);
        v.put(RELATIVE_PATH,DIRECTORY+"/");
        v.put(IS_PENDING,1);
        uri=resolver.insert(MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),v);
        if(uri==null) throw new IOException("无法创建下载文件");
        OutputStream out=resolver.openOutputStream(uri,"w");
        if(out==null) throw new IOException("无法写入下载目录");
        return out;
    }
    public void commit() throws IOException {
        ContentValues v=new ContentValues();
        v.put(IS_PENDING,0);
        if(resolver.update(uri,v,null,null)!=1) throw new IOException("保存失败");
    }
    public void abort() {
        if(uri!=null) try { resolver.delete(uri,null,null); } catch(RuntimeException ignored) {}
    }
}

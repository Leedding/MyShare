package cn.myshare.app;

import android.app.*;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.provider.OpenableColumns;
import cn.myshare.core.Wire;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;

public final class LinkService extends Service {
    private static final String CHANNEL="link";
    static volatile boolean active,online;
    static volatile String last="";
    static volatile TransferState sending,receiving;
    static final String STOP="cn.myshare.app.STOP";
    private final ExecutorService downloads=Executors.newSingleThreadExecutor();
    private final ExecutorService uploads=Executors.newSingleThreadExecutor();
    private final Handler main=new Handler(Looper.getMainLooper());
    private final Object guard=new Object();
    private volatile boolean stopped;
    private Wire watch,upload;
    private NotificationManager notifications;
    private long lastUpdate;

    public IBinder onBind(Intent i) { return null; }
    public void onCreate() {
        super.onCreate();
        notifications=getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL,"局域网连接",NotificationManager.IMPORTANCE_LOW));
        active=true;
        startForeground(1,notification());
        downloads.execute(this::watchLoop);
    }
    private Notification notification() {
        PendingIntent open=PendingIntent.getActivity(this,0,new Intent(this,MainActivity.class),PendingIntent.FLAG_IMMUTABLE);
        PendingIntent stop=PendingIntent.getService(this,1,new Intent(this,LinkService.class).setAction(STOP),PendingIntent.FLAG_IMMUTABLE);
        Notification.Builder builder=new Notification.Builder(this,CHANNEL).setSmallIcon(R.drawable.transfer)
                .setOngoing(true).setOnlyAlertOnce(true).setContentIntent(open)
                .addAction(new Notification.Action.Builder(null,"停止",stop).build());
        TransferState up=sending,down=receiving;
        TransferState current=up!=null && up.stage!=TransferState.Stage.COMPLETE ? up : down!=null ? down : up;
        if(current!=null) {
            builder.setContentTitle(current.title).setContentText(current.detail)
                    .setProgress(100,Math.max(0,current.percent),current.percent<0);
            if(up!=null && down!=null) builder.setStyle(new Notification.BigTextStyle()
                    .bigText(up.title+"\n"+up.detail+"\n"+down.title+"\n"+down.detail));
        } else {
            builder.setContentTitle(online?"MyShare  ·  已连接 Mac":"MyShare  ·  正在连接 Mac")
                    .setContentText(last.isEmpty()?"文件保存至 Download/MyShare":last);
        }
        return builder.build();
    }
    private synchronized void refresh(boolean force) {
        if(stopped) return;
        long now=SystemClock.elapsedRealtime();
        if(force || now-lastUpdate>=500) {
            lastUpdate=now;
            notifications.notify(1,notification());
        }
    }
    public int onStartCommand(Intent i,int flags,int id) {
        if(!Peer.paired(this) || (i!=null && STOP.equals(i.getAction()))) {
            if(i!=null && STOP.equals(i.getAction())) Peer.prefs(this).edit().putBoolean("enabled",false).apply();
            stopSelf(); return START_NOT_STICKY;
        }
        if(i!=null && i.getClipData()!=null) {
            ClipData clip=i.getClipData();
            ArrayList<Uri> batch=new ArrayList<>();
            for(int j=0;j<clip.getItemCount();j++) {
                Uri u=clip.getItemAt(j).getUri();
                if(u!=null && "content".equals(u.getScheme())) batch.add(u);
            }
            if(!batch.isEmpty()) uploads.execute(()->sendBatch(batch));
        }
        return START_STICKY;
    }

    private final class Meter implements Wire.Progress {
        final boolean outgoing;
        final Wire.Batch batch;
        String name;
        long previous=-1;
        TransferState value;
        Meter(boolean outgoing,Wire.Batch batch,String name) {
            this.outgoing=outgoing; this.batch=batch; this.name=name;
        }
        public void started(String name,long size) {
            this.name=name;
            update(0,size);
        }
        public void update(long bytes,long size) {
            long now=SystemClock.elapsedRealtime();
            if(previous>=0 && now-previous<100) return;
            previous=now;
            publish(bytes,size,TransferState.Stage.MOVING);
        }
        public void finishing(long bytes,long size) {
            publish(bytes,size,TransferState.Stage.SAVING);
        }
        void complete() {
            if(value!=null) publish(value.bytes,value.size,TransferState.Stage.COMPLETE);
        }
        void publish(long bytes,long size,TransferState.Stage stage) {
            TransferState snapshot=new TransferState(outgoing,batch,name,bytes,size,stage);
            synchronized(guard) {
                if(stopped) return;
                value=snapshot;
                if(outgoing) sending=snapshot; else receiving=snapshot;
            }
            refresh(false);
            if(stage==TransferState.Stage.COMPLETE) {
                main.postDelayed(()->{
                    if(stopped) return;
                    if(outgoing && sending==snapshot) sending=null;
                    else if(!outgoing && receiving==snapshot) receiving=null;
                    else return;
                    refresh(true);
                },1800);
            }
        }
    }

    private void watchLoop() {
        int delay=2;
        while(!stopped && Peer.paired(this)) {
            try(Wire w=Peer.connect(this,Wire.WATCH_BATCH)) {
                synchronized(guard) {
                    if(stopped) return;
                    watch=w;
                    online=true;
                }
                delay=2;
                refresh(true);
                while(!stopped) {
                    int code=w.in.readUnsignedByte();
                    if(code==Wire.PING) w.reply(Wire.OK);
                    else if(code==Wire.FILE) {
                        Wire.Batch batch=w.readBatch();
                        Meter meter=new Meter(false,batch,"");
                        String name=w.receive(new Downloads(getContentResolver()),meter);
                        if(stopped) return;
                        last="已接收  ·  "+name+(batch.count>1?"  ("+batch.index+"/"+batch.count+")":"");
                        meter.complete();
                    } else throw new IOException("连接响应异常");
                }
            } catch(Exception e) {
                synchronized(guard) {
                    if(stopped) return;
                    TransferState current=receiving;
                    if(current!=null && current.stage!=TransferState.Stage.COMPLETE) last="接收失败  ·  "+Peer.error(e);
                    watch=null; online=false; receiving=null;
                }
                refresh(true);
                try { Thread.sleep(delay*1000L); } catch(InterruptedException done) { return; }
                delay=Math.min(delay*2,30);
            }
        }
    }

    private static final class Source {
        final Uri uri;
        String name;
        long length=-1;
        Source(ContentResolver resolver,Uri u,int index) {
            uri=u;
            name="分享文件-"+System.currentTimeMillis()+"-"+index;
            try(Cursor cur=resolver.query(uri,new String[]{OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE},null,null,null)) {
                if(cur!=null && cur.moveToFirst()) {
                    int f=cur.getColumnIndex(OpenableColumns.DISPLAY_NAME), s=cur.getColumnIndex(OpenableColumns.SIZE);
                    if(f>=0 && !cur.isNull(f)) name=Wire.safeName(cur.getString(f));
                    if(s>=0 && !cur.isNull(s)) length=cur.getLong(s);
                }
            } catch(RuntimeException ignored) {}
        }
    }
    private void sendBatch(List<Uri> files) {
        ContentResolver resolver=getContentResolver();
        ArrayList<Source> sources=new ArrayList<>();
        long total=0, offset=0;
        last="正在准备 "+files.size()+" 个文件";
        for(Uri uri:files) {
            if(stopped) return;
            Source source=new Source(resolver,uri,sources.size()+1);
            sources.add(source);
            if(total<0 || source.length<0 || source.length>Long.MAX_VALUE-total) total=-1;
            else total+=source.length;
        }
        int done=0,failed=0;
        String detail="";
        for(int i=0;i<sources.size();i++) {
            if(stopped) return;
            Source source=sources.get(i);
            Wire.Batch batch=new Wire.Batch(i+1,sources.size(),offset,total);
            Meter meter=new Meter(true,batch,source.name);
            meter.update(0,source.length);
            try(InputStream in=resolver.openInputStream(source.uri); Wire w=Peer.connect(this,Wire.UPLOAD_BATCH)) {
                if(in==null) throw new IOException("无法打开文件");
                synchronized(guard) { if(stopped) return; upload=w; }
                w.send(source.name,source.length,in,batch,meter);
                if(stopped) return;
                done++;
                offset+=meter.value.bytes;
                meter.complete();
            } catch(Exception e) {
                if(stopped) return;
                sending=null;
                detail=Peer.error(e);
                failed++;
                if(!online) { failed=files.size()-done; break; }
            } finally { synchronized(guard) { upload=null; } }
        }
        if(stopped) return;
        last="已发送 "+done+" 个文件"+(failed==0?"":"，失败 "+failed+" 个 · "+detail);
        refresh(true);
    }
    public void onDestroy() {
        synchronized(guard) {
            stopped=true;
            active=false; online=false;
            sending=null; receiving=null;
            Wire a=watch,b=upload;
            new Thread(()->{
                for(Wire w:new Wire[]{a,b}) if(w!=null) try { w.close(); } catch(IOException ignored) {}
            }).start();
        }
        main.removeCallbacksAndMessages(null);
        uploads.shutdownNow(); downloads.shutdownNow();
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }
}

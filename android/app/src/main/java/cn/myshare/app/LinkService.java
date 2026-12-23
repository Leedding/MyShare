package cn.myshare.app;

import android.app.*;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;
import cn.myshare.core.Wire;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicLong;

public final class LinkService extends Service {
    private static final String CHANNEL="link";
    static final String STOP="cn.myshare.app.STOP";
    static final String EXTRA_SEND_TEXT="cn.myshare.app.SEND_TEXT";
    private static final int MAX_HISTORY=50;

    static final class HistoryItem {
        final long id;
        final String time;
        final boolean sending;
        final boolean isText;
        final String title;
        final String meta;
        final Uri uri;
        final String mimeType;
        final String textContent;

        HistoryItem(long id,boolean sending,boolean isText,String title,String meta,Uri uri,String mimeType,String textContent) {
            this.id=id;
            this.time=new SimpleDateFormat("HH:mm:ss",Locale.ROOT).format(new Date());
            this.sending=sending;
            this.isText=isText;
            this.title=title;
            this.meta=meta;
            this.uri=uri;
            this.mimeType=mimeType;
            this.textContent=textContent;
        }
    }

    static volatile boolean active,online;
    static volatile String last="";
    static volatile TransferState sending,receiving;
    private static final AtomicLong IDS=new AtomicLong(1);
    private static final LinkedList<HistoryItem> HISTORY=new LinkedList<>();
    private static final Handler MAIN=new Handler(Looper.getMainLooper());
    private static volatile Runnable uiListener;
    private static volatile LinkService instance;
    private static volatile boolean uiNotifyScheduled;

    private final ExecutorService downloads=Executors.newSingleThreadExecutor();
    private final ExecutorService uploads=Executors.newSingleThreadExecutor();
    private final Object guard=new Object();
    private volatile boolean stopped;
    private volatile boolean cancelUploadRequested;
    private volatile boolean cancelReceiveRequested;
    private Wire watch,upload;
    private NotificationManager notifications;
    private long lastUpdate;

    static void setListener(Runnable listener) {
        uiListener=listener;
    }

    static List<HistoryItem> historySnapshot() {
        synchronized(HISTORY) { return new ArrayList<>(HISTORY); }
    }

    static void clearHistory() {
        synchronized(HISTORY) { HISTORY.clear(); }
        last="";
        notifyUi();
    }

    static void cancelSending() {
        LinkService s=instance;
        if(s!=null) s.doCancelSending();
    }

    static void cancelReceiving() {
        LinkService s=instance;
        if(s!=null) s.doCancelReceiving();
    }

    private static void addHistory(boolean sending,boolean isText,String title,String meta,Uri uri,String mimeType,String textContent) {
        synchronized(HISTORY) {
            HISTORY.addFirst(new HistoryItem(IDS.getAndIncrement(),sending,isText,title,meta,uri,mimeType,textContent));
            while(HISTORY.size()>MAX_HISTORY) HISTORY.removeLast();
        }
        notifyUi();
    }

    private static void notifyUi() {
        Runnable listener=uiListener;
        if(listener==null || uiNotifyScheduled) return;
        uiNotifyScheduled=true;
        MAIN.postDelayed(()->{
            uiNotifyScheduled=false;
            Runnable current=uiListener;
            if(current!=null) current.run();
        },60);
    }

    public IBinder onBind(Intent i) { return null; }

    public void onCreate() {
        super.onCreate();
        instance=this;
        notifications=getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL,"局域网连接",NotificationManager.IMPORTANCE_LOW));
        active=true;
        startForeground(1,notification());
        notifyUi();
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
        notifyUi();
    }

    public int onStartCommand(Intent i,int flags,int id) {
        if(!Peer.paired(this) || (i!=null && STOP.equals(i.getAction()))) {
            if(i!=null && STOP.equals(i.getAction())) Peer.prefs(this).edit().putBoolean("enabled",false).apply();
            stopSelf(); return START_NOT_STICKY;
        }
        if(i!=null) {
            String text=i.getStringExtra(EXTRA_SEND_TEXT);
            if(text!=null && !text.trim().isEmpty()) {
                uploads.execute(()->sendText(text));
            }
            if(i.getClipData()!=null) {
                ClipData clip=i.getClipData();
                ArrayList<Uri> batch=new ArrayList<>();
                for(int j=0;j<clip.getItemCount();j++) {
                    Uri u=clip.getItemAt(j).getUri();
                    if(u!=null && "content".equals(u.getScheme())) batch.add(u);
                }
                if(!batch.isEmpty()) uploads.execute(()->sendBatch(batch));
            }
        }
        return START_STICKY;
    }

    private void doCancelSending() {
        Wire target;
        synchronized(guard) {
            cancelUploadRequested=true;
            target=upload;
            sending=null;
        }
        last="已取消发送";
        refresh(true);
        if(target!=null) new Thread(()->{ try { target.close(); } catch(IOException ignored) {} }).start();
    }

    private void doCancelReceiving() {
        Wire target;
        synchronized(guard) {
            cancelReceiveRequested=true;
            target=watch;
            receiving=null;
        }
        last="已取消接收";
        refresh(true);
        if(target!=null) new Thread(()->{ try { target.close(); } catch(IOException ignored) {} }).start();
    }

    private final class Meter implements Wire.Progress {
        final boolean outgoing;
        final Wire.Batch batch;
        String name;
        long startedAt=-1, previous=-1;
        long lastSampleTime=-1, lastSampleBytes=0;
        double smoothedSpeed=0;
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
            if(startedAt<0) { startedAt=now; lastSampleTime=now; lastSampleBytes=bytes; }
            if(previous>=0 && now-previous<100) return;
            long dt=now-lastSampleTime;
            if(dt>=200) {
                long delta=Math.max(0,bytes-lastSampleBytes);
                double instant=(delta*1000.0)/dt;
                smoothedSpeed=smoothedSpeed==0?instant:smoothedSpeed*0.65+instant*0.35;
                lastSampleTime=now;
                lastSampleBytes=bytes;
            } else if(smoothedSpeed==0 && bytes>0 && now-startedAt>=80) {
                smoothedSpeed=(bytes*1000.0)/Math.max(80,now-startedAt);
            }
            previous=now;
            publish(bytes,size,TransferState.Stage.MOVING,(long)smoothedSpeed);
        }
        public void finishing(long bytes,long size) {
            publish(bytes,size,TransferState.Stage.SAVING,0);
        }
        void complete() {
            if(value!=null) publish(value.bytes,value.size,TransferState.Stage.COMPLETE,0);
        }
        void publish(long bytes,long size,TransferState.Stage stage,long speed) {
            TransferState snapshot=new TransferState(outgoing,batch,name,bytes,size,stage,speed);
            synchronized(guard) {
                if(stopped) return;
                value=snapshot;
                if(outgoing) sending=snapshot; else receiving=snapshot;
            }
            refresh(false);
            if(stage==TransferState.Stage.COMPLETE) {
                MAIN.postDelayed(()->{
                    if(stopped) return;
                    if(outgoing && sending==snapshot) sending=null;
                    else if(!outgoing && receiving==snapshot) receiving=null;
                    else return;
                    refresh(true);
                },1800);
            }
        }
    }

    private static String clipText(String text) {
        String single=text.replace("\r\n"," ").replace('\n',' ').trim();
        return single.length()>44?single.substring(0,44)+"…":single;
    }

    private void watchLoop() {
        int delay=2;
        while(!stopped && Peer.paired(this)) {
            try(Wire w=Peer.connect(this,Wire.WATCH_V2)) {
                synchronized(guard) {
                    if(stopped) return;
                    watch=w;
                    online=true;
                    cancelReceiveRequested=false;
                }
                delay=2;
                refresh(true);
                while(!stopped) {
                    int code=w.in.readUnsignedByte();
                    if(code==Wire.PING) w.reply(Wire.OK);
                    else if(code==Wire.FILE) {
                        Wire.Batch batch=w.readBatch();
                        Meter meter=new Meter(false,batch,"");
                        Downloads sink=new Downloads(getContentResolver());
                        String name=w.receive(sink,meter);
                        if(stopped) return;
                        long bytes=meter.value!=null?meter.value.bytes:0;
                        last="已接收  ·  "+name+(batch.count>1?"  ("+batch.index+"/"+batch.count+")":"");
                        addHistory(false,false,name,TransferState.format(bytes),sink.savedUri(),sink.savedMime(),null);
                        meter.complete();
                    } else if(code==Wire.TEXT) {
                        String text=w.receiveText();
                        if(stopped) return;
                        String preview=clipText(text);
                        last="已接收文本  ·  "+preview;
                        addHistory(false,true,preview,text.length()+" 字",null,null,text);
                        refresh(true);
                    } else throw new IOException("连接响应异常");
                }
            } catch(Exception e) {
                boolean wasCancelled;
                synchronized(guard) {
                    if(stopped) return;
                    wasCancelled=cancelReceiveRequested;
                    cancelReceiveRequested=false;
                    TransferState current=receiving;
                    if(!wasCancelled && current!=null && current.stage!=TransferState.Stage.COMPLETE) {
                        last="接收失败  ·  "+Peer.error(e);
                    }
                    watch=null; online=false; receiving=null;
                }
                refresh(true);
                try { Thread.sleep((wasCancelled?1:delay)*1000L); } catch(InterruptedException done) { return; }
                delay=wasCancelled?2:Math.min(delay*2,30);
            }
        }
    }

    private void sendText(String text) {
        if(stopped) return;
        last="正在发送文本…";
        refresh(true);
        try(Wire w=Peer.connect(this,Wire.UPLOAD_TEXT)) {
            synchronized(guard) { if(stopped) return; upload=w; }
            w.sendText(text);
            if(stopped) return;
            String preview=clipText(text);
            last="已发送文本  ·  "+preview;
            addHistory(true,true,preview,text.length()+" 字",null,null,text);
            refresh(true);
        } catch(Exception e) {
            if(stopped) return;
            last="发送文本失败  ·  "+Peer.error(e);
            refresh(true);
        } finally {
            synchronized(guard) { upload=null; }
        }
    }

    private static final class Source {
        final Uri uri;
        String name;
        String mimeType;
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
            try { mimeType=resolver.getType(uri); } catch(RuntimeException ignored) {}
            if(mimeType==null || mimeType.isEmpty() || "application/octet-stream".equals(mimeType)) {
                int dot=name.lastIndexOf('.');
                if(dot>0 && dot<name.length()-1) {
                    String ext=name.substring(dot+1).toLowerCase(Locale.ROOT);
                    String guessed=MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
                    if(guessed!=null && !guessed.isEmpty()) mimeType=guessed;
                }
            }
            if(mimeType==null || mimeType.isEmpty()) mimeType="*/*";
        }
    }

    private void sendBatch(List<Uri> files) {
        cancelUploadRequested=false;
        ContentResolver resolver=getContentResolver();
        ArrayList<Source> sources=new ArrayList<>();
        long total=0, offset=0;
        last="正在准备 "+files.size()+" 个文件";
        notifyUi();
        for(Uri uri:files) {
            if(stopped || cancelUploadRequested) return;
            Source source=new Source(resolver,uri,sources.size()+1);
            sources.add(source);
            if(total<0 || source.length<0 || source.length>Long.MAX_VALUE-total) total=-1;
            else total+=source.length;
        }
        int done=0,failed=0;
        String detail="";
        for(int i=0;i<sources.size();i++) {
            if(stopped || cancelUploadRequested) break;
            Source source=sources.get(i);
            Wire.Batch batch=new Wire.Batch(i+1,sources.size(),offset,total);
            Meter meter=new Meter(true,batch,source.name);
            meter.update(0,source.length);
            try(InputStream in=resolver.openInputStream(source.uri); Wire w=Peer.connect(this,Wire.UPLOAD_BATCH)) {
                if(in==null) throw new IOException("无法打开文件");
                synchronized(guard) {
                    if(stopped || cancelUploadRequested) return;
                    upload=w;
                }
                w.send(source.name,source.length,in,batch,meter);
                if(stopped) return;
                done++;
                long sentBytes=meter.value!=null?meter.value.bytes:Math.max(0,source.length);
                offset+=sentBytes;
                addHistory(true,false,source.name,TransferState.format(sentBytes),source.uri,source.mimeType,null);
                meter.complete();
            } catch(Exception e) {
                if(stopped) return;
                sending=null;
                if(cancelUploadRequested) {
                    last="已取消发送（已完成 "+done+" 个）";
                    refresh(true);
                    return;
                }
                detail=Peer.error(e);
                failed++;
                if(!online) { failed=files.size()-done; break; }
            } finally { synchronized(guard) { upload=null; } }
        }
        if(stopped) return;
        if(cancelUploadRequested) {
            last="已取消发送（已完成 "+done+" 个）";
        } else {
            last="已发送 "+done+" 个文件"+(failed==0?"":"，失败 "+failed+" 个 · "+detail);
        }
        refresh(true);
    }

    public void onDestroy() {
        synchronized(guard) {
            stopped=true;
            active=false; online=false;
            sending=null; receiving=null;
            if(instance==this) instance=null;
            Wire a=watch,b=upload;
            new Thread(()->{
                for(Wire w:new Wire[]{a,b}) if(w!=null) try { w.close(); } catch(IOException ignored) {}
            }).start();
        }
        MAIN.removeCallbacksAndMessages(null);
        uploads.shutdownNow(); downloads.shutdownNow();
        stopForeground(STOP_FOREGROUND_REMOVE);
        notifyUi();
        super.onDestroy();
    }
}

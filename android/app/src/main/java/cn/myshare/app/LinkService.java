package cn.myshare.app;

import android.app.*;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.os.*;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;
import cn.myshare.core.MobileHost;
import cn.myshare.core.Wire;
import org.json.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicLong;

public final class LinkService extends Service {
    private static final String CHANNEL="link";
    static final String STOP="cn.myshare.app.STOP";
    static final String ACTION_CLIENT_START="cn.myshare.app.CLIENT_START";
    static final String ACTION_CLIENT_STOP="cn.myshare.app.CLIENT_STOP";
    static final String ACTION_HOST_START="cn.myshare.app.HOST_START";
    static final String ACTION_HOST_STOP="cn.myshare.app.HOST_STOP";
    static final String EXTRA_SEND_TEXT="cn.myshare.app.SEND_TEXT";
    static final String EXTRA_SEND_TO_HOST="cn.myshare.app.SEND_TO_HOST";
    static final String EXTRA_TARGET_HOST_PHONE_ID="cn.myshare.app.TARGET_HOST_PHONE_ID";
    static final String EXTRA_TARGET_CLIENT_PIN="cn.myshare.app.TARGET_CLIENT_PIN";
    private static final String PREF_HOST_ENABLED="host_enabled";
    private static final int MAX_HISTORY=100;
    private static final int MAX_PENDING_UPLOADS=500;
    private static final String HISTORY_FILE="history.json";

    static final class PendingHostApproval {
        final String deviceName;
        final String code;
        final CompletableFuture<Boolean> decision;
        PendingHostApproval(String deviceName,String code,CompletableFuture<Boolean> decision) {
            this.deviceName=deviceName;
            this.code=code;
            this.decision=decision;
        }
    }

    static final class HistoryItem {
        final long id;
        final long timestamp;
        final boolean sending;
        final boolean isText;
        final String title;
        final String meta;
        final Uri uri;
        final String mimeType;
        final String textContent;

        HistoryItem(long id,long timestamp,boolean sending,boolean isText,String title,String meta,Uri uri,String mimeType,String textContent) {
            this.id=id;
            this.timestamp=timestamp;
            this.sending=sending;
            this.isText=isText;
            this.title=title;
            this.meta=meta;
            this.uri=uri;
            this.mimeType=mimeType;
            this.textContent=textContent;
        }

        String displayTime() {
            Calendar now=Calendar.getInstance();
            Calendar then=Calendar.getInstance();
            then.setTimeInMillis(timestamp);
            boolean sameDay=now.get(Calendar.YEAR)==then.get(Calendar.YEAR)
                    && now.get(Calendar.DAY_OF_YEAR)==then.get(Calendar.DAY_OF_YEAR);
            return new SimpleDateFormat(sameDay?"HH:mm:ss":"MM-dd HH:mm",Locale.ROOT).format(new Date(timestamp));
        }
    }

    static volatile boolean active,online;
    static volatile boolean hostActive;
    static volatile MobileHost.Status hostStatus;
    static volatile PendingHostApproval hostApproval;
    static volatile String connectedPin="";
    static volatile String last="";
    static volatile String notice="";
    static volatile TransferState sending,receiving;
    private static final AtomicLong IDS=new AtomicLong(1);
    private static final LinkedList<HistoryItem> HISTORY=new LinkedList<>();
    private static final ExecutorService HISTORY_IO=Executors.newSingleThreadExecutor();
    private static volatile boolean historyLoaded;
    private static final Handler MAIN=new Handler(Looper.getMainLooper());
    private static final Object SERVICE_LOCK=new Object();
    private static final Object UI_LOCK=new Object();
    private static final Object PENDING_LOCK=new Object();
    private static final Map<String, LinkedList<PendingUpload>> PENDING_BY_PIN=new HashMap<>();
    private static volatile Runnable uiListener;
    private static volatile LinkService instance;
    private static boolean uiNotifyScheduled;
    private static final Runnable UI_DISPATCH=()->{
        Runnable current;
        synchronized(UI_LOCK) {
            uiNotifyScheduled=false;
            current=uiListener;
        }
        if(current!=null) current.run();
    };

    private static final class PendingUpload {
        final List<Uri> uris;
        final String text;
        PendingUpload(List<Uri> uris,String text) { this.uris=uris; this.text=text; }
        int count() { return uris!=null?uris.size():1; }
    }

    private final ExecutorService uploads=Executors.newSingleThreadExecutor();
    private final Handler instanceHandler=new Handler(Looper.getMainLooper());
    private final Object guard=new Object();
    private volatile boolean stopped;
    private volatile boolean cancelUploadRequested;
    private volatile boolean cancelReceiveRequested;
    private long watchGeneration;
    private long hostGeneration;
    private boolean hostStarting;
    private Thread watchThread;
    private Wire watch,upload;
    private MobileHost mobileHost;
    private NotificationManager notifications;
    private long lastUpdate;
    private int activeTransfers;
    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;
    private static final long WAKE_LOCK_TIMEOUT_MS=30L*60L*1000L;
    private final Runnable pairingTicker=new Runnable() {
        public void run() {
            if(stopped) return;
            MobileHost h;
            synchronized(guard) { h=mobileHost; }
            if(h!=null) {
                MobileHost.Status st=h.status();
                hostStatus=st;
                notifyUi();
                if(st.pairingRemaining>0) {
                    instanceHandler.postDelayed(this,1000);
                }
            }
        }
    };

    static boolean isHostEnabled(Context c) {
        return Peer.prefs(c).getBoolean(PREF_HOST_ENABLED,false);
    }

    static void setHostEnabledPref(Context c,boolean enabled) {
        Peer.prefs(c).edit().putBoolean(PREF_HOST_ENABLED,enabled).apply();
    }

    static String consumeNotice() {
        synchronized(UI_LOCK) {
            if(notice==null || notice.isEmpty()) return null;
            String value=notice;
            notice="";
            return value;
        }
    }

    private static void postNotice(String message) {
        synchronized(UI_LOCK) { notice=message; }
    }

    static void setListener(Runnable listener) {
        synchronized(UI_LOCK) {
            uiListener=listener;
        }
    }

    static void ensureHistoryLoaded(Context context) {
        if(historyLoaded || context==null) return;
        File file=new File(context.getApplicationContext().getFilesDir(),HISTORY_FILE);
        synchronized(HISTORY) {
            if(historyLoaded) return;
            historyLoaded=true;
            if(!file.isFile()) return;
            try(FileInputStream in=new FileInputStream(file)) {
                ByteArrayOutputStream buf=new ByteArrayOutputStream();
                byte[] chunk=new byte[8192];
                int n;
                while((n=in.read(chunk))>0) buf.write(chunk,0,n);
                JSONArray arr=new JSONArray(new String(buf.toByteArray(),StandardCharsets.UTF_8));
                int limit=Math.min(arr.length(),MAX_HISTORY);
                for(int i=0;i<limit;i++) {
                    JSONObject o=arr.optJSONObject(i);
                    if(o==null) continue;
                    long ts=o.optLong("timestamp",System.currentTimeMillis());
                    boolean send=o.optBoolean("sending",false);
                    boolean isText=o.optBoolean("isText",false);
                    String title=o.optString("title","");
                    String meta=o.optString("meta","");
                    String uriStr=o.optString("uri","");
                    Uri uri=uriStr.isEmpty()?null:Uri.parse(uriStr);
                    String mime=o.optString("mimeType","");
                    String text=o.has("textContent") && !o.isNull("textContent")?o.optString("textContent",null):null;
                    if(title.isEmpty() && text==null) continue;
                    HISTORY.addLast(new HistoryItem(IDS.getAndIncrement(),ts,send,isText,title,meta,uri,mime.isEmpty()?null:mime,text));
                }
            } catch(Exception ignored) {}
        }
    }

    private static void saveHistoryAsync(Context context) {
        if(context==null) return;
        final File dir=context.getApplicationContext().getFilesDir();
        final List<HistoryItem> snapshot=historySnapshot();
        HISTORY_IO.execute(()->{
            try {
                JSONArray arr=new JSONArray();
                int limit=Math.min(snapshot.size(),MAX_HISTORY);
                for(int i=0;i<limit;i++) {
                    HistoryItem item=snapshot.get(i);
                    JSONObject o=new JSONObject();
                    o.put("timestamp",item.timestamp);
                    o.put("sending",item.sending);
                    o.put("isText",item.isText);
                    o.put("title",item.title==null?"":item.title);
                    o.put("meta",item.meta==null?"":item.meta);
                    if(item.uri!=null) o.put("uri",item.uri.toString());
                    if(item.mimeType!=null) o.put("mimeType",item.mimeType);
                    if(item.textContent!=null) o.put("textContent",item.textContent);
                    arr.put(o);
                }
                File target=new File(dir,HISTORY_FILE);
                File tmp=new File(dir,HISTORY_FILE+".tmp");
                try(FileOutputStream out=new FileOutputStream(tmp)) {
                    out.write(arr.toString().getBytes(StandardCharsets.UTF_8));
                    out.getFD().sync();
                }
                if(!tmp.renameTo(target)) {
                    try(FileOutputStream out=new FileOutputStream(target)) {
                        out.write(arr.toString().getBytes(StandardCharsets.UTF_8));
                    }
                    tmp.delete();
                }
            } catch(Exception ignored) {}
        });
    }

    static List<HistoryItem> historySnapshot() {
        synchronized(HISTORY) { return new ArrayList<>(HISTORY); }
    }

    static void clearHistory(Context context) {
        synchronized(HISTORY) {
            HISTORY.clear();
            historyLoaded=true;
        }
        last="";
        saveHistoryAsync(context);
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

    static void setHostPairing(boolean open) {
        LinkService s=instance;
        if(s!=null) s.doSetHostPairing(open);
    }

    static void selectHostPhone(String id) {
        LinkService s=instance;
        if(s!=null) {
            MobileHost h;
            synchronized(s.guard) { h=s.mobileHost; }
            if(h!=null) h.selectPhone(id);
        }
    }

    static void removeHostPhone(String id) {
        LinkService s=instance;
        if(s!=null) {
            MobileHost h;
            synchronized(s.guard) { h=s.mobileHost; }
            if(h!=null) h.removePhone(id);
        }
    }

    static void revokeAllHostPhones() {
        LinkService s=instance;
        if(s!=null) {
            MobileHost h;
            synchronized(s.guard) { h=s.mobileHost; }
            if(h!=null) h.revokeAll();
        }
    }

    static void clearHostPendingQueue() {
        LinkService s=instance;
        if(s!=null) {
            MobileHost h;
            synchronized(s.guard) { h=s.mobileHost; }
            if(h!=null) h.clearPendingQueue();
        }
    }

    static void resolveHostApproval(boolean allow) {
        PendingHostApproval req=hostApproval;
        hostApproval=null;
        if(req!=null) req.decision.complete(allow);
        notifyUi();
    }

    private static int countListLocked(List<PendingUpload> list) {
        if(list==null) return 0;
        int sum=0;
        for(PendingUpload item:list) sum+=item.count();
        return sum;
    }

    private static int totalPendingCountLocked() {
        int sum=0;
        for(LinkedList<PendingUpload> q:PENDING_BY_PIN.values()) sum+=countListLocked(q);
        return sum;
    }

    static int pendingUploadCount(String pin) {
        if(pin==null || pin.isEmpty()) return 0;
        synchronized(PENDING_LOCK) {
            return countListLocked(PENDING_BY_PIN.get(pin));
        }
    }

    static int totalPendingUploadCount() {
        synchronized(PENDING_LOCK) {
            return totalPendingCountLocked();
        }
    }

    static void clearPendingUploads(String pin) {
        if(pin==null || pin.isEmpty()) return;
        int cleared;
        synchronized(PENDING_LOCK) {
            LinkedList<PendingUpload> removed=PENDING_BY_PIN.remove(pin);
            cleared=countListLocked(removed);
        }
        if(cleared>0) {
            last="已清空 "+cleared+" 个待发暂存项目";
            LinkService s=instance;
            if(s!=null) s.refresh(true); else notifyUi();
        } else {
            notifyUi();
        }
    }

    static void clearAllPendingUploads() {
        synchronized(PENDING_LOCK) {
            PENDING_BY_PIN.clear();
        }
        notifyUi();
    }

    static boolean enqueuePending(String pin,List<Uri> uris,String text,boolean front) {
        if(pin==null || pin.isEmpty()) return false;
        int add=uris!=null?uris.size():(text!=null?1:0);
        if(add<=0) return false;
        synchronized(PENDING_LOCK) {
            if(totalPendingCountLocked()+add>MAX_PENDING_UPLOADS) return false;
            LinkedList<PendingUpload> queue=PENDING_BY_PIN.get(pin);
            if(queue==null) {
                queue=new LinkedList<>();
                PENDING_BY_PIN.put(pin,queue);
            }
            PendingUpload item=new PendingUpload(uris==null?null:new ArrayList<>(uris),text);
            if(front) queue.addFirst(item); else queue.addLast(item);
            return true;
        }
    }

    private boolean isCurrentInstance() {
        synchronized(SERVICE_LOCK) {
            return instance==this && !stopped;
        }
    }

    private boolean isOnlineFor(String pin) {
        synchronized(SERVICE_LOCK) {
            return instance==this && !stopped && online && pin!=null && pin.equals(connectedPin);
        }
    }

    private void flushPendingUploads(String pin) {
        if(pin==null || pin.isEmpty() || !isCurrentInstance()) return;
        List<PendingUpload> staged;
        int total;
        synchronized(PENDING_LOCK) {
            LinkedList<PendingUpload> q=PENDING_BY_PIN.remove(pin);
            if(q==null || q.isEmpty()) return;
            staged=new ArrayList<>(q);
            total=countListLocked(staged);
        }
        last="对方已上线，自动发送暂存的 "+total+" 个项目";
        refresh(true);
        for(int idx=0;idx<staged.size();idx++) {
            PendingUpload item=staged.get(idx);
            try {
                if(item.text!=null) uploads.execute(()->sendText(pin,item.text));
                else if(item.uris!=null && !item.uris.isEmpty()) uploads.execute(()->sendBatch(pin,item.uris));
            } catch(RejectedExecutionException e) {
                for(int k=staged.size()-1;k>=idx;k--) {
                    PendingUpload rest=staged.get(k);
                    enqueuePending(pin,rest.uris,rest.text,true);
                }
                break;
            }
        }
    }

    private void addHistory(boolean sending,boolean isText,String title,String meta,Uri uri,String mimeType,String textContent) {
        ensureHistoryLoaded(this);
        synchronized(HISTORY) {
            HISTORY.addFirst(new HistoryItem(IDS.getAndIncrement(),System.currentTimeMillis(),sending,isText,title,meta,uri,mimeType,textContent));
            while(HISTORY.size()>MAX_HISTORY) HISTORY.removeLast();
        }
        saveHistoryAsync(this);
        notifyUi();
    }

    private static void notifyUi() {
        synchronized(UI_LOCK) {
            if(uiListener==null || uiNotifyScheduled) return;
            uiNotifyScheduled=true;
        }
        MAIN.postDelayed(UI_DISPATCH,60);
    }

    public IBinder onBind(Intent i) { return null; }

    private void acquireTransferLock() {
        synchronized(guard) {
            if(stopped) return;
            activeTransfers++;
            if(activeTransfers==1) {
                try {
                    if(wakeLock==null) {
                        PowerManager pm=(PowerManager)getApplicationContext().getSystemService(Context.POWER_SERVICE);
                        if(pm!=null) {
                            wakeLock=pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"MyShare:transfer");
                            wakeLock.setReferenceCounted(false);
                        }
                    }
                    if(wakeLock!=null) wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS);
                } catch(RuntimeException ignored) {}
                try {
                    if(wifiLock==null) {
                        WifiManager wm=(WifiManager)getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                        if(wm!=null) {
                            @SuppressWarnings("deprecation")
                            int mode=Build.VERSION.SDK_INT>=34?WifiManager.WIFI_MODE_FULL_LOW_LATENCY:WifiManager.WIFI_MODE_FULL_HIGH_PERF;
                            wifiLock=wm.createWifiLock(mode,"MyShare:transfer");
                            wifiLock.setReferenceCounted(false);
                        }
                    }
                    if(wifiLock!=null && !wifiLock.isHeld()) wifiLock.acquire();
                } catch(RuntimeException ignored) {}
            } else if(wakeLock!=null) {
                try { wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS); } catch(RuntimeException ignored) {}
            }
        }
    }

    private void renewTransferLock() {
        synchronized(guard) {
            if(!stopped && activeTransfers>0 && wakeLock!=null) {
                try { wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS); } catch(RuntimeException ignored) {}
            }
        }
    }

    private void releaseTransferLock() {
        synchronized(guard) {
            if(activeTransfers>0) activeTransfers--;
            if(activeTransfers==0) releaseLocksLocked();
        }
    }

    private void releaseLocksLocked() {
        activeTransfers=0;
        if(wakeLock!=null && wakeLock.isHeld()) {
            try { wakeLock.release(); } catch(RuntimeException ignored) {}
        }
        if(wifiLock!=null && wifiLock.isHeld()) {
            try { wifiLock.release(); } catch(RuntimeException ignored) {}
        }
    }

    public void onCreate() {
        super.onCreate();
        synchronized(SERVICE_LOCK) {
            instance=this;
            active=false;
            online=false;
            hostActive=false;
            hostStatus=null;
            connectedPin="";
            sending=null;
            receiving=null;
        }
        ensureHistoryLoaded(this);
        notifications=getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(CHANNEL,"局域网连接",NotificationManager.IMPORTANCE_LOW));
        startForeground(1,notification());
        notifyUi();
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
        } else if(hostActive && !active) {
            MobileHost.Status st=hostStatus;
            String titleText=(st!=null && st.online && st.activeName!=null)
                    ?"MyShare 接收端  ·  已连接 "+st.activeName
                    :"MyShare 本机接收端已开启";
            String detailText=(st!=null && !st.addresses.isEmpty())
                    ?"局域网地址 "+st.addresses.get(0)+(last.isEmpty()?"":"  ·  "+last)
                    :(last.isEmpty()?"文件保存至 Download/MyShare":last);
            builder.setContentTitle(titleText).setContentText(detailText);
        } else {
            String peerName=Peer.activeName(this);
            String titleText=online?"MyShare  ·  已连接 "+peerName:"MyShare  ·  正在连接 "+peerName;
            if(hostActive) titleText+="（含接收端）";
            builder.setContentTitle(titleText)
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

    private void ensureClientStarted() {
        if(!Peer.paired(this)) return;
        final long gen;
        synchronized(guard) {
            if(stopped) return;
            if(watchThread!=null && watchThread.isAlive()) {
                synchronized(SERVICE_LOCK) { if(instance==this) active=true; }
                return;
            }
            watchGeneration++;
            gen=watchGeneration;
            watchThread=new Thread(()->watchLoop(gen),"myshare-watch-"+gen);
            watchThread.start();
        }
        synchronized(SERVICE_LOCK) {
            if(instance==this) active=true;
        }
        refresh(true);
    }

    private void stopClientOnly() {
        Wire oldWatch,oldUpload;
        Thread t;
        synchronized(guard) {
            watchGeneration++;
            oldWatch=watch;
            oldUpload=upload;
            watch=null;
            upload=null;
            t=watchThread;
            watchThread=null;
        }
        synchronized(SERVICE_LOCK) {
            if(instance==this) {
                active=false;
                online=false;
                connectedPin="";
            }
        }
        if(t!=null) t.interrupt();
        new Thread(()->{
            for(Wire w:new Wire[]{oldWatch,oldUpload}) if(w!=null) try { w.close(); } catch(IOException ignored) {}
        }).start();
        refresh(true);
    }

    private void ensureHostStarted() {
        final long gen;
        synchronized(guard) {
            if(stopped || mobileHost!=null || hostStarting) return;
            hostStarting=true;
            hostGeneration++;
            gen=hostGeneration;
        }
        new Thread(()->{
            try {
                MobileHost created=new MobileHost(getFilesDir(),Wire.PORT,false,createHostCallbacks());
                created.start();
                boolean keep;
                synchronized(guard) {
                    if(stopped || hostGeneration!=gen || mobileHost!=null) {
                        keep=false;
                    } else {
                        mobileHost=created;
                        hostStarting=false;
                        keep=true;
                        guard.notifyAll();
                    }
                }
                if(!keep) {
                    created.stop();
                    return;
                }
                synchronized(SERVICE_LOCK) {
                    if(instance==this) {
                        hostActive=true;
                        hostStatus=created.status();
                    }
                }
                refresh(true);
            } catch(Exception e) {
                boolean currentAttempt;
                synchronized(guard) {
                    currentAttempt=(!stopped && hostGeneration==gen && mobileHost==null);
                    if(hostGeneration==gen) {
                        hostStarting=false;
                        guard.notifyAll();
                    }
                }
                if(!currentAttempt) return;
                setHostEnabledPref(this,false);
                String msg="启动本机接收端失败  ·  "+(e.getMessage()==null?"端口可能被占用":e.getMessage());
                last=msg;
                postNotice(msg);
                refresh(true);
                stopIfIdle();
            }
        },"myshare-host-boot-"+gen).start();
    }

    private void stopHostOnly() {
        MobileHost old;
        synchronized(guard) {
            hostGeneration++;
            hostStarting=false;
            old=mobileHost;
            mobileHost=null;
            guard.notifyAll();
        }
        instanceHandler.removeCallbacks(pairingTicker);
        PendingHostApproval req=hostApproval;
        hostApproval=null;
        if(req!=null) req.decision.complete(false);
        synchronized(SERVICE_LOCK) {
            if(instance==this) {
                hostActive=false;
                hostStatus=null;
            }
        }
        if(old!=null) new Thread(old::stop,"myshare-host-stop").start();
        refresh(true);
    }

    private void doSetHostPairing(boolean open) {
        MobileHost h;
        synchronized(guard) { h=mobileHost; }
        if(h==null) return;
        h.setPairing(open);
        hostStatus=h.status();
        instanceHandler.removeCallbacks(pairingTicker);
        if(open) instanceHandler.postDelayed(pairingTicker,1000);
        refresh(true);
    }

    private void stopIfIdle() {
        boolean shouldKeep;
        synchronized(guard) {
            boolean clientOn=Peer.paired(this) && Peer.prefs(this).getBoolean("enabled",true);
            boolean hostOn=isHostEnabled(this) || mobileHost!=null || hostStarting;
            shouldKeep=clientOn || hostOn;
        }
        if(!shouldKeep) stopSelf();
    }

    private MobileHost.Callbacks createHostCallbacks() {
        return new MobileHost.Callbacks() {
            public MobileHost.ReceiveSink createReceiveSink() {
                final Downloads sink=new Downloads(getContentResolver());
                return new MobileHost.ReceiveSink() {
                    public void checkSpace(long requiredBytes) throws IOException { sink.checkSpace(requiredBytes); }
                    public OutputStream open(String name) throws IOException { return sink.open(name); }
                    public void commit() throws IOException { sink.commit(); }
                    public void abort() { sink.abort(); }
                    public String savedTag() { return sink.savedUri()==null?null:sink.savedUri().toString(); }
                    public String savedMime() { return sink.savedMime(); }
                };
            }
            public void onStateChanged() {
                MobileHost h;
                synchronized(guard) { h=mobileHost; }
                if(h!=null) hostStatus=h.status();
                refresh(true);
            }
            public void onEvent(String message) {
                last=message;
                refresh(true);
            }
            public void onFileReceived(String phoneName,String name,long bytes,String savedTag,String mimeType,Wire.Batch batch) {
                Uri uri=(savedTag==null || savedTag.isEmpty())?null:Uri.parse(savedTag);
                last="已接收  ·  "+name+(batch.count>1?"  ("+batch.index+"/"+batch.count+")":"");
                addHistory(false,false,name,TransferState.format(bytes),uri,mimeType,null);
                refresh(true);
            }
            public void onFileSent(String phoneName,String name,long bytes,String sourceTag,String mimeType,Wire.Batch batch) {
                Uri uri=(sourceTag==null || sourceTag.isEmpty())?null:Uri.parse(sourceTag);
                last="已发送  ·  "+name+(batch.count>1?"  ("+batch.index+"/"+batch.count+")":"");
                addHistory(true,false,name,TransferState.format(bytes),uri,mimeType,null);
                refresh(true);
            }
            public void onTextReceived(String phoneName,String text) {
                String preview=clipText(text);
                last="已接收文本  ·  "+preview;
                addHistory(false,true,preview,text.length()+" 字",null,null,text);
                refresh(true);
            }
            public void onTextSent(String phoneName,String text) {
                String preview=clipText(text);
                last="已发送文本  ·  "+preview;
                addHistory(true,true,preview,text.length()+" 字",null,null,text);
                refresh(true);
            }
            public Wire.Progress createProgress(boolean outgoing,Wire.Batch batch,String initialName) {
                return new Meter(outgoing,batch,initialName);
            }
            public void onProgressComplete(boolean outgoing,Wire.Progress meter,boolean success) {
                if(meter instanceof Meter) {
                    if(success) ((Meter)meter).complete();
                    else {
                        synchronized(SERVICE_LOCK) {
                            if(instance==LinkService.this) {
                                if(outgoing) sending=null; else receiving=null;
                            }
                        }
                        refresh(true);
                    }
                }
            }
            public void requestApproval(String deviceName,String code,CompletableFuture<Boolean> decision) {
                hostApproval=new PendingHostApproval(deviceName,code,decision);
                notifyUi();
            }
            public void onTransferActivity(boolean active) {
                if(active) acquireTransferLock(); else releaseTransferLock();
            }
        };
    }

    public int onStartCommand(Intent i,int flags,int id) {
        String action=i==null?null:i.getAction();
        if(STOP.equals(action)) {
            Peer.prefs(this).edit().putBoolean("enabled",false).putBoolean(PREF_HOST_ENABLED,false).apply();
            stopSelf();
            return START_NOT_STICKY;
        }
        if(ACTION_HOST_STOP.equals(action)) {
            setHostEnabledPref(this,false);
            stopHostOnly();
            stopIfIdle();
            return START_STICKY;
        }
        if(ACTION_CLIENT_STOP.equals(action)) {
            Peer.prefs(this).edit().putBoolean("enabled",false).apply();
            stopClientOnly();
            stopIfIdle();
            return START_STICKY;
        }
        if(ACTION_HOST_START.equals(action)) {
            setHostEnabledPref(this,true);
        }
        if(ACTION_CLIENT_START.equals(action)) {
            if(Peer.paired(this)) {
                Peer.prefs(this).edit().putBoolean("enabled",true).apply();
            }
        }

        boolean wantClient=Peer.paired(this) && Peer.prefs(this).getBoolean("enabled",true);
        boolean wantHost=isHostEnabled(this);
        if(!wantClient && !wantHost) {
            stopSelf();
            return START_NOT_STICKY;
        }
        if(wantClient) ensureClientStarted();
        if(wantHost) ensureHostStarted();

        if(i!=null) {
            boolean sendToHost=i.getBooleanExtra(EXTRA_SEND_TO_HOST,false);
            String text=i.getStringExtra(EXTRA_SEND_TEXT);
            ArrayList<Uri> batch=new ArrayList<>();
            if(i.getClipData()!=null) {
                ClipData clip=i.getClipData();
                for(int j=0;j<clip.getItemCount();j++) {
                    Uri u=clip.getItemAt(j).getUri();
                    if(u!=null && "content".equals(u.getScheme())) batch.add(u);
                }
            }
            if(sendToHost) {
                String explicitTargetId=i.getStringExtra(EXTRA_TARGET_HOST_PHONE_ID);
                if(explicitTargetId==null || explicitTargetId.isEmpty()) {
                    explicitTargetId=currentHostActivePhoneId();
                }
                final String pinnedTargetId=explicitTargetId;
                if(text!=null && !text.trim().isEmpty()) {
                    uploads.execute(()->sendTextViaHost(text,pinnedTargetId));
                }
                if(!batch.isEmpty()) {
                    uploads.execute(()->sendFilesViaHost(batch,pinnedTargetId));
                }
            } else {
                String explicitPin=i.getStringExtra(EXTRA_TARGET_CLIENT_PIN);
                final String targetPin=(explicitPin!=null && !explicitPin.isEmpty())?explicitPin:Peer.activePin(this);
                final boolean isNonActiveExplicit=(explicitPin!=null && !explicitPin.isEmpty() && !explicitPin.equals(Peer.activePin(this)));
                if(!targetPin.isEmpty()) {
                    if(text!=null && !text.trim().isEmpty()) {
                        if(isOnlineFor(targetPin) || isNonActiveExplicit) {
                            uploads.execute(()->sendText(targetPin,text));
                        } else {
                            if(enqueuePending(targetPin,null,text,false)) {
                                last="对方暂未在线，已暂存文本，上线后自动发送";
                            } else {
                                String full="待发队列已满（上限 "+MAX_PENDING_UPLOADS+" 个项目），未入队";
                                last=full;
                                postNotice(full);
                            }
                            refresh(true);
                        }
                    }
                    if(!batch.isEmpty()) {
                        if(isOnlineFor(targetPin) || isNonActiveExplicit) {
                            uploads.execute(()->sendBatch(targetPin,batch));
                        } else {
                            if(enqueuePending(targetPin,batch,null,false)) {
                                last="对方暂未在线，已暂存 "+batch.size()+" 个文件，上线后自动发送";
                            } else {
                                String full="待发队列已满（上限 "+MAX_PENDING_UPLOADS+" 个项目），未入队";
                                last=full;
                                postNotice(full);
                            }
                            refresh(true);
                        }
                    }
                }
            }
        }
        return START_STICKY;
    }

    private String currentHostActivePhoneId() {
        MobileHost h;
        synchronized(guard) { h=mobileHost; }
        if(h!=null) return h.activePhoneId();
        MobileHost.Status st=hostStatus;
        return st==null?null:st.activeId;
    }

    private MobileHost awaitMobileHostReady() {
        long deadline=SystemClock.elapsedRealtime()+3000L;
        synchronized(guard) {
            while(!stopped && mobileHost==null && hostStarting) {
                long remain=deadline-SystemClock.elapsedRealtime();
                if(remain<=0) break;
                try { guard.wait(remain); } catch(InterruptedException e) { break; }
            }
            return mobileHost;
        }
    }

    private void sendTextViaHost(String text,String targetPhoneId) {
        MobileHost h=awaitMobileHostReady();
        if(h==null) {
            postNotice("请先开启本机接收端");
            notifyUi();
            return;
        }
        try {
            boolean queued=h.sendText(text,targetPhoneId);
            if(queued) postNotice("对方暂未在线，已暂存文本，上线后自动发送");
        } catch(IOException e) {
            String msg=e.getMessage()==null?"发送文本失败":e.getMessage();
            last=msg;
            postNotice(msg);
            refresh(true);
        }
    }

    private void sendFilesViaHost(List<Uri> uris,String targetPhoneId) {
        MobileHost h=awaitMobileHostReady();
        if(h==null) {
            postNotice("请先开启本机接收端");
            notifyUi();
            return;
        }
        ContentResolver resolver=getContentResolver();
        List<MobileHost.SendSource> sources=new ArrayList<>();
        for(int idx=0;idx<uris.size();idx++) {
            final Source src=new Source(resolver,uris.get(idx),idx+1);
            sources.add(new MobileHost.SendSource() {
                public String name() { return src.name; }
                public long length() { return src.length; }
                public InputStream open() throws IOException { return resolver.openInputStream(src.uri); }
                public String tag() { return src.uri.toString(); }
                public String mimeType() { return src.mimeType; }
            });
        }
        try {
            boolean queued=h.enqueueFiles(sources,targetPhoneId);
            if(queued) postNotice("对方暂未在线，已暂存 "+sources.size()+" 个文件，上线后自动发送");
        } catch(IOException e) {
            String msg=e.getMessage()==null?"发送文件失败":e.getMessage();
            last=msg;
            postNotice(msg);
            refresh(true);
        }
    }

    private void doCancelSending() {
        Wire target;
        MobileHost h;
        synchronized(guard) {
            cancelUploadRequested=true;
            target=upload;
            h=mobileHost;
        }
        synchronized(SERVICE_LOCK) {
            if(instance==this) sending=null;
        }
        last="已取消发送";
        refresh(true);
        if(target!=null) new Thread(()->{ try { target.close(); } catch(IOException ignored) {} }).start();
        if(h!=null) h.cancelSending();
    }

    private void doCancelReceiving() {
        Wire target;
        MobileHost h;
        synchronized(guard) {
            cancelReceiveRequested=true;
            target=watch;
            h=mobileHost;
        }
        synchronized(SERVICE_LOCK) {
            if(instance==this) receiving=null;
        }
        last="已取消接收";
        refresh(true);
        if(target!=null) new Thread(()->{ try { target.close(); } catch(IOException ignored) {} }).start();
        if(h!=null) h.cancelReceiving();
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
            synchronized(SERVICE_LOCK) {
                if(stopped || instance!=LinkService.this) return;
                value=snapshot;
                if(outgoing) sending=snapshot; else receiving=snapshot;
            }
            refresh(false);
            if(stage==TransferState.Stage.COMPLETE) {
                instanceHandler.postDelayed(()->{
                    synchronized(SERVICE_LOCK) {
                        if(stopped || instance!=LinkService.this) return;
                        if(outgoing && sending==snapshot) sending=null;
                        else if(!outgoing && receiving==snapshot) receiving=null;
                        else return;
                    }
                    refresh(true);
                },1800);
            }
        }
    }

    private static String clipText(String text) {
        String single=text.replace("\r\n"," ").replace('\n',' ').trim();
        return single.length()>44?single.substring(0,44)+"…":single;
    }

    private boolean isWatchCurrent(long gen) {
        synchronized(guard) { return !stopped && watchGeneration==gen; }
    }

    private void watchLoop(long gen) {
        int delay=2;
        while(isWatchCurrent(gen) && Peer.paired(this)) {
            final String targetPin=Peer.activePin(this);
            if(targetPin.isEmpty()) break;
            try(Wire w=Peer.connect(this,targetPin,Wire.WATCH_V2)) {
                synchronized(guard) {
                    if(!isWatchCurrent(gen)) return;
                    watch=w;
                    cancelReceiveRequested=false;
                }
                synchronized(SERVICE_LOCK) {
                    if(!isWatchCurrent(gen) || instance!=this) return;
                    online=true;
                    connectedPin=targetPin;
                }
                delay=2;
                refresh(true);
                flushPendingUploads(targetPin);
                while(isWatchCurrent(gen)) {
                    int code=w.in.readUnsignedByte();
                    if(code==Wire.PING) w.reply(Wire.OK);
                    else if(code==Wire.FILE) {
                        acquireTransferLock();
                        try {
                            Wire.Batch batch=w.readBatch();
                            Meter meter=new Meter(false,batch,"");
                            Downloads sink=new Downloads(getContentResolver());
                            String name=w.receive(sink,meter,batch);
                            if(!isWatchCurrent(gen)) return;
                            long bytes=meter.value!=null?meter.value.bytes:0;
                            last="已接收  ·  "+name+(batch.count>1?"  ("+batch.index+"/"+batch.count+")":"");
                            addHistory(false,false,name,TransferState.format(bytes),sink.savedUri(),sink.savedMime(),null);
                            meter.complete();
                        } finally {
                            releaseTransferLock();
                        }
                    } else if(code==Wire.TEXT) {
                        String text=w.receiveText();
                        if(!isWatchCurrent(gen)) return;
                        String preview=clipText(text);
                        last="已接收文本  ·  "+preview;
                        addHistory(false,true,preview,text.length()+" 字",null,null,text);
                        refresh(true);
                    } else throw new IOException("连接响应异常");
                }
            } catch(Exception e) {
                boolean wasCancelled;
                synchronized(guard) {
                    if(!isWatchCurrent(gen)) return;
                    wasCancelled=cancelReceiveRequested;
                    cancelReceiveRequested=false;
                    watch=null;
                }
                synchronized(SERVICE_LOCK) {
                    if(instance==this) {
                        TransferState current=receiving;
                        if(!wasCancelled && current!=null && current.stage!=TransferState.Stage.COMPLETE) {
                            last="接收失败  ·  "+Peer.error(e);
                        }
                        online=false; connectedPin=""; receiving=null;
                    }
                }
                refresh(true);
                try { Thread.sleep((wasCancelled?1:delay)*1000L); } catch(InterruptedException done) { return; }
                delay=wasCancelled?2:Math.min(delay*2,30);
            }
        }
    }

    private void sendText(String targetPin,String text) {
        if(stopped) {
            if(Peer.byPin(this,targetPin)!=null) enqueuePending(targetPin,null,text,true);
            return;
        }
        last="正在发送文本…";
        refresh(true);
        try(Wire w=Peer.connect(this,targetPin,Wire.UPLOAD_TEXT)) {
            synchronized(guard) { if(stopped) return; upload=w; }
            w.sendText(text);
            if(stopped) return;
            String preview=clipText(text);
            last="已发送文本  ·  "+preview;
            addHistory(true,true,preview,text.length()+" 字",null,null,text);
            refresh(true);
        } catch(Exception e) {
            if(stopped) return;
            if(!(e instanceof Wire.RejectedException) && !isOnlineFor(targetPin) && e instanceof IOException) {
                if(enqueuePending(targetPin,null,text,true)) {
                    last="对方暂未在线，已暂存文本，上线后自动发送";
                } else {
                    String full="待发队列已满（上限 "+MAX_PENDING_UPLOADS+" 个项目），未入队";
                    last=full;
                    postNotice(full);
                }
            } else {
                last="发送文本失败  ·  "+Peer.error(e);
            }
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

    private void sendBatch(String targetPin,List<Uri> files) {
        if(stopped) {
            if(Peer.byPin(this,targetPin)!=null) enqueuePending(targetPin,files,null,true);
            return;
        }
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
        acquireTransferLock();
        try {
            for(int i=0;i<sources.size();i++) {
                if(stopped || cancelUploadRequested) break;
                renewTransferLock();
                Source source=sources.get(i);
                Wire.Batch batch=new Wire.Batch(i+1,sources.size(),offset,total);
                Meter meter=new Meter(true,batch,source.name);
                meter.update(0,source.length);
                try(InputStream in=resolver.openInputStream(source.uri); Wire w=Peer.connect(this,targetPin,Wire.UPLOAD_BATCH)) {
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
                    synchronized(SERVICE_LOCK) { if(instance==this) sending=null; }
                    if(cancelUploadRequested) {
                        last="已取消发送（已完成 "+done+" 个）";
                        refresh(true);
                        return;
                    }
                    detail=Peer.error(e);
                    failed++;
                    if(e instanceof Wire.RejectedException) {
                        int remaining=sources.size()-i-1;
                        String suffix=remaining>0?"（已中止同批其余 "+remaining+" 个文件）":"";
                        last="发送失败  ·  "+source.name+"  "+detail+suffix;
                        postNotice(last);
                        refresh(true);
                        return;
                    }
                    if(!isOnlineFor(targetPin)) {
                        ArrayList<Uri> rest=new ArrayList<>();
                        for(int k=i;k<sources.size();k++) rest.add(sources.get(k).uri);
                        if(enqueuePending(targetPin,rest,null,true)) {
                            last="对方暂未在线，剩余 "+rest.size()+" 个文件已暂存，上线后自动续发";
                        } else {
                            String full="待发队列已满（上限 "+MAX_PENDING_UPLOADS+" 个项目），剩余 "+rest.size()+" 个文件未入队";
                            last=full;
                            postNotice(full);
                        }
                        refresh(true);
                        return;
                    }
                } finally { synchronized(guard) { upload=null; } }
            }
        } finally {
            releaseTransferLock();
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
        Wire a,b;
        MobileHost h;
        Thread t;
        synchronized(guard) {
            stopped=true;
            watchGeneration++;
            hostGeneration++;
            hostStarting=false;
            releaseLocksLocked();
            a=watch; b=upload; h=mobileHost; t=watchThread;
            watch=null; upload=null; mobileHost=null; watchThread=null;
            guard.notifyAll();
        }
        PendingHostApproval req=hostApproval;
        hostApproval=null;
        if(req!=null) req.decision.complete(false);
        synchronized(SERVICE_LOCK) {
            if(instance==this) {
                instance=null;
                active=false;
                online=false;
                hostActive=false;
                hostStatus=null;
                connectedPin="";
                sending=null;
                receiving=null;
            }
        }
        if(t!=null) t.interrupt();
        new Thread(()->{
            for(Wire w:new Wire[]{a,b}) if(w!=null) try { w.close(); } catch(IOException ignored) {}
            if(h!=null) h.stop();
        }).start();
        instanceHandler.removeCallbacksAndMessages(null);
        uploads.shutdownNow();
        stopForeground(STOP_FOREGROUND_REMOVE);
        notifyUi();
        super.onDestroy();
    }
}

package cn.myshare.app;

import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.*;
import android.provider.DocumentsContract;
import android.view.*;
import android.widget.*;
import cn.myshare.core.Wire;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;

public final class MainActivity extends Activity {
    private static final int INK=0xff14264a, BLUE=0xff1849c6, MUTED=0xff516583, BG=0xfff2f5fc;
    private final Handler handler=new Handler(Looper.getMainLooper());
    private final ArrayList<Uri> pending=new ArrayList<>();
    private TextView headline,hint,activity,status,change;
    private ProgressRow outgoing,incoming;
    private EditText address;
    private Button toggle,link;
    private AlertDialog verification;
    private volatile CompletableFuture<Boolean> choice;
    private volatile boolean destroyed;
    private boolean busy;
    private final Runnable tick=new Runnable() {
        public void run() {
            if(Peer.paired(MainActivity.this) && toggle!=null) {
                boolean on=LinkService.active, ready=LinkService.online;
                headline.setText(ready?"Mac 已连接":on?"正在连接 Mac":"接收已暂停");
                hint.setText(ready?"已配对  ·  "+Peer.ip(MainActivity.this):
                    on?"请保持 Mac 端运行，并接入同一局域网":"开启接收后，Mac 可直接发送文件");
                toggle.setText(on?"暂停接收":"开启接收");
                change.setVisibility(ready?View.GONE:View.VISIBLE);
                TransferState sent=LinkService.sending,received=LinkService.receiving;
                outgoing.render(sent);
                incoming.render(received);
                activity.setVisibility(sent==null && received==null?View.VISIBLE:View.GONE);
                activity.setText(LinkService.last.isEmpty()?"暂无传输记录":LinkService.last);
            }
            handler.postDelayed(this,150);
        }
    };
    public void onCreate(Bundle saved) {
        super.onCreate(saved);
        getWindow().setStatusBarColor(BG);
        getWindow().setNavigationBarColor(BG);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        if(saved!=null) {
            ArrayList<Uri> cached=saved.getParcelableArrayList("pending");
            if(cached!=null) pending.addAll(cached);
        } else if((getIntent().getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)==0) collect(getIntent(),false);
        draw();
        if(Peer.paired(this)) {
            if(!pending.isEmpty() || (!LinkService.active && Peer.prefs(this).getBoolean("enabled",true))) start();
        }
    }
    protected void onSaveInstanceState(Bundle b) { b.putParcelableArrayList("pending",pending); super.onSaveInstanceState(b); }
    protected void onStart() { super.onStart(); tick.run(); }
    protected void onStop() { handler.removeCallbacks(tick); super.onStop(); }
    protected void onDestroy() {
        destroyed=true;
        if(choice!=null) choice.complete(false);
        if(verification!=null) verification.dismiss();
        super.onDestroy();
    }
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        collect(intent,false);
        if(!pending.isEmpty() && Peer.paired(this)) start();
    }
    private void toast(String msg) { Toast.makeText(this,msg,Toast.LENGTH_LONG).show(); }
    private void collect(Intent i,boolean picked) {
        LinkedHashSet<Uri> uris=new LinkedHashSet<>();
        try {
            if(Intent.ACTION_SEND.equals(i.getAction())) {
                Uri u=i.getParcelableExtra(Intent.EXTRA_STREAM);
                if(u!=null) uris.add(u);
            } else if(Intent.ACTION_SEND_MULTIPLE.equals(i.getAction())) {
                ArrayList<Uri> list=i.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
                if(list!=null) uris.addAll(list);
            } else if(!picked) return;
            ClipData clip=i.getClipData();
            if(clip!=null) for(int j=0;j<clip.getItemCount();j++) uris.add(clip.getItemAt(j).getUri());
            if(i.getData()!=null && (picked || uris.isEmpty())) uris.add(i.getData());
            int n=pending.size();
            for(Uri u:uris) if(u!=null && "content".equals(u.getScheme())) pending.add(u);
            if(n==pending.size()) toast("请选择文件、照片或视频");
        } catch(RuntimeException e) { toast("无法读取分享内容，请重新选择文件"); }
    }
    private void start() {
        Intent service=new Intent(this,LinkService.class);
        if(!pending.isEmpty()) {
            ClipData clip=ClipData.newRawUri("MyShare",pending.get(0));
            for(int j=1;j<pending.size();j++) clip.addItem(new ClipData.Item(pending.get(j)));
            service.setClipData(clip);
            service.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        }
        try {
            startForegroundService(service);
            Peer.prefs(this).edit().putBoolean("enabled",true).apply();
            pending.clear();
            if(Build.VERSION.SDK_INT>=33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)!=PackageManager.PERMISSION_GRANTED
                    && !Peer.prefs(this).getBoolean("asked",false)) {
                Peer.prefs(this).edit().putBoolean("asked",true).apply();
                requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS},9);
            }
        } catch(RuntimeException e) { toast("无法启动传输，请重新打开应用或选择文件"); }
    }
    private void changeAddress() {
        EditText input=new EditText(this);
        input.setText(Peer.ip(this));
        input.setInputType(android.text.InputType.TYPE_CLASS_PHONE);
        input.setSelectAllOnFocus(true);
        new AlertDialog.Builder(this).setTitle("更新 Mac 地址").setView(input)
            .setMessage("输入配对电脑上的局域网 IPv4 地址，连接时会核对原有身份。")
            .setPositiveButton("重新连接",(d,n)->{
                String next=input.getText().toString().trim();
                try { Wire.address(next); } catch(IOException e) { toast(e.getMessage()); return; }
                Peer.prefs(this).edit().putString("ip",next).apply();
                stopService(new Intent(this,LinkService.class));
                start();
            }).setNegativeButton("取消",null).show();
    }
    private void openInbox() {
        new Thread(()->{
            Downloads.prepareDirectory();
            runOnUiThread(()->{
                if(isFinishing() || isDestroyed()) return;
                Uri directory=Downloads.directoryUri();
                Intent view=new Intent(Intent.ACTION_VIEW)
                        .setDataAndType(directory,DocumentsContract.Document.MIME_TYPE_DIR)
                        .putExtra(DocumentsContract.EXTRA_INITIAL_URI,directory);
                // Try both Xiaomi variants, then the platform's directory viewer.
                for(String pkg:new String[]{"com.android.fileexplorer","com.mi.android.globalFileexplorer",
                        "com.android.documentsui","com.google.android.documentsui",null}) {
                    if(launchFolder(new Intent(view).setPackage(pkg))) return;
                }
                // This picker is for browsing only. Never route a result to the send action.
                Intent browse=new Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*")
                        .addCategory(Intent.CATEGORY_OPENABLE)
                        .putExtra(DocumentsContract.EXTRA_INITIAL_URI,directory);
                if(!launchFolder(browse)) toast("请在文件管理中打开 "+Downloads.DIRECTORY);
            });
        },"open-inbox").start();
    }
    private boolean launchFolder(Intent intent) {
        try {
            startActivity(intent);
            return true;
        } catch(ActivityNotFoundException | SecurityException e) {
            return false;
        }
    }
    private void pick() {
        Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true);
        startActivityForResult(intent,42);
    }
    protected void onActivityResult(int request,int result,Intent data) {
        super.onActivityResult(request,result,data);
        if(request==42 && result==RESULT_OK && data!=null) {
            collect(data,true);
            if(!pending.isEmpty()) start();
        }
    }
    private void pair() {
        if(busy) return;
        busy=true;
        link.setEnabled(false);
        String input=address.getText().toString().trim();
        status.setText(input.isEmpty()?"正在查找附近的 Mac…":"正在连接…");
        new Thread(()->{
            try {
                String ip=input.isEmpty()?Peer.discover(this,""):input;
                try(Wire w=Wire.connect(ip,null,Wire.PAIR,null)) {
                    w.out.writeUTF(Build.MODEL); w.out.flush();
                    String nonce=w.in.readUTF();
                    if(!nonce.matches("[0-9A-F]{6}")) throw new IOException("配对码格式异常");
                    String code=Wire.code(w.pin,nonce);
                    CompletableFuture<Boolean> confirm=new CompletableFuture<>();
                    choice=confirm;
                    runOnUiThread(()->{
                        if(destroyed) { confirm.complete(false); return; }
                        address.setText(ip);
                        status.setText("请在 Mac 和手机上核对配对码");
                        verification=new AlertDialog.Builder(this).setTitle("核对两端配对码")
                            .setMessage(code+"\n\n请确认 Mac 显示的全部字符一致，再在两端同意配对。")
                            .setPositiveButton("一致，配对",(d,n)->{confirm.complete(true);status.setText("等待 Mac 同意…");})
                            .setNegativeButton("取消",(d,n)->confirm.complete(false))
                            .setOnCancelListener(d->confirm.complete(false)).show();
                    });
                    if(!confirm.get(85,TimeUnit.SECONDS)) throw new IOException("已取消配对");
                    w.reply(Wire.OK); w.check();
                    String token=w.in.readUTF();
                    if(!token.matches("[A-F0-9]{64}")) throw new IOException("配对信息无效");
                    if(!Peer.prefs(this).edit().putString("pin",w.pin).putString("token",token)
                            .putString("ip",ip).putBoolean("enabled",true).commit()) throw new IOException("保存配对失败");
                    runOnUiThread(()->{ if(!destroyed) { busy=false; draw(); start(); } });
                }
            } catch(Exception e) {
                runOnUiThread(()->{
                    if(destroyed) return;
                    if(verification!=null) verification.dismiss();
                    busy=false; link.setEnabled(true);
                    status.setText(e instanceof TimeoutException?"配对超时，请重试":Peer.error(e));
                });
            }
        },"pair").start();
    }
    private int dp(int n) { return Math.round(n*getResources().getDisplayMetrics().density); }
    private GradientDrawable round(int color,int radius) {
        GradientDrawable d=new GradientDrawable(); d.setColor(color); d.setCornerRadius(dp(radius)); return d;
    }
    private void add(LinearLayout p,View v,int margin,int height) {
        LinearLayout.LayoutParams l=new LinearLayout.LayoutParams(-1,height==-2?-2:dp(height));
        l.topMargin=dp(margin); p.addView(v,l);
    }
    private TextView label(LinearLayout p,String s,int size,int color,boolean bold,int margin) {
        TextView v=new TextView(this); v.setText(s); v.setTextSize(size); v.setTextColor(color);
        if(bold) v.setTypeface(Typeface.DEFAULT_BOLD);
        v.setLineSpacing(dp(3),1); add(p,v,margin,-2); return v;
    }
    private Button button(LinearLayout p,String s,boolean primary,Runnable action) {
        Button b=new Button(this); b.setText(s); b.setAllCaps(false); b.setTextSize(16);
        b.setBackground(round(primary?BLUE:0xffe7eeff,15));
        b.setTextColor(primary?Color.WHITE:BLUE); b.setOnClickListener(v->action.run());
        add(p,b,14,54); return b;
    }
    private LinearLayout card(LinearLayout parent) {
        LinearLayout p=new LinearLayout(this); p.setOrientation(LinearLayout.VERTICAL);
        p.setPadding(dp(20),dp(20),dp(20),dp(20)); p.setBackground(round(Color.WHITE,22));
        add(parent,p,18,-2); return p;
    }
    private final class ProgressRow {
        final LinearLayout row;
        final TextView title,detail;
        final ProgressBar bar;
        TransferState shown;
        ProgressRow(LinearLayout parent,int color) {
            row=new LinearLayout(MainActivity.this);
            row.setOrientation(LinearLayout.VERTICAL);
            add(parent,row,14,-2);
            title=label(row,"",15,color,true,0);
            title.setMaxLines(2);
            title.setEllipsize(android.text.TextUtils.TruncateAt.END);
            bar=new ProgressBar(MainActivity.this,null,android.R.attr.progressBarStyleHorizontal);
            bar.setProgressTintList(android.content.res.ColorStateList.valueOf(color));
            bar.setMax(100);
            add(row,bar,4,12);
            detail=label(row,"",13,MUTED,false,3);
            row.setVisibility(View.GONE);
        }
        void render(TransferState state) {
            if(state==shown) return;
            shown=state;
            row.setVisibility(state==null?View.GONE:View.VISIBLE);
            if(state==null) return;
            title.setText(state.title);
            detail.setText(state.detail);
            bar.setIndeterminate(state.percent<0);
            if(state.percent>=0) bar.setProgress(state.percent);
        }
    }
    private void draw() {
        ScrollView scroll=new ScrollView(this); scroll.setBackgroundColor(BG);
        scroll.setFitsSystemWindows(true);
        LinearLayout root=new LinearLayout(this); root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(22),dp(30),dp(22),dp(32)); scroll.addView(root);
        TextView title=label(root,"MyShare",26,INK,true,0);
        title.setCompoundDrawablesWithIntrinsicBounds(R.drawable.logo,0,0,0); title.setCompoundDrawablePadding(dp(12));
        LinearLayout main=card(root);
        LinearLayout inboxParent=root;
        if(!Peer.paired(this)) {
            label(main,"连接你的 Mac",23,INK,true,0);
            label(main,"两台设备接入同一局域网，在 Mac 上打开 MyShare，点击「开始配对」。",15,MUTED,false,10);
            address=new EditText(this); address.setSingleLine(); address.setHint("留空自动查找，或输入 Mac IP");
            address.setTextColor(INK); address.setTextSize(15);
            address.setInputType(android.text.InputType.TYPE_CLASS_PHONE); add(main,address,14,52);
            link=button(main,"查找并配对",true,this::pair);
            status=label(main,pending.isEmpty()?"首次配对后，文件将自动接收。":"配对后将发送 "+pending.size()+" 个文件",14,MUTED,false,14);
        } else {
            headline=label(main,"连接 Mac",24,INK,true,0);
            hint=label(main,Peer.ip(this),14,MUTED,false,8);
            button(main,"选择文件发到 Mac",true,this::pick);
            toggle=button(main,"开启接收",false,()->{
                if(LinkService.active) {
                    Peer.prefs(this).edit().putBoolean("enabled",false).apply();
                    stopService(new Intent(this,LinkService.class));
                } else start();
            });
            change=label(main,"更新 Mac 地址",15,BLUE,true,16);
            change.setOnClickListener(v->changeAddress());
            LinearLayout log=card(root);
            label(log,"传输动态",16,INK,true,0);
            outgoing=new ProgressRow(log,BLUE);
            incoming=new ProgressRow(log,0xff007f76);
            activity=label(log,"暂无传输记录",15,BLUE,false,10);
            inboxParent=log;
        }
        button(inboxParent,"打开接受目录",false,this::openInbox);
        if(Peer.paired(this)) {
            TextView remove=label(root,"解除配对",15,BLUE,true,22);
            remove.setOnClickListener(v->new AlertDialog.Builder(this).setTitle("解除配对？")
                .setMessage("当前传输将中断。重新配对前，请在 Mac 端也解除配对。")
                .setPositiveButton("解除",(d,n)->{
                    stopService(new Intent(this,LinkService.class));
                    Peer.prefs(this).edit().clear().apply();
                    LinkService.last=""; pending.clear(); toggle=null; draw();
                }).setNegativeButton("取消",null).show());
        }
        setContentView(scroll);
    }
}

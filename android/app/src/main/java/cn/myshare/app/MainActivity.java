package cn.myshare.app;

import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.net.Uri;
import android.os.*;
import android.provider.DocumentsContract;
import android.text.Editable;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.view.*;
import android.widget.*;
import cn.myshare.core.Wire;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;

public final class MainActivity extends Activity {
    private boolean dark;
    private int cBg,cCard,cBorder,cInk,cMuted,cBlue,cSecondaryBg,cRipple,cDanger,cGreen,cOrange,cTeal,cInputBg;

    private final ArrayList<Uri> pending=new ArrayList<>();
    private String pendingText;
    private TextView headline,hint,activity,status,change,badgeDot,badgeText,clearBtn,pendingQueueText,devicesBtn;
    private LinearLayout badgeBox,historyList,pendingQueueBox;
    private ProgressRow outgoing,incoming;
    private EditText address;
    private Button toggle,link;
    private Dialog verification;
    private volatile CompletableFuture<Boolean> choice;
    private volatile boolean destroyed;
    private boolean busy;
    private boolean historyExpanded;
    private long lastHistoryHeadId=-1;
    private int lastHistorySize=-1;
    private boolean lastHistoryExpanded;

    private void loadPalette() {
        int mode=getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        dark=(mode==Configuration.UI_MODE_NIGHT_YES);
        if(dark) {
            cBg=0xff0f1420;
            cCard=0xff182032;
            cBorder=0x22ffffff;
            cInk=0xffedf3ff;
            cMuted=0xff96a8c6;
            cBlue=0xff4c82f7;
            cSecondaryBg=0xff223150;
            cRipple=0x33ffffff;
            cDanger=0xfff26b6b;
            cGreen=0xff34d399;
            cOrange=0xfffbbf24;
            cTeal=0xff2dd4bf;
            cInputBg=0xff111827;
        } else {
            cBg=0xfff2f5fc;
            cCard=0xffffffff;
            cBorder=0x161849c6;
            cInk=0xff14264a;
            cMuted=0xff516583;
            cBlue=0xff1849c6;
            cSecondaryBg=0xffe7eeff;
            cRipple=0x221849c6;
            cDanger=0xffc62828;
            cGreen=0xff16a34a;
            cOrange=0xffd97706;
            cTeal=0xff007f76;
            cInputBg=0xfff7f9ff;
        }
    }

    private void syncState() {
        if(destroyed) return;
        String notice=LinkService.consumeNotice();
        if(notice!=null) toast(notice);
        boolean paired=Peer.paired(this);
        if(badgeBox!=null) {
            boolean on=LinkService.active, ready=LinkService.online;
            int dotColor=!paired?cMuted:(ready?cGreen:(on?cOrange:cMuted));
            String text=!paired?"未配对":(ready?"已连接":(on?"连接中":"已暂停"));
            badgeDot.setBackground(round(dotColor,6));
            badgeText.setText(text);
            badgeText.setTextColor(dotColor);
            badgeBox.setBackground(round((dotColor & 0x00ffffff) | (dark?0x26000000:0x18000000),14));
        }
        if(paired && toggle!=null) {
            boolean on=LinkService.active, ready=LinkService.online;
            String activeName=Peer.activeName(this);
            int deviceCount=Peer.list(this).size();
            headline.setText(ready?activeName+" 已连接":on?"正在连接 "+activeName:"接收已暂停 · "+activeName);
            hint.setText(ready?"已配对  ·  "+Peer.ip(this):
                on?"请保持 Mac 端运行，并接入同一局域网":"开启接收后，Mac 可直接发送文件与文本");
            if(devicesBtn!=null) {
                devicesBtn.setText(deviceCount>1?"切换设备 ("+deviceCount+")":"多设备管理");
            }
            toggle.setText(on?"暂停接收":"开启接收");
            change.setVisibility(ready?View.GONE:View.VISIBLE);
            if(pendingQueueBox!=null) {
                int pq=LinkService.pendingUploadCount(Peer.activePin(this));
                pendingQueueBox.setVisibility(pq>0?View.VISIBLE:View.GONE);
                if(pq>0) pendingQueueText.setText("待发队列："+pq+" 个项目（Mac 上线后自动发送）");
            }
            TransferState sent=LinkService.sending,received=LinkService.receiving;
            outgoing.render(sent);
            incoming.render(received);
            renderHistory(sent!=null || received!=null);
        }
    }

    private void renderHistory(boolean transferring) {
        if(historyList==null || activity==null) return;
        List<LinkService.HistoryItem> items=LinkService.historySnapshot();
        long headId=items.isEmpty()?-1:items.get(0).id;
        boolean empty=items.isEmpty();
        if(clearBtn!=null) clearBtn.setVisibility(empty?View.GONE:View.VISIBLE);
        if(empty) {
            historyExpanded=false;
            historyList.setVisibility(View.GONE);
            activity.setVisibility(transferring?View.GONE:View.VISIBLE);
            activity.setText(LinkService.last.isEmpty()?"暂无传输记录":LinkService.last);
            lastHistoryHeadId=-1;
            lastHistorySize=0;
            lastHistoryExpanded=false;
            return;
        }
        activity.setVisibility(View.GONE);
        historyList.setVisibility(View.VISIBLE);
        if(items.size()<=15) historyExpanded=false;
        if(headId==lastHistoryHeadId && items.size()==lastHistorySize && historyExpanded==lastHistoryExpanded) return;
        lastHistoryHeadId=headId;
        lastHistorySize=items.size();
        lastHistoryExpanded=historyExpanded;
        historyList.removeAllViews();
        int limit=historyExpanded?items.size():Math.min(items.size(),15);
        for(int i=0;i<limit;i++) {
            LinkService.HistoryItem item=items.get(i);
            historyList.addView(buildHistoryRow(item));
        }
        if(items.size()>15) {
            TextView expandBtn=new TextView(this);
            expandBtn.setText(historyExpanded?"收起列表":"展开全部（还有 "+(items.size()-15)+" 条）");
            expandBtn.setTextSize(13.5f);
            expandBtn.setTextColor(cBlue);
            expandBtn.setTypeface(Typeface.DEFAULT_BOLD);
            expandBtn.setGravity(Gravity.CENTER);
            expandBtn.setPadding(dp(12),dp(10),dp(12),dp(10));
            expandBtn.setBackground(ripple(dark?0xff1e2940:0xfff1f5ff,12,0));
            LinearLayout.LayoutParams exLp=new LinearLayout.LayoutParams(-1,-2);
            exLp.topMargin=dp(10);
            expandBtn.setOnClickListener(v->{
                historyExpanded=!historyExpanded;
                renderHistory(LinkService.sending!=null || LinkService.receiving!=null);
            });
            historyList.addView(expandBtn,exLp);
        }
    }

    private View buildBadgeView(LinkService.HistoryItem item) {
        FrameLayout box=new FrameLayout(this);
        int iconRes=0;
        String tag=null;
        int tint;
        if(item.isText) {
            String raw=item.textContent==null?"":item.textContent.trim().toLowerCase(Locale.ROOT);
            iconRes=(raw.startsWith("http://") || raw.startsWith("https://"))?R.drawable.ic_file_link:R.drawable.ic_file_text;
            tint=item.sending?cBlue:cTeal;
        } else {
            String name=item.title==null?"":item.title;
            int dot=name.lastIndexOf('.');
            String ext=(dot>0 && dot<name.length()-1)?name.substring(dot+1).toLowerCase(Locale.ROOT):"";
            switch(ext) {
                case "jpg": case "jpeg": case "png": case "heic": case "heif": case "webp":
                case "gif": case "bmp": case "svg": case "avif": case "tif": case "tiff":
                case "ico": case "raw": case "dng":
                    iconRes=R.drawable.ic_file_image;
                    tint=dark?0xffa78bfa:0xff8b5cf6;
                    break;
                case "mp4": case "mov": case "mkv": case "avi": case "webm": case "m4v":
                case "flv": case "wmv": case "3gp":
                    iconRes=R.drawable.ic_file_video;
                    tint=dark?0xfffb7185:0xffe11d48;
                    break;
                case "mp3": case "wav": case "m4a": case "aac": case "flac": case "ogg":
                case "opus": case "wma": case "aiff":
                    iconRes=R.drawable.ic_file_audio;
                    tint=dark?0xfffb923c:0xffea580c;
                    break;
                case "pdf":
                    iconRes=R.drawable.ic_file_pdf;
                    tint=dark?0xfff87171:0xffdc2626;
                    break;
                case "doc": case "docx": case "pages": case "rtf": case "txt": case "md":
                case "markdown": case "odt":
                    iconRes=R.drawable.ic_file_doc;
                    tint=dark?0xff60a5fa:0xff2563eb;
                    break;
                case "xls": case "xlsx": case "csv": case "numbers": case "ods": case "tsv":
                    iconRes=R.drawable.ic_file_sheet;
                    tint=dark?0xff4ade80:0xff16a34a;
                    break;
                case "ppt": case "pptx": case "key": case "odp":
                    iconRes=R.drawable.ic_file_slide;
                    tint=dark?0xfffbbf24:0xffd97706;
                    break;
                case "zip": case "rar": case "7z": case "tar": case "gz": case "tgz":
                case "bz2": case "xz": case "zst":
                    iconRes=R.drawable.ic_file_archive;
                    tint=dark?0xfff59e0b:0xffb45309;
                    break;
                case "apk": case "aab": case "dmg": case "pkg": case "ipa": case "exe":
                case "msi": case "app": case "deb": case "rpm":
                    iconRes=R.drawable.ic_file_package;
                    tint=dark?0xff2dd4bf:0xff0d9488;
                    break;
                case "json": case "xml": case "yaml": case "yml": case "toml": case "ini":
                case "html": case "htm": case "css": case "js": case "jsx": case "ts": case "tsx":
                case "py": case "java": case "kt": case "swift": case "c": case "cpp": case "h":
                case "go": case "rs": case "rb": case "php": case "sql": case "sh": case "zsh":
                case "bash": case "log": case "plist":
                    iconRes=R.drawable.ic_file_code;
                    tint=dark?0xff818cf8:0xff4f46e5;
                    break;
                default:
                    tint=dark?0xff94a3b8:0xff64748b;
                    String upper=ext.toUpperCase(Locale.ROOT);
                    if(upper.matches("[A-Z0-9]{1,4}")) {
                        tag=upper;
                    } else {
                        iconRes=R.drawable.ic_file_generic;
                    }
                    break;
            }
        }
        int bgAlpha=dark?0x30000000:0x1c000000;
        box.setBackground(round((tint & 0x00ffffff) | bgAlpha,10));
        if(tag!=null) {
            TextView tv=new TextView(this);
            tv.setText(tag);
            tv.setTextSize(tag.length()>=4?9f:10.5f);
            tv.setTypeface(Typeface.DEFAULT_BOLD);
            tv.setTextColor(tint);
            tv.setGravity(Gravity.CENTER);
            tv.setSingleLine(true);
            box.addView(tv,new FrameLayout.LayoutParams(-1,-1));
        } else {
            ImageView iv=new ImageView(this);
            iv.setImageResource(iconRes);
            iv.setImageTintList(ColorStateList.valueOf(tint));
            FrameLayout.LayoutParams ivLp=new FrameLayout.LayoutParams(dp(20),dp(20),Gravity.CENTER);
            box.addView(iv,ivLp);
        }
        return box;
    }

    private View buildHistoryRow(LinkService.HistoryItem item) {
        LinearLayout row=new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(10),dp(10),dp(10),dp(10));
        row.setBackground(ripple(dark?0xff1e2940:0xfff7f9ff,12,0));
        LinearLayout.LayoutParams lp=new LinearLayout.LayoutParams(-1,-2);
        lp.topMargin=dp(8);
        row.setLayoutParams(lp);

        View badge=buildBadgeView(item);
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(36),dp(36));
        iconLp.rightMargin=dp(11);
        row.addView(badge,iconLp);

        LinearLayout center=new LinearLayout(this);
        center.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams centerLp=new LinearLayout.LayoutParams(0,-2,1f);
        row.addView(center,centerLp);

        TextView title=new TextView(this);
        title.setText(item.title);
        title.setTextSize(14);
        title.setTextColor(cInk);
        title.setMaxLines(1);
        title.setEllipsize(TextUtils.TruncateAt.MIDDLE);
        center.addView(title);

        TextView sub=new TextView(this);
        String dir=item.sending?"↑":"↓";
        String actionHint=item.isText?"点击复制":(item.uri!=null?"点击打开 · 长按分享":"已发送");
        sub.setText(item.displayTime()+"  ·  "+dir+" "+item.meta+"  ·  "+actionHint);
        sub.setTextSize(12);
        sub.setTextColor(cMuted);
        sub.setMaxLines(1);
        sub.setEllipsize(TextUtils.TruncateAt.END);
        center.addView(sub);

        row.setOnClickListener(v->{
            if(item.isText && item.textContent!=null) {
                ClipboardManager cm=getSystemService(ClipboardManager.class);
                if(cm!=null) {
                    cm.setPrimaryClip(ClipData.newPlainText("MyShare",item.textContent));
                    toast("已复制文本到剪贴板");
                }
            } else if(item.uri!=null) {
                openSavedFile(item);
            } else {
                toast("已发送："+item.title);
            }
        });
        if(item.uri!=null) {
            row.setOnLongClickListener(v->{
                shareSavedFile(item);
                return true;
            });
        }
        return row;
    }

    private void openSavedFile(LinkService.HistoryItem item) {
        String mime=(item.mimeType==null || item.mimeType.isEmpty())?"*/*":item.mimeType;
        Intent view=new Intent(Intent.ACTION_VIEW)
                .setDataAndType(item.uri,mime)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        view.setClipData(ClipData.newRawUri("MyShare",item.uri));
        try { startActivity(view); }
        catch(ActivityNotFoundException e) { toast("没有找到可打开此文件的应用"); }
        catch(SecurityException e) { toast("原文件访问权限已失效"); }
    }

    private void shareSavedFile(LinkService.HistoryItem item) {
        String mime=(item.mimeType==null || item.mimeType.isEmpty())?"*/*":item.mimeType;
        Intent share=new Intent(Intent.ACTION_SEND)
                .setType(mime)
                .putExtra(Intent.EXTRA_STREAM,item.uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        share.setClipData(ClipData.newRawUri("MyShare",item.uri));
        try { startActivity(Intent.createChooser(share,"转发文件")); }
        catch(ActivityNotFoundException | SecurityException e) { toast("无法分享该文件"); }
    }

    public void onCreate(Bundle saved) {
        super.onCreate(saved);
        LinkService.ensureHistoryLoaded(this);
        loadPalette();
        if(saved!=null) {
            ArrayList<Uri> cached=saved.getParcelableArrayList("pending");
            if(cached!=null) pending.addAll(cached);
            pendingText=saved.getString("pendingText");
        } else if((getIntent().getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)==0) {
            collect(getIntent(),false);
        }
        draw();
        configureSystemBars();
        if(Peer.paired(this)) {
            if(!pending.isEmpty() || pendingText!=null || (!LinkService.active && Peer.prefs(this).getBoolean("enabled",true))) start();
        }
    }

    private static final class Api30 {
        static void setSystemBarsAppearance(Window w,boolean dark) {
            WindowInsetsController c=w.getInsetsController();
            if(c!=null) {
                int mask=WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                c.setSystemBarsAppearance(dark?0:mask,mask);
            }
        }
        static Insets systemBars(WindowInsets insets) {
            return insets.getInsets(WindowInsets.Type.systemBars());
        }
    }

    @SuppressWarnings("deprecation")
    private void configureSystemBars() {
        Window w=getWindow();
        w.setStatusBarColor(cBg);
        w.setNavigationBarColor(cBg);
        View decor=w.getDecorView();
        if(Build.VERSION.SDK_INT>=30) {
            decor.post(()->{
                if(destroyed) return;
                try { Api30.setSystemBarsAppearance(w,dark); }
                catch(Throwable ignored) {}
            });
        } else {
            int flags=dark?0:(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
            decor.setSystemUiVisibility(flags);
        }
    }

    protected void onSaveInstanceState(Bundle b) {
        b.putParcelableArrayList("pending",pending);
        b.putString("pendingText",pendingText);
        super.onSaveInstanceState(b);
    }

    protected void onStart() {
        super.onStart();
        LinkService.setListener(this::syncState);
        syncState();
    }

    protected void onStop() {
        LinkService.setListener(null);
        super.onStop();
    }

    protected void onDestroy() {
        destroyed=true;
        LinkService.setListener(null);
        if(choice!=null) choice.complete(false);
        if(verification!=null) verification.dismiss();
        super.onDestroy();
    }

    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        collect(intent,false);
        if((!pending.isEmpty() || pendingText!=null) && Peer.paired(this)) start();
    }

    private void toast(String msg) { Toast.makeText(this,msg,Toast.LENGTH_SHORT).show(); }

    private void collect(Intent i,boolean picked) {
        LinkedHashSet<Uri> uris=new LinkedHashSet<>();
        try {
            if(Intent.ACTION_SEND.equals(i.getAction())) {
                Uri u=i.getParcelableExtra(Intent.EXTRA_STREAM);
                if(u!=null) uris.add(u);
                else {
                    CharSequence text=i.getCharSequenceExtra(Intent.EXTRA_TEXT);
                    if(text!=null && !text.toString().trim().isEmpty()) {
                        pendingText=text.toString();
                        return;
                    }
                }
            } else if(Intent.ACTION_SEND_MULTIPLE.equals(i.getAction())) {
                ArrayList<Uri> list=i.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
                if(list!=null) uris.addAll(list);
            } else if(!picked) return;
            ClipData clip=i.getClipData();
            if(clip!=null) for(int j=0;j<clip.getItemCount();j++) {
                Uri u=clip.getItemAt(j).getUri();
                if(u!=null) uris.add(u);
            }
            if(i.getData()!=null && (picked || uris.isEmpty())) uris.add(i.getData());
            int n=pending.size();
            for(Uri u:uris) if(u!=null && "content".equals(u.getScheme())) pending.add(u);
            if(n==pending.size()) toast("请选择文件、照片、视频或文本");
        } catch(RuntimeException e) { toast("无法读取分享内容，请重新选择"); }
    }

    private void start() {
        Intent service=new Intent(this,LinkService.class);
        if(!pending.isEmpty()) {
            ClipData clip=ClipData.newRawUri("MyShare",pending.get(0));
            for(int j=1;j<pending.size();j++) clip.addItem(new ClipData.Item(pending.get(j)));
            service.setClipData(clip);
            service.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        }
        if(pendingText!=null && !pendingText.trim().isEmpty()) {
            service.putExtra(LinkService.EXTRA_SEND_TEXT,pendingText);
        }
        try {
            startForegroundService(service);
            Peer.prefs(this).edit().putBoolean("enabled",true).apply();
            pending.clear();
            pendingText=null;
            if(Build.VERSION.SDK_INT>=33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)!=PackageManager.PERMISSION_GRANTED
                    && !Peer.prefs(this).getBoolean("asked",false)) {
                Peer.prefs(this).edit().putBoolean("asked",true).apply();
                requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS},9);
            }
        } catch(RuntimeException e) { toast("无法启动传输，请重新打开应用或选择文件"); }
    }

    private void sendClipboard() {
        ClipboardManager cm=getSystemService(ClipboardManager.class);
        if(cm==null || !cm.hasPrimaryClip()) { toast("剪贴板里暂无文本"); return; }
        ClipData clip=cm.getPrimaryClip();
        if(clip==null || clip.getItemCount()==0) { toast("剪贴板里暂无文本"); return; }
        CharSequence cs=clip.getItemAt(0).coerceToText(this);
        String text=cs==null?"":cs.toString();
        if(text.trim().isEmpty()) { toast("剪贴板里暂无文本"); return; }
        pendingText=text;
        start();
        toast("正在发送剪贴板文本…");
    }

    private void openTextDialog() {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        // Header row: icon + title + live character count pill
        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        sheet.addView(header,new LinearLayout.LayoutParams(-1,-2));

        FrameLayout iconBox=new FrameLayout(this);
        iconBox.setBackground(round((cBlue & 0x00ffffff) | (dark?0x30000000:0x1a000000),10));
        ImageView icon=new ImageView(this);
        icon.setImageResource(R.drawable.ic_file_text);
        icon.setImageTintList(ColorStateList.valueOf(cBlue));
        iconBox.addView(icon,new FrameLayout.LayoutParams(dp(18),dp(18),Gravity.CENTER));
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(34),dp(34));
        iconLp.rightMargin=dp(10);
        header.addView(iconBox,iconLp);

        TextView title=new TextView(this);
        title.setText("发送文本到 Mac");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        TextView counter=new TextView(this);
        counter.setText("0 字");
        counter.setTextSize(12);
        counter.setTextColor(cMuted);
        counter.setPadding(dp(9),dp(4),dp(9),dp(4));
        counter.setBackground(round(dark?0x22ffffff:0x101849c6,10));
        header.addView(counter,new LinearLayout.LayoutParams(-2,-2));

        // Rounded multiline editor matching MyShare card style
        EditText input=new EditText(this);
        input.setBackground(borderedRound(cInputBg,14,cBorder));
        input.setHint("输入或粘贴要发送的文字、网址或验证码…");
        input.setHintTextColor(cMuted);
        input.setTextColor(cInk);
        input.setTextSize(15);
        input.setLineSpacing(dp(4),1f);
        input.setMinLines(4);
        input.setMaxLines(8);
        input.setGravity(Gravity.TOP | Gravity.START);
        input.setPadding(dp(14),dp(12),dp(14),dp(12));
        input.setVerticalScrollBarEnabled(true);
        LinearLayout.LayoutParams inputLp=new LinearLayout.LayoutParams(-1,-2);
        inputLp.topMargin=dp(14);
        sheet.addView(input,inputLp);

        // Quick helper bar: paste clipboard + clear input
        LinearLayout tools=new LinearLayout(this);
        tools.setOrientation(LinearLayout.HORIZONTAL);
        tools.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams toolsLp=new LinearLayout.LayoutParams(-1,-2);
        toolsLp.topMargin=dp(10);
        sheet.addView(tools,toolsLp);

        TextView pasteBtn=new TextView(this);
        pasteBtn.setText("粘贴剪贴板");
        pasteBtn.setTextSize(13);
        pasteBtn.setTextColor(cBlue);
        pasteBtn.setTypeface(Typeface.DEFAULT_BOLD);
        pasteBtn.setPadding(dp(12),dp(6),dp(12),dp(6));
        pasteBtn.setBackground(ripple(cSecondaryBg,10,0));
        tools.addView(pasteBtn,new LinearLayout.LayoutParams(-2,-2));

        View spacer=new View(this);
        tools.addView(spacer,new LinearLayout.LayoutParams(0,1,1f));

        TextView resetBtn=new TextView(this);
        resetBtn.setText("清空内容");
        resetBtn.setTextSize(13);
        resetBtn.setTextColor(cMuted);
        resetBtn.setPadding(dp(10),dp(6),dp(4),dp(6));
        resetBtn.setVisibility(View.GONE);
        resetBtn.setOnClickListener(v->input.setText(""));
        tools.addView(resetBtn,new LinearLayout.LayoutParams(-2,-2));

        // Action buttons: Cancel + Send
        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(16);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",dialog::dismiss);
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button sendBtn=new Button(this);
        sendBtn.setText("发送");
        sendBtn.setAllCaps(false);
        sendBtn.setTextSize(15);
        sendBtn.setTypeface(Typeface.DEFAULT_BOLD);
        sendBtn.setStateListAnimator(null);
        sendBtn.setBackground(ripple(cBlue,12,0));
        sendBtn.setTextColor(Color.WHITE);
        sendBtn.setEnabled(false);
        sendBtn.setAlpha(0.42f);
        LinearLayout.LayoutParams sendLp=new LinearLayout.LayoutParams(0,dp(46),1.35f);
        sendLp.leftMargin=dp(6);
        actions.addView(sendBtn,sendLp);

        Runnable syncButton=()->{
            String raw=input.getText()==null?"":input.getText().toString();
            int len=raw.length();
            boolean valid=!raw.trim().isEmpty();
            counter.setText(len+" 字");
            resetBtn.setVisibility(len>0?View.VISIBLE:View.GONE);
            sendBtn.setEnabled(valid);
            sendBtn.setAlpha(valid?1f:0.42f);
        };

        input.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            public void onTextChanged(CharSequence s,int start,int before,int count) {}
            public void afterTextChanged(Editable s) { syncButton.run(); }
        });

        pasteBtn.setOnClickListener(v->{
            ClipboardManager cm=getSystemService(ClipboardManager.class);
            if(cm==null || !cm.hasPrimaryClip() || cm.getPrimaryClip()==null || cm.getPrimaryClip().getItemCount()==0) {
                toast("剪贴板里暂无文本");
                return;
            }
            CharSequence cs=cm.getPrimaryClip().getItemAt(0).coerceToText(this);
            String clipText=cs==null?"":cs.toString();
            if(clipText.trim().isEmpty()) { toast("剪贴板里暂无文本"); return; }
            input.setText(clipText);
            input.setSelection(clipText.length());
        });

        sendBtn.setOnClickListener(v->{
            String text=input.getText().toString();
            if(text.trim().isEmpty()) { toast("发送内容不能为空"); return; }
            dialog.dismiss();
            pendingText=text;
            start();
        });

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.94f),dp(440));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
            w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE | WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        }
        dialog.show();
        input.requestFocus();
    }

    private void showConfirmDialog(int iconRes,String titleText,String messageText,String confirmText,boolean destructive,Runnable onConfirm) {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        int accent=destructive?cDanger:cBlue;

        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        sheet.addView(header,new LinearLayout.LayoutParams(-1,-2));

        FrameLayout iconBox=new FrameLayout(this);
        iconBox.setBackground(round((accent & 0x00ffffff) | (dark?0x30000000:0x1a000000),10));
        ImageView icon=new ImageView(this);
        icon.setImageResource(iconRes);
        icon.setImageTintList(ColorStateList.valueOf(accent));
        iconBox.addView(icon,new FrameLayout.LayoutParams(dp(19),dp(19),Gravity.CENTER));
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(36),dp(36));
        iconLp.rightMargin=dp(11);
        header.addView(iconBox,iconLp);

        TextView title=new TextView(this);
        title.setText(titleText);
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        TextView body=new TextView(this);
        body.setText(messageText);
        body.setTextSize(14.5f);
        body.setTextColor(cMuted);
        body.setLineSpacing(dp(4),1f);
        LinearLayout.LayoutParams bodyLp=new LinearLayout.LayoutParams(-1,-2);
        bodyLp.topMargin=dp(12);
        sheet.addView(body,bodyLp);

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(18);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",dialog::dismiss);
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button okBtn=new Button(this);
        okBtn.setText(confirmText);
        okBtn.setAllCaps(false);
        okBtn.setTextSize(15);
        okBtn.setTypeface(Typeface.DEFAULT_BOLD);
        okBtn.setStateListAnimator(null);
        okBtn.setBackground(ripple(accent,12,0));
        okBtn.setTextColor(Color.WHITE);
        okBtn.setOnClickListener(v->{
            dialog.dismiss();
            onConfirm.run();
        });
        LinearLayout.LayoutParams okLp=new LinearLayout.LayoutParams(0,dp(46),1.25f);
        okLp.leftMargin=dp(6);
        actions.addView(okBtn,okLp);

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.90f),dp(390));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
        }
        dialog.show();
    }

    private void changeAddress() {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        sheet.addView(header,new LinearLayout.LayoutParams(-1,-2));

        FrameLayout iconBox=new FrameLayout(this);
        iconBox.setBackground(round((cBlue & 0x00ffffff) | (dark?0x30000000:0x1a000000),10));
        ImageView icon=new ImageView(this);
        icon.setImageResource(R.drawable.ic_file_link);
        icon.setImageTintList(ColorStateList.valueOf(cBlue));
        iconBox.addView(icon,new FrameLayout.LayoutParams(dp(19),dp(19),Gravity.CENTER));
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(36),dp(36));
        iconLp.rightMargin=dp(11);
        header.addView(iconBox,iconLp);

        TextView title=new TextView(this);
        title.setText("更新 Mac 地址");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        TextView desc=new TextView(this);
        desc.setText("输入配对电脑上的局域网 IPv4 地址，连接时会核对原有身份。");
        desc.setTextSize(13.5f);
        desc.setTextColor(cMuted);
        desc.setLineSpacing(dp(3),1f);
        LinearLayout.LayoutParams descLp=new LinearLayout.LayoutParams(-1,-2);
        descLp.topMargin=dp(10);
        sheet.addView(desc,descLp);

        EditText input=new EditText(this);
        input.setSingleLine(true);
        input.setText(Peer.ip(this));
        input.setHint("例如 192.168.1.22");
        input.setHintTextColor(cMuted);
        input.setTextColor(cInk);
        input.setTextSize(16);
        input.setTypeface(Typeface.MONOSPACE);
        input.setInputType(android.text.InputType.TYPE_CLASS_PHONE);
        input.setSelectAllOnFocus(true);
        input.setBackground(borderedRound(cInputBg,14,cBorder));
        input.setPadding(dp(14),dp(12),dp(14),dp(12));
        LinearLayout.LayoutParams inputLp=new LinearLayout.LayoutParams(-1,dp(50));
        inputLp.topMargin=dp(14);
        sheet.addView(input,inputLp);

        TextView errorLabel=new TextView(this);
        errorLabel.setTextSize(12.5f);
        errorLabel.setTextColor(cDanger);
        errorLabel.setVisibility(View.GONE);
        LinearLayout.LayoutParams errLp=new LinearLayout.LayoutParams(-1,-2);
        errLp.topMargin=dp(6);
        sheet.addView(errorLabel,errLp);

        input.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            public void onTextChanged(CharSequence s,int start,int before,int count) {}
            public void afterTextChanged(Editable s) { errorLabel.setVisibility(View.GONE); }
        });

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(18);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",dialog::dismiss);
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button okBtn=new Button(this);
        okBtn.setText("重新连接");
        okBtn.setAllCaps(false);
        okBtn.setTextSize(15);
        okBtn.setTypeface(Typeface.DEFAULT_BOLD);
        okBtn.setStateListAnimator(null);
        okBtn.setBackground(ripple(cBlue,12,0));
        okBtn.setTextColor(Color.WHITE);
        okBtn.setOnClickListener(v->{
            String next=input.getText().toString().trim();
            try { Wire.address(next); }
            catch(IOException e) {
                errorLabel.setText(e.getMessage());
                errorLabel.setVisibility(View.VISIBLE);
                return;
            }
            dialog.dismiss();
            Peer.Device current=Peer.active(this);
            if(current!=null) Peer.updateIp(this,current.pin,next);
            stopService(new Intent(this,LinkService.class));
            start();
        });
        LinearLayout.LayoutParams okLp=new LinearLayout.LayoutParams(0,dp(46),1.3f);
        okLp.leftMargin=dp(6);
        actions.addView(okBtn,okLp);

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.92f),dp(420));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
            w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE | WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        }
        dialog.show();
        input.requestFocus();
    }

    private Dialog showPairVerificationDialog(String code,CompletableFuture<Boolean> confirm,TextView targetStatus) {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        sheet.addView(header,new LinearLayout.LayoutParams(-1,-2));

        FrameLayout iconBox=new FrameLayout(this);
        iconBox.setBackground(round((cBlue & 0x00ffffff) | (dark?0x30000000:0x1a000000),10));
        ImageView icon=new ImageView(this);
        icon.setImageResource(R.drawable.ic_file_link);
        icon.setImageTintList(ColorStateList.valueOf(cBlue));
        iconBox.addView(icon,new FrameLayout.LayoutParams(dp(19),dp(19),Gravity.CENTER));
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(36),dp(36));
        iconLp.rightMargin=dp(11);
        header.addView(iconBox,iconLp);

        TextView title=new TextView(this);
        title.setText("核对两端配对码");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        TextView codeBox=new TextView(this);
        codeBox.setText(code);
        codeBox.setTextSize(18);
        codeBox.setTextColor(cBlue);
        codeBox.setTypeface(Typeface.MONOSPACE,Typeface.BOLD);
        codeBox.setGravity(Gravity.CENTER);
        codeBox.setPadding(dp(14),dp(16),dp(14),dp(16));
        codeBox.setBackground(borderedRound(cInputBg,14,(cBlue & 0x00ffffff) | (dark?0x55000000:0x33000000)));
        LinearLayout.LayoutParams codeLp=new LinearLayout.LayoutParams(-1,-2);
        codeLp.topMargin=dp(14);
        sheet.addView(codeBox,codeLp);

        TextView desc=new TextView(this);
        desc.setText("请确认 Mac 显示的全部字符完全一致，再在两端同意配对。");
        desc.setTextSize(13.5f);
        desc.setTextColor(cMuted);
        desc.setLineSpacing(dp(4),1f);
        LinearLayout.LayoutParams descLp=new LinearLayout.LayoutParams(-1,-2);
        descLp.topMargin=dp(12);
        sheet.addView(desc,descLp);

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(18);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",()->{
            confirm.complete(false);
            dialog.dismiss();
        });
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button okBtn=new Button(this);
        okBtn.setText("一致，配对");
        okBtn.setAllCaps(false);
        okBtn.setTextSize(15);
        okBtn.setTypeface(Typeface.DEFAULT_BOLD);
        okBtn.setStateListAnimator(null);
        okBtn.setBackground(ripple(cBlue,12,0));
        okBtn.setTextColor(Color.WHITE);
        okBtn.setOnClickListener(v->{
            confirm.complete(true);
            if(targetStatus!=null) targetStatus.setText("等待 Mac 同意…");
            dialog.dismiss();
        });
        LinearLayout.LayoutParams okLp=new LinearLayout.LayoutParams(0,dp(46),1.3f);
        okLp.leftMargin=dp(6);
        actions.addView(okBtn,okLp);

        dialog.setOnCancelListener(d->confirm.complete(false));
        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.92f),dp(420));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
        }
        dialog.show();
        return dialog;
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
                .setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION);
        startActivityForResult(intent,42);
    }

    protected void onActivityResult(int request,int result,Intent data) {
        super.onActivityResult(request,result,data);
        if(request==42 && result==RESULT_OK && data!=null) {
            int before=pending.size();
            collect(data,true);
            for(int i=before;i<pending.size();i++) {
                try { getContentResolver().takePersistableUriPermission(pending.get(i),Intent.FLAG_GRANT_READ_URI_PERMISSION); }
                catch(RuntimeException ignored) {}
            }
            if(!pending.isEmpty()) start();
        }
    }

    private void showDevicesDialog() {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        List<Peer.Device> devices=Peer.list(this);
        Peer.Device current=Peer.active(this);

        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        sheet.addView(header,new LinearLayout.LayoutParams(-1,-2));

        FrameLayout iconBox=new FrameLayout(this);
        iconBox.setBackground(round((cBlue & 0x00ffffff) | (dark?0x30000000:0x1a000000),10));
        ImageView icon=new ImageView(this);
        icon.setImageResource(R.drawable.ic_file_link);
        icon.setImageTintList(ColorStateList.valueOf(cBlue));
        iconBox.addView(icon,new FrameLayout.LayoutParams(dp(19),dp(19),Gravity.CENTER));
        LinearLayout.LayoutParams iconLp=new LinearLayout.LayoutParams(dp(36),dp(36));
        iconLp.rightMargin=dp(11);
        header.addView(iconBox,iconLp);

        TextView title=new TextView(this);
        title.setText("已配对的 Mac");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        TextView countBadge=new TextView(this);
        countBadge.setText(devices.size()+" 台");
        countBadge.setTextSize(12);
        countBadge.setTextColor(cMuted);
        countBadge.setPadding(dp(9),dp(4),dp(9),dp(4));
        countBadge.setBackground(round(dark?0x22ffffff:0x101849c6,10));
        header.addView(countBadge,new LinearLayout.LayoutParams(-2,-2));

        TextView sub=new TextView(this);
        sub.setText("点选设备即可切换当前连接目标，所有设备均保留独立的证书校验。");
        sub.setTextSize(13);
        sub.setTextColor(cMuted);
        sub.setLineSpacing(dp(3),1f);
        LinearLayout.LayoutParams subLp=new LinearLayout.LayoutParams(-1,-2);
        subLp.topMargin=dp(8);
        sheet.addView(sub,subLp);

        LinearLayout listBox=new LinearLayout(this);
        listBox.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams listLp=new LinearLayout.LayoutParams(-1,-2);
        listLp.topMargin=dp(12);
        sheet.addView(listBox,listLp);

        for(Peer.Device d:devices) {
            boolean isActive=current!=null && current.pin.equals(d.pin);
            LinearLayout row=new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(dp(12),dp(11),dp(10),dp(11));
            int rowBg=isActive?((cBlue & 0x00ffffff) | (dark?0x2c000000:0x14000000)):(dark?0xff1e2940:0xfff7f9ff);
            row.setBackground(ripple(rowBg,14,isActive?((cBlue & 0x00ffffff) | 0x55000000):0));
            LinearLayout.LayoutParams rowLp=new LinearLayout.LayoutParams(-1,-2);
            rowLp.topMargin=dp(8);
            listBox.addView(row,rowLp);

            TextView dot=new TextView(this);
            dot.setBackground(round(isActive?cBlue:cMuted,5));
            LinearLayout.LayoutParams dotLp=new LinearLayout.LayoutParams(dp(9),dp(9));
            dotLp.rightMargin=dp(10);
            row.addView(dot,dotLp);

            LinearLayout info=new LinearLayout(this);
            info.setOrientation(LinearLayout.VERTICAL);
            row.addView(info,new LinearLayout.LayoutParams(0,-2,1f));

            TextView nameTv=new TextView(this);
            nameTv.setText(d.name+(isActive?"  ·  当前":""));
            nameTv.setTextSize(14.5f);
            nameTv.setTextColor(isActive?cBlue:cInk);
            nameTv.setTypeface(Typeface.DEFAULT_BOLD);
            nameTv.setMaxLines(1);
            nameTv.setEllipsize(TextUtils.TruncateAt.END);
            info.addView(nameTv);

            TextView ipTv=new TextView(this);
            ipTv.setText(d.ip.isEmpty()?"自动发现":d.ip);
            ipTv.setTextSize(12);
            ipTv.setTypeface(Typeface.MONOSPACE);
            ipTv.setTextColor(cMuted);
            info.addView(ipTv);

            TextView renameBtn=new TextView(this);
            renameBtn.setText("改名");
            renameBtn.setTextSize(12.5f);
            renameBtn.setTextColor(cBlue);
            renameBtn.setTypeface(Typeface.DEFAULT_BOLD);
            renameBtn.setPadding(dp(9),dp(6),dp(9),dp(6));
            renameBtn.setOnClickListener(v->{
                dialog.dismiss();
                showRenameDeviceDialog(d);
            });
            row.addView(renameBtn);

            TextView delBtn=new TextView(this);
            delBtn.setText("移除");
            delBtn.setTextSize(12.5f);
            delBtn.setTextColor(cDanger);
            delBtn.setTypeface(Typeface.DEFAULT_BOLD);
            delBtn.setPadding(dp(7),dp(6),dp(4),dp(6));
            delBtn.setOnClickListener(v->{
                dialog.dismiss();
                showConfirmDialog(
                    R.drawable.ic_action_clear,
                    "移除「"+d.name+"」？",
                    "将从白名单移除该 Mac，如需再次连接需重新配对。",
                    "确认移除",
                    true,
                    ()->{
                        boolean wasActive=current!=null && current.pin.equals(d.pin);
                        LinkService.clearPendingUploads(d.pin);
                        Peer.remove(this,d.pin);
                        if(!Peer.paired(this)) {
                            stopService(new Intent(this,LinkService.class));
                            pending.clear(); pendingText=null; toggle=null; draw(); syncState();
                        } else if(wasActive) {
                            stopService(new Intent(this,LinkService.class));
                            draw(); start(); syncState();
                        } else {
                            syncState();
                        }
                        toast("已移除 "+d.name);
                    }
                );
            });
            row.addView(delBtn);

            row.setOnClickListener(v->{
                if(isActive) { dialog.dismiss(); return; }
                dialog.dismiss();
                Peer.setActive(this,d.pin);
                stopService(new Intent(this,LinkService.class));
                start();
                syncState();
                toast("已切换到 "+d.name);
            });
        }

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(18);
        sheet.addView(actions,actionsLp);

        Button closeBtn=compactButton("关闭",dialog::dismiss);
        closeBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        closeBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams closeLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        closeLp.rightMargin=dp(6);
        actions.addView(closeBtn,closeLp);

        Button addBtn=new Button(this);
        addBtn.setText("+ 配对新 Mac");
        addBtn.setAllCaps(false);
        addBtn.setTextSize(15);
        addBtn.setTypeface(Typeface.DEFAULT_BOLD);
        addBtn.setStateListAnimator(null);
        addBtn.setBackground(ripple(cBlue,12,0));
        addBtn.setTextColor(Color.WHITE);
        addBtn.setOnClickListener(v->{
            dialog.dismiss();
            showAddDeviceDialog();
        });
        LinearLayout.LayoutParams addLp=new LinearLayout.LayoutParams(0,dp(46),1.35f);
        addLp.leftMargin=dp(6);
        actions.addView(addBtn,addLp);

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.94f),dp(440));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
        }
        dialog.show();
    }

    private void showRenameDeviceDialog(Peer.Device device) {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        TextView title=new TextView(this);
        title.setText("修改设备名称");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        sheet.addView(title);

        EditText input=new EditText(this);
        input.setSingleLine(true);
        input.setText(device.name);
        input.setHint("例如 公司 Mac、家里 Mac");
        input.setHintTextColor(cMuted);
        input.setTextColor(cInk);
        input.setTextSize(15.5f);
        input.setSelectAllOnFocus(true);
        input.setBackground(borderedRound(cInputBg,14,cBorder));
        input.setPadding(dp(14),dp(12),dp(14),dp(12));
        LinearLayout.LayoutParams inputLp=new LinearLayout.LayoutParams(-1,dp(50));
        inputLp.topMargin=dp(14);
        sheet.addView(input,inputLp);

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(18);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",dialog::dismiss);
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button okBtn=new Button(this);
        okBtn.setText("保存");
        okBtn.setAllCaps(false);
        okBtn.setTextSize(15);
        okBtn.setTypeface(Typeface.DEFAULT_BOLD);
        okBtn.setStateListAnimator(null);
        okBtn.setBackground(ripple(cBlue,12,0));
        okBtn.setTextColor(Color.WHITE);
        okBtn.setOnClickListener(v->{
            String name=input.getText().toString().trim();
            if(name.isEmpty()) { toast("名称不能为空"); return; }
            Peer.rename(this,device.pin,name);
            dialog.dismiss();
            syncState();
            toast("已更新设备名称");
        });
        LinearLayout.LayoutParams okLp=new LinearLayout.LayoutParams(0,dp(46),1.25f);
        okLp.leftMargin=dp(6);
        actions.addView(okBtn,okLp);

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.90f),dp(400));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
            w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE | WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        }
        dialog.show();
        input.requestFocus();
    }

    private void showAddDeviceDialog() {
        Dialog dialog=new Dialog(this);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);

        FrameLayout outer=new FrameLayout(this);
        outer.setPadding(dp(16),dp(16),dp(16),dp(16));

        LinearLayout sheet=new LinearLayout(this);
        sheet.setOrientation(LinearLayout.VERTICAL);
        sheet.setPadding(dp(20),dp(20),dp(20),dp(18));
        sheet.setBackground(borderedRound(cCard,22,cBorder));
        sheet.setElevation(dark?0f:dp(6));
        outer.addView(sheet,new FrameLayout.LayoutParams(-1,-2));

        TextView title=new TextView(this);
        title.setText("配对新 Mac");
        title.setTextSize(17.5f);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        sheet.addView(title);

        TextView desc=new TextView(this);
        desc.setText("在新 Mac 的 MyShare 点击「开始配对」或「添加新设备」，保持在同一局域网。");
        desc.setTextSize(13.5f);
        desc.setTextColor(cMuted);
        desc.setLineSpacing(dp(3),1f);
        LinearLayout.LayoutParams descLp=new LinearLayout.LayoutParams(-1,-2);
        descLp.topMargin=dp(8);
        sheet.addView(desc,descLp);

        EditText nameInput=new EditText(this);
        nameInput.setSingleLine(true);
        nameInput.setHint("设备备注（选填，如 公司 Mac）");
        nameInput.setHintTextColor(cMuted);
        nameInput.setTextColor(cInk);
        nameInput.setTextSize(15);
        nameInput.setBackground(borderedRound(cInputBg,14,cBorder));
        nameInput.setPadding(dp(14),dp(12),dp(14),dp(12));
        LinearLayout.LayoutParams nameLp=new LinearLayout.LayoutParams(-1,dp(48));
        nameLp.topMargin=dp(12);
        sheet.addView(nameInput,nameLp);

        EditText ipInput=new EditText(this);
        ipInput.setSingleLine(true);
        ipInput.setHint("留空自动查找，或输入 Mac IP");
        ipInput.setHintTextColor(cMuted);
        ipInput.setTextColor(cInk);
        ipInput.setTextSize(15);
        ipInput.setTypeface(Typeface.MONOSPACE);
        ipInput.setInputType(android.text.InputType.TYPE_CLASS_PHONE);
        ipInput.setBackground(borderedRound(cInputBg,14,cBorder));
        ipInput.setPadding(dp(14),dp(12),dp(14),dp(12));
        LinearLayout.LayoutParams ipLp=new LinearLayout.LayoutParams(-1,dp(48));
        ipLp.topMargin=dp(10);
        sheet.addView(ipInput,ipLp);

        TextView pairStatus=new TextView(this);
        pairStatus.setTextSize(13);
        pairStatus.setTextColor(cMuted);
        pairStatus.setVisibility(View.GONE);
        LinearLayout.LayoutParams stLp=new LinearLayout.LayoutParams(-1,-2);
        stLp.topMargin=dp(10);
        sheet.addView(pairStatus,stLp);

        LinearLayout actions=new LinearLayout(this);
        actions.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams actionsLp=new LinearLayout.LayoutParams(-1,-2);
        actionsLp.topMargin=dp(16);
        sheet.addView(actions,actionsLp);

        Button cancelBtn=compactButton("取消",dialog::dismiss);
        cancelBtn.setBackground(ripple(dark?0xff232d42:0xffedf1fa,12,0));
        cancelBtn.setTextColor(cMuted);
        LinearLayout.LayoutParams cancelLp=new LinearLayout.LayoutParams(0,dp(46),1f);
        cancelLp.rightMargin=dp(6);
        actions.addView(cancelBtn,cancelLp);

        Button pairBtn=new Button(this);
        pairBtn.setText("查找并配对");
        pairBtn.setAllCaps(false);
        pairBtn.setTextSize(15);
        pairBtn.setTypeface(Typeface.DEFAULT_BOLD);
        pairBtn.setStateListAnimator(null);
        pairBtn.setBackground(ripple(cBlue,12,0));
        pairBtn.setTextColor(Color.WHITE);
        pairBtn.setOnClickListener(v->{
            pairStatus.setVisibility(View.VISIBLE);
            executePairing(ipInput,nameInput.getText().toString().trim(),pairBtn,pairStatus,dialog);
        });
        LinearLayout.LayoutParams pairLp=new LinearLayout.LayoutParams(0,dp(46),1.35f);
        pairLp.leftMargin=dp(6);
        actions.addView(pairBtn,pairLp);

        dialog.setContentView(outer);
        Window w=dialog.getWindow();
        if(w!=null) {
            w.setBackgroundDrawableResource(android.R.color.transparent);
            int width=Math.min((int)(getResources().getDisplayMetrics().widthPixels*0.92f),dp(420));
            w.setLayout(width,ViewGroup.LayoutParams.WRAP_CONTENT);
            w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE | WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        }
        dialog.show();
    }

    private void pair() {
        executePairing(address,"",link,status,null);
    }

    private void executePairing(EditText ipField,String customName,Button triggerBtn,TextView statusLabel,Dialog hostDialog) {
        if(busy) return;
        busy=true;
        triggerBtn.setEnabled(false);
        triggerBtn.setAlpha(0.55f);
        String input=ipField.getText().toString().trim();
        statusLabel.setText(input.isEmpty()?"正在查找附近的 Mac…":"正在连接…");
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
                        ipField.setText(ip);
                        statusLabel.setText("请在 Mac 和手机上核对配对码");
                        verification=showPairVerificationDialog(code,confirm,statusLabel);
                    });
                    if(!confirm.get(85,TimeUnit.SECONDS)) throw new IOException("已取消配对");
                    w.reply(Wire.OK); w.check();
                    String token=w.in.readUTF();
                    if(!token.matches("[A-F0-9]{64}")) throw new IOException("配对信息无效");
                    if(!Peer.addOrUpdate(this,w.pin,token,ip,customName,true)) throw new IOException("保存配对失败");
                    runOnUiThread(()->{
                        if(!destroyed) {
                            busy=false;
                            if(hostDialog!=null) hostDialog.dismiss();
                            stopService(new Intent(this,LinkService.class));
                            draw(); start(); syncState();
                            toast("已配对并连接到 "+Peer.activeName(this));
                        }
                    });
                }
            } catch(Exception e) {
                runOnUiThread(()->{
                    if(destroyed) return;
                    if(verification!=null) verification.dismiss();
                    busy=false; triggerBtn.setEnabled(true); triggerBtn.setAlpha(1f);
                    statusLabel.setText(e instanceof TimeoutException?"配对超时，请重试":Peer.error(e));
                });
            }
        },"pair").start();
    }

    private int dp(int n) { return Math.round(n*getResources().getDisplayMetrics().density); }

    private GradientDrawable round(int color,int radius) {
        GradientDrawable d=new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(dp(radius));
        return d;
    }

    private GradientDrawable borderedRound(int color,int radius,int strokeColor) {
        GradientDrawable d=round(color,radius);
        d.setStroke(dp(1),strokeColor);
        return d;
    }

    private RippleDrawable ripple(int color,int radius,int strokeColor) {
        GradientDrawable content=strokeColor==0?round(color,radius):borderedRound(color,radius,strokeColor);
        return new RippleDrawable(ColorStateList.valueOf(cRipple),content,round(Color.WHITE,radius));
    }

    private void add(LinearLayout p,View v,int margin,int height) {
        LinearLayout.LayoutParams l=new LinearLayout.LayoutParams(-1,height==-2?-2:dp(height));
        l.topMargin=dp(margin); p.addView(v,l);
    }

    private TextView label(LinearLayout p,String s,float size,int color,boolean bold,int margin) {
        TextView v=new TextView(this); v.setText(s); v.setTextSize(size); v.setTextColor(color);
        if(bold) v.setTypeface(Typeface.DEFAULT_BOLD);
        v.setLineSpacing(dp(3),1); add(p,v,margin,-2); return v;
    }

    private Button button(LinearLayout p,String s,boolean primary,Runnable action) {
        Button b=new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextSize(15.5f);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setStateListAnimator(null);
        b.setBackground(ripple(primary?cBlue:cSecondaryBg,14,0));
        b.setTextColor(primary?Color.WHITE:cBlue);
        b.setOnClickListener(v->action.run());
        add(p,b,12,50);
        return b;
    }

    private Button compactButton(String s,Runnable action) {
        Button b=new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextSize(14);
        b.setTypeface(Typeface.DEFAULT_BOLD);
        b.setStateListAnimator(null);
        b.setBackground(ripple(cSecondaryBg,12,0));
        b.setTextColor(cBlue);
        b.setOnClickListener(v->action.run());
        return b;
    }

    private LinearLayout card(LinearLayout parent) {
        LinearLayout p=new LinearLayout(this);
        p.setOrientation(LinearLayout.VERTICAL);
        p.setPadding(dp(18),dp(18),dp(18),dp(18));
        p.setBackground(borderedRound(cCard,20,cBorder));
        p.setElevation(dark?0f:dp(2));
        add(parent,p,16,-2);
        return p;
    }

    private final class ProgressRow {
        final LinearLayout row;
        final TextView title,detail,cancel;
        final ProgressBar bar;
        TransferState shown;

        ProgressRow(LinearLayout parent,int color,Runnable onCancel) {
            row=new LinearLayout(MainActivity.this);
            row.setOrientation(LinearLayout.VERTICAL);
            row.setPadding(dp(12),dp(10),dp(12),dp(10));
            row.setBackground(round((color & 0x00ffffff) | (dark?0x20000000:0x10000000),12));
            add(parent,row,12,-2);

            LinearLayout top=new LinearLayout(MainActivity.this);
            top.setOrientation(LinearLayout.HORIZONTAL);
            top.setGravity(Gravity.CENTER_VERTICAL);
            row.addView(top,new LinearLayout.LayoutParams(-1,-2));

            title=new TextView(MainActivity.this);
            title.setTextSize(14.5f);
            title.setTextColor(color);
            title.setTypeface(Typeface.DEFAULT_BOLD);
            title.setMaxLines(2);
            title.setEllipsize(TextUtils.TruncateAt.MIDDLE);
            top.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

            cancel=new TextView(MainActivity.this);
            cancel.setText("取消");
            cancel.setTextSize(12.5f);
            cancel.setTextColor(cDanger);
            cancel.setTypeface(Typeface.DEFAULT_BOLD);
            cancel.setPadding(dp(10),dp(4),dp(4),dp(4));
            cancel.setOnClickListener(v->onCancel.run());
            top.addView(cancel,new LinearLayout.LayoutParams(-2,-2));

            bar=new ProgressBar(MainActivity.this,null,android.R.attr.progressBarStyleHorizontal);
            bar.setProgressTintList(ColorStateList.valueOf(color));
            bar.setMax(100);
            add(row,bar,6,10);
            detail=label(row,"",12.5f,cMuted,false,4);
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
            cancel.setVisibility(state.stage==TransferState.Stage.COMPLETE?View.GONE:View.VISIBLE);
        }
    }

    private void draw() {
        lastHistoryHeadId=-1;
        lastHistorySize=-1;
        lastHistoryExpanded=historyExpanded;
        ScrollView scroll=new ScrollView(this);
        scroll.setBackgroundColor(cBg);
        scroll.setClipToPadding(false);

        LinearLayout root=new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        final int padH=dp(20), padTop=dp(22), padBottom=dp(28);
        root.setPadding(padH,padTop,padH,padBottom);
        scroll.addView(root);

        scroll.setOnApplyWindowInsetsListener((v,insets)->{
            try {
                if(Build.VERSION.SDK_INT>=30) {
                    Insets bars=Api30.systemBars(insets);
                    root.setPadding(padH+bars.left,padTop+bars.top,padH+bars.right,padBottom+bars.bottom);
                } else {
                    root.setPadding(padH,padTop+insets.getSystemWindowInsetTop(),padH,padBottom+insets.getSystemWindowInsetBottom());
                }
            } catch(Throwable ignored) {}
            return insets;
        });

        // Header with brand and status badge
        LinearLayout header=new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        root.addView(header,new LinearLayout.LayoutParams(-1,-2));

        TextView title=new TextView(this);
        title.setText("MyShare");
        title.setTextSize(24);
        title.setTextColor(cInk);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setCompoundDrawablesWithIntrinsicBounds(R.drawable.logo,0,0,0);
        title.setCompoundDrawablePadding(dp(10));
        title.setGravity(Gravity.CENTER_VERTICAL);
        header.addView(title,new LinearLayout.LayoutParams(0,-2,1f));

        badgeBox=new LinearLayout(this);
        badgeBox.setOrientation(LinearLayout.HORIZONTAL);
        badgeBox.setGravity(Gravity.CENTER_VERTICAL);
        badgeBox.setPadding(dp(10),dp(5),dp(12),dp(5));
        badgeDot=new TextView(this);
        LinearLayout.LayoutParams dotLp=new LinearLayout.LayoutParams(dp(8),dp(8));
        dotLp.rightMargin=dp(6);
        badgeBox.addView(badgeDot,dotLp);
        badgeText=new TextView(this);
        badgeText.setTextSize(12.5f);
        badgeText.setTypeface(Typeface.DEFAULT_BOLD);
        badgeBox.addView(badgeText);
        header.addView(badgeBox,new LinearLayout.LayoutParams(-2,-2));

        LinearLayout main=card(root);
        LinearLayout inboxParent=root;
        if(!Peer.paired(this)) {
            toggle=null; historyList=null; activity=null; clearBtn=null; pendingQueueBox=null; pendingQueueText=null; devicesBtn=null;
            label(main,"连接你的 Mac",22,cInk,true,0);
            label(main,"两台设备接入同一局域网，在 Mac 上打开 MyShare，点击「开始配对」。",14.5f,cMuted,false,8);
            address=new EditText(this);
            address.setSingleLine();
            address.setHint("留空自动查找，或输入 Mac IP");
            address.setHintTextColor(cMuted);
            address.setTextColor(cInk);
            address.setTextSize(15.5f);
            address.setTypeface(Typeface.MONOSPACE);
            address.setPadding(dp(14),dp(12),dp(14),dp(12));
            address.setBackground(borderedRound(cInputBg,14,cBorder));
            address.setInputType(android.text.InputType.TYPE_CLASS_PHONE);
            add(main,address,14,50);
            link=button(main,"查找并配对",true,this::pair);
            String pendingHint=pendingText!=null?"配对后将发送待发文本":
                (pending.isEmpty()?"首次配对后，文件与文本将自动接收。":"配对后将发送 "+pending.size()+" 个文件");
            status=label(main,pendingHint,13.5f,cMuted,false,12);
        } else {
            LinearLayout titleRow=new LinearLayout(this);
            titleRow.setOrientation(LinearLayout.HORIZONTAL);
            titleRow.setGravity(Gravity.CENTER_VERTICAL);
            main.addView(titleRow,new LinearLayout.LayoutParams(-1,-2));

            headline=new TextView(this);
            headline.setText("连接 Mac");
            headline.setTextSize(20.5f);
            headline.setTextColor(cInk);
            headline.setTypeface(Typeface.DEFAULT_BOLD);
            headline.setMaxLines(1);
            headline.setEllipsize(TextUtils.TruncateAt.END);
            titleRow.addView(headline,new LinearLayout.LayoutParams(0,-2,1f));

            devicesBtn=new TextView(this);
            devicesBtn.setText("多设备管理");
            devicesBtn.setTextSize(12.5f);
            devicesBtn.setTextColor(cBlue);
            devicesBtn.setTypeface(Typeface.DEFAULT_BOLD);
            devicesBtn.setPadding(dp(10),dp(6),dp(10),dp(6));
            devicesBtn.setBackground(ripple(cSecondaryBg,10,0));
            devicesBtn.setOnClickListener(v->showDevicesDialog());
            LinearLayout.LayoutParams devLp=new LinearLayout.LayoutParams(-2,-2);
            devLp.leftMargin=dp(8);
            titleRow.addView(devicesBtn,devLp);

            hint=label(main,Peer.ip(this),13.5f,cMuted,false,6);
            button(main,"选择文件发到 Mac",true,this::pick);

            LinearLayout textRow=new LinearLayout(this);
            textRow.setOrientation(LinearLayout.HORIZONTAL);
            Button clipBtn=compactButton("发剪贴板",this::sendClipboard);
            Button msgBtn=compactButton("发文本…",this::openTextDialog);
            LinearLayout.LayoutParams halfLeft=new LinearLayout.LayoutParams(0,dp(44),1f);
            halfLeft.rightMargin=dp(6);
            LinearLayout.LayoutParams halfRight=new LinearLayout.LayoutParams(0,dp(44),1f);
            halfRight.leftMargin=dp(6);
            textRow.addView(clipBtn,halfLeft);
            textRow.addView(msgBtn,halfRight);
            add(main,textRow,10,-2);

            pendingQueueBox=new LinearLayout(this);
            pendingQueueBox.setOrientation(LinearLayout.HORIZONTAL);
            pendingQueueBox.setGravity(Gravity.CENTER_VERTICAL);
            pendingQueueBox.setPadding(dp(12),dp(10),dp(10),dp(10));
            pendingQueueBox.setBackground(round((cBlue & 0x00ffffff) | (dark?0x26000000:0x14000000),12));
            pendingQueueBox.setVisibility(View.GONE);
            pendingQueueText=new TextView(this);
            pendingQueueText.setTextSize(12.5f);
            pendingQueueText.setTextColor(cInk);
            pendingQueueBox.addView(pendingQueueText,new LinearLayout.LayoutParams(0,-2,1f));
            TextView clearPending=new TextView(this);
            clearPending.setText("清空");
            clearPending.setTextSize(12.5f);
            clearPending.setTextColor(cBlue);
            clearPending.setTypeface(Typeface.DEFAULT_BOLD);
            clearPending.setPadding(dp(10),dp(4),dp(4),dp(4));
            clearPending.setOnClickListener(v->LinkService.clearPendingUploads(Peer.activePin(this)));
            pendingQueueBox.addView(clearPending,new LinearLayout.LayoutParams(-2,-2));
            add(main,pendingQueueBox,10,-2);

            toggle=button(main,"开启接收",false,()->{
                if(LinkService.active) {
                    Peer.prefs(this).edit().putBoolean("enabled",false).apply();
                    stopService(new Intent(this,LinkService.class));
                    syncState();
                } else start();
            });
            change=label(main,"更新 Mac 地址",14.5f,cBlue,true,14);
            change.setOnClickListener(v->changeAddress());

            LinearLayout log=card(root);
            LinearLayout logHeader=new LinearLayout(this);
            logHeader.setOrientation(LinearLayout.HORIZONTAL);
            logHeader.setGravity(Gravity.CENTER_VERTICAL);
            log.addView(logHeader,new LinearLayout.LayoutParams(-1,-2));

            TextView logTitle=new TextView(this);
            logTitle.setText("传输动态");
            logTitle.setTextSize(16);
            logTitle.setTextColor(cInk);
            logTitle.setTypeface(Typeface.DEFAULT_BOLD);
            logHeader.addView(logTitle,new LinearLayout.LayoutParams(0,-2,1f));

            clearBtn=new TextView(this);
            clearBtn.setText("清空");
            clearBtn.setTextSize(13);
            clearBtn.setTextColor(cMuted);
            clearBtn.setPadding(dp(8),dp(4),dp(2),dp(4));
            clearBtn.setVisibility(View.GONE);
            clearBtn.setOnClickListener(v->showConfirmDialog(
                R.drawable.ic_action_clear,
                "清空传输动态？",
                "仅清除当前列表记录，不会删除手机上已保存的文件。",
                "确认清空",
                true,
                ()->LinkService.clearHistory(this)
            ));
            logHeader.addView(clearBtn);

            outgoing=new ProgressRow(log,cBlue,LinkService::cancelSending);
            incoming=new ProgressRow(log,cTeal,LinkService::cancelReceiving);
            activity=label(log,"暂无传输记录",14.5f,cMuted,false,10);
            historyList=new LinearLayout(this);
            historyList.setOrientation(LinearLayout.VERTICAL);
            historyList.setVisibility(View.GONE);
            add(log,historyList,4,-2);
            inboxParent=log;
        }
        button(inboxParent,"打开接收目录",false,this::openInbox);
        if(Peer.paired(this)) {
            int count=Peer.list(this).size();
            TextView remove=label(root,count>1?"移除当前 Mac":"解除配对",14.5f,cDanger,true,20);
            remove.setGravity(Gravity.CENTER);
            remove.setPadding(0,dp(6),0,dp(6));
            remove.setOnClickListener(v->{
                Peer.Device active=Peer.active(this);
                if(active==null) return;
                showConfirmDialog(
                    R.drawable.ic_file_link,
                    count>1?"移除「"+active.name+"」？":"解除配对？",
                    "当前传输将中断。重新配对前，请在 Mac 端也移除对应设备。",
                    "确认解除",
                    true,
                    ()->{
                        stopService(new Intent(this,LinkService.class));
                        LinkService.clearPendingUploads(active.pin);
                        Peer.remove(this,active.pin);
                        if(!Peer.paired(this)) {
                            LinkService.clearHistory(this);
                            pending.clear(); pendingText=null; toggle=null;
                            draw(); syncState();
                        } else {
                            draw(); start(); syncState();
                            toast("已切换到 "+Peer.activeName(this));
                        }
                    }
                );
            });
        }
        setContentView(scroll);
        syncState();
    }
}

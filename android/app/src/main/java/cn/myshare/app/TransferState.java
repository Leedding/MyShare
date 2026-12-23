package cn.myshare.app;

import cn.myshare.core.Wire;
import java.util.Locale;

/** Immutable snapshot shared between the worker, the activity and the notification. */
final class TransferState {
    enum Stage { MOVING, SAVING, COMPLETE }
    final boolean sending;
    final Wire.Batch batch;
    final String name;
    final long bytes,size;
    final Stage stage;
    final int percent;
    final String title,detail;

    TransferState(boolean sending, Wire.Batch batch, String name, long bytes, long size, Stage stage) {
        this.sending=sending;
        this.batch=batch;
        this.name=name;
        this.bytes=bytes;
        this.size=size;
        this.stage=stage;
        String action;
        if(stage==Stage.COMPLETE) action=sending?"已发送":"已接收";
        else if(stage==Stage.SAVING) action=sending?"等待对方保存":"保存中";
        else action=sending?"发送中":"接收中";
        percent=stage==Stage.COMPLETE ? 100 : size<0 ? -1 :
                size==0 ? (stage==Stage.MOVING?0:100) : ratio(bytes,size);
        title=action+(batch.count>1?"  "+batch.index+"/"+batch.count:"")+"  ·  "+name;
        String amount=format(bytes)+(size>=0?" / "+format(size):"");
        String overall=batch.count>1 && batch.total>0?"  ·  整批 "+ratio((double)batch.offset+bytes,batch.total)+"%":"";
        detail=amount+(percent<0?"":"  ·  "+percent+"%")+overall;
    }

    private static int ratio(double done,long total) {
        return (int)Math.min(100,100.0*done/total);
    }
    private static String format(long n) {
        if(n<1000) return n+" B";
        if(n<1000000) return String.format(Locale.ROOT,"%.1f KB",n/1000.0);
        if(n<1000000000) return String.format(Locale.ROOT,"%.1f MB",n/1000000.0);
        return String.format(Locale.ROOT,"%.2f GB",n/1000000000.0);
    }
}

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
    final long speedBytesPerSec;
    final String title,detail;

    TransferState(boolean sending, Wire.Batch batch, String name, long bytes, long size, Stage stage) {
        this(sending,batch,name,bytes,size,stage,0);
    }

    TransferState(boolean sending, Wire.Batch batch, String name, long bytes, long size, Stage stage, long speedBytesPerSec) {
        this.sending=sending;
        this.batch=batch;
        this.name=name;
        this.bytes=bytes;
        this.size=size;
        this.stage=stage;
        this.speedBytesPerSec=stage==Stage.MOVING?Math.max(0,speedBytesPerSec):0;
        String action;
        if(stage==Stage.COMPLETE) action=sending?"已发送":"已接收";
        else if(stage==Stage.SAVING) action=sending?"等待对方保存":"保存中";
        else action=sending?"发送中":"接收中";
        percent=stage==Stage.COMPLETE ? 100 : size<0 ? -1 :
                size==0 ? (stage==Stage.MOVING?0:100) : ratio(bytes,size);
        title=action+(batch.count>1?"  "+batch.index+"/"+batch.count:"")+"  ·  "+name;
        String amount=format(bytes)+(size>=0?" / "+format(size):"");
        String overall=batch.count>1 && batch.total>0?"  ·  整批 "+ratio((double)batch.offset+bytes,batch.total)+"%":"";
        String speed=this.speedBytesPerSec>=1024?"  ·  "+format(this.speedBytesPerSec)+"/s":"";
        String eta=formatEta(size-bytes,this.speedBytesPerSec);
        detail=amount+(percent<0?"":"  ·  "+percent+"%")+speed+eta+overall;
    }

    private static int ratio(double done,long total) {
        return (int)Math.min(100,100.0*done/total);
    }
    private static String formatEta(long remainingBytes,long speed) {
        if(remainingBytes<=0 || speed<1024) return "";
        long seconds=(long)Math.ceil((double)remainingBytes/speed);
        if(seconds<1) return "";
        if(seconds<60) return "  ·  剩余 "+seconds+"秒";
        long mins=seconds/60, rem=seconds%60;
        if(mins<60) return rem==0?"  ·  剩余 "+mins+"分":"  ·  剩余 "+mins+"分"+rem+"秒";
        return "  ·  剩余 "+(mins/60)+"时"+(mins%60)+"分";
    }
    static String format(long n) {
        if(n<1000) return n+" B";
        if(n<1000000) return String.format(Locale.ROOT,"%.1f KB",n/1000.0);
        if(n<1000000000) return String.format(Locale.ROOT,"%.1f MB",n/1000000.0);
        return String.format(Locale.ROOT,"%.2f GB",n/1000000000.0);
    }
}

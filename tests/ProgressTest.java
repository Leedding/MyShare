package cn.myshare.app;

import cn.myshare.core.Wire;
import static cn.myshare.app.TransferState.Stage.*;

public class ProgressTest {
    static void check(boolean valid) { if(!valid) throw new AssertionError(); }
    public static void main(String[] args) {
        Wire.Batch batch = new Wire.Batch(2,3,400,1000);
        TransferState s = new TransferState(true,batch,"视频.mp4",200,400,MOVING);
        check(s.percent==50 && s.title.contains("2/3") && s.detail.contains("整批 60%"));
        TransferState fast = new TransferState(true,batch,"大视频.mp4",100_000_000L,500_000_000L,MOVING,40_000_000L);
        check(fast.percent==20 && fast.detail.contains("40.0 MB/s") && fast.detail.contains("剩余 10秒"));
        check(new TransferState(false,batch,"x",500,-1,MOVING).percent==-1);
        check(new TransferState(true,batch,"empty",0,0,SAVING).title.contains("等待对方保存"));
        check(new TransferState(false,batch,"empty",0,0,COMPLETE).percent==100);
        check(new TransferState(true,batch,"video",3000000000L,6000000000L,MOVING).percent==50);
        System.out.println("ANDROID PROGRESS PASSED");
    }
}

package com.pace.multisync;
import android.app.job.*;
public class CatchUp extends JobService {
    public boolean onStartJob(JobParameters p){
        new Thread(()->{try{SyncService.runSync(this);}finally{jobFinished(p,false);}}).start();
        return true;
    }
    public boolean onStopJob(JobParameters p){return true;}
}

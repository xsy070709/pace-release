package com.pace.multisync;

import android.app.*;
import android.app.job.*;
import android.content.*;
import android.database.ContentObserver;
import android.os.*;
import android.provider.CalendarContract;
import java.util.*;
import java.text.SimpleDateFormat;

public class SyncService extends Service {
    HandlerThread thread;
    Handler handler;
    ContentObserver observer;
    static SharedPreferences settings(Context c){return c.getSharedPreferences("settings",0);}
    static void status(Context c,String text){
        settings(c).edit().putString("status",new SimpleDateFormat("HH:mm:ss",Locale.CHINA).format(new Date())+"  "+text).apply();
    }
    static synchronized boolean runSync(Context c){
        SharedPreferences s=settings(c);
        if(!s.getBoolean("on",false))return true;
        try{
            String[] items=s.getString("ids","").split(",");
            long[] ids=new long[items.length];
            for(int i=0;i<ids.length;i++){
                ids[i]=Long.parseLong(items[i]);
                if(!Mirror.identity(c.getContentResolver(),ids[i]).equals(s.getString("identity:"+ids[i],"")))
                    throw new IllegalStateException("账户已改变，请重新选择");
            }
            String mode=s.getString("mode","");
            if(mode.equals("wifi")){
                try {
                    status(c,"电脑同步 "+new Provider(c).sync(s.getString("url",""),s.getString("token",""),ids,ids[0]));
                } finally {
                    // Local edits still reschedule reminders while the host is offline.
                    if (s.getBoolean("on",false) && "wifi".equals(s.getString("mode",""))
                            && items[0].equals(s.getString("ids","").split(",")[0]))
                        PaceReminders.refresh(c,ids[0]);
                }
                return true;
            }
            String message="";
            boolean cloud=mode.equals("cloud");
            if(mode.equals("probe")||cloud){
                boolean unplugged=s.getBoolean("unplug",false);
                Intent battery=c.registerReceiver(null,new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
                if(unplugged&&(battery==null||battery.getIntExtra(BatteryManager.EXTRA_PLUGGED,-1)!=0)){
                    status(c,"正在等待拔掉 USB 和充电线");return true;
                }
                message=Probe.step(c,ids[0],ids[1]);
                if(message.startsWith("PASS")||message.startsWith("FAIL")){
                    String result=(unplugged?"拔线后 · ":"")+(cloud?message.replace("手机两本测试日历双向同步成功","手机已完成单条往返，待核对 Google 云端"):message);
                    s.edit().putString("result",result).putString("mode",cloud?"cloud":"mirror").putBoolean("on",!cloud).commit();
                    if(cloud)c.getSystemService(JobScheduler.class).cancel(42);
                    status(c,result);return true;
                }
            }
            String only=cloud?c.getSharedPreferences("probe",0).getString("title",""):"";
            if(cloud&&!only.startsWith("PACE-Test-"))throw new IllegalStateException("缺少测试标识");
            String summary=new Mirror(c).sync(ids,only);
            status(c,message.isEmpty()?summary:message);
            return true;
        }catch(Exception e){
            status(c,e instanceof SecurityException?"缺少日历权限":e instanceof IllegalStateException?e.getMessage():"暂未完成，稍后重试 · "+e.getClass().getSimpleName());
            android.util.Log.w("PaceSync",e.getClass().getSimpleName()+" "+(e.getStackTrace().length>0?e.getStackTrace()[0]:""));
            return false;
        }
    }
    int failures=0;
    final Runnable tick=new Runnable(){
        public void run(){
            boolean ok=runSync(SyncService.this);
            failures=ok?0:Math.min(failures+1,5);
            if(!settings(SyncService.this).getBoolean("on",false)){stopSelf();return;}
            handler.removeCallbacks(this);
            String mode=settings(SyncService.this).getString("mode","");
            long delay=(mode.equals("probe")||mode.equals("cloud"))?1800:mode.equals("wifi")?1000:60000;
            if(!ok&&mode.equals("wifi"))delay=Math.min(60000L,delay*(1L<<failures));
            handler.postDelayed(this,delay);
        }
    };
    public void onCreate(){
        super.onCreate();
        NotificationManager m=getSystemService(NotificationManager.class);
        m.createNotificationChannel(new NotificationChannel("sync","日历同步",NotificationManager.IMPORTANCE_LOW));
        PendingIntent open=PendingIntent.getActivity(this,0,new Intent(this,MainActivity.class),PendingIntent.FLAG_IMMUTABLE);
        startForeground(21,new Notification.Builder(this,"sync").setSmallIcon(android.R.drawable.ic_popup_sync)
            .setContentTitle("PACE 正在同步日历").setContentText("点此查看范围或停止同步").setContentIntent(open).setOngoing(true).build());
        thread=new HandlerThread("PACE");thread.start();handler=new Handler(thread.getLooper());
        observer=new ContentObserver(handler){public void onChange(boolean self){if(failures>0)return;handler.removeCallbacks(tick);handler.postDelayed(tick,400);}};
        getContentResolver().registerContentObserver(CalendarContract.Events.CONTENT_URI,true,observer);
    }
    public int onStartCommand(Intent intent,int flags,int id){
        handler.removeCallbacks(tick);handler.post(tick);
        return START_STICKY;
    }
    public void onDestroy(){
        getContentResolver().unregisterContentObserver(observer);
        handler.removeCallbacksAndMessages(null);thread.quitSafely();super.onDestroy();
    }
    public IBinder onBind(Intent i){return null;}
}

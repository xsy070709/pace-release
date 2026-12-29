package com.pace.multisync;

import android.app.*;
import android.app.job.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.os.*;
import android.view.*;
import android.widget.*;
import java.util.*;
import android.Manifest;

public class MainActivity extends Activity {
    LinearLayout box;
    SharedPreferences s;
    TextView status,report;
    Handler h=new Handler(Looper.getMainLooper());
    Map<Long,CheckBox> calendars=new LinkedHashMap<>();
    EditText url,token;
    int dp(int n){return (int)(n*getResources().getDisplayMetrics().density);}
    TextView line(String text,int size){
        TextView t=new TextView(this);t.setText(text);t.setTextSize(size);t.setTextColor(0xff17354a);
        t.setPadding(0,dp(7),0,dp(7));box.addView(t);return t;
    }
    void button(String title,View.OnClickListener click){
        Button b=new Button(this);b.setText(title);b.setAllCaps(false);b.setOnClickListener(click);box.addView(b);
    }
    boolean granted(){
        return checkSelfPermission(Manifest.permission.READ_CALENDAR)==0&&checkSelfPermission(Manifest.permission.WRITE_CALENDAR)==0;
    }
    public void onCreate(Bundle b){
        super.onCreate(b);s=SyncService.settings(this);render();
        if(!granted())ask();
        else if (s.getBoolean("on",false) && "wifi".equals(s.getString("mode","")))
            startForegroundService(new Intent(this,SyncService.class));
    }
    void ask(){
        ArrayList<String> p=new ArrayList<>(Arrays.asList(Manifest.permission.READ_CALENDAR,Manifest.permission.WRITE_CALENDAR));
        if(Build.VERSION.SDK_INT>=33)p.add(Manifest.permission.POST_NOTIFICATIONS);
        requestPermissions(p.toArray(new String[0]),51);
    }
    public void onRequestPermissionsResult(int id,String[] p,int[] results){
        super.onRequestPermissionsResult(id,p,results);render();
    }
    final Runnable refresh=new Runnable(){
        public void run(){
            if(status!=null){
                status.setText((s.getBoolean("on",false)?"已启用 · "+s.getString("ids",""):"已暂停")+"\n"+s.getString("status","尚未同步"));
                report.setText(s.getString("result",""));
            }
            h.postDelayed(this,1000);
        }
    };
    protected void onResume(){super.onResume();h.post(refresh);}
    protected void onPause(){h.removeCallbacks(refresh);super.onPause();}
    void render(){
        calendars.clear();
        ScrollView scroll=new ScrollView(this);box=new LinearLayout(this);box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20),dp(36),dp(20),dp(50));scroll.addView(box);setContentView(scroll);
        line("PACE  /  日历同步",26);
        status=line("",16);report=line("",15);
        button("停止同步",v->{
            s.edit().putBoolean("on",false).remove("token").commit();
            PaceReminders.clear(this);
            getSystemService(JobScheduler.class).cancel(42);
            stopService(new Intent(this,SyncService.class));SyncService.status(this,"已停止，保留现有日程");
        });
        if(!granted()){button("申请日历权限",v->ask());return;}
        if (!getSystemService(NotificationManager.class).areNotificationsEnabled()) {
            line("通知已关闭，手机无法显示 PACE 日程提醒。",15);
            button("开启通知",v->startActivity(new Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE,getPackageName())));
        }
        line("独立测试",20);
        line("只使用 PACE-WiFi-A 和 B 两本本地日历。测试会新建一条日程并在另一本改期。",14);
        button("立即自测",v->probe(false));
        button("拔线后自测",v->probe(true));
        button("拔线后测试 Google 单条同步",v->cloud());
        line("跨账户同步",20);
        line("勾选至少两本日历。每本都将收到其他所选日历中普通定时日程的副本，包括已有日程。同步标题、起止时间，不联动删除。云端上传由各账户的同步服务执行。",14);
        Set<String> selected=new HashSet<>(Arrays.asList(s.getString("ids","").split(",")));
        if(!s.getBoolean("on",false)||s.getString("mode","").equals("cloud"))selected.clear();
        try{
            for(Provider.Choice x:new Provider(this).choices()){
                CheckBox b=new CheckBox(this);b.setText("#"+x.id+"  "+x.label);b.setChecked(selected.contains(""+x.id));
                calendars.put(x.id,b);box.addView(b);
            }
        }catch(Exception e){line("日历读取失败，请检查权限",15);return;}
        button("启用所选日历互通",v->confirm(false));
        line("可选 · 连接 Windows",20);
        line("仅在受控私有网络用合成日程测试。连接后改用电脑同步模式，第一本所选日历接收电脑新建项。",14);
        url=new EditText(this);url.setHint("http://192.168.x.x:18765");url.setText(s.getString("url",""));box.addView(url);
        token=new EditText(this);token.setHint("配对码");token.setInputType(129);box.addView(token);
        button("连接电脑同步",v->confirm(true));
    }
    void probe(boolean unplug){
        try{
            long[] ids=new Provider(this).labs();
            getSharedPreferences("probe",0).edit().clear().commit();
            s.edit().putBoolean("unplug",unplug).remove("result").commit();
            start(ids,"probe");render();
        }catch(Exception e){SyncService.status(this,"自测未启动 · "+e.getClass().getSimpleName());}
    }
    void cloud(){
        try(android.database.Cursor c=getContentResolver().query(android.provider.CalendarContract.Calendars.CONTENT_URI,
            new String[]{"_id","isPrimary"},"account_type=? AND sync_events=1 AND calendar_access_level>=500",
            new String[]{"com.google"},null)){
            long found=-1;
            while(c!=null&&c.moveToNext())if(c.getInt(1)==1){
                if(found!=-1)throw new IllegalStateException();
                found=c.getLong(0);
            }
            if(found==-1)throw new IllegalStateException();
            final long google=found;
            new AlertDialog.Builder(this).setTitle("单条云端测试")
                .setMessage("拔线后在测试日历 A 新建一条 PACE-Test 日程，只将这一条复制到 Google 主日历并改期。不会复制其他日程。")
                .setNegativeButton("取消",null).setPositiveButton("等待拔线",(d,w)->{
                    try{
                        long a=new Provider(this).labs()[0];
                        getSharedPreferences("probe",0).edit().clear().commit();
                        s.edit().putBoolean("unplug",true).remove("result").commit();
                        start(new long[]{a,google},"cloud");
                    }catch(Exception e){SyncService.status(this,"测试无法启动");}
                }).show();
        }catch(Exception e){SyncService.status(this,"需要唯一且可写的 Google 主日历 · "+e.getClass().getSimpleName());}
    }
    void confirm(boolean wifi){
        ArrayList<Long> list=new ArrayList<>();
        for(Map.Entry<Long,CheckBox> e:calendars.entrySet())if(e.getValue().isChecked())list.add(e.getKey());
        long[] ids=list.stream().mapToLong(x->x).toArray();
        if(ids.length<(wifi?1:2)){Toast.makeText(this,"请选择日历",Toast.LENGTH_LONG).show();return;}
        if(wifi){
            String address=url.getText().toString().trim();
            if(!address.matches("http://(127[.]0[.]0[.]1|(10[.]|192[.]168[.]|172[.](1[6-9]|2[0-9]|3[01])[.])[0-9.]+):[0-9]+")||token.getText().length()<20){
                Toast.makeText(this,"请检查私网地址和配对码",Toast.LENGTH_LONG).show();return;
            }
        }
        new AlertDialog.Builder(this).setTitle("确认同步 "+Arrays.toString(ids))
            .setMessage(wifi?"所选日历会通过明文局域网发送到配对电脑。删除手机收到的 PACE 副本会同步删除电脑原记录，电脑删除也会移除未改动的接收副本。提醒默认提前 15 分钟，截止事项提前 1 小时。":"所选日历之间会相互复制已有和新增的普通日程，可能上传到对应云账户。请确认这些账户可以共享内容。")
            .setNegativeButton("取消",null).setPositiveButton("开始同步",(d,w)->{
                if(wifi)s.edit().putString("url",url.getText().toString().trim()).putString("token",token.getText().toString().trim()).commit();
                try{start(ids,wifi?"wifi":"mirror");}catch(Exception e){SyncService.status(this,"启动失败，请重新检查权限");}
            }).show();
    }
    void start(long[] ids,String mode)throws Exception{
        SharedPreferences.Editor ed=s.edit();StringJoiner names=new StringJoiner(",");
        for(long id:ids){
            names.add(""+id);
            ed.putString("identity:"+id,Mirror.identity(getContentResolver(),id));
        }
        ed.putBoolean("on",true).putString("mode",mode).putString("ids",names.toString()).remove("only").commit();
        if (!"wifi".equals(mode)) PaceReminders.clear(this);
        startForegroundService(new Intent(this,SyncService.class));
        getSystemService(JobScheduler.class).schedule(new JobInfo.Builder(42,new ComponentName(this,CatchUp.class)).setPeriodic(900000).build());
    }
}

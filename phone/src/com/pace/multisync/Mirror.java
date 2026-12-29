package com.pace.multisync;

import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.provider.CalendarContract.Calendars;
import android.provider.CalendarContract.Events;
import java.security.MessageDigest;
import java.util.*;

final class Mirror {
    private final ContentResolver db;
    private final SharedPreferences links;
    private static final String FILTER="deleted=0 AND allDay=0 AND dtstart IS NOT NULL AND dtend IS NOT NULL "
        +"AND rrule IS NULL AND rdate IS NULL AND original_id IS NULL AND (eventStatus IS NULL OR eventStatus<>2) "
        +"AND hasAttendeeData=0 AND title IS NOT NULL";
    Mirror(Context c){
        db=c.getContentResolver();
        links=c.getSharedPreferences("mirror",0);
    }
    static String hash(String value) throws Exception {
        byte[] bytes=MessageDigest.getInstance("SHA-256").digest(value.getBytes("UTF-8"));
        return android.util.Base64.encodeToString(bytes,11);
    }
    static class Row {
        long id,calendar,start,end;
        String title,zone,group,version;
        Row(Cursor c) throws Exception {
            id=c.getLong(0);calendar=c.getLong(1);title=c.getString(2);
            start=c.getLong(3);end=c.getLong(4);zone=c.getString(5);
            version=hash(start+"|"+end+"|"+title);
        }
        ContentValues fields(){
            ContentValues v=new ContentValues();
            v.put(Events.TITLE,title); v.put(Events.DTSTART,start);v.put(Events.DTEND,end);
            return v;
        }
    }
    static String identity(ContentResolver db,long id) throws Exception {
        try(Cursor c=db.query(Calendars.CONTENT_URI,new String[]{"account_type","account_name","name"},
                "_id=? AND calendar_access_level>=500 AND sync_events=1",new String[]{""+id},null)){
            if(c==null||!c.moveToFirst())throw new IllegalStateException("所选日历不可写或已停用");
            return hash(id+"|"+c.getString(0)+"|"+c.getString(1)+"|"+c.getString(2));
        }
    }
    String sync(long[] ids, String only) throws Exception {
        Map<String,Map<Long,Row>> groups=new LinkedHashMap<>();
        for(long id:ids){
            String account=identity(db,id);
            String filter="calendar_id=? AND "+FILTER;
            String[] args={""+id};
            if(!only.isEmpty()){
                filter+=" AND (title=? OR title=?)";
                args=new String[]{""+id,only,only+"：已改期"};
            }
            try(Cursor c=db.query(Events.CONTENT_URI,new String[]{"_id","calendar_id","title","dtstart","dtend","eventTimezone","customAppUri"},filter,args,null)){
                if(c==null)throw new IllegalStateException("读取失败");
                while(c.moveToNext()){
                    Row r=new Row(c);
                    if(r.title.trim().isEmpty()||r.end<r.start)continue;
                    String tag=c.getString(6);
                    String key="row:"+id+":"+r.id;
                    String g=links.getString(key,null);
                    if(g==null&&tag!=null&&tag.startsWith("pace-mirror-")){
                        g=tag.substring(12);
                        if(!links.contains("base:"+g))continue;
                    }
                    if(g==null)g=hash(account+":"+r.id);
                    r.group=g;
                    Map<Long,Row> members=groups.computeIfAbsent(g,k->new HashMap<>());
                    if(members.put(id,r)!=null)throw new IllegalStateException("检测到重复副本，已停止");
                }
            }
        }
        int updates=0,conflicts=0,missing=0;
        for(Map.Entry<String,Map<Long,Row>> entry:groups.entrySet()){
            String g=entry.getKey();
            Map<Long,Row> rows=entry.getValue();
            String base=links.getString("base:"+g,null);
            Row winner=null;
            boolean conflict=false;
            for(Row r:rows.values()){
                if(!r.version.equals(base)){
                    if(winner!=null&&!winner.version.equals(r.version))conflict=true;
                    winner=r;
                }
            }
            if(conflict){conflicts++;continue;}
            if(winner==null)winner=rows.values().iterator().next();
            if(base==null){
                base=winner.version;
                links.edit().putString("base:"+g,base).putString("row:"+winner.calendar+":"+winner.id,g)
                    .putLong("member:"+g+":"+winner.calendar,winner.id).commit();
            }
            for(long id:ids){
                Row old=rows.get(id);
                String member="member:"+g+":"+id;
                if(old==null){
                    if(links.contains(member)){missing++;continue;}
                    ContentValues v=winner.fields();
                    v.put(Events.CALENDAR_ID,id);
                    v.put(Events.EVENT_TIMEZONE,winner.zone==null?"UTC":winner.zone);
                    v.put(Events.CUSTOM_APP_URI,"pace-mirror-"+g);
                    Uri uri=db.insert(Events.CONTENT_URI,v);
                    if(uri==null)throw new IllegalStateException("目标账户拒绝写入");
                    long row=ContentUris.parseId(uri);
                    links.edit().putString("row:"+id+":"+row,g).putLong(member,row).commit();
                    updates++;
                }else{
                    if(!links.contains(member))links.edit().putString("row:"+id+":"+old.id,g).putLong(member,old.id).commit();
                    if(old.version.equals(winner.version))continue;
                    int n=db.update(Events.CONTENT_URI,winner.fields(),FILTER+" AND _id=? AND calendar_id=? AND title=? AND dtstart=? AND dtend=?",
                        new String[]{""+old.id,""+id,old.title,""+old.start,""+old.end});
                    if(n!=1)throw new IllegalStateException("日程同时发生变更，等待重试");
                    updates++;
                }
            }
            if(!winner.version.equals(base))links.edit().putString("base:"+g,winner.version).commit();
        }
        return "已核对 "+groups.size()+" 条   更新 "+updates+"   冲突 "+conflicts+"   缺失 "+missing;
    }
}

package com.pace.multisync;

import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.provider.CalendarContract;
import android.provider.CalendarContract.Calendars;
import android.provider.CalendarContract.Events;
import org.json.*;
import java.net.*;
import java.io.*;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.*;
import java.security.MessageDigest;

final class Provider {
    static final class Choice {
        final long id; final String label; final boolean lab;
        Choice(long id,String label,boolean lab){this.id=id;this.label=label;this.lab=lab;}
        public String toString(){return label;}
    }
    private final ContentResolver resolver;
    private final SharedPreferences prefs;
    Provider(Context c){resolver=c.getContentResolver();prefs=c.getSharedPreferences("pace-sync",0);}
    List<Choice> choices(){
        List<Choice> out=new ArrayList<>();
        try(Cursor c=resolver.query(Calendars.CONTENT_URI,new String[]{Calendars._ID,Calendars.CALENDAR_DISPLAY_NAME,Calendars.ACCOUNT_NAME},Calendars.CALENDAR_ACCESS_LEVEL+">=? AND "+Calendars.SYNC_EVENTS+"=1",new String[]{"500"},null)){
            if(c==null)throw new IllegalStateException("无法读取日历");
            while(c.moveToNext()){String account=c.getString(2);out.add(new Choice(c.getLong(0),c.getString(1),account!=null&&account.startsWith("PACE-WiFi-")));}
        } return out;
    }
    long[] labs(){return new long[]{lab("PACE-WiFi-A"),lab("PACE-WiFi-B")};}
    private long lab(String name){
        try(Cursor c=resolver.query(Calendars.CONTENT_URI,new String[]{Calendars._ID},Calendars.ACCOUNT_NAME+"=? AND "+Calendars.ACCOUNT_TYPE+"=?",new String[]{name,"LOCAL"},null)){
            if(c!=null&&c.moveToFirst())return c.getLong(0);
        }
        ContentValues v=new ContentValues();v.put(Calendars.ACCOUNT_NAME,name);v.put(Calendars.ACCOUNT_TYPE,"LOCAL");v.put(Calendars.NAME,name);v.put(Calendars.CALENDAR_DISPLAY_NAME,name);v.put(Calendars.OWNER_ACCOUNT,name);v.put(Calendars.CALENDAR_ACCESS_LEVEL,700);v.put(Calendars.VISIBLE,1);v.put(Calendars.SYNC_EVENTS,1);v.put(Calendars.CALENDAR_COLOR,0xff365a74);v.put(Calendars.CALENDAR_TIME_ZONE,"Asia/Shanghai");
        Uri u=Calendars.CONTENT_URI.buildUpon().appendQueryParameter(CalendarContract.CALLER_IS_SYNCADAPTER,"true").appendQueryParameter(Calendars.ACCOUNT_NAME,name).appendQueryParameter(Calendars.ACCOUNT_TYPE,"LOCAL").build();
        Uri r=resolver.insert(u,v);if(r==null)throw new IllegalStateException("无法创建测试日历");return ContentUris.parseId(r);
    }
    private static String iso(long millis){return Instant.ofEpochMilli(millis).truncatedTo(ChronoUnit.SECONDS).toString().replaceAll("Z$","Z");}
    private static long ms(String iso){return Instant.parse(iso).toEpochMilli();}
    private static String tag(String uid)throws Exception{byte[] b=MessageDigest.getInstance("SHA-256").digest(uid.getBytes("UTF-8"));StringBuilder s=new StringBuilder("pace-wifi-");for(byte x:b)s.append(String.format(java.util.Locale.ROOT,"%02x",x&255));return s.toString();}
    private static String metadata(JSONObject event)throws JSONException{
        JSONObject out=new JSONObject();
        for(String field:new String[]{"type","completed","reminder_minutes"})
            if(event.has(field))out.put(field,event.get(field));
        return out.toString();
    }
    synchronized JSONObject sync(String endpoint,String token,long[] sources,long target)throws Exception{
        String device=prefs.getString("device",null);if(device==null){device=UUID.randomUUID().toString();prefs.edit().putString("device",device).commit();}
        Set<Long> allowed=new HashSet<>();for(Choice x:choices())allowed.add(x.id);
        StringBuilder in=new StringBuilder();for(long id:sources){if(!allowed.contains(id))throw new IllegalStateException("日历不可写");if(in.length()>0)in.append(",");in.append(id);}
        if(in.length()==0||!allowed.contains(target)||!Arrays.stream(sources).anyMatch(x->x==target))throw new IllegalArgumentException("请选择接收日历");
        JSONArray entries=new JSONArray();Map<String,JSONObject> local=new HashMap<>();
        String[] cols={Events._ID,Events.CALENDAR_ID,Events.TITLE,Events.DTSTART,Events.DTEND,Events.CUSTOM_APP_URI};
        String where=Events.CALENDAR_ID+" IN ("+in+") AND "+Events.DELETED+"=0 AND "+Events.ALL_DAY+"=0 AND "+Events.DTSTART+" IS NOT NULL AND "+Events.DTEND+" IS NOT NULL AND "+Events.RRULE+" IS NULL AND "+Events.RDATE+" IS NULL AND "+Events.ORIGINAL_ID+" IS NULL AND "+Events.HAS_ATTENDEE_DATA+"=0 AND ("+Events.STATUS+" IS NULL OR "+Events.STATUS+"<>2)";
        try(Cursor c=resolver.query(Events.CONTENT_URI,cols,where,null,null)){
            if(c==null)throw new IllegalStateException("无法读取日程");
            while(c.moveToNext()){
                String title=c.getString(2),key=c.getLong(1)+":"+c.getLong(0),uri=c.getString(5);
                if(uri!=null&&uri.startsWith("pace-mirror-"))continue;
                if(title==null||title.trim().isEmpty()||!title.equals(title.trim())||title.length()>300)continue;
                if(uri!=null&&uri.startsWith("pace-wifi-")&&!prefs.contains("uid:"+key)){
                    String pending=prefs.getString("pending:"+uri,null);if(pending==null)throw new IllegalStateException("接收日程映射丢失");
                    JSONObject p=new JSONObject(pending);prefs.edit().putString("uid:"+key,p.getString("uid")).putString("base:"+key,p.getString("base")).remove("pending:"+uri).commit();
                }
                JSONObject e=new JSONObject().put("id",key).put("title",title).put("start",iso(c.getLong(3))).put("end",iso(c.getLong(4))).put("base",prefs.getString("base:"+key,""));
                String uid=prefs.getString("uid:"+key,null);
                if(uid!=null){
                    e.put("uid",uid);
                    String complete=prefs.getString("complete:"+key,""),version=prefs.getString("delete_version:"+key,"");
                    JSONObject meta=new JSONObject(prefs.getString("meta:"+key,"{}"));
                    if(!complete.isEmpty()&&complete.equals(version)&&c.getLong(1)==target&&tag(uid).equals(uri)
                            &&Mirror.identity(resolver,target).equals(prefs.getString("identity:"+key,null))
                            &&"task".equals(meta.optString("type"))&&!meta.optBoolean("completed",false)){
                        e.put("complete_version",complete);
                    }
                }
                entries.put(e);local.put(key,e);
                if(uid!=null&&tag(uid).equals(uri))
                    prefs.edit().putString("identity:"+key,Mirror.identity(resolver,c.getLong(1))).commit();
            }
        }
        JSONArray deletions=new JSONArray();Map<String,String> deletionUids=new HashMap<>();
        String targetIdentity=Mirror.identity(resolver,target);
        for(Map.Entry<String,?> entry:prefs.getAll().entrySet()){
            if(!entry.getKey().startsWith("uid:")||!(entry.getValue() instanceof String))continue;
            String key=entry.getKey().substring(4),parts[]=key.split(":");
            if(parts.length!=2||!parts[0].equals(Long.toString(target))||local.containsKey(key))continue;
            String uid=(String)entry.getValue(),base=prefs.getString("base:"+key,""),version=prefs.getString("delete_version:"+key,"");
            if(base.isEmpty()||version.isEmpty()||!targetIdentity.equals(prefs.getString("identity:"+key,null)))continue;
            long row;
            try{row=Long.parseLong(parts[1]);}catch(NumberFormatException ex){continue;}
            Uri eventUri=ContentUris.withAppendedId(Events.CONTENT_URI,row);
            try(Cursor c=resolver.query(eventUri,new String[]{Events.DELETED,Events.CALENDAR_ID},null,null,null)){
                if(c==null)throw new IllegalStateException("无法确认已删除日程");
                if(c.moveToFirst()&&(c.getLong(1)!=target||c.getInt(0)==0))continue;
            }
            deletions.put(new JSONObject().put("id",key).put("uid",uid).put("base",base).put("delete_version",version));
            deletionUids.put(key,uid);
        }
        JSONObject req=new JSONObject().put("device",device).put("events",entries).put("deletions",deletions).put("receive",true);
        HttpURLConnection h=(HttpURLConnection)new URL(endpoint.replaceAll("/+$","")+"/sync").openConnection();h.setConnectTimeout(8000);h.setReadTimeout(15000);h.setRequestMethod("POST");h.setDoOutput(true);h.setRequestProperty("Authorization","Bearer "+token);h.setRequestProperty("Content-Type","application/json; charset=utf-8");
        try(OutputStream out=h.getOutputStream()){out.write(req.toString().getBytes("UTF-8"));}
        if(h.getResponseCode()!=200)throw new IOException("同步服务返回 "+h.getResponseCode());
        ByteArrayOutputStream bytes=new ByteArrayOutputStream();try(InputStream input=h.getInputStream()){byte[] buf=new byte[4096];int n;while((n=input.read(buf))!=-1){bytes.write(buf,0,n);if(bytes.size()>4194304)throw new IOException("响应过大");}}finally{h.disconnect();}
        JSONObject result=new JSONObject(bytes.toString("UTF-8"));JSONArray events=result.getJSONArray("events");int changed=0;
        for(int i=0;i<events.length();i++){
            JSONObject e=events.getJSONObject(i),old=local.get(e.getString("id"));if(old==null)throw new IOException("未知日程");
            String key=e.getString("id");String[] parts=key.split(":");
            if(!old.getString("title").equals(e.getString("title"))||!old.getString("start").equals(e.getString("start"))||!old.getString("end").equals(e.getString("end"))){
                ContentValues v=new ContentValues();v.put(Events.TITLE,e.getString("title"));v.put(Events.DTSTART,ms(e.getString("start")));v.put(Events.DTEND,ms(e.getString("end")));
                String condition=Events._ID+"=? AND "+Events.CALENDAR_ID+"=? AND "+Events.TITLE+"=? AND "+Events.DTSTART+"=? AND "+Events.DTEND+"=? AND "+Events.DELETED+"=0";
                int n=resolver.update(Events.CONTENT_URI,v,condition,new String[]{parts[1],parts[0],old.getString("title"),Long.toString(ms(old.getString("start"))),Long.toString(ms(old.getString("end")))});if(n!=1)throw new IOException("手机日程已变动，请重试");changed++;
            }
            prefs.edit().putString("base:"+key,e.getString("base")).putString("meta:"+key,metadata(e)).putString("delete_version:"+key,e.optString("delete_version","")).commit();
            String pending=prefs.getString("complete:"+key,"");
            if(!pending.isEmpty()&&(e.optBoolean("completed",false)||!pending.equals(e.optString("delete_version",""))))
                prefs.edit().remove("complete:"+key).commit();
        }
        JSONArray deleted=result.optJSONArray("deleted");
        if(deleted!=null)for(int i=0;i<deleted.length();i++){
            String key=deleted.getString(i);JSONObject old=local.get(key);
            if(old==null||!old.has("uid"))continue;
            String uid=old.getString("uid"),marker=tag(uid),parts[]=key.split(":");
            if(parts.length!=2||!uid.equals(prefs.getString("uid:"+key,null)))continue;
            String condition=Events._ID+"=? AND "+Events.CALENDAR_ID+"=? AND "+Events.CUSTOM_APP_URI+"=? AND "+Events.TITLE+"=? AND "+Events.DTSTART+"=? AND "+Events.DTEND+"=? AND "+Events.DELETED+"=0";
            int n=resolver.delete(Events.CONTENT_URI,condition,new String[]{parts[1],parts[0],marker,old.getString("title"),Long.toString(ms(old.getString("start"))),Long.toString(ms(old.getString("end")))});
            if(n==1){prefs.edit().remove("uid:"+key).remove("base:"+key).remove("identity:"+key).remove("meta:"+key).remove("delete_version:"+key).commit();changed++;}
        }
        JSONArray acknowledged=result.optJSONArray("acknowledged_deletions");
        if(acknowledged!=null)for(int i=0;i<acknowledged.length();i++){
            String key=acknowledged.getString(i),uid=deletionUids.get(key);
            if(uid!=null&&uid.equals(prefs.getString("uid:"+key,null)))
                prefs.edit().remove("uid:"+key).remove("base:"+key).remove("identity:"+key).remove("meta:"+key).remove("delete_version:"+key).commit();
        }
        JSONArray incoming=result.getJSONArray("incoming");
        JSONArray restores=result.optJSONArray("restore_deletions");
        if(restores!=null)for(int i=0;i<restores.length();i++){
            String key=restores.getString(i),uid=deletionUids.get(key);
            if(uid==null||!uid.equals(prefs.getString("uid:"+key,null)))continue;
            boolean found=false;
            for(int j=0;j<incoming.length();j++)if(uid.equals(incoming.getJSONObject(j).optString("uid"))){found=true;break;}
            if(found){
                prefs.edit().remove("uid:"+key).remove("base:"+key).remove("identity:"+key).remove("meta:"+key).remove("delete_version:"+key).remove("complete:"+key).commit();
                deletionUids.remove(key);
            }
        }
        for(int i=0;i<incoming.length();i++){
            JSONObject e=incoming.getJSONObject(i);String uid=e.getString("uid"),marker=tag(uid);
            if(deletionUids.containsValue(uid))continue;
            prefs.edit().putString("pending:"+marker,new JSONObject().put("uid",uid).put("base",e.getString("base")).toString()).commit();
            long row=0;try(Cursor c=resolver.query(Events.CONTENT_URI,new String[]{Events._ID},Events.CALENDAR_ID+"=? AND "+Events.CUSTOM_APP_URI+"=? AND "+Events.DELETED+"=0",new String[]{Long.toString(target),marker},null)){if(c!=null&&c.moveToFirst()){row=c.getLong(0);if(c.moveToNext())throw new IOException("接收日程重复");}}
            if(row==0){ContentValues v=new ContentValues();v.put(Events.CALENDAR_ID,target);v.put(Events.TITLE,e.getString("title"));v.put(Events.DTSTART,ms(e.getString("start")));v.put(Events.DTEND,ms(e.getString("end")));v.put(Events.EVENT_TIMEZONE,"Asia/Shanghai");v.put(Events.CUSTOM_APP_URI,marker);Uri r=resolver.insert(Events.CONTENT_URI,v);if(r==null)throw new IOException("无法写入接收日历");row=ContentUris.parseId(r);changed++;}
            String key=target+":"+row;prefs.edit().putString("uid:"+key,uid).putString("base:"+key,e.getString("base")).putString("identity:"+key,targetIdentity).putString("meta:"+key,metadata(e)).putString("delete_version:"+key,e.optString("delete_version","")).remove("pending:"+marker).commit();
        }
        return new JSONObject().put("count",events.length()).put("changed",changed).put("conflicts",result.getJSONArray("conflicts").length()).put("missing",result.getJSONArray("missing").length());
    }
}

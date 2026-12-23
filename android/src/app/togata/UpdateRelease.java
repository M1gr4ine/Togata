package app.togata;

import org.json.*;
import java.io.IOException;

/** Validates release metadata and constructs links from fixed official origins. */
final class UpdateRelease {
    static final String API="https://api.github.com/repos/M1gr4ine/Togata/releases/latest";
    static final String RELEASES="https://github.com/M1gr4ine/Togata/releases";
    static final String ASSET="Togata-Android.apk";
    final String tag,notes;
    final boolean hasApk;
    private final int[] version;
    private UpdateRelease(String tag,int[] version,String notes,boolean hasApk){
        this.tag=tag;this.version=version;this.notes=notes;this.hasApk=hasApk;
    }
    static int[] version(String value)throws IOException{
        if(value==null||!value.matches("v(0|[1-9][0-9]{0,5})\\.(0|[1-9][0-9]{0,5})\\.(0|[1-9][0-9]{0,5})"))
            throw new IOException("版本号无效");
        String[] parts=value.substring(1).split("\\.");
        return new int[]{Integer.parseInt(parts[0]),Integer.parseInt(parts[1]),Integer.parseInt(parts[2])};
    }
    static UpdateRelease parse(String json)throws IOException{
        try{
            JSONObject root=new JSONObject(json);
            if(root.optBoolean("draft",false)||root.optBoolean("prerelease",false))throw new IOException("不是稳定版");
            String tag=root.getString("tag_name");
            int[] v=version(tag);
            JSONArray assets=root.optJSONArray("assets");boolean apk=false;
            if(assets!=null)for(int i=0;i<assets.length();i++){
                JSONObject item=assets.optJSONObject(i);
                if(item!=null&&ASSET.equals(item.optString("name"))&&"uploaded".equals(item.optString("state")))apk=true;
            }
            String notes=root.optString("body","").replaceAll("[\\p{Cntrl}&&[^\\n\\t]]","").trim();
            if(notes.length()>1200)notes=notes.substring(0,1200)+"…";
            return new UpdateRelease(tag,v,notes,apk);
        }catch(JSONException|IllegalArgumentException e){throw new IOException("更新信息无效",e);}
    }
    boolean newerThan(String current)throws IOException{
        int[] installed=version("v"+current);
        for(int i=0;i<3;i++)if(version[i]!=installed[i])return version[i]>installed[i];
        return false;
    }
    String releaseUrl(){return RELEASES+"/tag/"+tag;}
    String apkUrl(){return RELEASES+"/download/"+tag+"/"+ASSET;}
}

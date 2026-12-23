package app.togata;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.security.*;
import java.util.*;
import javax.crypto.*;
import javax.crypto.spec.GCMParameterSpec;
import okhttp3.HttpUrl;
import org.json.*;

final class TranslationProfiles {
    private static final String ALIAS="app.togata.subtitle.profiles.v1";
    private static final int LIMIT=20, NONCE=12;

    static final class Profile {
        final String id,name,endpoint,model,key;
        Profile(String id,String name,String endpoint,String model,String key){
            this.id=id;this.name=name;this.endpoint=endpoint;this.model=model;this.key=key;
        }
        String provider(){
            ApiProvider provider=ApiProvider.find(endpoint);
            if(provider!=null)return provider.name;
            HttpUrl url=HttpUrl.parse(endpoint);
            return url==null?"自定义":url.host();
        }
        String masked(){return key.length()<9?"••••":"••••"+key.substring(key.length()-4);}
        boolean reuse(String address){
            try{return TranslationApi.resolve(endpoint).equals(TranslationApi.resolve(address));}
            catch(IOException invalid){return false;}
        }
        void validate()throws IOException{
            if(name.trim().isEmpty()||name.length()>80||!name.equals(name.trim())||
                name.codePoints().anyMatch(Character::isISOControl))throw new IOException("请填写 1 到 80 个字符的配置名称");
            TranslationApi.validate(endpoint,model,key);
            for(String field:Arrays.asList(name,endpoint,model))
                if(field.equals(key)||key.length()>=8&&field.contains(key))throw new IOException("请仅在密钥栏中填写 API 密钥");
        }
    }

    interface Keys { SecretKey get(boolean create)throws GeneralSecurityException,IOException; }
    private static SecretKey deviceKey(boolean create)throws GeneralSecurityException,IOException{
        KeyStore store=KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        Key existing=store.getKey(ALIAS,null);
        if(existing instanceof SecretKey)return (SecretKey)existing;
        if(!create||store.containsAlias(ALIAS))throw new KeyStoreException();
        KeyGenerator generator=KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(ALIAS,KeyProperties.PURPOSE_ENCRYPT|KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }
    private static TranslationProfiles open(Context context){
        return new TranslationProfiles(context.getNoBackupFilesDir(),TranslationProfiles::deviceKey);
    }
    static synchronized List<Profile> list(Context context)throws IOException{return open(context).read().profiles;}
    static synchronized Profile current(Context context)throws IOException{return open(context).read().selected;}
    static synchronized void save(Context context,Profile p)throws IOException{open(context).put(p);}
    static synchronized void delete(Context context,String id)throws IOException{open(context).remove(id);}

    private final Path file;
    private final Keys keys;
    final List<Profile> profiles=new ArrayList<>();
    Profile selected;
    TranslationProfiles(File directory,Keys keys){
        file=directory.toPath().resolve("subtitle-profiles.v1");
        this.keys=keys;
    }
    TranslationProfiles read()throws IOException{
        profiles.clear();selected=null;
        if(Files.notExists(file))return this;
        try{
            long size=Files.size(file);
            if(size<NONCE+16||size>1024*1024)throw new IOException();
            byte[] bytes=Files.readAllBytes(file);
            Cipher cipher=Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE,keys.get(false),new GCMParameterSpec(128,bytes,0,NONCE));
            byte[] plain=cipher.doFinal(bytes,NONCE,bytes.length-NONCE);
            JSONObject data=new JSONObject(new String(plain,StandardCharsets.UTF_8));
            String preferred=data.getString("selected");
            JSONArray rows=data.getJSONArray("profiles");
            if(rows.length()>LIMIT)throw new IOException();
            for(int i=0;i<rows.length();i++){
                JSONObject row=rows.getJSONObject(i);
                Profile p=new Profile(row.getString("id"),row.getString("name"),row.getString("endpoint"),
                    row.getString("model"),row.getString("key"));
                p.validate();
                profiles.add(p);
                if(p.id.equals(preferred))selected=p;
            }
            return this;
        }catch(Exception invalid){
            profiles.clear();selected=null;
            throw new IOException("无法解密或读取字幕翻译配置");
        }
    }
    void put(Profile p)throws IOException{
        p.validate();
        read();
        for(Profile other:profiles){
            if(!other.id.equals(p.id)&&other.name.equalsIgnoreCase(p.name))throw new IOException("配置名称已存在");
            if(other.key.equals(p.key)&&!other.reuse(p.endpoint)&&other.id.equals(p.id))
                throw new IOException("服务地址已更改，请使用对应的密钥");
        }
        if(!p.id.isEmpty()&&!profiles.removeIf(old->old.id.equals(p.id)))throw new IOException("配置已不存在");
        if(profiles.size()>=LIMIT)throw new IOException("最多保存 20 套配置");
        selected=p.id.isEmpty()?new Profile(UUID.randomUUID().toString(),p.name,p.endpoint,p.model,p.key):p;
        profiles.add(0,selected);
        write();
    }
    void remove(String id)throws IOException{
        read();
        if(!profiles.removeIf(old->old.id.equals(id)))return;
        if(selected!=null&&selected.id.equals(id))selected=null;
        write();
    }
    private void write()throws IOException{
        try{
            JSONArray rows=new JSONArray();
            for(Profile p:profiles)rows.put(new JSONObject().put("id",p.id).put("name",p.name)
                .put("endpoint",p.endpoint).put("model",p.model).put("key",p.key));
            JSONObject data=new JSONObject().put("selected",selected==null?"":selected.id).put("profiles",rows);
            Cipher cipher=Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE,keys.get(Files.notExists(file)));
            byte[] nonce=cipher.getIV();
            if(nonce.length!=NONCE)throw new IOException();
            byte[] encrypted=cipher.doFinal(data.toString().getBytes(StandardCharsets.UTF_8));
            Path temp=Files.createTempFile(file.getParent(),"subtitle-", ".tmp");
            try{
                try(FileOutputStream out=new FileOutputStream(temp.toFile())){
                    out.write(nonce);out.write(encrypted);out.getFD().sync();
                }
                Files.move(temp,file,StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING);
            }finally{Files.deleteIfExists(temp);}
        }catch(Exception failed){throw new IOException("无法加密保存配置，请检查设备密钥库和存储空间");}
    }
}

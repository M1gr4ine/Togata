package app.togata;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.Arrays;
import javax.crypto.*;
import static app.togata.TranslationProfiles.Profile;

final class TranslationProfileChecks {
    interface Action {void run()throws Exception;}
    private static void rejected(Action action)throws Exception{
        try{action.run();throw new AssertionError("expected rejection");}
        catch(IOException expected){}
    }
    private static void check(boolean value){if(!value)throw new AssertionError();}
    static void run()throws Exception{
        Path temp=Files.createTempDirectory("togata-profiles");
        Path file=temp.resolve("subtitle-profiles.v1");
        String url="https://api.openai.com/v1",secret="dummy-profile-value",model="gpt-4o";
        KeyGenerator generator=KeyGenerator.getInstance("AES");
        generator.init(256);
        SecretKey key=generator.generateKey();
        TranslationProfiles db=new TranslationProfiles(temp.toFile(),create->key);
        try{
            check(db.read().profiles.isEmpty());
            db.put(new Profile("","影院",url,model,secret));
            Profile first=db.read().selected;
            check(!first.id.isEmpty()&&first.provider().equals("OpenAI")&&first.key.equals(secret));
            check(first.reuse(url+"/chat/completions")&&!first.reuse(url+"/other")&&!first.reuse("http://example.org"));
            check(first.masked().equals("••••alue"));
            String disk=new String(Files.readAllBytes(file),StandardCharsets.UTF_8);
            check(!disk.contains(secret)&&!disk.contains("影院")&&!disk.contains(url));
            rejected(()->db.put(new Profile("",secret,url,model,secret)));
            rejected(()->db.put(new Profile("","影院",url,model,secret)));
            rejected(()->db.put(new Profile("","invalid",url,"bad id",secret)));
            rejected(()->db.put(new Profile(first.id,"换地址","https://example.org",model,secret)));
            db.put(new Profile("","Second","https://example.org/v1",model,"short"));
            Profile second=db.read().selected;
            check(second.provider().equals("example.org")&&second.masked().equals("••••"));
            check(db.profiles.size()==2);
            rejected(()->db.put(new Profile("","second",url,model,secret)));
            db.put(new Profile(first.id,"新版",url,"gpt-4o-mini",secret));
            check(db.read().profiles.size()==2&&db.selected.name.equals("新版")&&db.selected.id.equals(first.id));
            db.remove(first.id);
            check(db.read().selected==null&&db.profiles.size()==1);
            for(int i=1;i<20;i++)db.put(new Profile("","配置"+i,url,model,secret));
            rejected(()->db.put(new Profile("","太多",url,model,secret)));
            check(db.read().profiles.size()==20);
            TranslationProfiles missing=new TranslationProfiles(temp.toFile(),create->{check(!create);throw new IOException();});
            rejected(()->missing.put(first));
            check(db.read().profiles.size()==20);
            byte[] damaged=Files.readAllBytes(file);
            damaged[damaged.length-1]^=1;
            Files.write(file,damaged);
            rejected(db::read);
            rejected(()->db.remove(second.id));
            check(Arrays.equals(damaged,Files.readAllBytes(file)));
            System.out.println("PASS encrypted translation profiles, selection, key scope and corruption recovery guard");
        }finally{Files.deleteIfExists(file);Files.deleteIfExists(temp);}
    }
}

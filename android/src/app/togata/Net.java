package app.togata;

import okhttp3.*;
import java.io.*;
import java.net.*;
import java.util.*;
import java.util.concurrent.TimeUnit;
import java.nio.charset.StandardCharsets;

final class Net {
    private static volatile boolean paused;
    static void pause(){
        paused=true;
        // The poster cache client and Media3 share this dispatcher.
        client.dispatcher().cancelAll();
    }
    static void resume(){paused=false;}
    private static void checkActive()throws InterruptedIOException{
        if(paused||Thread.currentThread().isInterrupted())throw new InterruptedIOException("请求已暂停");
    }
    // All catalogues, posters, manifests, redirects and playback GETs share one guard.
    // Filter DNS answers inside the transport, not in a separate preflight lookup.
    private static final OkHttpClient transport = new OkHttpClient.Builder()
        .connectTimeout(5,TimeUnit.SECONDS).readTimeout(9,TimeUnit.SECONDS)
        .followRedirects(false).followSslRedirects(false)
        .dns(host->{
            List<InetAddress> result=new ArrayList<>();
            for(InetAddress a:Dns.SYSTEM.lookup(host))if(isPublic(a))result.add(a);
            if(result.isEmpty())throw new UnknownHostException("非公开地址");
            return result;
        }).build();
    static final OkHttpClient client=transport.newBuilder()
        .addInterceptor(chain->{
            Request req=chain.request().newBuilder().header("User-Agent","Togata/1.4.0 (Android; https://github.com/M1gr4ine/Togata)").build();
            for(int redirect=0;redirect<=5;redirect++){
                checkActive();
                if(!req.method().equals("GET")||!safe(req.url()))throw new IOException("不是公开 HTTPS 地址");
                if(req.tag(Sidecar.class)!=null&&!SubtitlePolicy.allowed(req.tag(Sidecar.class).id,req.url(),redirect>0))
                    throw new IOException("字幕地址不属于本片");
                Response r=chain.proceed(req);
                if(!r.isRedirect())return r;
                String next=r.header("Location"); r.close();
                HttpUrl dest=next==null?null:req.url().resolve(next);
                if(!safe(dest))throw new IOException("不安全的跳转");
                req=req.newBuilder().url(dest).build();
            }
            throw new IOException("跳转次数过多");
        }).build();

    static boolean isPublic(InetAddress addr){
        byte[] b=addr.getAddress();
        if(addr.isAnyLocalAddress()||addr.isLoopbackAddress()||addr.isLinkLocalAddress()||
            addr.isSiteLocalAddress()||addr.isMulticastAddress())return false;
        if(b.length==16)return (b[0]&224)==32&&!(b[0]==32&&b[1]==1&&
            ((b[2]==13&&b[3]==(byte)184)||b[2]==0&&b[3]==2));
        int a=b[0]&255,c=b[1]&255;
        return a>0&&a<224&&!(a==100&&c>=64&&c<=127||a==192&&c==0||
            a==198&&(c==18||c==19||c==51&&(b[2]&255)==100)||a==203&&c==0&&(b[2]&255)==113);
    }
    private static boolean safe(HttpUrl u) {
        if(u==null||!u.isHttps()||u.port()!=443||u.fragment()!=null||!u.username().isEmpty()||!u.password().isEmpty())return false;
        String host=u.host();
        if(host.length()>253||!host.contains(".")||host.endsWith(".")||
            host.matches(".*\\.(local|internal|localhost|home|lan|arpa|test|invalid|onion)"))return false;
        // Reject all literal, short numeric and hexadecimal addresses from untrusted feeds.
        return host.substring(host.lastIndexOf('.')+1).matches("[a-z][a-z0-9-]{1,62}");
    }
    static String resolve(String base,String path) throws IOException {
        if(path.isEmpty()||path.length()>8192||path.indexOf('\\')>=0)throw new IOException("地址无效");
        for(int i=0;i<path.length();i++)if(Character.isISOControl(path.charAt(i)))throw new IOException("地址无效");
        HttpUrl u=base==null?HttpUrl.parse(path):HttpUrl.get(base).resolve(path);
        if(!safe(u))throw new IOException("不是公开 HTTPS 地址");
        return u.toString();
    }
    static byte[] read(InputStream in,int cap,boolean partial) throws IOException{
        ByteArrayOutputStream out=new ByteArrayOutputStream();
        byte[] buf=new byte[8192];
        while(out.size()<cap){
            int n=in.read(buf,0,Math.min(buf.length,cap-out.size()));
            if(n<0)break;
            out.write(buf,0,n);
        }
        if(out.size()==cap&&!partial&&in.read()!=-1)throw new IOException("数据过大");
        return out.toByteArray();
    }
    // One optional bounded range for progressive files whose moov follows mdat.
    static byte[] videoIndex(String url,long start)throws IOException{
        checkActive();
        if(start<VideoHeader.LIMIT||start>(512L<<30))throw new IOException("视频索引超出范围");
        Request request=new Request.Builder().url(resolve(null,url))
            .header("Range","bytes="+start+"-"+(start+VideoHeader.LIMIT-1))
            .header("Accept-Encoding","identity").build();
        Call call=client.newCall(request);call.timeout().timeout(5,TimeUnit.SECONDS);
        try(Response response=call.execute()){
            if(response.code()!=206||response.body()==null||!response.header("Content-Range","").startsWith("bytes "+start+"-"))
                throw new IOException("无法读取视频索引");
            return read(response.body().byteStream(),VideoHeader.LIMIT,true);
        }
    }
    static final class Reply {
        final String url;
        final byte[] data;
        final long length;
        Reply(String u,byte[] b){this(u,b,0);}
        Reply(String u,byte[] b,long length){url=u;data=b;this.length=length;}
        String text(){return new String(data, StandardCharsets.UTF_8).replaceFirst("^\\uFEFF","").trim();}
    }
    private static final class Sidecar {
        final String id;
        Sidecar(String id){this.id=id;}
    }
    /** Cancel a single time-based transfer without touching any player or poster call. */
    static final class Transfer{
        private volatile boolean cancelled;
        private volatile Call active;
        private String catalogue;
        Reply sidecar(String id,String url)throws IOException{
            if(!SubtitlePolicy.allowed(id,HttpUrl.parse(url),false))throw new IOException();
            catalogue=id;return get(url,Captions.MAX);
        }
        List<String> translate(String endpoint,String lang,List<String> cues)throws IOException{
            checkActive();
            if(cancelled)throw new InterruptedIOException();
            String target=SubtitlePolicy.endpoint(endpoint);
            RequestBody payload=RequestBody.create(SubtitlePolicy.body(cues,lang),MediaType.get("application/json; charset=utf-8"));
            Request req=new Request.Builder().url(target).post(payload).build();
            // Dedicated POST only, without GET redirect handling, cache or automatic retries.
            Call call=transport.newBuilder().retryOnConnectionFailure(false).build().newCall(req);
            call.timeout().timeout(6,TimeUnit.SECONDS);active=call;
            if(cancelled)call.cancel();
            try(Response response=call.execute()){
                if(!response.isSuccessful()||response.body()==null)throw new IOException("翻译服务不可用");
                return SubtitlePolicy.parse(new String(read(response.body().byteStream(),64*1024,false),StandardCharsets.UTF_8),cues.size());
            }finally{active=null;}
        }
        void cancel(){cancelled=true;Call c=active;if(c!=null)c.cancel();}
        Reply get(String url,int cap)throws IOException{return get(url,cap,false);}
        Reply get(String url,int cap,boolean prefix)throws IOException{
            if(cancelled)throw new InterruptedIOException("请求已取消");
            return Net.get(client,url,cap,prefix,this);
        }
    }
    static Reply get(String url,int cap,boolean prefix) throws IOException {
        return get(client,url,cap,prefix);
    }
    static Reply get(OkHttpClient transport,String url,int cap,boolean prefix) throws IOException {
        return get(transport,url,cap,prefix,null);
    }
    private static Reply get(OkHttpClient transport,String url,int cap,boolean prefix,Transfer transfer) throws IOException {
        checkActive();
        Request.Builder req=new Request.Builder().url(resolve(null,url));
        if(transfer!=null&&transfer.catalogue!=null)req.tag(Sidecar.class,new Sidecar(transfer.catalogue));
        if(prefix)req.header("Range","bytes=0-"+(cap-1)).header("Accept-Encoding","identity");
        Call call=transport.newCall(req.build());
        call.timeout().timeout(transfer==null?10:7,TimeUnit.SECONDS);
        if(transfer!=null){transfer.active=call;if(transfer.cancelled)call.cancel();}
        try(Response resp=call.execute()){
            if(!resp.isSuccessful()||resp.body()==null)throw new IOException("HTTP "+resp.code());
            long length=resp.code()==200?resp.body().contentLength():0;
            if(resp.code()==206){
                String range=resp.header("Content-Range","");
                if(range.matches("bytes 0-[0-9]+/[0-9]{1,12}"))length=Long.parseLong(range.substring(range.indexOf('/')+1));
            }
            return new Reply(resp.request().url().toString(),read(resp.body().byteStream(),cap,prefix),length);
        }finally{if(transfer!=null)transfer.active=null;}
    }
}

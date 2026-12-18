package app.togata;

/** Keep the latest landing point visible while Media3 catches up. Main thread only. */
final class Scrub {
    static final long SETTLE_MS=64;
    private int token;
    private long target=-1,sentAt=-1;
    int request(long ms){target=Math.max(0,ms);sentAt=-1;return ++token;}
    void clear(){++token;target=sentAt=-1;}
    long send(int id,long now){
        if(id!=token||target<0||sentAt>=0)return -1;
        sentAt=now;return target;
    }
    long visible(long actual,long now){
        if(target<0)return actual;
        if(sentAt<0||now-sentAt<140)return target;
        if(Math.abs(actual-target)>1500&&now-sentAt<2200)return target;
        clear();return actual;
    }
}

package app.togata;

enum Design {
    EDITORIAL("editorial","电影刊物",0xff111110,0xfff5f2ec,0xffaba9a3,0xffff795c,0xff1c1c1a,0xff353532,0xff33312f,2),
    MATERIAL("material","Material 3",0xfffff8f5,0xff281915,0xff6f5a53,0xff904832,0xfff8eae4,0xffddc6be,0xffffd9cb,15);
    final String id,label;
    final int bg,ink,dim,accent,surface,rule,selected,radius;
    Design(String id,String label,int bg,int ink,int dim,int accent,int surface,int rule,int selected,int radius){
        this.id=id;this.label=label;this.bg=bg;this.ink=ink;this.dim=dim;this.accent=accent;
        this.surface=surface;this.rule=rule;this.selected=selected;this.radius=radius;
    }
    boolean light(){return this==MATERIAL;}
    static Design read(String id){
        for(Design d:values())if(d.id.equals(id))return d;
        return EDITORIAL;
    }
}

final class LayoutSpec {
    static int margin(int width){return width<350?14:width<600?18:Math.min(60,width/24);}
    static int gutter(int width){return width<350?10:width<600?12:16;}
    static int columns(int width){return Math.max(2,Math.min(9,(width-2*margin(width)+gutter(width))/(width<420?102:128)));}
    static int poster(int width){
        int cols=columns(width);
        return (width-2*margin(width)-(cols-1)*gutter(width)-2)/cols;
    }
    static int hero(int width,int height){
        int band=Math.max(280,Math.min(488,height-344));
        return Math.min(band,Math.max(298,Math.round(width*.92f)));
    }
    static int shelfWidth(int width,boolean landscape){
        int span=width-margin(width);
        return landscape?Math.max(150,Math.min(265,Math.round(span*.57f))):
            Math.max(90,Math.min(164,Math.round(span*.327f)));
    }
}

/** DP geometry used by both transport layouts. Width excludes the display cutout. */
final class CinemaPlan {
    static final int COCOA=0xff211714,PLATE=0xff392924,CREAM=0xffffeee5,PEACH=0xffffb79e,
        QUIET=0xffd9c1b8,SEAM=0xff57423a,ON_PEACH=0xff482011;
    static final int QUALITY_WIDTH=78;
    final boolean material,wide,quality,cc,stacked;
    final int top,foot,main,side,space,timeWidth,centerY,captionLines;
    CinemaPlan(int width,int height,boolean m){
        material=m;wide=width>=580;cc=width>=288;
        quality=width>=(m?392:352);
        stacked=m&&height>=235;
        top=height<214?48:m?56:52;
        foot=stacked?72:m?54:50;
        main=height<214?50:m?66:60;
        side=width<300?48:m?54:56;
        space=width<300?4:m?10:wide?26:16;
        timeWidth=width<288?48:wide?76:63;
        int reserve=Math.min(56,Math.max(0,height-top-foot-main-6));
        centerY=Math.max(top+main/2,Math.min(height/2,height-foot-reserve-(main+1)/2));
        captionLines=reserve>=43?2:1;
    }
    int stageHeight(int width,int height){
        return Math.max(material?258:232,Math.min(width*9/16,height/2));
    }
    int transportWidth(){return side*2+main+space*2;}
    int titleSpace(int width){
        return width-48-96-(cc?48:0)-(quality?QUALITY_WIDTH:0)-(!material&&wide?156:0)-(material?20:4);
    }
    int railSpace(int width){
        int usable=width-(material?76:64)-(material&&wide?164:0);
        return usable-(stacked?0:timeWidth*2);
    }
    static int[] fitVideo(int boxW,int boxH,int width,int height,float pixelAspect){
        if(boxW<=0||boxH<=0||width<=0||height<=0)return new int[]{0,0};
        if(!Float.isFinite(pixelAspect)||pixelAspect<=0)pixelAspect=1f;
        double aspect=(double)width*pixelAspect/height;
        if(aspect*boxH>boxW)return new int[]{boxW,Math.max(1,(int)Math.round(boxW/aspect))};
        return new int[]{Math.max(1,(int)Math.round(boxH*aspect)),boxH};
    }
    static int[] captureSize(int w,int h,long memory){
        if(w<=0||h<=0||memory<=0)throw new IllegalArgumentException();
        long pixels=Math.min(3840L*2160,memory/32);
        double scale=Math.min(1,Math.sqrt((double)pixels/((long)w*h)));
        return new int[]{Math.max(1,(int)(w*scale)),Math.max(1,(int)(h*scale))};
    }
}

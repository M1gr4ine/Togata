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

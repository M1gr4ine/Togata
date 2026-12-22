using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private int _headerTier=-1;
    private int HeaderTier => Browse.ActualWidth switch { >=1380=>3, >=1200=>2, >=1060=>1, _=>0 };

    private void ResetHeader()
    {
        _headerTier=-1;
        _navUpdates.Clear();
        TopTrack.Reset();
        RailTrack.Reset();
        LibraryTrack.Reset();
        BrandButton.Width=110;
        BrandButton.Height=46;
        Wordmark.Visibility=Visible(!Forma);
        FormaBrand.Visibility=Visible(Forma);
        WeekendGreeting.Visibility=Visibility.Collapsed;
        SearchBox.Margin=new Thickness(30,0,30,0);
        SearchBox.Width=double.NaN;
        NavColumn.Width=new GridLength(0);
        TopNavHost.Visibility=Visibility.Collapsed;
        Masthead.BorderThickness=new Thickness(0);
        Masthead.Margin=new Thickness(0);
        SideRail.Visibility=Visible(!Forma || Look=="weekend");
        RailLogo.Margin=new Thickness(0,0,0,20);
        if(!Forma)return;
        bool weekend=Look=="weekend";
        Spine.Width=new GridLength(weekend?88:0);
        HeadHeight.Height=new GridLength(weekend?108:84);
        if(weekend)
        {
            SideRail.Background=Paint("#FCFCF6");
            AvatarBack.Background=Paint("#E4EFDE");
            RailLogo.Margin=new Thickness(0,0,0,11);
        }
        Drawer.CornerRadius=new CornerRadius(Look=="poster"?3:18);
        Drawer.Margin=new Thickness(Look=="poster"?0:12);
        Drawer.BorderThickness=new Thickness(1);
    }

    private void ResizeFormaNavigation()
    {
        if(Forma && _headerTier!=HeaderTier) BuildNavigation();
    }

    private Button ToolAction(string icon,string caption,Action click,string tooltip,bool label)
    {
        var button=GlyphButton(icon,caption,click,19,tooltip,40);
        if(label)
        {
            var row=new StackPanel{Orientation=Orientation.Horizontal,Margin=new Thickness(12,0,12,0)};
            row.Children.Add(new LineIcon(icon,17));
            var text=Label(caption);
            text.FontWeight=FontWeights.SemiBold;
            text.Margin=new Thickness(8,0,0,0);
            row.Children.Add(text);
            button.Content=row;
            button.Width=double.NaN;
        }
        return button;
    }

    private Button DrawButton(bool label)
    {
        var draw=ToolAction("shuffle","随机放映",ShowDraw,"从想看抽一部    Ctrl + R",label);
        draw.HorizontalAlignment=HorizontalAlignment.Center;
        draw.Margin=new Thickness(label?4:0,0,label?4:0,0);
        draw.Background=Paint(Look switch
        {
            "weekend"=>"#FFE18B","dusk"=>"#24FFFFFF","poster"=>"#FFDBCA",
            "material"=>"#FFE0CE",_=>"#292926"
        });
        if(Look=="weekend")draw.Foreground=Paint("#292918");
        AutomationProperties.SetHelpText(draw,"只从想看里抽一部，可以按剩余片长筛选");
        AutomationProperties.SetAcceleratorKey(draw,"Ctrl+R");
        return draw;
    }

    private void BuildFormaNavigation()
    {
        int tier=_headerTier=HeaderTier;
        bool dusk=Look=="dusk",poster=Look=="poster",weekend=Look=="weekend";
        bool top=!weekend;
        bool compact=tier==0;
        var side=compact?14:tier==1?22:32;

        Header.Margin=new Thickness(weekend?(compact?20:32):side,0,10,0);
        HeadHeight.Height=new GridLength(weekend?compact?86:106:compact?70:84);
        if(poster)
        {
            Masthead.BorderThickness=new Thickness(0,0,0,2);
            Masthead.BorderBrush=Paint("#201F1B");
            Masthead.Margin=new Thickness(side,0,side,0);
            Header.Margin=new Thickness(0);
        }
        BrandButton.Width=weekend?(compact?150:222):compact?104:134;
        BrandButton.Height=weekend?compact?74:88:50;
        TitleEmblem.Visibility=Visible(!weekend);
        TitleEmblem.Width=TitleEmblem.Height=compact?32:40;
        TitleEmblem.Margin=new Thickness(0,0,compact?4:6,0);
        FormaLogo.FontSize=weekend?20:compact?20:26;
        FormaLogo.Foreground=Paint(weekend?"#255740":_skin.Text);
        WeekendGreeting.Visibility=Visible(weekend);
        if(weekend)_navUpdates.Add(()=>WeekendGreeting.Text=LibraryHeader?"电影片库":_page switch
        {
            Page.Saved=>"我的想看",Page.History=>"观看历史",Page.Options=>"设置",Page.Results=>"搜索电影",_=>"今晚看什么？"
        });
        WeekendGreeting.FontSize=compact?23:32;

        NavColumn.Width=top?GridLength.Auto:new GridLength(0);
        TopNavHost.Visibility=Visible(top);
        TopNavHost.HorizontalAlignment=HorizontalAlignment.Center;
        TopNavHost.Margin=new Thickness(compact?8:poster?22:16,0,5,0);
        TopNavHost.Background=dusk?Paint("#61212B32"):Brushes.Transparent;
        TopNavHost.BorderBrush=dusk?Paint("#55CEDBE4"):Brushes.Transparent;
        TopNavHost.BorderThickness=new Thickness(dusk?1:0);
        TopNavHost.Padding=new Thickness(dusk?4:0);
        TopNavHost.CornerRadius=new CornerRadius(dusk?28:0);
        SearchBox.MaxWidth=weekend?780:830;
        SearchBox.Height=weekend?45:41;
        SearchBox.Margin=new Thickness(compact?12:24,0,compact?12:24,0);
        SearchBox.CornerRadius=new CornerRadius(weekend?24:poster?3:21);
        SearchBox.Background=Paint(weekend?"#FFFFFF":_skin.Raised);
        SearchBox.BorderBrush=Paint(_skin.Hair);
        SearchBox.BorderThickness=new Thickness(poster?0:1);
        SearchBox.HorizontalAlignment=HorizontalAlignment.Stretch;


        foreach(var (page,caption,shape,click) in new (Page?,string,string,Action)[]
        {
            (Page.Discover,"发现","discover",()=>Navigate(Page.Discover)),
            (Page.Library,"片库","grid",()=>ChooseChannel(DefaultChannel)),
            (Page.Saved,"想看","saved",()=>Navigate(Page.Saved)),
            (Page.History,"历史","history",()=>Navigate(Page.History)),
            (null,"留影","camera",()=>ShowFrames())
        })
        {
            bool iconOnly=compact && !weekend;
            var tab=ActionButton("",click,"Flat");
            tab.ToolTip=caption;
            AutomationProperties.SetName(tab,caption);
            tab.Height=weekend?54:42;
            tab.Width=weekend?62:iconOnly?41:poster?(tier==1?60:69):tier==1?72:tier==2?83:94;
            tab.Margin=weekend?new Thickness(0,0,0,6):new Thickness(0);
            var row=new StackPanel{Orientation=weekend?Orientation.Vertical:Orientation.Horizontal};
            LineIcon? glyph=null;
            TextBlock? text=null;
            if(!poster || iconOnly)
            {
                glyph=new LineIcon(shape,weekend?21:17);
                row.Children.Add(glyph);
            }
            if(!iconOnly)
            {
                text=Label(caption);
                text.FontSize=weekend?12:poster?16:14;
                text.Margin=weekend?new Thickness(0,4,0,0):dusk?new Thickness(7,0,0,0):new Thickness(0);
                row.Children.Add(text);
            }
            tab.Content=poster?new Border{Child=row,Padding=new Thickness(0,7,0,7),
                BorderThickness=new Thickness(0,0,0,3),BorderBrush=Brushes.Transparent}:row;
            _navUpdates.Add(()=>
            {
                bool selected=page==_page || page==Page.Library && LibraryHeader;
                AutomationProperties.SetItemStatus(tab,selected?"已选中":"");
                BrowseMotion.Ink(tab,Paint(selected && dusk?"#141A1A":weekend?selected?"#225636":"#50665A":_skin.Text));
                if(glyph!=null)glyph.Kind=selected && page==Page.Saved?"marked":shape;
                if(text!=null)text.FontWeight=selected?FontWeights.Bold:FontWeights.Medium;
                if(!selected)return;
                if(poster)TopTrack.Select((Border)tab.Content,Paint("#FF5021"),new(1),true);
                else if(dusk)TopTrack.Select(tab,Paint("#F3F3EE"),new(22));
                else RailTrack.Select(tab,Paint("#DDECCF"),new(22));
            });
            (weekend?RailTabs:TopNav).Children.Add(tab);
        }

        if(weekend)
        {
            RailTabs.Children.Add(DrawButton(false));
            HeaderItem(RailLower,"appearance","外观",ShowLooks);
            HeaderItem(RailLower,"open","打开影片",OpenPanel,"文件、链接或片单    Ctrl + O");
            HeaderItem(RailLower,"settings","片源与设置",()=>Navigate(Page.Options));
        }
        else
        {
            TopNav.Children.Add(DrawButton(tier>=2));
            TopNav.Children.Add(GlyphButton("more","更多",ShowTools,19,"外观、文件、片源与设置",40));
        }
    }
}

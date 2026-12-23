using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private void ShowNetworkRules()
    {
        ShowDrawer("网络加速");
        var routes=_desk.Routes;
        var choices=new Dictionary<string,NetworkMode>();
        foreach(var site in routes.Sites)
            if(P.NetworkRules.GetValueOrDefault(site.Host) is NetworkMode.Auto or NetworkMode.Direct)
                choices[site.Host]=P.NetworkRules[site.Host];
        DrawerBody.Children.Add(Paragraph("自动择优会比较系统和直连的响应时间。直连时若首个地址连接慢，会同时试下一个地址，只发一次请求。"));
        DrawerBody.Children.Add(Paragraph("默认跟随系统。自动择优和直连都可能绕过系统代理，向站点显示你的出口 IP。只影响下列域名，不改变 BT 节点连接。"));
        var rows=new List<Action>();
        void Refresh(){foreach(var update in rows)update();}
        void Set(IEnumerable<NetworkSite> sites,NetworkMode mode)
        {
            foreach(var site in sites)
                if(mode==NetworkMode.System)choices.Remove(site.Host);
                else choices[site.Host]=mode;
            Refresh();
        }

        var presets=new WrapPanel();
        presets.Children.Add(ActionButton("全部自动择优",()=>Set(routes.Sites,NetworkMode.Auto),"Link"));
        presets.Children.Add(ActionButton("全部跟随系统",()=>Set(routes.Sites,NetworkMode.System),"Link"));
        presets.Children.Add(ActionButton("刷新读数",Refresh,"Link"));
        DrawerBody.Children.Add(presets);
        foreach(var group in routes.Sites.GroupBy(site=>site.Group))
        {
            var heading=new DockPanel{Margin=new(0,22,0,6)};
            var bulk=new WrapPanel();
            DockPanel.SetDock(bulk,Dock.Right);
            heading.Children.Add(bulk);
            heading.Children.Add(Label(group.Key,"Heading"));
            DrawerBody.Children.Add(heading);
            foreach(var (mode,name) in new[]{(NetworkMode.System,"整组系统"),(NetworkMode.Auto,"整组自动"),(NetworkMode.Direct,"整组直连")})
            {
                var button=ActionButton(name,()=>Set(group,mode),"Link");
                button.Padding=new(8,5,8,5);
                AutomationProperties.SetName(button,group.Key+"，"+name);
                bulk.Children.Add(button);
            }
            foreach(var site in group)
            {
                var row=new StackPanel{Margin=new(0,12,0,12)};
                row.Children.Add(Label(site.Name,null,true));
                row.Children.Add(Label(site.Host,"Small",true));
                var buttons=new WrapPanel{Margin=new(-4,6,0,0)};
                row.Children.Add(buttons);
                var status=Label("","Small",true);
                row.Children.Add(status);
                DrawerBody.Children.Add(new Border{BorderBrush=BrushOf("Line"),BorderThickness=new(0,1,0,0),Child=row});
                foreach(var (mode,name) in new[]{(NetworkMode.System,"系统"),(NetworkMode.Auto,"自动择优"),(NetworkMode.Direct,"直连")})
                {
                    var button=ActionButton(name,()=>Set([site],mode),"Link");
                    button.Padding=new(10,6,10,6);
                    button.Margin=new(0,0,4,4);
                    buttons.Children.Add(button);
                    rows.Add(()=>{
                        bool selected=choices.GetValueOrDefault(site.Host)==mode;
                        button.Style=(Style)FindResource(selected?"Secondary":"Link");
                        button.FontWeight=selected?FontWeights.Bold:FontWeights.Normal;
                        AutomationProperties.SetName(button,$"{site.Name}，{name}"+(selected?"，已选":""));
                    });
                }
                rows.Add(()=>{
                    var mode=choices.GetValueOrDefault(site.Host);
                    status.Text=mode!=P.NetworkRules.GetValueOrDefault(site.Host)?"保存后对新请求生效":
                        mode!=NetworkMode.System?routes.Status(site.Host):"";
                    status.Visibility=status.Text.Length==0?Visibility.Collapsed:Visibility.Visible;
                });
            }
        }
        Refresh();
        var save=ActionButton("保存线路规则",()=>{
            P.NetworkRules=choices;
            routes.Apply(choices);
            _desk.Save();
            HideDrawer();
            BuildSettings();
            Toast("已保存线路规则，下一次请求生效");
        },"Strong");
        save.Margin=new(30,10,30,24);
        save.Height=46;
        save.HorizontalAlignment=HorizontalAlignment.Stretch;
        DrawerActions.Content=save;
    }
}

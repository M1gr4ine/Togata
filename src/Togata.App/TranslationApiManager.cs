using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private void ShowTranslationApi()
    {
        ShowDrawer("翻译配置");
        var profiles=TranslationApiStore.Profiles;
        var current=TranslationApiStore.Current;
        var tools=new DockPanel{Margin=new(0,0,0,14)};
        var add=ActionButton("＋  新建配置",()=>ShowTranslationApiEditor(null),"Strong");
        add.IsEnabled=profiles.Count<20;
        add.Height=38;
        DockPanel.SetDock(add,Dock.Right);
        tools.Children.Add(add);
        var count=Label("","Small");
        count.Margin=new(12,0,14,0);
        DockPanel.SetDock(count,Dock.Right);
        tools.Children.Add(count);
        var search=new TextBox{MaxLength=200,Padding=new(11,7,11,7),Height=38};
        AutomationProperties.SetName(search,"搜索配置名称、模型供应商或模型 ID");
        var hint=Label("搜索名称、模型供应商或模型 ID","Small");
        hint.IsHitTestVisible=false;
        hint.Margin=new(12,0,0,0);
        var field=new Grid();
        field.Children.Add(search);
        field.Children.Add(hint);
        tools.Children.Add(field);
        DrawerBody.Children.Add(tools);

        var rows=new StackPanel();
        const string note="切换默认配置会沿用它的自动翻译设置。密钥由当前 Windows 账户加密保存。";
        var footer=Paragraph(note);
        footer.Margin=new(32,8,32,19);
        DrawerActions.Content=footer;
        void Change(Action change)
        {
            try {change();}
            catch(Exception){footer.Text="未能更新本机配置，请检查账户和存储权限。";return;}
            BuildSettings();
            ShowTranslationApi();
        }

        // Put the actions in a fixed-width column. Long endpoint and model
        // names are truncated visually and remain readable in the tooltip.
        Grid Row()
        {
            var row=new Grid{Margin=new(3,0,0,0)};
            foreach(double width in new[]{1.12,1.0,1.35,79,200})
                row.ColumnDefinitions.Add(new(){Width=new GridLength(width,width>10?GridUnitType.Pixel:GridUnitType.Star)});
            return row;
        }
        static void Place(Grid row,int col,UIElement value)
        {
            Grid.SetColumn(value,col);
            row.Children.Add(value);
        }
        void Cell(Grid row,int col,string value,bool small=false)
        {
            var label=Label(value,small?"Small":null);
            label.TextTrimming=TextTrimming.CharacterEllipsis;
            label.Margin=new(0,0,8,0);
            label.ToolTip=value;
            Place(row,col,label);
        }
        var heading=Row();
        heading.Height=31;
        string[] names=["配置名称","模型供应商","模型 ID","密钥","默认配置与操作"];
        for(int i=0;i<names.Length;i++)Cell(heading,i,names[i],true);
        DrawerBody.Children.Add(heading);
        DrawerBody.Children.Add(rows);
        void Refresh()
        {
            footer.Text=note;
            rows.Children.Clear();
            string term=search.Text.Trim();
            hint.Visibility=Visible(search.Text.Length==0);
            int shown=0;
            foreach(var item in profiles.OrderByDescending(p=>p.Id==current.Id))
            {
                if(!new[]{item.Name,item.ProviderName,item.Model}.Any(t=>t.Contains(term,StringComparison.OrdinalIgnoreCase)))continue;
                shown++;
                var row=Row();
                row.MinHeight=54;
                Cell(row,0,item.Name);
                Cell(row,1,item.ProviderName);
                Cell(row,2,item.Model);
                Cell(row,3,item.ApiKey.Length switch {0=>"未填写",<9=>"••••",_=>"••••"+item.ApiKey[^4..]},true);
                var actions=new StackPanel{Orientation=Orientation.Horizontal,VerticalAlignment=VerticalAlignment.Center};
                Place(row,4,actions);
                Button Act(string title,Action handler,double width)
                {
                    var button=ActionButton(title,handler,"Secondary");
                    button.Width=width;
                    button.Height=31;
                    button.FontSize=13;
                    button.Padding=new(4,1,4,1);
                    button.Margin=new(0,0,4,0);
                    AutomationProperties.SetName(button,title+" · "+item.Name);
                    return button;
                }
                void Normal()
                {
                    actions.Children.Clear();
                    if(current.Id==item.Id)
                    {
                        var active=Label("✓  默认","Small");
                        active.Width=84;
                        active.Foreground=BrushOf("Accent");
                        actions.Children.Add(active);
                    }
                    else actions.Children.Add(Act("设为默认",()=>Change(()=>TranslationApiStore.Save(item)),80));
                    actions.Children.Add(Act("编辑",()=>ShowTranslationApiEditor(item),50));
                    actions.Children.Add(Act("删除",()=>
                    {
                        actions.Children.Clear();
                        actions.Children.Add(Act("取消",Refresh,60));
                        actions.Children.Add(Act("确认删除",()=>Change(()=>TranslationApiStore.Delete(item.Id)),88));
                        footer.Text="只从本机删除这套配置，不会注销服务商的密钥。删除默认配置后恢复本地翻译。";
                    },50));
                }
                Normal();
                rows.Children.Add(new Border{BorderBrush=BrushOf("Line"),BorderThickness=new(0,1,0,0),Child=row});
            }
            count.Text=term.Length==0?$"{profiles.Count} / 20 套":$"找到 {shown} 套";
            if(shown==0)
            {
                var empty=Paragraph(profiles.Count==0?"尚未添加配置。新建一套后，可在播放时选择要用的服务。":"没有匹配的配置。");
                empty.Margin=new(4,22,4,8);
                rows.Children.Add(empty);
            }
        }
        search.TextChanged+=(_,_)=>Refresh();
        Refresh();
    }
}

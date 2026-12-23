using System.Text.Json;
using System.Windows.Documents;

namespace Togata.App;

public partial class MainWindow
{
    // Drive the real settings row without a window, network client, shell or installer.
    internal bool CheckUpdateSection(string look,string output)
    {
        InitializeComponent();
        UseLook(look,false);
        var actions=new List<UpdateCommand>();
        var panel=new UpdateSection(actions.Add);
        var host=new StackPanel {Background=(Brush)Browse.Resources["Base"],Resources=Browse.Resources,
            Width=640,Margin=new Thickness(0),Children={panel}};
        TextElement.SetForeground(host,(Brush)Browse.Resources["Bright"]);
        TextElement.SetFontFamily(host,(FontFamily)Browse.Resources["Sans"]);
        var tests=new Dictionary<string,bool>();
        var item=new TogataRelease(new Version(1,12,0),"## 放映体验\n- 调整片库切换动效\n- 优化字幕排版",200L*1024*1024,
            new Uri("https://github.com/M1gr4ine/Togata/releases/download/v1.12.0/Togata-Windows-x64.zip"),new string('a',64));
        var current=new Version(1,11,1);
        void Layout(double width)
        {
            host.Width=width;
            host.Measure(new Size(width,double.PositiveInfinity));
            host.Arrange(new Rect(host.DesiredSize));
            host.UpdateLayout();
        }
        var action=FindVisuals<Button>(panel).Single();
        var positions=new Dictionary<int,Point>();
        void Check(string name,UpdateCommand command,string label)
        {
            foreach(int width in new[]{396,740})
            {
                Layout(width);
                var button=FindVisuals<Button>(panel).Single();
                actions.Clear();
                var pos=button.TranslatePoint(new Point(),host);
                positions.TryAdd(width,pos);
                button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                tests[name+width]=button==action && Shown(button) && Equals(button.Content,label) &&
                    actions.SequenceEqual([command]) && positions[width]==pos && pos.X+button.ActualWidth<=width+1;
            }
        }
        Check("idle",UpdateCommand.Check,"检查更新");
        panel.Checking();Check("checking",UpdateCommand.Cancel,"取消");
        panel.Current(current);Check("current",UpdateCommand.Check,"检查更新");
        panel.Available(item);Check("new",UpdateCommand.Download,"更新");
        panel.Downloading(item);
        panel.Progress(item.Size/2);
        Check("downloading",UpdateCommand.Cancel,"取消下载");
        var meter=FindVisuals<ProgressBar>(panel).Single();
        tests["halfway"]=meter.Value==.5 && Shown(meter) &&
            FindVisuals<TextBlock>(panel).Any(t=>t.Text.Contains("50%"));
        panel.Cancelling();
        tests["cancelPending"]=!action.IsEnabled;
        panel.Extracting();Check("verifying",UpdateCommand.Cancel,"取消");
        tests["noStaleProgress"]=!Shown(meter);
        panel.Error("连接超时，请稍后重试。");Check("retry",UpdateCommand.Check,"检查更新");
        panel.Ready(item.Version);Check("ready",UpdateCommand.Restart,"重启并更新");
        panel.Available(item);
        panel.Margin=new Thickness(20,0,20,0);
        Layout(680);
        var image=new RenderTargetBitmap((int)host.Width,(int)Math.Ceiling(host.ActualHeight),96,96,PixelFormats.Pbgra32);
        image.Render(host);
        var encoder=new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(image));
        using var file=File.Open(Path.Combine(output,look+"-updates.png"),FileMode.CreateNew,FileAccess.Write);
        encoder.Save(file);
        File.WriteAllText(Path.Combine(output,look+"-updates.json"),JsonSerializer.Serialize(tests));
        return tests.Values.All(v=>v);
    }
}

using System.Diagnostics;
using System.Windows.Automation;
using System.Windows.Media.Imaging;

namespace Togata.App;

public partial class MainWindow
{
    private const int FramesPerPage=6;
    private static readonly SemaphoreSlim FrameReaders=new(2);
    private static string FrameFolder=>Path.Combine(App.DataPath,"screenshots");

    private void OpenFrameFolder()
    {
        if (App.BackgroundCheck) return;
        try
        {
            Directory.CreateDirectory(FrameFolder);
            Process.Start(new ProcessStartInfo(FrameFolder){UseShellExecute=true});
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        { Toast("无法打开截图目录。"); }
    }

    private void ShowFrames(int page=0,int direction=0)
    {
        ShowDrawer("我的留影");
        var total=Math.Max(1,(P.Frames.Count+FramesPerPage-1)/FramesPerPage);
        page=Math.Clamp(page,0,total-1);
        var header=new WrapPanel { Margin=new Thickness(-7,0,0,12) };
        header.Children.Add(ActionButton("打开图片文件夹  ↗",OpenFrameFolder,"Link"));
        if (total>1)
        {
            var prev=ActionButton("上一页",()=>ShowFrames(page-1,-1),"Link");
            prev.IsEnabled=page>0;
            var next=ActionButton("下一页",()=>ShowFrames(page+1,1),"Link");
            next.IsEnabled=page+1<total;
            header.Children.Add(prev); header.Children.Add(Label($"{page+1} / {total}","Small")); header.Children.Add(next);
        }
        DrawerBody.Children.Add(header);
        if (P.Frames.Count==0)
        {
            DrawerBody.Children.Add(Paragraph("播放时按 S 保存当前画面和正在显示的字幕。开启观看记录后，可以从这里回到影片的那一刻。"));
            return;
        }
        DrawerBody.Children.Add(Paragraph("点画面从这一刻重看。移出留影只取消时间标记，原图保存在图片文件夹。"));
        var frames=new StackPanel();
        DrawerBody.Children.Add(frames);
        BrowseMotion.FollowTab(frames,direction,horizontal:true);
        var batch=P.Frames.Skip(page*FramesPerPage).Take(FramesPerPage).ToArray();
        foreach(var mark in batch)
        {
            var image=new Border {Height=215,Background=BrushOf("Raised"),CornerRadius=new CornerRadius(5)};
            var caption=Label("正在加载画面","Small");
            caption.HorizontalAlignment=HorizontalAlignment.Center;
            image.Child=caption;
            var frame=ActionButton("",()=>Revisit(mark));
            frame.Padding=new Thickness(0);
            frame.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            frame.Content=image;
            frame.ToolTip="从 "+Display.Time(mark.Position)+" 重看";
            AutomationProperties.SetName(frame,mark.Title+" 从 "+Display.Time(mark.Position)+" 重看");
            frames.Children.Add(frame);
            var row=new DockPanel {Margin=new Thickness(0,4,0,19)};
            var remove=ActionButton("移出",()=>
            {
                P.Frames.Remove(mark);
                _desk.Save();
                ShowFrames(page);
            },"Link");
            DockPanel.SetDock(remove,Dock.Right);
            row.Children.Add(remove);
            var label=Label(Display.Join(mark.Title,Display.Time(mark.Position)),null,true);
            label.FontWeight=FontWeights.SemiBold;
            row.Children.Add(label);
            frames.Children.Add(row);
            image.Loaded+=LoadOnce;
            void LoadOnce(object sender,RoutedEventArgs args)
            {
                image.Loaded-=LoadOnce;
                _=LoadFrame(mark,image,caption);
            }
        }
    }

    private void Revisit(FrameMark mark)
    {
        var film=mark.Find(P.History.Select(h=>h.Movie).Concat(P.Watchlist).Concat(BrowseMovies).Concat(_desk.Features));
        if(film==null)
        {
            Toast("原版本已不在片库，画面仍保存在图片文件夹。");
            return;
        }
        Play(film,startAt:mark.Position,markDuration:mark.Duration);
    }
    private async Task LoadFrame(FrameMark mark,Border border,TextBlock caption)
    {
        await FrameReaders.WaitAsync();
        try
        {
            if (_leaving || !border.IsLoaded) return;
            var bitmap=await Task.Run(()=>
            {
                if(!mark.Ready(FrameFolder)) return null;
                using var file=File.OpenRead(mark.PathIn(FrameFolder));
                var frame=BitmapFrame.Create(file,BitmapCreateOptions.IgnoreColorProfile,BitmapCacheOption.None);
                if(frame.PixelWidth is <1 or >10000 || frame.PixelHeight<1 || frame.PixelHeight>frame.PixelWidth*2 ||
                    (long)frame.PixelWidth*frame.PixelHeight>48000000) return null;
                file.Position=0;
                var image=new BitmapImage();
                image.BeginInit();
                image.CacheOption=BitmapCacheOption.OnLoad;
                image.DecodePixelWidth=Math.Min(920,frame.PixelWidth);
                image.StreamSource=file;
                image.EndInit();
                image.Freeze();
                return image;
            });
            if (!border.IsLoaded || _leaving) return;
            if (bitmap==null) {caption.Text="找不到原图，仍可点此重看";return;}
            border.Background=new ImageBrush(bitmap){Stretch=Stretch.Uniform};
            border.Child=null;
        }
        catch(Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or
            InvalidOperationException or ArgumentException or NotSupportedException or System.Runtime.InteropServices.COMException)
        { caption.Text="原图不可用，仍可点此重看"; }
        finally { FrameReaders.Release(); }
    }
}

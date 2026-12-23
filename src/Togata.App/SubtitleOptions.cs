using System.Windows.Automation;

namespace Togata.App;

public partial class PlayerPane
{
    private void SubtitleOptions()
    {
        SheetHeading.Text="字幕";
        SubtitleTracksButton.Content="文件与时间";
        AutomationProperties.SetName(SubtitleTracksButton,"打开字幕文件或调整时间");
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        var embedded=_state.Tracks.Where(t=>t.EmbeddedText && !EmbeddedChinese(t)).ToArray();
        bool useSpeech=_speechMode!=null || (embedded.Length==0 && TranslationSource()==null);
        bool api=useSpeech?SpeechViaApi:CaptionViaApi;
        var row=new DockPanel{Margin=new(11,4,8,9),MinWidth=267};
        var local=new TextBlock{Text="本地",VerticalAlignment=VerticalAlignment.Center,Margin=new(0,0,10,0)};
        row.Children.Add(local);
        var toggle=new CheckBox{IsChecked=api,Content="API",VerticalAlignment=VerticalAlignment.Center,
            ToolTip="仅对当前影片生效。使用 API 会发送字幕或识别文字，服务商可能收费。"};
        AutomationProperties.SetName(toggle,"本地或 API 翻译");
        row.Children.Add(toggle);
        var picked=ApiSettings;
        var detail=api?picked.ProviderName+" · "+picked.Model:"";
        if(api)
        {
            var profile=MiniButton(Display.Limit(detail,23),picked.Name+" · "+detail+"，切换翻译配置",()=>TranslationProfiles(true));
            profile.HorizontalAlignment=HorizontalAlignment.Right;
            profile.FontSize=12;
            profile.Margin=new(8,0,0,0);
            row.Children.Add(profile);
        }
        else row.Children.Add(new Border());
        SheetList.Children.Add(row);
        toggle.Click+=(_,_)=>
        {
            if(toggle.IsChecked!=true){ChangeBackend(null);return;}
            // Never start a paid batch on the default profile while the
            // viewer is still choosing between their providers.
            var choices=AvailableApiProfiles();
            if(choices.Length==1 && choices[0]==picked){ChangeBackend(picked);return;}
            toggle.IsChecked=false;
            if(choices.Length>0){TranslationProfiles(false);return;}
            Sheet.IsOpen=false;
            InfoMessage("请先在「片源与设置 → 放映 → 字幕翻译 API」新建配置并填写密钥");
        };

        // Text already carries exact timings. Only use buffered audio when
        // there is no usable text track or that mode is already selected.
        if(_speechMode==SpeechMode.Ahead || !TranslationMenu())
            Option("提前预译",()=>ToggleSpeech(SpeechMode.Ahead,api),_speechMode==SpeechMode.Ahead);
        if(_playing && embedded.Length>0)
        {
            if(_embeddedSource is {} active)
                Option("内置字幕预译",()=>ChooseCaptionTrack(active),true,SubtitleTrackName(active));
            else Option("内置字幕预译",()=>
            {
                SheetHeading.Text="内置字幕预译";
                SubtitleTracksButton.Content="返回";
                AutomationProperties.SetName(SubtitleTracksButton,"返回字幕菜单");
                SheetList.Children.Clear();
                SheetScroll.ScrollToTop();
                Caption(api?"选择原文轨。仅发送当前和后续少量台词，服务商可能计费。":"选择英文字幕轨，未标注语种时默认英译中。");
                foreach(var track in embedded.OrderByDescending(t=>t.IsSelected))
                {
                    bool supported=api || EmbeddedEnglish(track);
                    Option(SubtitleTrackName(track),()=>
                    {
                        if(!supported){InfoMessage("本地预译支持英语，其他外语请切换到 API。");return;}
                        if(api!=CaptionViaApi)SetTranslationBackend(api?ApiSettings:null);
                        ChooseEmbeddedTranslation(track);
                    },track.IsSelected,supported?null:"需要 API 翻译");
                }
            },keepOpen:true);
        }
        Option("实时听译",()=>ToggleSpeech(SpeechMode.Live,api),_speechMode==SpeechMode.Live);
        if(_playing)CaptionTrackOptions(_state.Tracks,_speechMode!=null);
        else Caption("开播后可选择影片字幕。");
    }

    // Track discovery may finish after the viewer has opened the sheet.
    // Leave the profile chooser and timing controls alone.
    partial void RefreshSubtitleOptions()
    {
        if(!Sheet.IsOpen || _menuAnchor!=SubButton || SheetHeading.Text!="字幕")return;
        double offset=SheetScroll.VerticalOffset;
        bool focused=SheetList.IsKeyboardFocusWithin;
        SubtitleOptions();
        SheetScroll.ScrollToVerticalOffset(offset);
        if(focused && !App.BackgroundCheck)FocusMenuOption();
    }

    private void TranslationProfiles(bool active)
    {
        SheetHeading.Text="翻译配置";
        SubtitleTracksButton.Content="返回";
        AutomationProperties.SetName(SubtitleTracksButton,"返回字幕菜单");
        SheetList.Children.Clear();
        SheetScroll.ScrollToTop();
        foreach(var item in AvailableApiProfiles())
            Option(item.Name,()=>ChangeBackend(item),active && item.Id==ApiSettings.Id,
                item.ProviderName+" · "+item.Model,keepOpen:true);
    }

    private void ChangeBackend(TranslationApiSettings? profile)
    {
        bool restart=_speechMode!=null;
        if(restart)StopSpeech();
        SetTranslationBackend(profile);
        if(restart)BeginSpeech();
        SubtitleOptions();
    }
}

using Togata.Core;

internal static class ApiLanguageChecks
{
    internal static void Run()
    {
        static Subtitle Track(string label,string language="")=>new(label,@"C:\Movies\movie.srt",language);
        static void Check(bool value,string message)
        {
            if(!value)throw new InvalidDataException("API language: "+message);
        }
        foreach(string tag in new[]{"en","eng","en-US","ja","jpn","ja-JP","ko-KR","fr","fre","deu","es-ES","ru-RU","it","pt-BR","uk"})
            Check(CaptionChoice.ApiLanguage(Track("Untitled",tag)),"valid language "+tag);
        foreach(string label in new[]{"English CC","Japanese · CC","Japanese subtitles","日本語字幕","日语字幕","日語 · VTT",
            "韓語 · SRT","한국어","Français","Deutsch SDH","español","русский","Русский · VTT","ja.cc · SRT","ko.sdh · VTT"})
            Check(CaptionChoice.ApiLanguage(Track(label)),"valid label "+label);
        foreach(var (label,language) in new[]{("English 中文","en"),("日中双语","ja"),("韩中","ko"),("简日双语","ja"),("日繁","ja"),
            ("简体","zh-Hans"),("English commentary","en"),("Japanese forced","ja"),("Japanese Songs","ja"),
            ("片名 The ja Movie",""),("Best de film",""),("Video en release","und"),("中文字幕","en"),
            ("Untitled",""),("SDH","und"),("歌曲","ja"),("仅标识","ru"),("日本語解説","ja")})
            Check(!CaptionChoice.ApiLanguage(Track(label,language)),"rejected "+label+" "+language);
        Check(CaptionChoice.English(Track("English CC")) && !CaptionChoice.English(Track("日文")),"existing English choice changed");

        string root=Path.Combine(AppContext.BaseDirectory,"api-language-spec");
        Directory.CreateDirectory(root);
        string movie=Path.Combine(root,"film.mkv");
        File.WriteAllText(movie,"fixture");
        string[] tags=["ja","ko.sdh","fr-FR","de","es","ru","zh-cn","en","ja.notes","ja.forced"];
        foreach(var tag in tags)File.WriteAllText(Path.Combine(root,"film."+tag+".srt"),"fixture");
        var defaults=CaptionChoice.FindSidecars(movie,default);
        Check(defaults.Count==2 && defaults.Any(s=>s.Url.EndsWith(".en.srt")) &&
            defaults.Any(s=>s.Url.EndsWith(".zh-cn.srt")),"default discovery changed");
        var expanded=CaptionChoice.FindSidecars(movie,default,true);
        foreach(var tag in new[]{"ja","ko.sdh","fr-FR","de","es","ru"})
            Check(expanded.Any(s=>s.Url.EndsWith("."+tag+".srt",StringComparison.OrdinalIgnoreCase)),"missing sidecar "+tag);
        Check(expanded.All(s=>!s.Url.EndsWith(".ja.notes.srt")),"unrecognized suffix was accepted");
        Check(expanded.Where(s=>s.Url.EndsWith(".ja.forced.srt")).All(s=>!CaptionChoice.ApiLanguage(s)),"forced sidecar accepted");
        Console.WriteLine("PASS API language tags, labels, exclusions and optional sidecar discovery");
    }
}

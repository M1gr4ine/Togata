using System.Text.RegularExpressions;
using BergamotTranslatorSharp;

namespace Togata.Speech;

// Common standalone expressions with a stable meaning. Everything else goes
// through the model so scene context, names and longer sentences stay intact.
internal sealed class SpeechTranslation : IDisposable
{
    private static readonly IReadOnlyDictionary<string,string> Phrases =
        new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase)
        {
            ["you have got to be kidding me"]="你一定是在开玩笑吧",
            ["you've got to be kidding me"]="你一定是在开玩笑吧",
            ["you gotta be kidding me"]="你一定是在开玩笑吧",
            ["you must be kidding me"]="你一定是在开玩笑吧",
            ["are you kidding me"]="你在跟我开玩笑吗",
            ["you can't be serious"]="你不会是认真的吧",
            ["are you out of your mind"]="你疯了吗",
            ["what on earth are you doing"]="你到底在干什么",
            ["keep your voice down"]="小声点",
            ["keep your voices down"]="你们小声点",
            ["i could use a hand"]="我需要人帮个忙"
        };

    // In single-line inference the lexical shortlist can omit essential
    // Chinese words. Use the full vocabulary and a two-candidate beam.
    private readonly BlockingService translator=new("speech.txt");

    internal static string? CommonPhrase(string text)
    {
        var cleaned=Regex.Replace(text.Trim().Replace('\u2019','\''),@"\s+"," ");
        if(cleaned.Length==0)return null;
        string punctuation="";
        char last=cleaned[^1];
        if(last is '.' or '?' or '!' or '。' or '？' or '！')
        {
            punctuation=last switch { '.' or '。'=>"。", '?' or '？'=>"？", _=>"！" };
            cleaned=cleaned[..^1].TrimEnd();
        }
        return Phrases.TryGetValue(cleaned,out var chinese)?chinese+punctuation:null;
    }

    internal static string SelectTranslation(string source,string? translated)
    {
        if(string.IsNullOrWhiteSpace(translated) || translated.Length>2048 ||
           translated.Any(c=>char.IsControl(c) && c is not ('\r' or '\n' or '\t')))
            return source;
        return Regex.Replace(translated.Trim(),@"(?<=[\u3400-\u9fff])([,!?])",m=>m.Value switch
        {
            ","=>"，","!"=>"！",_=>"？"
        });
    }

    public string Translate(string text)
    {
        if(string.IsNullOrWhiteSpace(text))return text;
        var phrase=CommonPhrase(text);
        if(phrase!=null)return phrase;
        try {return SelectTranslation(text,translator.Translate(new[]{text}).FirstOrDefault());}
        catch(Exception) {return text;}
    }

    public void Dispose()=>translator.Dispose();
}

using System.Text;
using Togata.Translation;

internal static class RollingChecks
{
    internal static async Task Run()
    {
        static void Check(bool ok,string why){if(!ok)throw new Exception("Rolling captions: "+why);}
        static byte[] Make(params (int Start,int End,string Text)[] cues)=>Encoding.UTF8.GetBytes(
            string.Concat(cues.Select(c=>$"00:{c.Start/60:00}:{c.Start%60:00}.000 --> 00:{c.End/60:00}:{c.End%60:00}.000\n{c.Text}\n\n")));
        static bool Chinese(string text)=>text.StartsWith('中');
        var input=Make(Enumerable.Range(0,70).Select(i=>(i,i+1,$"Line {i}")).ToArray());
        var calls=new List<string[]>();
        using var film=new FilmTranslation((lines,token)=>
        {
            token.ThrowIfCancellationRequested();
            calls.Add(lines.ToArray());
            return Task.FromResult(lines.Select(s=>"中"+s).ToArray());
        });
        Check(await film.TranslateWindowAsync(input,0,false,default)==null && calls.Count==0,"pause started work");
        var first=TimedCaptions.Parse((await film.TranslateWindowAsync(input,0,true,default))!);
        Check(calls.Count==1 && calls[0].Length==8,"first batch limit");
        Check(first.Cues.Take(8).All(c=>Chinese(c.Text)) && !Chinese(first.Cues[8].Text),"first batch or English fallback");
        await film.TranslateWindowAsync(input,0,true,default);
        await film.TranslateWindowAsync(input,0,true,default);
        Check(calls.Count==2 && calls.All(c=>c.Length<=8) && calls.SelectMany(c=>c).All(s=>int.Parse(s[5..])<=20),"20-second horizon");
        Check(await film.TranslateWindowAsync(input,0,true,default)==null,"unchanged result refreshed");
        Check(await film.TranslateWindowAsync(input,8,false,default)==null && calls.Count==2,"pause translated further");
        await film.TranslateWindowAsync(input,8,true,default);
        Check(calls.Count==3 && calls[2][0]=="Line 16","low-water refill");
        var sparse=Make((0,5,"A"),(5,10,"B"),(10,15,"C"),(15,20,"D"),(20,25,"E"),(25,30,"F"));
        var sparseResult=TimedCaptions.Parse((await film.TranslateWindowAsync(sparse,0,true,default))!);
        Check(Chinese(sparseResult.Cues[4].Text) && !Chinese(sparseResult.Cues[5].Text),"20 s edge");
        Check(await film.TranslateWindowAsync(sparse,5,true,default)==null,"unnecessary distant one-line batch");
        var seek=TimedCaptions.Parse((await film.TranslateWindowAsync(input,50,true,default))!);
        Check(Chinese(seek.Cues[50].Text) && !Chinese(seek.Cues[35].Text),"seek translated skipped area");
        int count=calls.Count;
        var replay=await film.TranslateWindowAsync(input.ToArray(),50,false,default,true);
        Check(replay!=null && calls.Count==count && Chinese(TimedCaptions.Parse(replay).Cues[50].Text),"same captions did not reuse cached result");
        replay![0]=0;
        Check((await film.TranslateWindowAsync(input,50,false,default,true))![0]!=0,"consumer mutated cache");
        var gap=Make((0,1,"First"),(2,3,"Second"),(12,13,"After silence"));
        var gapResult=TimedCaptions.Parse((await film.TranslateWindowAsync(gap,0,true,default))!);
        Check(Chinese(gapResult.Cues[0].Text) && Chinese(gapResult.Cues[1].Text) && !Chinese(gapResult.Cues[2].Text),"translated across long silence");
        gapResult=TimedCaptions.Parse((await film.TranslateWindowAsync(gap,8,true,default))!);
        Check(Chinese(gapResult.Cues[2].Text),"future cue after advancing");
        using var canceled=new CancellationTokenSource();
        int attempts=0;
        using var retry=new FilmTranslation((lines,token)=>
        {
            attempts++;
            if(attempts==1)canceled.Cancel();
            return Task.FromResult(lines.Select(s=>"中"+s).ToArray());
        });
        try
        {
            await retry.TranslateWindowAsync(gap,0,true,canceled.Token);
            throw new Exception("canceled batch returned");
        }
        catch(OperationCanceledException){}
        Check(await retry.TranslateWindowAsync(gap,0,false,default,true)==null,"canceled batch was cached");
        Check(await retry.TranslateWindowAsync(gap,0,true,default)!=null && attempts==2,"canceled batch did not retry");
        Console.WriteLine("PASS rolling batch, pause, horizon, seek, long gap, cache, cancellation and fallback");
    }
}

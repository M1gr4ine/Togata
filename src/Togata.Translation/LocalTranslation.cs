using System.Diagnostics;
using System.Reflection;
using System.Text;
using System.Text.Json;

namespace Togata.Translation;

// Only UTF-8 text batches travel over anonymous pipes. Neither the film URL
// nor the filename is supplied to the worker. No online fall-back.
public static class LocalTranslation
{
    internal static ProcessStartInfo Command()
    {
        var host=Environment.ProcessPath??throw new InvalidOperationException();
        var psi=new ProcessStartInfo(host) {
            RedirectStandardInput=true,RedirectStandardOutput=true,RedirectStandardError=true,
            UseShellExecute=false,CreateNoWindow=true,WorkingDirectory=AppContext.BaseDirectory,
            StandardInputEncoding=new UTF8Encoding(false),StandardOutputEncoding=new UTF8Encoding(false,true)
        };
        if(Path.GetFileNameWithoutExtension(host).Equals("dotnet",StringComparison.OrdinalIgnoreCase))
            psi.ArgumentList.Add(Assembly.GetEntryAssembly()?.Location??throw new InvalidOperationException());
        psi.ArgumentList.Add(Worker.Argument);
        return psi;
    }

    public static async Task<byte[]> TranslateAsync(byte[] bytes, double position, CancellationToken token,
        Func<byte[],Task>? preview=null)
    {
        token.ThrowIfCancellationRequested();
        if (!Worker.Supported) throw new PlatformNotSupportedException();
        var input=TimedCaptions.Parse(bytes);
        var cues=input.Cues;
        var lines=new string?[cues.Count];
        int ms=(int)Math.Clamp(double.IsFinite(position)?position*1000:0,0,86_400_000);
        int first=0;
        while(first<cues.Count && cues[first].End<ms)first++;
        if(first==cues.Count)first=0;
        int[] order=Enumerable.Range(first,cues.Count-first).Concat(Enumerable.Range(0,first)).ToArray();
        using var work=CancellationTokenSource.CreateLinkedTokenSource(token);
        work.CancelAfter(TimeSpan.FromMinutes(3));
        using var process=Process.Start(Command())??throw new IOException();
        try
        {
            try { process.PriorityClass=ProcessPriorityClass.BelowNormal; }
            catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception) { }
            var errors=process.StandardError.BaseStream.CopyToAsync(Stream.Null,work.Token);
            for(int off=0;off<order.Length;off+=32)
            {
                work.Token.ThrowIfCancellationRequested();
                var ids=order[off..Math.Min(order.Length,off+32)];
                string json=JsonSerializer.Serialize(ids.Select(k=>cues[k].Text));
                await process.StandardInput.WriteLineAsync(json.AsMemory(),work.Token).ConfigureAwait(false);
                string reply=await process.StandardOutput.ReadLineAsync(work.Token).ConfigureAwait(false)
                    ?? throw new EndOfStreamException();
                var translated=JsonSerializer.Deserialize<string[]>(reply);
                if (translated==null || translated.Length!=ids.Length)throw new InvalidDataException();
                for(int i=0;i<ids.Length;i++)lines[ids[i]]=translated[i];
                // Give the viewer the first dialogue immediately. Untranslated
                // cues use their original text, including after a long seek.
                if (off==0 && preview!=null && cues.Count>128)
                {
                    work.Token.ThrowIfCancellationRequested();
                    await preview(input.Render(lines)).ConfigureAwait(false);
                }
            }
            process.StandardInput.Close();
            await process.WaitForExitAsync(work.Token).ConfigureAwait(false);
            await errors.ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if(process.ExitCode!=0)throw new InvalidDataException();
            return input.Render(lines);
        }
        finally
        {
            try { if(!process.HasExited)process.Kill(); }
            catch(Exception ex) when(ex is InvalidOperationException or System.ComponentModel.Win32Exception) { }
        }
    }
}

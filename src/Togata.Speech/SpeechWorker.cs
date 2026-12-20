using System.Diagnostics;
using System.Reflection;
using System.Runtime.Intrinsics.X86;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using BergamotTranslatorSharp;
using Togata.Translation;
using Whisper.net;

namespace Togata.Speech;

public sealed record SpeechLine(string Original,string Chinese);

/// <summary>Isolated decoder. Only bounded PCM packets and caption text cross the two anonymous pipes.</summary>
public static class SpeechWorker
{
    public const string Argument="--speech-worker";
    public static string Model=>Path.Combine(AppContext.BaseDirectory,"speech","ggml-small-q5_1.bin");
    public static bool Supported=>OperatingSystem.IsWindowsVersionAtLeast(10,0,20348) && Avx2.IsSupported &&
        Worker.Supported && File.Exists(Model) && File.Exists(Path.Combine(AppContext.BaseDirectory,"runtimes","win-x64","whisper.dll"));
    public static bool ValidMode(string mode)=>mode is "en" or "auto" or "zh" or "ru" or "fr" or "bg" or "de" or "es" or "it" or "ja" or "ko" or "pt";
    public static int Run(string language)
    {
        if(!Supported || !ValidMode(language) || !Console.IsInputRedirected || !Console.IsOutputRedirected) return 2;
        try
        {
            using var input=new BinaryReader(Console.OpenStandardInput());
            using var output=new StreamWriter(Console.OpenStandardOutput(),new UTF8Encoding(false)){AutoFlush=true};
            Directory.SetCurrentDirectory(AppContext.BaseDirectory);
            using var factory=WhisperFactory.FromPath(Model);
            var builder=factory.CreateBuilder().WithThreads(Math.Clamp(Environment.ProcessorCount/2,2,6))
                .WithLanguage(language).WithNoContext().WithSingleSegment().WithTemperature(0)
                .WithTemperatureInc(0).WithMaxTokensPerSegment(80).WithNoSpeechThreshold(.55f)
                .WithProbabilities().WithGreedySamplingStrategy();
            // Whisper translates INTO English. Only the second model translates into Chinese.
            if(language is not ("en" or "zh")) builder.WithTranslate();
            var original=new StringBuilder();
            string? detected=null;
            bool fixedLanguage=language!="auto";
            builder.WithSegmentEventHandler(segment=>
            {
                if(segment.Probability>=.25f)
                {
                    original.Append(segment.Text.Trim()).Append(' ');
                    detected=segment.Language;
                }
            });
            using var processor=builder.Build();
            Directory.SetCurrentDirectory(Worker.Root);
            using var translator=language=="zh"?null:new BlockingService("config.txt");
            output.WriteLine("ready");
            while(true)
            {
                int n;
                try {n=input.ReadInt32();}catch(EndOfStreamException){return 0;}
                if(n is <3200 or >96000) return 3;
                var samples=new float[n];
                input.BaseStream.ReadExactly(System.Runtime.InteropServices.MemoryMarshal.AsBytes(samples.AsSpan()));
                if(samples.Any(f=>!float.IsFinite(f)||Math.Abs(f)>1.01f))return 3;
                original.Clear();
                processor.Process(samples);
                string src=Regex.Replace(original.ToString(),@"\s+"," ").Trim();
                if(src.Length>550 || !src.Any(char.IsLetterOrDigit) || Regex.IsMatch(src,
                    @"(?i)^\s*(\[.*?\]|\(.*?\)|♪+|subtitles by .*|thanks? (you )?for watching[.!]*|thank you for watching[.!]*)\s*$"))
                    src="";
                // Auto-detect once per audio track. Re-running language detection on
                // every packet doubles CPU time and makes short replies unstable.
                if(!fixedLanguage && src.Length>=5 && !string.IsNullOrWhiteSpace(detected))
                {
                    processor.ChangeLanguage(detected);
                    fixedLanguage=true;
                }
                string zh=src;
                if(zh.Length>0 && translator!=null)
                {
                    try {zh=translator.Translate(new[]{src}).FirstOrDefault()??src;}
                    catch(Exception){zh=src;}
                }
                output.WriteLine(JsonSerializer.Serialize(new SpeechLine(src,zh)));
            }
        }
        catch(Exception ex){Console.Error.WriteLine(ex.GetType().Name);return 5;}
    }
}

public sealed class SpeechDecoder : IDisposable
{
    private readonly Process child;
    private readonly SemaphoreSlim gate=new(1,1);
    private int closed;
    private SpeechDecoder(string language)
    {
        if(!SpeechWorker.ValidMode(language))throw new ArgumentException(nameof(language));
        if(!SpeechWorker.Supported)throw new PlatformNotSupportedException();
        string host=Environment.ProcessPath??throw new InvalidOperationException();
        var info=new ProcessStartInfo(host){UseShellExecute=false,CreateNoWindow=true,
            WorkingDirectory=AppContext.BaseDirectory,RedirectStandardInput=true,
            RedirectStandardOutput=true,RedirectStandardError=true,StandardOutputEncoding=new UTF8Encoding(false,true)};
        if(Path.GetFileNameWithoutExtension(host).Equals("dotnet",StringComparison.OrdinalIgnoreCase))
            info.ArgumentList.Add(Assembly.GetEntryAssembly()!.Location);
        info.ArgumentList.Add(SpeechWorker.Argument);
        info.ArgumentList.Add(language);
        child=Process.Start(info)??throw new InvalidOperationException();
        child.ErrorDataReceived+=(_,_)=>{};
        child.BeginErrorReadLine();
        try{child.PriorityClass=ProcessPriorityClass.BelowNormal;}catch(Exception){}
    }
    public static async Task<SpeechDecoder> StartAsync(string mode,CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var decoder=new SpeechDecoder(mode);
        try
        {
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(TimeSpan.FromSeconds(35));
            if(await decoder.child.StandardOutput.ReadLineAsync(limit.Token).ConfigureAwait(false)!="ready")
                throw new InvalidDataException("Whisper 初始化失败");
            return decoder;
        }
        catch{decoder.Dispose();throw;}
    }
    public async Task<SpeechLine> ReadAsync(float[] pcm,CancellationToken ct)
    {
        if(pcm.Length is <3200 or >96000) throw new ArgumentOutOfRangeException(nameof(pcm));
        await gate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(TimeSpan.FromSeconds(18));
            var bytes=new byte[4+pcm.Length*4];
            BitConverter.TryWriteBytes(bytes.AsSpan(),pcm.Length);
            Buffer.BlockCopy(pcm,0,bytes,4,bytes.Length-4);
            await child.StandardInput.BaseStream.WriteAsync(bytes,limit.Token).ConfigureAwait(false);
            await child.StandardInput.BaseStream.FlushAsync(limit.Token).ConfigureAwait(false);
            var line=await child.StandardOutput.ReadLineAsync(limit.Token).ConfigureAwait(false);
            return line is {Length:<=16384} ? JsonSerializer.Deserialize<SpeechLine>(line)??throw new InvalidDataException()
                :throw new InvalidDataException("Whisper 返回异常");
        }
        catch{Dispose();throw;}
        finally{gate.Release();}
    }
    public void Dispose()
    {
        if(Interlocked.Exchange(ref closed,1)!=0)return;
        try{if(!child.HasExited)child.Kill();}catch(Exception){}
        child.Dispose();
    }
}

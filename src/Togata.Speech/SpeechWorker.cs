using System.Diagnostics;
using System.Reflection;
using System.Runtime.Intrinsics.X86;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Togata.Translation;
using Whisper.net;
using Whisper.net.LibraryLoader;

namespace Togata.Speech;

public sealed record SpeechLine(string Original,string Chinese,float Confidence=0,bool IsChinese=false);

/// <summary>Isolated decoder. Only bounded PCM packets and caption text cross the two anonymous pipes.</summary>
public static class SpeechWorker
{
    public const string Argument="--speech-worker";
    public static string Model=>Path.Combine(AppContext.BaseDirectory,"speech","ggml-small-q5_1.bin");
    public static bool Supported=>OperatingSystem.IsWindowsVersionAtLeast(10,0,20348) && Avx2.IsSupported &&
        Worker.Supported && File.Exists(Path.Combine(Worker.Root,"speech.txt")) && File.Exists(Model) &&
        File.Exists(Path.Combine(AppContext.BaseDirectory,"runtimes","win-x64","whisper.dll"));
    public static bool ValidMode(string mode)=>mode is "en" or "auto" or "zh" or "ru" or "fr" or "bg" or "de" or "es" or "it" or "ja" or "ko" or "pt";
    internal const string ForceCpu="TOGATA_SPEECH_CPU";
    internal static bool CanTryVulkan=>Environment.GetEnvironmentVariable(ForceCpu)!="1" &&
        File.Exists(Path.Combine(Environment.SystemDirectory,"vulkan-1.dll")) &&
        File.Exists(Path.Combine(AppContext.BaseDirectory,"runtimes","vulkan","win-x64","ggml-vulkan-whisper.dll"));

    public static string LanguageHint(string? language)
    {
        var tag=language?.Trim().ToLowerInvariant().Split(['-','_'],2)[0];
        return tag switch
        {
            "eng"=>"en","chi" or "zho" or "cmn"=>"zh","fra" or "fre"=>"fr","rus"=>"ru","bul"=>"bg",
            "jpn"=>"ja","kor"=>"ko","spa"=>"es","deu" or "ger"=>"de","ita"=>"it","por"=>"pt",
            _=>tag!=null && ValidMode(tag)?tag:"auto"
        };
    }

    internal static bool NeedsEnglishPivot(string language)=>language is not ("en" or "zh");

    public static int Run(string language)
    {
        if(!Supported || !ValidMode(language) || !Console.IsInputRedirected || !Console.IsOutputRedirected) return 2;
        try
        {
            using var input=new BinaryReader(Console.OpenStandardInput());
            using var output=new StreamWriter(Console.OpenStandardOutput(),new UTF8Encoding(false)){AutoFlush=true};
            Directory.SetCurrentDirectory(AppContext.BaseDirectory);
            bool gpu=CanTryVulkan;
            RuntimeOptions.ForcedRuntimeLibrary=gpu?RuntimeLibrary.Vulkan:RuntimeLibrary.Cpu;
            using var factory=WhisperFactory.FromPath(Model);
            string words="";
            float confidence=0;
            WhisperProcessor Create(bool translate)
            {
                // Packets are at most six seconds. Leave padding for the encoder,
                // but don't run a full 30-second encoder for every short reply.
                var builder=factory.CreateBuilder().WithThreads(Math.Clamp(Environment.ProcessorCount/2,2,6))
                    .WithLanguage(language=="auto"?"en":language).WithAudioContextSize(512)
                    .WithNoContext().WithSingleSegment().WithTemperature(0).WithTemperatureInc(0)
                    .WithMaxTokensPerSegment(80).WithNoSpeechThreshold(.55f).WithProbabilities()
                    .WithBeamSearchSamplingStrategy(s=>s.WithBeamSize(3))
                    .WithSegmentEventHandler(segment=>{words=segment.Text;confidence=segment.Probability;});
                if(translate)builder.WithTranslate();
                return builder.Build();
            }
            using var direct=Create(false);
            using var pivot=NeedsEnglishPivot(language)?Create(true):null;
            // Compile shaders before accepting requests. The parent can use the
            // CPU while a cold driver is still preparing this isolated worker.
            if(gpu)direct.Process(new float[16000]);
            Directory.SetCurrentDirectory(Worker.Root);
            using var translator=language=="zh"?null:new SpeechTranslation();
            var languages=new SpeechLanguage(language);
            output.WriteLine("ready");
            while(true)
            {
                int n;
                try {n=input.ReadInt32();}catch(EndOfStreamException){return 0;}
                if(n is <3200 or >96000) return 3;
                var samples=new float[n];
                input.BaseStream.ReadExactly(System.Runtime.InteropServices.MemoryMarshal.AsBytes(samples.AsSpan()));
                if(samples.Any(f=>!float.IsFinite(f)||Math.Abs(f)>1.01f))return 3;
                string source=languages.Current;
                float score=0;
                if(source=="auto")
                {
                    var (detected,probability)=direct.DetectLanguageWithProbability(samples);
                    source=SpeechLanguage.DetectOrEnglish(detected,probability);
                    score=!string.IsNullOrWhiteSpace(detected) && float.IsFinite(probability)?probability:0;
                }
                var processor=NeedsEnglishPivot(source)?pivot!:direct;
                processor.ChangeLanguage(source);
                words="";
                confidence=0;
                processor.Process(samples);
                string src=Regex.Replace(words,@"\s+"," ").Trim();
                if(!float.IsFinite(confidence) || confidence<.35f || src.Length>550 || !src.Any(char.IsLetterOrDigit) || Regex.IsMatch(src,
                    @"(?i)^\s*(\[.*?\]|\(.*?\)|♪+|subtitles by .*|thanks? (you )?for watching[.!]*|thank you for watching[.!]*)\s*$"))
                    src="";
                languages.Observe(source,score,confidence,n,src);
                string zh=source=="zh" || src.Length==0?src:translator!.Translate(src);
                output.WriteLine(JsonSerializer.Serialize(new SpeechLine(src,zh,src.Length==0?0:confidence,source=="zh")));
            }
        }
        catch(Exception ex){Console.Error.WriteLine(ex.GetType().Name);return 5;}
    }
}

// Ignore weak evidence from a short reply, a title card or opening music.
internal sealed class SpeechLanguage(string mode)
{
    internal static string DetectOrEnglish(string? detected,float probability)=>
        !string.IsNullOrWhiteSpace(detected) && float.IsFinite(probability) && probability>=.6f?detected:"en";
    internal string Current { get; private set; }=mode;
    private string? candidate;
    internal void Observe(string language,float score,float confidence,int samples,string text)
    {
        if(Current!="auto" || samples<16000 || !float.IsFinite(confidence) || !float.IsFinite(score) || confidence<.55f || score<.6f ||
            text.Count(char.IsLetterOrDigit)<4)return;
        if((score>=.92f && samples>=25600) || candidate==language)Current=language;
        candidate=language;
    }
}

internal sealed class SpeechProcess : IDisposable
{
    private readonly Process child;
    private int closed;
    public SpeechProcess(string language,bool gpu)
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
        if(!gpu)info.Environment[SpeechWorker.ForceCpu]="1";
        child=Process.Start(info)??throw new InvalidOperationException();
        try
        {
            child.ErrorDataReceived+=(_,_)=>{};
            child.BeginErrorReadLine();
        }
        catch{Dispose();throw;}
        try{child.PriorityClass=ProcessPriorityClass.BelowNormal;}catch(Exception){}
    }
    public async Task<bool> ReadyAsync(CancellationToken ct)
    {
        try
        {
            using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(TimeSpan.FromSeconds(35));
            if(await child.StandardOutput.ReadLineAsync(limit.Token).ConfigureAwait(false)=="ready")return true;
        }
        catch(Exception e) when(e is IOException or InvalidOperationException or OperationCanceledException or DecoderFallbackException){}
        Dispose();
        return false;
    }
    public async Task<SpeechLine> ReadAsync(float[] pcm,CancellationToken ct)
    {
        var bytes=new byte[4+pcm.Length*4];
        BitConverter.TryWriteBytes(bytes.AsSpan(),pcm.Length);
        Buffer.BlockCopy(pcm,0,bytes,4,bytes.Length-4);
        await child.StandardInput.BaseStream.WriteAsync(bytes,ct).ConfigureAwait(false);
        await child.StandardInput.BaseStream.FlushAsync(ct).ConfigureAwait(false);
        var line=await child.StandardOutput.ReadLineAsync(ct).ConfigureAwait(false);
        return line is {Length:<=16384} ? JsonSerializer.Deserialize<SpeechLine>(line)??throw new InvalidDataException()
            :throw new InvalidDataException("Whisper 返回异常");
    }
    public void Dispose()
    {
        if(Interlocked.Exchange(ref closed,1)!=0)return;
        try{if(!child.HasExited)child.Kill();}catch(Exception){}
        child.Dispose();
    }
}

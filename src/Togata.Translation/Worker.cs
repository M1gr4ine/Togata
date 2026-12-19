using System.Diagnostics;
using System.Runtime.Intrinsics.X86;
using System.Text;
using System.Text.Json;
using BergamotTranslatorSharp;

namespace Togata.Translation;

// The model runs out of process. A corrupt model, unsupported instruction or
// native allocation failure cannot terminate the player or block the UI thread.
public static class Worker
{
    public const string Argument="--caption-worker";
    public const string Revision="en-zh-4e5accc1-1";
    public static string Root => Path.Combine(AppContext.BaseDirectory,"translation","enzh");
    public static bool Supported => OperatingSystem.IsWindows() && Avx2.IsSupported &&
        File.Exists(Path.Combine(Root,"model.enzh.intgemm.alphas.bin"));

    public static int Run()
    {
        if (!Supported || !Console.IsInputRedirected || !Console.IsOutputRedirected) return 2;
        try
        {
            // Relative paths also work in a non-ASCII installation directory.
            Directory.SetCurrentDirectory(Root);
            using var input = new StreamReader(Console.OpenStandardInput(),new UTF8Encoding(false,true));
            using var output = new StreamWriter(Console.OpenStandardOutput(),new UTF8Encoding(false)){ AutoFlush=true };
            using var service = new BlockingService("config.txt");
            while (input.ReadLine() is { } line)
            {
                if (line.Length>320_000) return 3;
                var batch=JsonSerializer.Deserialize<string[]>(line);
                if (batch is not {Length: >0 and <=64} ||
                    batch.Any(s=>s is not {Length: >0 and <=640} || s.Contains('\0'))) return 3;
                var translated=service.Translate(batch).ToArray();
                if (translated.Length!=batch.Length) return 4;
                output.WriteLine(JsonSerializer.Serialize(translated));
            }
            return 0;
        }
        catch(Exception ex)
        {
            Console.Error.WriteLine(ex.GetType().Name);
            return 5;
        }
    }
}

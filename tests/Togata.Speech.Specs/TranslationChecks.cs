using Togata.Speech;
using Togata.Translation;

internal static class TranslationChecks
{
    internal static void Run()
    {
        static void Check(bool ok,string message)
        {
            if(!ok)throw new InvalidDataException(message);
        }

        Check(SpeechTranslation.CommonPhrase("You have got to be kidding me.")=="你一定是在开玩笑吧。","known phrase");
        Check(SpeechTranslation.CommonPhrase(" YOU’VE   GOT TO BE KIDDING ME! ")=="你一定是在开玩笑吧！","case, spaces and apostrophe");
        Check(SpeechTranslation.CommonPhrase("Are you kidding me?")=="你在跟我开玩笑吗？","question punctuation");
        Check(SpeechTranslation.CommonPhrase("Are you kidding me, Kate?")==null,"keep named person");
        Check(SpeechTranslation.CommonPhrase("I said you have got to be kidding me.")==null,"whole sentence only");
        Check(SpeechTranslation.CommonPhrase("Hold on a second.")==null,"ambiguous action");
        Check(SpeechTranslation.CommonPhrase("Look out!")==null,"ambiguous context");
        Check(SpeechTranslation.CommonPhrase("So let's jump right in.")==null,"literal jump");
        Check(SpeechTranslation.CommonPhrase("All right, that's all I got.")==null,"context matters");
        Check(SpeechTranslation.CommonPhrase("Are you kidding me?!")==null,"unknown punctuation preserved");
        Check(SpeechTranslation.SelectTranslation("hello",null)=="hello","null fallback");
        Check(SpeechTranslation.SelectTranslation("hello"," \t")=="hello","empty fallback");
        Check(SpeechTranslation.SelectTranslation("hello","\0")=="hello","invalid control fallback");
        Check(SpeechTranslation.SelectTranslation("hello",new string('a',2049))=="hello","excessive output fallback");
        Check(SpeechTranslation.SelectTranslation("hello","你好")=="你好","valid model result");
        Check(SpeechTranslation.SelectTranslation("one","好,1,200!")=="好，1,200!","keep numbers intact");
        Console.WriteLine("PASS speech translation phrase boundaries and output fallback");
    }

    // This check requires the deployed native library and translation assets.
    internal static void RunModel()
    {
        var previous=Directory.GetCurrentDirectory();
        try
        {
            Directory.SetCurrentDirectory(Worker.Root);
            using var service=new SpeechTranslation();
            if(service.Translate("You have got to be kidding me.")!="你一定是在开玩笑吧。")
                throw new InvalidDataException("phrase translation");
            var output=service.Translate("Good morning.");
            if(!output.Any(c=>c is >= '\u4e00' and <= '\u9fff'))
                throw new InvalidDataException("model translation");
            if(!service.Translate("and the sun").Contains("太阳") ||
                !service.Translate("She's gonna be all right.").Contains("没事"))
                throw new InvalidDataException("short dialogue lost essential vocabulary");
            Console.WriteLine("PASS native speech translation and phrase handling");
        }
        finally {Directory.SetCurrentDirectory(previous);}
    }
}

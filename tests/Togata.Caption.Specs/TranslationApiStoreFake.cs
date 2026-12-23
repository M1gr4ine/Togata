namespace Togata.App;

internal sealed class TranslationApiSettings(bool enabled,bool speech,string endpoint,string model,string apiKey,string id="",string name="")
{
    public bool Enabled { get; }=enabled;
    public bool Speech { get; }=speech;
    public string Endpoint { get; }=endpoint;
    public string Model { get; }=model;
    public string ApiKey { get; }=apiKey;
    public string Id { get; }=id;
    public string Name { get; }=name;
    public CancellationToken Revoked { get; init; }
}

internal static class TranslationApiStore
{
    public static TranslationApiSettings Current { get; set; }=new(false,false,"","","");
    public static IReadOnlyList<TranslationApiSettings> Profiles { get; set; }=[];
}

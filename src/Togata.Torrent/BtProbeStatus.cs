namespace Togata.Torrent;

// Safe diagnostics for an incomplete probe. Never retain the magnet, filename or peer addresses.
public sealed class BtProbeStatus
{
    internal ProbeBudget? Budget {get;set;}
    public long Received=>Budget?.Received??0;
    public long Sent=>Budget?.Sent??0;
    public string Stage {get;internal set;}="start";
}

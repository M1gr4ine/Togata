namespace Togata.Core;

/// <summary>Short-lived state for speculative starts. Manual choices never consult this guard.</summary>
public sealed class WarmSelection
{
    private readonly object _gate=new();
    private readonly Dictionary<string,long> _failed=new(StringComparer.Ordinal);
    private string? _selected;
    private long _until;

    public int Priority(string url,long now)
    {
        lock(_gate)
        {
            if(_failed.TryGetValue(url,out long retry) && now<retry) return -1;
            return _selected==url && now<_until?1:0;
        }
    }

    public bool TryBegin(string url,long now)
    {
        lock(_gate)
        {
            if ((_selected==url && _until>now) || (_failed.TryGetValue(url,out long retry) && now<retry)) return false;
            _selected=url;
            _until=now+65_000;
            return true;
        }
    }

    public void Reject(string url,long now)
    {
        lock(_gate)
        {
            if(_selected!=url) return;
            _selected=null;
            if (_failed.Count>=32) _failed.Remove(_failed.MinBy(pair=>pair.Value).Key);
            _failed[url]=now+25_000;
        }
    }

    public void Cancel()
    {
        lock(_gate) _selected=null;
    }
}

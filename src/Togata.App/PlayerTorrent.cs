using Togata.Torrent;

namespace Togata.App;

public partial class PlayerPane
{
    private TorrentPlayback? _torrent;
    private readonly List<Task> _btTasks=[];

    // Ownership transfers only on the UI thread. A late result from an old
    // route must release its own engine, never close the current session.
    private Task<TorrentPlayback?> BeginTorrent(string input,BtOption? option,CancellationToken token)
    {
        async Task<TorrentPlayback?> Open()
        {
            var folder=Path.Combine(Path.GetTempPath(),"Togata","bt");
            var metadata=option==null?Array.Empty<byte>():await _owner.ReadBtManifest(option,token);
            var stream=await Task.Run(()=>TorrentPlayback.OpenAsync(input,folder,token,metadata),token);
            if(token.IsCancellationRequested)
            {
                await ReleaseTorrent(stream);
                return null;
            }
            return _torrent=stream;
        }

        _btTasks.RemoveAll(t=>t.IsCompleted);
        var opening=Open();
        _btTasks.Add(opening);
        return opening;
    }

    private static Task ReleaseTorrent(TorrentPlayback stream)=>Task.Run(async ()=>
    {
        try {await stream.DisposeAsync();}
        catch(Exception e){App.Log("BT cleanup "+e.GetType().Name);}
    });

    private void CloseTorrent()
    {
        if(_torrent==null)return;
        _btTasks.Add(ReleaseTorrent(_torrent));
        _torrent=null;
    }

    private async Task DrainTorrents()
    {
        try {await Task.WhenAll(_btTasks).WaitAsync(TimeSpan.FromSeconds(10));}
        catch(Exception e){App.Log("BT shutdown "+e.GetType().Name);}
        _btTasks.Clear();
    }
}

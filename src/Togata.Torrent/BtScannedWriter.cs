using System;
using MonoTorrent;
using MonoTorrent.PieceWriter;
using ReusableTasks;

namespace Togata.Torrent;

// Decorates the existing writer factory so other factory customizations,
// including the peer-connection budget, remain intact.
internal static class BtScannedWriter
{
    internal static Factories Attach(Factories current,BtSafety scanner,Action rejected)
    {
        ArgumentNullException.ThrowIfNull(current);
        ArgumentNullException.ThrowIfNull(scanner);
        ArgumentNullException.ThrowIfNull(rejected);
        return current.WithPieceWriterCreator(maxOpenFiles=>
            new Writer(current.CreatePieceWriter(maxOpenFiles),scanner,rejected));
    }

    private sealed class Writer(IPieceWriter inner,BtSafety scanner,Action rejected):IPieceWriter
    {
        private const int ScanChunk=256*1024;
        public int OpenFiles=>inner.OpenFiles;
        public int MaximumOpenFiles=>inner.MaximumOpenFiles;
        public ReusableTask CloseAsync(ITorrentManagerFile file)=>inner.CloseAsync(file);
        public ReusableTask<bool> ExistsAsync(ITorrentManagerFile file)=>inner.ExistsAsync(file);
        public ReusableTask FlushAsync(ITorrentManagerFile file)=>inner.FlushAsync(file);
        public ReusableTask MoveAsync(ITorrentManagerFile file,string fullPath,bool overwrite)=>inner.MoveAsync(file,fullPath,overwrite);
        public ReusableTask<int> ReadAsync(ITorrentManagerFile file,long offset,Memory<byte> buffer)=>inner.ReadAsync(file,offset,buffer);
        public ReusableTask SetMaximumOpenFilesAsync(int maximumOpenFiles)=>inner.SetMaximumOpenFilesAsync(maximumOpenFiles);
        public void Dispose()=>inner.Dispose();

        public ReusableTask WriteAsync(ITorrentManagerFile file,long offset,ReadOnlyMemory<byte> buffer)
        {
            try
            {
                for(int start=0;start<buffer.Length;)
                {
                    int size=Math.Min(ScanChunk,buffer.Length-start);
                    byte[] data=buffer.Slice(start,size).ToArray();
                    scanner.Scan(data,data.Length,file.Path);
                    start+=size;
                }
            }
            catch(BtSafetyException)
            {
                // A failure while signaling must not cause the unscanned bytes
                // to reach the disk writer or mask the original safety error.
                try{rejected();}catch(Exception){}
                throw;
            }
            return inner.WriteAsync(file,offset,buffer);
        }
    }
}

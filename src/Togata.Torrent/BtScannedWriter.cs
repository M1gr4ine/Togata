using System;
using System.Buffers;
using System.Collections.Generic;
using System.IO;
using MonoTorrent;
using MonoTorrent.PieceWriter;
using ReusableTasks;

namespace Togata.Torrent;

// Decorates the existing writer factory so other factory customizations,
// including the peer-connection budget, remain intact.
internal static class BtScannedWriter
{
    internal static Factories Attach(Factories current,BtSafety scanner,Action rejected,
        Func<ITorrentManagerFile,bool>? isFeature=null)
    {
        ArgumentNullException.ThrowIfNull(current);
        ArgumentNullException.ThrowIfNull(scanner);
        ArgumentNullException.ThrowIfNull(rejected);
        return current.WithPieceWriterCreator(maxOpenFiles=>
            new Writer(current.CreatePieceWriter(maxOpenFiles),scanner,rejected,isFeature));
    }

    private sealed class Writer(IPieceWriter inner,BtSafety scanner,Action rejected,
        Func<ITorrentManagerFile,bool>? isFeature):IPieceWriter
    {
        private const int ScanChunk=256*1024;
        private const int PageSize=16*1024;
        // The manifest permits 64 MiB pieces: two boundary pieces fit here.
        // Validity bitmaps add at most another 16 MiB, plus dictionary overhead.
        private const int MaxPages=128*1024*1024/PageSize;
        private readonly object gate=new();
        private readonly Dictionary<ITorrentManagerFile,Dictionary<long,Page>> attachments=
            new(ReferenceEqualityComparer.Instance);
        private int pageCount;
        private bool disposed;

        private sealed class Page
        {
            internal readonly byte[] Data=new byte[PageSize];
            internal readonly byte[] Present=new byte[PageSize/8];
            internal bool Has(int index)=>(Present[index/8]&(1<<(index%8)))!=0;
            internal void Mark(int index)=>Present[index/8]|=(byte)(1<<(index%8));
        }

        private bool Feature(ITorrentManagerFile file)=>isFeature is null || isFeature(file);
        public int OpenFiles=>inner.OpenFiles;
        public int MaximumOpenFiles=>inner.MaximumOpenFiles;
        public ReusableTask CloseAsync(ITorrentManagerFile file)=>Feature(file)?inner.CloseAsync(file):ReusableTask.CompletedTask;
        public ReusableTask<bool> ExistsAsync(ITorrentManagerFile file)=>Feature(file)?inner.ExistsAsync(file):ReusableTask.FromResult(false);
        public ReusableTask FlushAsync(ITorrentManagerFile file)=>Feature(file)?inner.FlushAsync(file):ReusableTask.CompletedTask;
        public ReusableTask MoveAsync(ITorrentManagerFile file,string fullPath,bool overwrite)=>Feature(file)?inner.MoveAsync(file,fullPath,overwrite):ReusableTask.CompletedTask;
        public ReusableTask<int> ReadAsync(ITorrentManagerFile file,long offset,Memory<byte> buffer)
        {
            if(Feature(file))return inner.ReadAsync(file,offset,buffer);
            if(offset<0 || offset>file.Length)throw new ArgumentOutOfRangeException(nameof(offset));
            lock(gate)
            {
                ObjectDisposedException.ThrowIf(disposed,this);
                int length=(int)Math.Min(buffer.Length,file.Length-offset);
                if(!attachments.TryGetValue(file,out var pages))return ReusableTask.FromResult(0);
                int read=0;
                while(read<length)
                {
                    long position=offset+read;
                    if(!pages.TryGetValue(position/PageSize,out var page))break;
                    int inPage=(int)(position%PageSize);
                    int count=Math.Min(length-read,PageSize-inPage);
                    int available=0;
                    while(available<count && page.Has(inPage+available))available++;
                    page.Data.AsSpan(inPage,available).CopyTo(buffer.Span.Slice(read,available));
                    read+=available;
                    if(available<count)break;
                }
                return ReusableTask.FromResult(read);
            }
        }
        public ReusableTask SetMaximumOpenFilesAsync(int maximumOpenFiles)=>inner.SetMaximumOpenFilesAsync(maximumOpenFiles);
        public void Dispose()
        {
            lock(gate){disposed=true;attachments.Clear();pageCount=0;}
            inner.Dispose();
        }

        public ReusableTask WriteAsync(ITorrentManagerFile file,long offset,ReadOnlyMemory<byte> buffer)
        {
            try
            {
                if(!Feature(file))
                {
                    StoreAttachment(file,offset,buffer.Span);
                    return ReusableTask.CompletedTask;
                }
                for(int start=0;start<buffer.Length;)
                {
                    int size=Math.Min(ScanChunk,buffer.Length-start);
                    byte[] data=ArrayPool<byte>.Shared.Rent(size);
                    try
                    {
                        buffer.Span.Slice(start,size).CopyTo(data);
                        scanner.Scan(data,size,file.Path);
                    }
                    finally{ArrayPool<byte>.Shared.Return(data,clearArray:true);}
                    start+=size;
                }
            }
            catch(BtSafetyException)
            {
                // Signaling failure cannot send unscanned bytes to disk or mask the error.
                try{rejected();}catch(Exception){}
                throw;
            }
            return inner.WriteAsync(file,offset,buffer);
        }

        private void StoreAttachment(ITorrentManagerFile file,long offset,ReadOnlySpan<byte> data)
        {
            if(offset<0 || offset>file.Length || data.Length>file.Length-offset)
                throw new ArgumentOutOfRangeException(nameof(offset));
            if(data.IsEmpty)return;
            lock(gate)
            {
                ObjectDisposedException.ThrowIf(disposed,this);
                attachments.TryGetValue(file,out var pages);
                long first=offset/PageSize,last=(offset+data.Length-1)/PageSize;
                int missing=0;
                for(long i=first;i<=last;i++)
                    if(pages is null || !pages.ContainsKey(i))missing++;
                if(missing>MaxPages-pageCount)
                    throw new BtSafetyException("非正片边界数据超过内存安全上限。");
                if(pages is null){pages=new();attachments.Add(file,pages);}
                int written=0;
                while(written<data.Length)
                {
                    long position=offset+written,index=position/PageSize;
                    if(!pages.TryGetValue(index,out var page))
                    {page=new Page();pages.Add(index,page);pageCount++;}
                    int inPage=(int)(position%PageSize);
                    int count=Math.Min(data.Length-written,PageSize-inPage);
                    data.Slice(written,count).CopyTo(page.Data.AsSpan(inPage,count));
                    for(int i=0;i<count;i++)page.Mark(inPage+i);
                    written+=count;
                }
            }
        }
    }
}

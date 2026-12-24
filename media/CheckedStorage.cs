using System.Collections;
using MonoTorrent;
using MonoTorrent.PieceWriter;
using ReusableTasks;

namespace Togata.Media;

internal sealed class CheckedStorage(IPieceWriter disk, MediaSafety scanner,
    Func<ITorrentManagerFile, bool> isVideo, Action refused) : IPieceWriter
{
    private const int PageBytes = 16 << 10;
    private const int PageLimit = (128 << 20) / PageBytes;
    private readonly Dictionary<(ITorrentManagerFile File, long Index), Page> boundary = [];

    private sealed class Page
    {
        public readonly byte[] Bytes = new byte[PageBytes];
        public readonly BitArray Present = new(PageBytes);
    }

    public int OpenFiles => disk.OpenFiles;
    public int MaximumOpenFiles => disk.MaximumOpenFiles;
    public ReusableTask SetMaximumOpenFilesAsync(int maximumOpenFiles) => disk.SetMaximumOpenFilesAsync(maximumOpenFiles);
    public ReusableTask FlushAsync(ITorrentManagerFile file) => isVideo(file) ? disk.FlushAsync(file) : ReusableTask.CompletedTask;
    public ReusableTask CloseAsync(ITorrentManagerFile file) => isVideo(file) ? disk.CloseAsync(file) : ReusableTask.CompletedTask;
    public ReusableTask<bool> ExistsAsync(ITorrentManagerFile file) => isVideo(file) ? disk.ExistsAsync(file) : ReusableTask.FromResult(false);
    public ReusableTask MoveAsync(ITorrentManagerFile file, string fullPath, bool overwrite) =>
        isVideo(file) ? disk.MoveAsync(file, fullPath, overwrite) : ReusableTask.CompletedTask;

    public ReusableTask WriteAsync(ITorrentManagerFile file, long offset, ReadOnlyMemory<byte> buffer)
    {
        try
        {
            if (isVideo(file))
            {
                for (int pos = 0; pos < buffer.Length; pos += 256 << 10)
                    scanner.Inspect(buffer.Span.Slice(pos, Math.Min(256 << 10, buffer.Length - pos)), file.Path);
                return disk.WriteAsync(file, offset, buffer);
            }
            lock (boundary)
            {
                while (!buffer.IsEmpty)
                {
                    var key = (file, offset / PageBytes);
                    if (!boundary.TryGetValue(key, out var page))
                    {
                        if (boundary.Count >= PageLimit) throw new ScanRejected("非正片边界数据超过内存上限。");
                        page = new Page();
                        boundary.Add(key, page);
                    }
                    int start = (int)(offset % PageBytes);
                    int count = Math.Min(buffer.Length, PageBytes - start);
                    buffer.Span[..count].CopyTo(page.Bytes.AsSpan(start, count));
                    for (int i = start; i < start + count; i++) page.Present[i] = true;
                    buffer = buffer[count..];
                    offset += count;
                }
            }
            return ReusableTask.CompletedTask;
        }
        catch (ScanRejected)
        {
            refused();
            throw;
        }
    }

    public ReusableTask<int> ReadAsync(ITorrentManagerFile file, long offset, Memory<byte> buffer)
    {
        if (isVideo(file)) return disk.ReadAsync(file, offset, buffer);
        int read = 0;
        lock (boundary)
        {
            while (read < buffer.Length && boundary.TryGetValue((file, offset / PageBytes), out var page))
            {
                int start = (int)(offset % PageBytes);
                int limit = Math.Min(PageBytes, start + buffer.Length - read);
                int end = start;
                while (end < limit && page.Present[end]) end++;
                int count = end - start;
                page.Bytes.AsSpan(start, count).CopyTo(buffer.Span.Slice(read, count));
                read += count;
                offset += count;
                if (end != PageBytes) break;
            }
        }
        return ReusableTask.FromResult(read);
    }

    public void Dispose()
    {
        lock (boundary) boundary.Clear();
        disk.Dispose();
    }
}

using System.Collections.ObjectModel;

namespace Togata.Core;

// Both lists are ordered JSON arrays. Rebuild the index only on the first
// lookup after an edit, including replacements that don't change the count.
public sealed class ProfileEntries<T> : Collection<T> where T : class
{
    private sealed class Index
    {
        private readonly Dictionary<string, int> _byId;
        private readonly Dictionary<string, int> _byIdentity;

        public Index(ProfileEntries<T> entries, Func<T, Film> movie)
        {
            _byId = new(entries.Count);
            _byIdentity = new(entries.Count);
            for (int i = 0; i < entries.Count; i++)
            {
                var film = movie(entries[i]);
                _byId.TryAdd(film.Id, i);
                _byIdentity.TryAdd(film.Identity, i);
            }
        }

        // An old ID and a renamed title can match different records.
        // Preserve the first match in display order, whichever key found it.
        public int First(Film film) => Math.Min(
            _byId.TryGetValue(film.Id, out int byId) ? byId : int.MaxValue,
            _byIdentity.TryGetValue(film.Identity, out int byIdentity) ? byIdentity : int.MaxValue);

        public bool Contains(Film film) => _byId.ContainsKey(film.Id) || _byIdentity.ContainsKey(film.Identity);
    }

    private Index? _index;

    internal bool ContainsFilm(Film film, Func<T, Film> movie) =>
        Count > 0 && (_index ??= new(this, movie)).Contains(film);

    internal T? Find(Film film, Func<T, Film> movie)
    {
        if (Count == 0) return null;
        int i = (_index ??= new(this, movie)).First(film);
        return i < Count ? this[i] : null;
    }

    public void AddRange(IEnumerable<T> items)
    {
        foreach (var item in items) Add(item);
    }

    public int RemoveAll(Predicate<T> match)
    {
        int before = Count;
        for (int i = Count - 1; i >= 0; i--)
            if (match(this[i])) RemoveAt(i);
        return before - Count;
    }

    protected override void ClearItems() { base.ClearItems(); _index = null; }
    protected override void InsertItem(int index, T item) { base.InsertItem(index, item); _index = null; }
    protected override void RemoveItem(int index) { base.RemoveItem(index); _index = null; }
    protected override void SetItem(int index, T item) { base.SetItem(index, item); _index = null; }
}

using static Togata.Providers.ProviderHttp;

namespace Togata.Providers;

public sealed record MoviePage(int Number,int PageCount,int Total,IReadOnlyList<ProviderFilm> Movies);

public sealed partial class MacCmsProvider
{
    // Use the site's own film taxonomy. Numeric ids and even the meaning of id=1 vary by provider.
    private static readonly Dictionary<string,string> MovieTypes = new()
    {
        ["剧情片"]="剧情", ["动作片"]="动作", ["科幻片"]="科幻", ["喜剧片"]="喜剧",
        ["悬疑片"]="悬疑", ["爱情片"]="爱情", ["恐怖片"]="恐怖", ["战争片"]="战争",
        ["惊悚片"]="惊悚", ["犯罪片"]="犯罪", ["动画片"]="动画", ["动漫电影"]="动画",
        ["动画电影"]="动画", ["纪录片"]="纪录", ["记录片"]="纪录", ["奇幻片"]="奇幻",
        ["历史片"]="历史", ["家庭片"]="家庭", ["灾难片"]="灾难",["冒险片"]="冒险",["西部片"]="西部"
    };
    public async Task<Dictionary<string,int>> CategoriesAsync(CancellationToken token=default)
    {
        using var doc=await ReadAsync(_client,_endpoint+"ac=list&pg=1",token).ConfigureAwait(false);
        var categories=new Dictionary<string,int>();
        foreach(var row in doc.RootElement.Field("class").Items().Take(300))
        {
            if (MovieTypes.TryGetValue(row.Text("type_name"),out var type) &&
                int.TryParse(row.Text("type_id"),out var id) && id>0)
                categories.TryAdd(type,id);
        }
        return categories;
    }
    public async Task<MoviePage> BrowseAsync(int typeId,int page,CancellationToken token=default)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(typeId);
        if (page is <1 or >100_000) throw new ArgumentOutOfRangeException(nameof(page));
        using var doc=await ReadAsync(_client,_endpoint+$"ac=detail&t={typeId}&pg={page}",token).ConfigureAwait(false);
        var root=doc.RootElement;
        if(root.Text("code") is not ("1" or "200" or "") || root.Field("list").ValueKind!=System.Text.Json.JsonValueKind.Array)
            throw new InvalidDataException("没有返回电影目录");
        int.TryParse(root.Text("pagecount"),out var pages);
        int.TryParse(root.Text("total"),out var total);
        if (int.TryParse(root.Text("page"),out var actual) && actual!=page) return new(page,pages,total,[]);
        var rows=root.Field("list").Items()
            .Where(x=>int.TryParse(x.Text("type_id"),out var id) && id==typeId && MovieTypes.ContainsKey(x.Text("type_name")))
            .Take(60).ToArray();
        var films=await ParseRowsAsync(rows,token).ConfigureAwait(false);
        return new(page,Math.Clamp(pages,0,100_000),Math.Max(0,total),films);
    }
}

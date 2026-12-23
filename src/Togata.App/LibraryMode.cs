using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    // Ordinary results stay in the same library shell, including during a BT round trip.
    private string _ordinaryText="";
    private bool _ordinaryNeedsRefresh;
    private Page _searchOrigin=Page.Discover;
    private bool _resultsInLibrary;
    private bool LibraryHeader=>_page==Page.Library || _page==Page.Results && _resultsInLibrary;
    private bool BtHeader=>LibraryHeader && BtWorkspace.Visibility==Visibility.Visible;
    private BtBrowser? ActiveBt=>BtWorkspace.Visibility==Visibility.Visible?BtWorkspace.Content as BtBrowser:null;

    private void ChangePage(Page page,bool openBt)
    {
        if(page==Page.Results && !Searching) _searchOrigin=_page;
        bool wasLibrary=LibraryHeader;
        _resultsInLibrary=page==Page.Results && wasLibrary;
        _page=page;
        if(!LibraryHeader || !wasLibrary)
        {
            CloseBtBrowser();
            _ordinaryText="";
        }
        _ordinaryNeedsRefresh=false;
        ShowLibraryLayer(LibraryHeader,openBt);
    }

    private void SelectLibraryTab(bool bt)
    {
        LibraryTrack.Select(bt?BtTab:OrdinaryTab,BrushOf("Action"),new(6),
            outline:(SolidColorBrush)BrushOf("Accent"));
        foreach(var tab in new[]{OrdinaryTab,BtTab})
        {
            bool active=bt==(tab==BtTab);
            BrowseMotion.Ink(tab,(SolidColorBrush)BrushOf(active?"ActionText":"Subtle"));
            AutomationProperties.SetItemStatus(tab,active?"已选中":"");
        }
    }

    private void ShowLibraryLayer(bool library,bool bt)
    {
        var switching=library && LibraryModes.Visibility==Visibility.Visible &&
            bt!=(BtWorkspace.Visibility==Visibility.Visible);
        LibraryModes.Visibility=library?Visibility.Visible:Visibility.Collapsed;
        BtWorkspace.Visibility=bt?Visibility.Visible:Visibility.Collapsed;
        // Keep the ordinary page measured so its scroll offset survives a round trip.
        CanvasScroll.Visibility=bt?Visibility.Hidden:Visibility.Visible;
        OrdinaryFilters.Visibility=bt || _resultsInLibrary?Visibility.Collapsed:Visibility.Visible;
        BtFilters.Visibility=bt?Visibility.Visible:Visibility.Collapsed;
        ListTitle.Visibility=library && !_resultsInLibrary?Visibility.Collapsed:Visibility.Visible;
        ListPage.Margin=new Thickness(Gutter,library?0:22,Gutter,0);
        if(!library){LibraryTrack.Reset();return;}
        SelectLibraryTab(bt);
        if(switching)
        {
            if(!bt)
            {
                ScheduleViewport();
                if(!_artworkTick.IsEnabled)_artworkTick.Start();
            }
            int direction=LibraryTrack.DirectionToSelection(bt?1:-1,horizontal:true);
            BrowseMotion.FollowTab(bt?BtFilters:OrdinaryFilters,direction,horizontal:true,distance:12);
            BrowseMotion.FollowTab(bt?BtWorkspace:ListPage,direction,horizontal:true,distance:22);
        }
    }
}

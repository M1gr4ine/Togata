using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private BtBrowser? ActiveBt=>BtWorkspace.Visibility==Visibility.Visible?BtWorkspace.Content as BtBrowser:null;

    private void ShowLibraryLayer(bool library,bool bt)
    {
        LibraryModes.Visibility=library?Visibility.Visible:Visibility.Collapsed;
        BtWorkspace.Visibility=bt?Visibility.Visible:Visibility.Collapsed;
        // Keep the ordinary page measured so its scroll offset survives a round trip.
        CanvasScroll.Visibility=bt?Visibility.Hidden:Visibility.Visible;
        OrdinaryFilters.Visibility=bt?Visibility.Collapsed:Visibility.Visible;
        BtFilters.Visibility=bt?Visibility.Visible:Visibility.Collapsed;
        ListTitle.Visibility=library?Visibility.Collapsed:Visibility.Visible;
        ListPage.Margin=new Thickness(Gutter,library?0:Material?10:22,Gutter,0);
        if(!library)return;
        foreach(var tab in new[]{OrdinaryTab,BtTab})
        {
            bool active=bt==(tab==BtTab);
            tab.SetResourceReference(StyleProperty,active?"Strong":"Link");
            AutomationProperties.SetItemStatus(tab,active?"已选中":"");
        }
    }
}

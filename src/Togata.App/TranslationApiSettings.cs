using System.Windows.Automation;
using Togata.Translation;

namespace Togata.App;

public partial class MainWindow
{
    private sealed class TranslationModelChoice(string id,string label)
    {
        internal string Id { get; }=id;
        public override string ToString()=>label;
    }

    private void ShowTranslationApiEditor(TranslationApiSettings? edit)
    {
        ShowDrawer(edit==null?"新建翻译配置":"编辑翻译配置");
        var saved=edit??new TranslationApiSettings(false,false,CaptionProvider.Default.Endpoint,
            CaptionProvider.Default.DefaultModel,"");
        DrawerBody.Children.Add(Paragraph("选好提供商和模型，填入自己的 API 密钥。仅在启用后发送当批台词文字，服务商可能收费。"));
        var presets=CaptionProvider.All;
        var original=saved.Provider;
        var choices=new Dictionary<CaptionProvider,string>();
        if(original!=null)choices[original]=saved.Model;
        void Heading(string title)
        {
            var label=Label(title,"Small",true);
            label.Margin=new(0,3,0,6);
            DrawerBody.Children.Add(label);
        }
        ComboBox Picker(string title)
        {
            var box=new ApiChoice{Margin=new(0,0,0,8)};
            AutomationProperties.SetName(box,title);
            // Scrolling through the settings must not silently change a paid model.
            box.PreviewMouseWheel+=(_,e)=>
            {
                if(box.IsDropDownOpen)return;
                e.Handled=true;
                DrawerScroll.ScrollToVerticalOffset(DrawerScroll.VerticalOffset-e.Delta);
            };
            DrawerBody.Children.Add(box);
            return box;
        }
        TextBox Field(string title,int limit)
        {
            var input=new TextBox{MaxLength=limit,Margin=new(0,0,0,10)};
            AutomationProperties.SetName(input,title);
            DrawerBody.Children.Add(input);
            return input;
        }
        Heading("配置名称");
        var configName=Field("翻译配置名称",80);
        configName.Text=edit==null?"":saved.Name;
        configName.ToolTip="给这套配置起一个容易识别的名称，例如「阿里云 · 影视翻译」";
        Heading("模型供应商");
        var providers=Picker("翻译提供商");
        providers.ItemsSource=presets.Select(p=>p.Name).Append("自定义 · OpenAI 兼容").ToArray();
        providers.SelectedIndex=original==null?presets.Count:presets.ToList().IndexOf(original);
        var addressNote=Paragraph("");
        addressNote.Margin=new(0,0,0,10);
        DrawerBody.Children.Add(addressNote);
        var endpoint=Field("API 服务地址",2048);
        if(original==null)endpoint.Text=saved.Endpoint;
        Heading("翻译模型");
        var filterLabel=Label("筛选模型","Small");
        filterLabel.Visibility=Visibility.Collapsed;
        filterLabel.Margin=new(0,0,0,4);
        DrawerBody.Children.Add(filterLabel);
        var filter=Field("筛选模型",200);
        filter.ToolTip="按模型 ID 筛选";
        filter.Visibility=Visibility.Collapsed;
        var models=Picker("预设模型");
        var model=Field("自定义模型名称",200);
        var compatibility=Paragraph("非预设模型按通用接口调用，可能额外消耗推理时间和费用。");
        DrawerBody.Children.Add(compatibility);
        var fetch=ActionButton("获取模型",()=>{},"Link");
        fetch.ToolTip="仅获取服务的模型列表，不发送字幕";
        DrawerBody.Children.Add(fetch);
        Heading("API 密钥");
        var key=new PasswordBox
        {
            MaxLength=4096,Margin=new Thickness(0,0,0,6),Padding=new Thickness(10,9,10,9),
            Background=BrushOf("Raised"),Foreground=BrushOf("Bright"),BorderBrush=BrushOf("Line"),
            BorderThickness=new Thickness(1)
        };
        AutomationProperties.SetName(key,"API 密钥");
        DrawerBody.Children.Add(key);
        var keyNote=Paragraph("");
        DrawerBody.Children.Add(keyNote);

        CheckBox Switch(string label,bool active)
        {
            var row=new DockPanel{Margin=new Thickness(0,8,0,8),LastChildFill=true};
            var box=new CheckBox{IsChecked=active,Margin=new Thickness(14,0,0,0),VerticalAlignment=VerticalAlignment.Center};
            AutomationProperties.SetName(box,label);
            DockPanel.SetDock(box,Dock.Right);
            row.Children.Add(box);
            row.Children.Add(Label(label,null,true));
            DrawerBody.Children.Add(row);
            return box;
        }
        var enabled=Switch("对文字字幕使用 API 翻译",saved.Enabled);
        var speech=Switch("对 Whisper 听译使用 API 翻译",saved.Speech);
        DrawerBody.Children.Add(Paragraph(
            "开启相应的自动翻译或自动听译后，播放时会自动请求。每批最多 8 条，文字字幕只预译接下来 20 秒。暂停不追加，跳转跳过中间内容。已发出的请求即使取消也可能计费。"));
        DrawerBody.Children.Add(Paragraph(
            "保存密钥后可在播放器中为当前影片手动选择本地或 API 翻译，不需要打开自动选项。使用 API 听译时只发送识别出的外语文字，中文听写留在本机。不发送音视频、字幕文件或影片地址。「测试连接」会发送一句示例台词，可能计费。"));
        var footer=new StackPanel{Margin=new(30,8,30,22)};
        var status=Paragraph("");
        status.Foreground=BrushOf("Accent");
        status.Margin=new(0,0,0,5);
        footer.Children.Add(status);
        DrawerActions.Content=footer;
        CancellationTokenSource? pendingTest=null;
        CancellationTokenSource? pendingModels=null;
        CaptionProvider? selected=null;
        string customModel=original==null?saved.Model:"";
        var fetched=new List<string>();
        var options=new List<TranslationModelChoice>();
        bool updating=false;
        string Address()=>selected?.Endpoint??endpoint.Text.Trim();
        string ModelName()=>models.SelectedItem is TranslationModelChoice choice?choice.Id:model.Text.Trim();
        void ShowCompatibility()=>compatibility.Visibility=Visible(selected==null || !selected.Models.Contains(ModelName()));
        void InvalidateTest()
        {
            pendingTest?.Cancel();
            status.Text="";
        }
        void RefillModels(string current)
        {
            updating=true;
            var all=(selected?.Models??[]).Concat(fetched).Distinct(StringComparer.Ordinal).ToList();
            string term=filter.Text.Trim();
            // Large catalogues can contain thousands of models. Keep the
            // popup responsive while allowing searches over the entire list.
            var visible=all.Where(id=>term.Length==0 || id.Contains(term,StringComparison.OrdinalIgnoreCase)).Take(200).ToList();
            // Filtering or a new model list must not change the selected ID.
            if(current.Length>0 && all.Contains(current,StringComparer.Ordinal) && !visible.Contains(current,StringComparer.Ordinal))
                visible.Insert(0,current);
            options=visible.Select(id=>new TranslationModelChoice(id,selected?.ModelLabel(id)??id)).ToList();
            models.ItemsSource=options.Cast<object>().Append("自定义模型…").ToArray();
            int index=options.FindIndex(item=>item.Id==current);
            models.SelectedIndex=index<0?options.Count:index;
            model.Text=index<0?current:"";
            bool show=selected!=null || fetched.Count>0;
            models.Visibility=Visible(show);
            filterLabel.Text=all.Count>200?"筛选模型（最多显示 200 项）":"筛选模型";
            filterLabel.Visibility=Visible(all.Count>8);
            filter.Visibility=Visible(all.Count>8);
            model.Visibility=Visible(index<0);
            ShowCompatibility();
            updating=false;
        }
        void InvalidateModels()
        {
            pendingModels?.Cancel();
            pendingModels=null;
            fetch.IsEnabled=true;
            string name=ModelName();
            fetched.Clear();
            filter.Text="";
            RefillModels(name);
        }
        void AddressChanged()
        {
            InvalidateTest();
            InvalidateModels();
            key.Clear();
            keyNote.Text=saved.CanReuseKey(Address())
                ?"已加密保存，留空沿用。只更换模型无需重新输入。"
                :saved.ApiKey.Length>0?"请填写新地址的密钥。保存后将替换之前的配置。"
                :"密钥使用当前 Windows 账户加密保存在本机。";
        }
        void SelectProvider()
        {
            selected=presets.ElementAtOrDefault(providers.SelectedIndex);
            addressNote.Text=selected?.Endpoint??"服务地址，例如 https://example.com/v1";
            endpoint.Visibility=Visible(selected==null);
            string name=selected==null?customModel:choices.GetValueOrDefault(selected,selected.DefaultModel);
            AddressChanged();
            RefillModels(name);
        }
        SelectProvider();
        providers.SelectionChanged+=(_,_)=>
        {
            if(selected==null)customModel=ModelName();
            else choices[selected]=ModelName();
            SelectProvider();
        };
        models.SelectionChanged+=(_,_)=>
        {
            if(updating)return;
            InvalidateTest();
            model.Visibility=Visible(models.SelectedItem is not TranslationModelChoice);
            ShowCompatibility();
            if(model.Visibility==Visibility.Visible)model.Focus();
        };
        filter.TextChanged+=(_,_)=>
        {
            if(!updating)RefillModels(ModelName());
        };
        endpoint.TextChanged+=(_,_)=>AddressChanged();
        model.TextChanged+=(_,_)=>InvalidateTest();
        key.PasswordChanged+=(_,_)=>
        {
            InvalidateTest();
            InvalidateModels();
        };

        TranslationApiSettings? Candidate(bool testing,bool listing=false)
        {
            string address=Address(),name=ModelName();
            if(listing)name="model-list";
            try
            {
                _=CaptionApi.ResolveEndpoint(address);
                bool same=saved.CanReuseKey(address);
                string secret=key.Password;
                if(secret.Length==0 && same)secret=saved.ApiKey;
                if(name.Length is 0 or >200 || name.Any(char.IsWhiteSpace) || name.Any(char.IsControl))
                {
                    status.Text="请填写有效的模型名称。";
                    return null;
                }
                if(secret.Length==0 && (testing || enabled.IsChecked==true || speech.IsChecked==true))
                {
                    status.Text=saved.ApiKey.Length==0?"请填写 API 密钥。":"服务地址已更改，请重新输入 API 密钥。";
                    return null;
                }
                if(secret.Length>4096 || secret.Any(c=>c is <'!' or >'~'))
                {
                    status.Text="API 密钥格式无效。";
                    return null;
                }
                string title=configName.Text.Trim();
                if(!testing && (title.Length is 0 or >80 || title.Any(char.IsControl)))
                {
                    status.Text="请填写配置名称。";
                    return null;
                }
                if(!listing && secret.Length>0 && (name==secret || title==secret || secret.Length>=8 &&
                    (name.Contains(secret,StringComparison.Ordinal) || title.Contains(secret,StringComparison.OrdinalIgnoreCase))))
                {
                    status.Text="请勿将 API 密钥填入配置名称或模型 ID。";
                    return null;
                }
                if(!testing && TranslationApiStore.Profiles.Any(p=>p.Id!=saved.Id &&
                    string.Equals(p.Name,title,StringComparison.OrdinalIgnoreCase)))
                {
                    status.Text="已有同名配置，请换一个名称。";
                    return null;
                }
                return new(enabled.IsChecked==true,speech.IsChecked==true,address,name,secret,saved.Id,title);
            }
            catch(Exception e) when(e is ArgumentException or InvalidDataException or UriFormatException)
            {
                status.Text="请输入有效的 HTTPS 服务地址，本机回环地址也可使用 HTTP。";
                return null;
            }
        }

        var buttons=new WrapPanel();
        var test=ActionButton("测试连接",()=>{},"Secondary");
        test.Unloaded+=(_,_)=>
        {
            pendingTest?.Cancel();
            pendingModels?.Cancel();
            fetched.Clear();
        };
        test.ToolTip="发送一句虚构台词进行测试，服务商可能计费";
        test.Click+=async (_,_) =>
        {
            var value=Candidate(true);
            if(value==null)return;
            test.IsEnabled=false;
            status.Text="正在发送测试台词，可能产生费用…";
            using var limit=pendingTest=new CancellationTokenSource();
            try
            {
                using var api=new CaptionApi(value.Endpoint,value.Model,value.ApiKey);
                var result=await api.TranslateAsync(["Hello, my friend."],limit.Token);
                if(limit.IsCancellationRequested)return;
                status.Text=result.Length==1 && !string.IsNullOrWhiteSpace(result[0])
                    ?"连接成功，已收到译文。":"服务返回的译文不完整。";
            }
            catch(Exception) when(limit.IsCancellationRequested){}
            catch(CaptionApiException ex){status.Text=ex.Message;}
            catch(Exception){status.Text="测试未成功，请检查地址、模型和密钥。";}
            finally {pendingTest=null;test.IsEnabled=true;}
        };
        fetch.Click+=async (_,_) =>
        {
            var value=Candidate(true,true);
            if(value==null)return;
            pendingModels?.Cancel();
            using var limit=pendingModels=new CancellationTokenSource();
            fetch.IsEnabled=false;
            status.Text="正在获取模型列表，不发送字幕…";
            try
            {
                using var api=new CaptionApi(value.Endpoint,value.Model,value.ApiKey);
                var found=await api.ListModelsAsync(limit.Token);
                if(limit.IsCancellationRequested || !ReferenceEquals(pendingModels,limit))return;
                string name=ModelName();
                fetched.Clear();
                fetched.AddRange(found);
                RefillModels(name);
                status.Text=found.Count==0?"服务未返回可用模型，可继续手动填写。":$"已获取 {found.Count} 个模型，请自行选择。";
            }
            catch(Exception) when(limit.IsCancellationRequested){}
            catch(CaptionApiException ex){status.Text=ex.Message;}
            catch(Exception){status.Text="模型列表获取失败，可继续使用预设或手动填写。";}
            finally
            {
                if(ReferenceEquals(pendingModels,limit))
                {
                    pendingModels=null;
                    fetch.IsEnabled=true;
                }
            }
        };
        buttons.Children.Add(test);
        buttons.Children.Add(ActionButton("保存并设为当前",()=>
        {
            var value=Candidate(false);
            if(value==null)return;
            try
            {
                TranslationApiStore.Save(value);
                pendingTest?.Cancel();
                pendingModels?.Cancel();
                key.Clear();
                BuildSettings();
                ShowTranslationApi();
                Toast("翻译配置已保存");
            }
            catch(ArgumentException)
            {
                status.Text="配置数量已达上限，或配置名称、模型、密钥无效。";
            }
            catch(Exception)
            {
                status.Text="无法保存配置，请检查本机账户和存储权限。";
            }
        },"Strong"));
        buttons.Children.Add(ActionButton("返回",()=>
        {
            pendingTest?.Cancel();
            pendingModels?.Cancel();
            key.Clear();
            ShowTranslationApi();
        },"Link"));
        footer.Children.Add(buttons);
        if(!App.BackgroundCheck)providers.Focus();
    }
}

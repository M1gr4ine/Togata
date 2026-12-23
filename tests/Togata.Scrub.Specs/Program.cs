using Togata.App;

void Check(bool condition,string label)
{
    if (!condition) throw new Exception(label);
    Console.WriteLine("ok "+label);
}

var scrub=new PlayerScrub();
Check(PlayerScrub.At(-100,1012,200)==0 && PlayerScrub.At(1100,1012,200)==199.85 &&
    PlayerScrub.At(506,1012,200)==100,"pointer outside rail, tail protection and midpoint");
scrub.Begin();
double preview=0;
for (int x=6;x<=906;x++)
{
    preview=PlayerScrub.At(x,1012,200);
    if (!scrub.HoldsPosition || scrub.Take(200,x)!=null)
        throw new Exception("dragging issued an engine seek");
}
Check(preview==180 && scrub.Release(PlayerScrub.At(906,1012,200),200,910),"preview commits final pointer");
Check(!scrub.Release(12,200,911) && scrub.Take(200,912) is {Target:180} &&
      scrub.Take(200,913)==null,"mouse up and capture loss issue one command");
scrub.Begin();
Check(scrub.Complete(180,15,930) && scrub.HoldsPosition,"restart cannot move a newer drag");
scrub.Release(60,200,940);
scrub.Take(200,941);
scrub.Queue(75,200,960);
scrub.Take(200,961);
Check(!scrub.Complete(60,5,970) && !scrub.Complete(75,30,971) && scrub.Pending is {Target:75},
    "ignore old destination and older command with same destination");
Check(scrub.Complete(75.04,25,990) && !scrub.HoldsPosition,"matching restart with frame rounding releases rail");
scrub.Queue(170,200,1000);
scrub.Queue(185,200,1050);
Check(!scrub.Expire(10000) && scrub.Take(125,11000) is {Target:124.85,ReleasedMs:1050},
    "only last pre-load target sent, limited to actual film duration");
Check(!scrub.Expire(18999) && scrub.Expire(19000) && !scrub.HoldsPosition &&
    !scrub.Complete(124.85,8100,19100),"bounded timeout and late reply");
scrub.Begin();
scrub.CancelDrag();
Check(!scrub.Release(20,200,20000) && !scrub.HoldsPosition,"cancelled capture has no side effects");
scrub.Queue(20,200,21000);
scrub.Begin();
scrub.Reset();
Check(scrub.Take(200,21001)==null && !scrub.HoldsPosition,"changing film drops pending and active drag");
Check(!scrub.Queue(double.NaN,200,21002) && !scrub.Queue(20,0,21003),"invalid timeline blocked");

scrub.Begin();
scrub.EndReached();
Check(scrub.HoldsPosition && !scrub.ResolveEnd(200,false,out _),"EOF keeps active pointer capture");
scrub.Release(42,200,22000);
Check(scrub.Take(200,22001)==null && scrub.ResolveEnd(200,false,out var replay) &&
    replay is {Target:42} && !scrub.HoldsPosition,"release after EOF opens at final position");
Check(!scrub.ResolveEnd(200,false,out _),"duplicate release cannot reopen again");
scrub.EndReached();
Check(scrub.ResolveEnd(200,false,out var again) && again==null,"EOF on reopened film cannot loop");

scrub.Queue(172,200,23000);
scrub.Take(200,23001);
scrub.Begin();
scrub.EndReached();
scrub.CancelDrag();
Check(scrub.ResolveEnd(200,false,out var cancelled) && cancelled==null,
    "capture cancellation at EOF does not resurrect superseded intent");
scrub.Begin();
scrub.EndReached();
scrub.Reset();
Check(!scrub.Release(16,200,24000) && !scrub.ResolveEnd(200,false,out _) && !scrub.HoldsPosition,
    "stop or route replacement invalidates deferred EOF");

scrub.Queue(55,200,25000);
scrub.Take(200,25001);
scrub.EndReached();
Check(scrub.ResolveEnd(200,false,out var sent) && sent is {Target:55},"EOF before acknowledgment retains sent intent");
foreach (bool paused in new[]{true,false})
{
    scrub.Queue(200,200,26000);
    scrub.Take(200,26001);
    scrub.EndReached();
    Check(scrub.ResolveEnd(200,paused,out var tail) && (tail!=null)==paused,
        $"intent at last frame honours paused={paused}");
}

scrub.Queue(55,200,27000);
scrub.Take(200,27001);
Check(!scrub.Reconcile(55,false,27150) && !scrub.Complete(30,100,27200) &&
      !scrub.Reconcile(55,false,27220) && !scrub.Reconcile(55,true,27350) &&
      !scrub.Reconcile(30,false,27360) && scrub.Reconcile(55.04,false,27400) &&
      !scrub.HoldsPosition,"late target after stale restart needs corroborating non-buffering snapshot");
scrub.Queue(20,200,28000);
scrub.Take(200,28001);
scrub.Complete(10,80,28100);
scrub.Queue(10,200,28110);
scrub.Take(200,28111);
Check(!scrub.Reconcile(10,false,28300) && scrub.Complete(10,220,28332),
    "new target cannot reuse previous restart evidence");

var switching=new PlayerScrub();
var remote=new PlayerScrub();
remote.Queue(1707.77,3558,0);
remote.Take(3558,10);
Check(!remote.Expire(9670,true) && remote.RetryAt(43,false,13509,1)==null && remote.RetryAt(43,false,13510,1) is {Target:1707.77} &&
    remote.CarryOver(43,true,3558)==1707.77,"stale remote MP4 clock preserves the requested time through reconnect");
Check(remote.RetryAt(1707.79,false,13511,0)==null && remote.RetryAt(1711,false,13511,1)==null &&
    remote.RetryAt(1707.77,true,13511,0)!=null,"respect a paused or moving recovered clock, not a buffering estimate");
remote.Begin();
Check(remote.RetryAt(43,false,13512,0)==null && !remote.Expire(13512),"never reopen under a new drag");
remote.Release(3379.96,3558,13520);
remote.Take(3558,13521);
Check(remote.RetryAt(43,false,13522,0)==null && remote.RetryAt(43,false,27021,0) is {Target:3379.96},
    "last release wins even while paused");
remote.Reset();
Check(remote.RetryAt(43,false,32000,1)==null,"one timeout cannot start a reopen loop");
Check(switching.CarryOver(33.25,true,180)==33.25 &&
    switching.CarryOver(33.25,false,250)==0,"same cut resumes, different edition starts over");
switching.Queue(127,180,100);
Check(switching.CarryOver(22,true,180)==127 && switching.CarryOver(22,true,0)==127,
    "line change before first frame carries the last seek instead of the previous clock");
switching.Take(180,200);
Check(switching.CarryOver(22,true,127)==0 && switching.CarryOver(22,false,180)==0 &&
    switching.CarryOver(22,true,179)==127,"sent seek kept only on compatible in-bounds cuts");
switching.Reset();
Check(switching.CarryOver(double.NaN,true,300)==0 && switching.CarryOver(-4,true,100)==0 &&
    switching.CarryOver(0,true,100)==0,"invalid route positions never reach the player");

var bt=new PlayerScrub();
bt.Queue(1707.77,3558,0);
bt.Take(3558,10);
Check(bt.BtTimeout(13510)==null && bt.Pending is {Target:1707.77} &&
    bt.BtTimeout(90009)==null && bt.BtTimeout(90010) is {Target:1707.77} &&
    bt.Pending is {Target:1707.77},"BT retains target beyond ordinary remote timeout and returns it for explicit retry");
bt.Begin();
Check(bt.BtTimeout(100000)==null,"BT timeout cannot interrupt another drag");
bt.Release(2000,3558,100010);
bt.Take(3558,100020);
Check(bt.BtTimeout(100100)==null && bt.Pending is {Target:2000},"new BT seek replaces older timeout and target");
Check(!bt.ReconcileBt(2000,true,true,100150) &&
    !bt.ReconcileBt(2000,false,false,100250) &&
    !bt.ReconcileBt(2000,false,true,100350) &&
    !bt.ReconcileBt(2000,false,true,100500) &&
    bt.Pending is {Target:2000},"a buffered, paused or stationary time-pos cannot confirm a BT seek");
Check(bt.ReconcileBt(2000.15,false,true,100600) && bt.Pending==null,
    "two actively advancing non-buffering samples near BT target confirm a missing restart");
bt.Queue(90,3558,200000);
bt.Take(3558,200000);
Check(!bt.ReconcileBt(90,false,true,200100),"first target sample alone is insufficient");
bt.Queue(91,3558,200101);
bt.Take(3558,200101);
Check(!bt.ReconcileBt(91.2,false,true,200300) && bt.Pending is {Target:91},
    "a later BT seek cannot reuse an earlier seek sample");
bt.Reset();
Check(bt.BtTimeout(400000)==null && bt.Pending==null,"BT close clears pending timeout and sample");

bt.Queue(72,200,0);
Check(bt.BtWait(95000,0,8)==null && bt.BtTimeout(95000)==null,
    "waiting for the first frame does not spend the BT seek deadline");
bt.Take(200,95000);
Check(bt.BtWait(95349,0,2)==null && bt.BtWait(97000,0,1)=="定位 · 等待节点 2 秒" &&
    bt.BtWait(98500,3,1)=="定位 · 等待分片 3 秒" && bt.BtWait(99000,3,0)=="定位 · 等待画面 4 秒" &&
    bt.BtWait(100000,0,0)=="定位 · 等待画面 5 秒",
    "seek clock uses the dispatch time and does not imply a peer problem without a pending read");
Check(bt.BtWait(184999,null,0)=="定位 · 等待画面 89 秒" && bt.BtTimeout(185000) is {Target:72},
    "BT progress and retry target survive without any additional decoder samples");
bt.Begin();
Check(bt.BtWait(185010,0,6)==null && bt.BtTimeout(185010)==null,"new drag suppresses stale wait and timeout");
bt.Release(90,200,185100);
bt.Take(200,185110);
Check(bt.BtWait(186110,1,7)=="定位 · 等待分片 1 秒" && bt.BtTimeout(186110)==null &&
    bt.Complete(90,1010,186130) && bt.BtWait(186140,1,7)==null,
    "last release restarts the clock and a matching restart clears the wait even when paused");

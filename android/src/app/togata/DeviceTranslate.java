package app.togata;

import android.content.Context;
import android.os.CancellationSignal;
import android.view.translation.*;
import java.io.IOException;
import java.util.*;
import java.util.concurrent.*;

/** Loaded only on Android 12+. Only use a language pair already available on device. */
@android.annotation.TargetApi(31)
final class DeviceTranslate implements CaptionTranslator.Service {
    private Translator translator;
    private boolean closed;
    private final CancellationSignal signal=new CancellationSignal();
    private final CompletableFuture<Translator> session=new CompletableFuture<>();

    private static void release(Translator value){
        if(value!=null)try{if(!value.isDestroyed())value.destroy();}catch(RuntimeException ignored){}
    }
    private synchronized void created(Translator value){
        if(closed){release(value);return;}
        translator=value;
        session.complete(value);
    }
    public synchronized void cancel(){
        closed=true;session.cancel(false);
        try{signal.cancel();}catch(RuntimeException ignored){}
        release(translator);translator=null;
    }
    private Translator ready(Context context,String language)throws Exception{
        if(!session.isDone()){
            TranslationManager manager=context.getSystemService(TranslationManager.class);
            if(manager==null)throw new IOException();
            int text=TranslationSpec.DATA_FORMAT_TEXT;
            TranslationCapability pair=null;
            for(TranslationCapability item:manager.getOnDeviceTranslationCapabilities(text,text)){
                if(item.getState()!=TranslationCapability.STATE_ON_DEVICE||
                   !language.equals(item.getSourceSpec().getLocale().getLanguage())||
                   !"zh".equals(item.getTargetSpec().getLocale().getLanguage()))continue;
                pair=item;
                if(!"Hant".equals(item.getTargetSpec().getLocale().getScript()))break;
            }
            if(pair==null||signal.isCanceled())throw new IOException();
            TranslationContext selection=new TranslationContext.Builder(pair.getSourceSpec(),pair.getTargetSpec()).build();
            manager.createOnDeviceTranslator(selection,Runnable::run,this::created);
        }
        Translator t=session.get(5,TimeUnit.SECONDS);
        if(t==null||t.isDestroyed())throw new IOException();
        return t;
    }
    public List<String> apply(Context context,String language,List<String> cues)throws Exception{
        List<TranslationRequestValue> inputs=new ArrayList<>();
        for(String cue:cues)inputs.add(TranslationRequestValue.forText(cue));
        TranslationRequest request=new TranslationRequest.Builder().setTranslationRequestValues(inputs).build();
        CompletableFuture<TranslationResponse> result=new CompletableFuture<>();
        ready(context,language).translate(request,signal,Runnable::run,result::complete);
        TranslationResponse response=result.get(6,TimeUnit.SECONDS);
        if(response==null||response.getTranslationStatus()!=TranslationResponse.TRANSLATION_STATUS_SUCCESS)
            throw new IOException();
        List<String> output=new ArrayList<>();
        for(int i=0;i<cues.size();i++){
            TranslationResponseValue value=response.getTranslationResponseValues().get(i);
            if(value==null||value.getStatusCode()!=TranslationResponseValue.STATUS_SUCCESS||value.getText()==null)
                throw new IOException();
            output.add(SubtitlePolicy.clean(value.getText().toString()));
        }
        return output;
    }
}
